import AppKit
import SwiftUI

/// Pure, unit-testable gate preventing the classic macOS NSStatusItem + NSPopover
/// close-then-immediately-reopen race when an external dismiss races with the
/// status bar button click.
struct PopoverToggleGate: Sendable {
    enum CloseSource: Equatable, Sendable {
        case statusButtonToggle
        case internalAction
        case externalDismiss
    }

    enum ToggleDecision: Equatable, Sendable {
        case open
        case close
        case suppressReopen
    }

    let reopenSuppressInterval: TimeInterval
    private(set) var lastExternalCloseTime: TimeInterval?

    init(reopenSuppressInterval: TimeInterval = 0.25) {
        self.reopenSuppressInterval = reopenSuppressInterval
    }

    mutating func recordClose(source: CloseSource, at now: TimeInterval) {
        switch source {
        case .externalDismiss:
            lastExternalCloseTime = now
        case .statusButtonToggle, .internalAction:
            lastExternalCloseTime = nil
        }
    }

    mutating func decisionOnStatusButtonClick(isCurrentlyShown: Bool, at now: TimeInterval) -> ToggleDecision {
        if isCurrentlyShown {
            return .close
        }
        if let closedAt = lastExternalCloseTime {
            lastExternalCloseTime = nil
            let elapsed = now - closedAt
            if elapsed >= 0 && elapsed < reopenSuppressInterval {
                return .suppressReopen
            }
        }
        return .open
    }

    static func isPointInsideStatusButton(
        _ point: NSPoint,
        buttonScreenFrame: NSRect?,
        tolerance: CGFloat = 2.0
    ) -> Bool {
        guard let frame = buttonScreenFrame else { return false }
        return frame.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
    }
}

/// Manages the NSStatusItem in the macOS menu bar.
/// Renders a crisp white monochrome microphone icon and a dynamic status dot (🟢 Ready / 🟡 Permissions / 🔴 Paused).
final class StatusBarController: NSObject, NSPopoverDelegate {

    private let statusItem: NSStatusItem
    private let settings = AppSettings.shared
    private(set) var status: AppStatus = .idle
    private var popover: NSPopover?
    private var popoverToggleGate = PopoverToggleGate()
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?
    private var appActivateObserver: NSObjectProtocol?
    private var themeObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var axObserver: NSObjectProtocol?

    var onOpenSettings: (() -> Void)?
    var onOpenOnboarding: (() -> Void)?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        setupStatusItem()
        renderButton()
        setupPermissionsObserver()
    }

    deinit {
        if let themeObserver {
            DistributedNotificationCenter.default().removeObserver(themeObserver)
        }
        if let axObserver {
            DistributedNotificationCenter.default().removeObserver(axObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        removePopoverMonitors()
    }

    private func setupStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        // Trigger on mouseDown like native macOS menu bar extras so click-outside monitors
        // cannot dismiss the popover on mouseDown and cause mouseUp to reopen it.
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
    }

    private func setupPermissionsObserver() {
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.renderButton()
        }

        axObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.renderButton()
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.renderButton()
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.renderButton()
        }
    }

    // MARK: Actions

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.type == .rightMouseUp {
            toggleEnabled()
        } else {
            togglePopover(sender)
        }
    }

    private func toggleEnabled() {
        withAnimation {
            settings.enabled.toggle()
        }
        renderButton(animated: true)
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        let now = ProcessInfo.processInfo.systemUptime
        let isShown = popover?.isShown ?? false
        switch popoverToggleGate.decisionOnStatusButtonClick(isCurrentlyShown: isShown, at: now) {
        case .close:
            closePopover(source: .statusButtonToggle)
        case .open:
            showPopover(sender)
        case .suppressReopen:
            break
        }
    }

    private func showPopover(_ sender: NSStatusBarButton) {
        if popover != nil {
            closePopover(source: .internalAction)
        }
        renderButton()
        DictationHistory.shared.reload()

        let hosting = NSHostingController(
            rootView: MenuBarView(onClosePopover: { [weak self] in
                self?.closePopover(source: .internalAction)
            })
        )
        hosting.sizingOptions = .preferredContentSize

        let pop = NSPopover()
        pop.delegate = self
        pop.behavior = .applicationDefined
        pop.animates = true
        pop.contentViewController = hosting
        self.popover = pop

        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKey()

        installPopoverMonitors()
    }

    private func closePopover(source: PopoverToggleGate.CloseSource) {
        removePopoverMonitors()
        guard let pop = popover else { return }
        popover = nil
        popoverToggleGate.recordClose(source: source, at: ProcessInfo.processInfo.systemUptime)
        pop.delegate = nil
        pop.performClose(nil)
    }

    private func installPopoverMonitors() {
        removePopoverMonitors()

        // Global click-outside monitor (clicks delivered to other apps or desktop).
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            if PopoverToggleGate.isPointInsideStatusButton(
                NSEvent.mouseLocation,
                buttonScreenFrame: self.statusItemButtonFrame
            ) {
                return
            }
            self.closePopover(source: .externalDismiss)
        }

        // Local monitor for Escape key and clicks inside other SingAR windows (Settings/History/Onboarding).
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let pop = self.popover, pop.isShown else { return event }

            if event.type == .keyDown {
                if event.keyCode == 53 && RunLoop.current.currentMode != .eventTracking {
                    self.closePopover(source: .externalDismiss)
                    return nil
                }
                return event
            }

            if RunLoop.current.currentMode == .eventTracking {
                return event
            }
            if PopoverToggleGate.isPointInsideStatusButton(
                NSEvent.mouseLocation,
                buttonScreenFrame: self.statusItemButtonFrame
            ) {
                return event
            }

            let popoverWindow = pop.contentViewController?.view.window
            let clickedWindow = event.window
            let isInsidePopoverOrStatus = (clickedWindow === popoverWindow)
                || (clickedWindow?.parent === popoverWindow)
                || (clickedWindow === self.statusItem.button?.window)
                || ((clickedWindow?.level.rawValue ?? 0) >= NSWindow.Level.popUpMenu.rawValue)

            if !isInsidePopoverOrStatus {
                self.closePopover(source: .externalDismiss)
            }
            return event
        }

        // Dismiss popover when user switches to another app via keyboard (e.g., Cmd+Tab).
        let myPID = ProcessInfo.processInfo.processIdentifier
        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let pop = self.popover, pop.isShown else { return }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != myPID {
                self.closePopover(source: .externalDismiss)
            }
        }
    }

    private func removePopoverMonitors() {
        if let globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivateObserver)
            self.appActivateObserver = nil
        }
    }

    // MARK: NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        popover = nil
        removePopoverMonitors()
        popoverToggleGate.recordClose(source: .externalDismiss, at: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: Status Updates

    func setStatus(_ newStatus: AppStatus) {
        guard status != newStatus else { return }
        status = newStatus
        renderButton(animated: true)
    }

    func flashStatus() {
        guard let button = statusItem.button else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            button.alphaValue = 0.2
        }, completionHandler: { [weak self] in
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                button.alphaValue = 1.0
            }, completionHandler: { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.renderButton(animated: true)
                }
            })
        })
    }

    var statusItemButtonFrame: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let frameInWindow = button.convert(button.bounds, to: nil)
        return window.convertToScreen(frameInWindow)
    }

    // MARK: Combined Menu Bar Button Rendering (Microphone + Status Dot)

    func renderButton(animated: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let button = self.statusItem.button else { return }

            let isEnabled = self.settings.enabled
            let permissionsOk = PermissionChecker.shared.allGranted

            // 1. Determine Status Dot Color
            let dotColor: NSColor
            if !isEnabled {
                dotColor = .systemRed       // 🔴 Paused
            } else if !permissionsOk {
                dotColor = .systemOrange    // 🟡 Missing permissions
            } else {
                dotColor = .systemGreen     // 🟢 Active & Ready
            }

            // 2. Microphone Glyph Styling
            let isDark = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")
                || (button.window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
                || (NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            let baseColor: NSColor = isDark ? .white : NSColor(white: 0.1, alpha: 1.0)
            let activeColor = (self.status != .idle && isEnabled) ? self.status.color : baseColor

            let symbolName = isEnabled ? self.status.symbol : "mic.slash"
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            let colorConfig = NSImage.SymbolConfiguration(paletteColors: [activeColor])
            let finalConfig = config.applying(colorConfig)

            guard let glyph = NSImage(systemSymbolName: symbolName, accessibilityDescription: self.status.tooltip)?
                .withSymbolConfiguration(finalConfig) else { return }

            let totalWidth: CGFloat = 28
            let totalHeight: CGFloat = 18

            let combinedImage = NSImage(size: NSSize(width: totalWidth, height: totalHeight), flipped: false) { rect in
                // Draw Microphone icon on the left
                let glyphRect = NSRect(
                    x: 0,
                    y: (totalHeight - glyph.size.height) / 2,
                    width: glyph.size.width,
                    height: glyph.size.height
                )

                // High-precision mask fill to guarantee pure white in dark mode
                if let cgImage = glyph.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    let ctx = NSGraphicsContext.current?.cgContext
                    ctx?.saveGState()
                    ctx?.clip(to: glyphRect, mask: cgImage)
                    activeColor.setFill()
                    ctx?.fill(glyphRect)
                    ctx?.restoreGState()
                } else {
                    activeColor.set()
                    glyph.draw(in: glyphRect)
                }

                // Draw Status Circle Dot on the right (🟢/🟡/🔴)
                let dotSize: CGFloat = 6.0
                let dotRect = NSRect(
                    x: totalWidth - dotSize - 1,
                    y: (totalHeight - dotSize) / 2,
                    width: dotSize,
                    height: dotSize
                )
                let path = NSBezierPath(ovalIn: dotRect)
                dotColor.setFill()
                path.fill()

                return true
            }

            button.image = combinedImage
            button.toolTip = isEnabled ? (permissionsOk ? self.status.tooltip : "Требуются разрешения") : "SingAR на паузе"
        }
    }
}
