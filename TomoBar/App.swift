import SwiftUI
import LaunchAtLogin
#if SPARKLE
import Sparkle
#endif

extension NSImage.Name {
    static let idle = Self("BarIconIdle")
    static let work = Self("BarIconWork")
    static let shortRest = Self("BarIconShortRest")
    static let longRest = Self("BarIconLongRest")
    static let pause = Self("BarIconPause")
}

private enum UIConstants {
    static let fontSizeIncrement: CGFloat = 2
    static let ptMonoFontName = "PT Mono"
    static let ptMonoFontSizeIncrement: CGFloat = 1
    static let sfMonoFontName = "SF Mono"
    static let sfMonoFontSizeIncrement: CGFloat = 1
    static let buttonCornerRadius: CGFloat = 4
    static let grayBackgroundMaxAlpha: CGFloat = 10.0  // Divider for opacity calculation
    static let longPressMinDuration: TimeInterval = 0.5
}

@main
struct TBApp: App {
    @NSApplicationDelegateAdaptor(TBStatusItem.self) var appDelegate

    init() {
        TBStatusItem.shared = appDelegate
        LaunchAtLogin.migrateIfNeeded()
        logger.append(event: TBLogEventAppStart())
    }

    var body: some Scene {
        Settings {}
    }
}

class TBStatusItem: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var popover = NSPopover()
    var statusBarItem: NSStatusItem?
    static var shared: TBStatusItem!
    private var timer: TBTimer!
    /*
     Built on open and released on close. Keeping an NSHostingView alive while
     the popover is hidden leaves a live SwiftUI view graph attached to the
     window, which AppKit keeps re-laying-out and which the timer's per-second
     @Published updates keep invalidating.
     */
    private var hostingView: NSHostingView<TBPopoverView>?
    private var activeChildView = ChildView.intervals
    // Cached status bar title state, so a repeated title is not re-rendered
    private var appliedTitle: String?
    private var appliedFontMode: TimerFontMode?
    private var appliedBackgroundOpacity: Int?
    private var hasAppliedTitle = false
    private var cachedTitleAttributes: [NSAttributedString.Key: Any]?
    private var longPressWorkItem: DispatchWorkItem?
    private var longPressTriggered = false
    private var doubleClickWorkItem: DispatchWorkItem?
    private var clickCount = 0
    private let doubleClickTimeInterval: TimeInterval = 0.3
    #if SPARKLE
    private let updaterController: SPUStandardUpdaterController
    private let userDriverDelegate = TBStatusItemUserDriverDelegate()
    #endif

    // Read display settings directly from AppStorage
    @AppStorage("timerFontMode") private var timerFontMode = Default.timerFontMode
    @AppStorage("grayBackgroundOpacity") private var grayBackgroundOpacity = Default.grayBackgroundOpacity
    @AppStorage("rightClickAction") private var rightClickAction = Default.rightClickAction
    @AppStorage("longRightClickAction") private var longRightClickAction = Default.longRightClickAction
    @AppStorage("doubleRightClickAction") private var doubleRightClickAction = Default.doubleRightClickAction

    override init() {
        #if SPARKLE
        updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: userDriverDelegate)
        #endif
        super.init()
    }

    func applicationDidFinishLaunching(_: Notification) {
        timer = TBTimer()

        popover.behavior = .transient
        popover.delegate = self
        // Content view controller is created on open and dropped on close

        statusBarItem = NSStatusBar.system.statusItem(
            withLength: NSStatusItem.variableLength
        )
        statusBarItem?.button?.imagePosition = .imageLeft
        statusBarItem?.button?.wantsLayer = true
        statusBarItem?.button?.layer?.cornerRadius = UIConstants.buttonCornerRadius
        setIcon(name: .idle)
        statusBarItem?.button?.sendAction(on: [.leftMouseUp, .rightMouseDown, .rightMouseUp])
        statusBarItem?.button?.action = #selector(TBStatusItem.handleClick(_:))

        timer.updateDisplay()
        timer.startOnLaunch()
    }

    @objc func handleClick(_ sender: AnyObject?) {
        let event = NSApp.currentEvent

        switch event?.type {
        case .leftMouseUp:
            togglePopover(nil)
        case .rightMouseDown:
            longPressTriggered = false
            longPressWorkItem = DispatchWorkItem {
                self.longPressTriggered = true
                self.performLongPressAction()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + UIConstants.longPressMinDuration, execute: longPressWorkItem!)
        case .rightMouseUp:
            longPressWorkItem?.cancel()
            longPressWorkItem = nil
            if !longPressTriggered {
                if doubleRightClickAction == .off {
                    performAction(rightClickAction)
                } else {
                    clickCount += 1
                    doubleClickWorkItem?.cancel()
                    let workItem = DispatchWorkItem { [weak self] in
                        guard let self = self else { return }
                        if self.clickCount == 1 {
                            self.performAction(self.rightClickAction)
                        } else if self.clickCount >= 2 {
                            self.performAction(self.doubleRightClickAction)
                        }
                        self.clickCount = 0
                    }
                    doubleClickWorkItem = workItem
                    DispatchQueue.main.asyncAfter(deadline: .now() + doubleClickTimeInterval, execute: workItem)
                }
            }
        default:
            break
        }
    }

    private func performLongPressAction() {
        performAction(longRightClickAction)
    }

    private func performAction(_ action: RightClickAction) {
        switch action {
        case .off:
            return
        case .startStop:
            timer.startStop()
        case .pauseResume:
            timer.pauseResume()
        case .addMinute:
            timer.addMinutes(1)
        case .addFiveMinutes:
            timer.addMinutes(5)
        case .skipInterval:
            timer.skipInterval()
        }
    }

    func applicationWillTerminate(_: Notification) {
        _ = timer.dnd.setImmediate(focus: false)
    }

    func setTitle(title: String?) {
        let fontMode = timerFontMode
        let backgroundOpacity = grayBackgroundOpacity

        /*
         Called once a second for the whole life of the timer, including in
         .disabled mode where the title is always nil. Re-assigning
         attributedTitle re-lays-out the variable-length status item, so skip
         the whole thing when nothing it depends on has changed.
         */
        if hasAppliedTitle,
           title == appliedTitle,
           fontMode == appliedFontMode,
           backgroundOpacity == appliedBackgroundOpacity {
            return
        }

        let attributes = titleAttributes(for: fontMode)

        // Update button background: only show gray background when title is shown
        if title == nil || backgroundOpacity == 0 {
            statusBarItem?.button?.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            let alpha = CGFloat(backgroundOpacity) / UIConstants.grayBackgroundMaxAlpha  // Convert 0-10 to 0.0-1.0
            statusBarItem?.button?.layer?.backgroundColor = NSColor.systemGray.withAlphaComponent(alpha).cgColor
        }

        let attributedTitle = NSAttributedString(
            string: title != nil ? " \(title!)" : "",
            attributes: attributes
        )
        statusBarItem?.button?.attributedTitle = attributedTitle

        appliedTitle = title
        appliedFontMode = fontMode
        appliedBackgroundOpacity = backgroundOpacity
        hasAppliedTitle = true
    }

    private func titleAttributes(for fontMode: TimerFontMode) -> [NSAttributedString.Key: Any] {
        // The font and paragraph style only depend on the font mode
        if fontMode == appliedFontMode, let cachedTitleAttributes {
            return cachedTitleAttributes
        }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = NSTextAlignment.center

        let font: NSFont
        switch fontMode {
        case .fontSystem:
            // System monospaced digit font
            font = NSFont.monospacedDigitSystemFont(ofSize: 0, weight: .regular)
        case .ptMono:
            // PT Mono font
            let fontSize = NSFont.systemFontSize + UIConstants.ptMonoFontSizeIncrement
            font = NSFont(name: UIConstants.ptMonoFontName, size: fontSize) ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        case .sfMono:
            // SF Mono font
            let fontSize = NSFont.systemFontSize + UIConstants.sfMonoFontSizeIncrement
            font = NSFont(name: UIConstants.sfMonoFontName, size: fontSize) ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }

        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key.font: font,
            NSAttributedString.Key.paragraphStyle: paragraphStyle,
            NSAttributedString.Key.baselineOffset: 0
        ]
        cachedTitleAttributes = attributes
        return attributes
    }

    func setIcon(name: NSImage.Name) {
        statusBarItem?.button?.image = NSImage(named: name)
    }

    private func installHostingView() {
        guard hostingView == nil else {
            return
        }

        let rootView = TBPopoverView(
            timer: timer,
            activeChildView: Binding(
                get: { [unowned self] in self.activeChildView },
                set: { [unowned self] newValue in self.activeChildView = newValue }
            )
        )
        let hosting = NSHostingView(rootView: rootView)
        /*
         A fresh content view controller each time, rather than reassigning an
         existing controller's `view`: NSPopover wires its window from the
         controller it is given, and does not pick up a view swapped in behind
         it, which leaves the popover opening empty.
         */
        let contentViewController = NSViewController()
        contentViewController.view = hosting
        popover.contentViewController = contentViewController
        popover.contentSize = hosting.intrinsicContentSize
        hostingView = hosting
    }

    private func tearDownHostingView() {
        /*
         The popover can be reopened before this runs (it is deferred by one
         runloop turn), in which case the view is in use again - leave it.
         */
        guard !popover.isShown, hostingView != nil else {
            return
        }

        // Dropping the controller releases the hosting view and its view graph
        popover.contentViewController = nil
        hostingView = nil
    }

    func showPopover(_: AnyObject?) {
        if let button = statusBarItem?.button {
            installHostingView()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: NSRectEdge.minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    func closePopover(_ sender: AnyObject?) {
        popover.performClose(sender)
    }

    /*
     Covers every way the popover goes away, including the .transient dismissal
     that happens when the user clicks elsewhere without going through
     closePopover.
     */
    func popoverDidClose(_: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.tearDownHostingView()
        }
    }

    func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            closePopover(sender)
        } else {
            showPopover(sender)
        }
    }

    func checkForUpdates() {
        #if SPARKLE
        updaterController.checkForUpdates(nil)
        #else
        // Updates are managed by the App Store or not available
        NSLog("TomoBar: Auto-update is not available in this build")
        #endif
    }
}

#if SPARKLE
class TBStatusItemUserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool {
        return true
    }
}
#endif
