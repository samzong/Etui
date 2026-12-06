import AppKit

struct FnKeyState: Equatable, Sendable {
    private(set) var armed = false

    mutating func flagsChanged(_ flags: CGEventFlags) -> Bool {
        let others: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        if !flags.isDisjoint(with: others) {
            armed = false
            return false
        }
        let hasFn = flags.contains(.maskSecondaryFn)
        if hasFn {
            armed = true
            return false
        }
        if armed {
            armed = false
            return true
        }
        return false
    }

    mutating func keyDown() {
        armed = false
    }

    mutating func reset() {
        armed = false
    }
}

private final class FnMonitor: @unchecked Sendable {
    private let onTrigger: @Sendable () -> Void
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var state = FnKeyState()

    var isRunning: Bool {
        tap != nil
    }

    init(onTrigger: @escaping @Sendable () -> Void) {
        self.onTrigger = onTrigger
    }

    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        guard AXIsProcessTrusted() else { return false }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<FnMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                monitor.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: context
        ) else {
            return false
        }
        tap = port
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        return true
    }

    func stop() {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        tap = nil
        source = nil
        state.reset()
    }

    private func handle(type: CGEventType, event: CGEvent) {
        dispatchPrecondition(condition: .onQueue(.main))
        switch type {
        case .flagsChanged:
            if state.flagsChanged(event.flags) {
                let fire = onTrigger
                DispatchQueue.main.async { fire() }
            }
        case .keyDown:
            state.keyDown()
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            state.reset()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        default:
            break
        }
    }
}

@MainActor
private final class DotView: NSView {
    var onHover: ((Bool) -> Void)?
    var onClick: (() -> Void)?
    var radius: CGFloat = 5 {
        didSet { needsDisplay = true }
    }

    private var generation = 0

    override func draw(_: NSRect) {
        let diameter = radius * 2
        let rect = NSRect(
            x: (bounds.width - diameter) / 2,
            y: (bounds.height - diameter) / 2,
            width: diameter,
            height: diameter
        )
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: rect).fill()
    }

    func animate(to target: CGFloat) {
        generation &+= 1
        let expected = generation
        let start = radius
        let steps = 10
        for step in 1 ... steps {
            let t = CGFloat(step) / CGFloat(steps)
            let eased = t * t * (3 - 2 * t)
            let value = start + (target - start) * eased
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(step)) { [weak self] in
                guard let self, generation == expected else { return }
                radius = value
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    override func mouseUp(with _: NSEvent) { onClick?() }
    override func mouseEntered(with _: NSEvent) { onHover?(true) }
    override func mouseExited(with _: NSEvent) { onHover?(false) }
}

@MainActor
private final class SelectionDot {
    private let panel: NSPanel
    private let dot = DotView()
    var onClick: (() -> Void)?

    var isVisible: Bool {
        panel.isVisible
    }

    init() {
        let size = RewriteLayout.dotSize
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: size, height: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        dot.frame = NSRect(x: 0, y: 0, width: size, height: size)
        dot.autoresizingMask = [.width, .height]
        panel.contentView = dot
        dot.onHover = { [weak self] hovered in
            self?.dot.animate(to: hovered ? 10 : 5)
        }
        dot.onClick = { [weak self] in
            self?.onClick?()
        }
    }

    func show(near bounds: CGRect) {
        let point = NSPoint(x: bounds.midX, y: bounds.midY)
        guard let screen = screenFor(point: point) else { return }
        let origin = RewriteLayout.dotOrigin(near: bounds, visible: screen.visibleFrame)
        dot.radius = 5
        panel.setFrameOrigin(origin)
        panel.orderFront(nil)
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        dot.radius = 5
    }
}

@MainActor
final class RewriteController {
    static let dotEnabledKey = "rewriteDot"

    private let clipboard: Clipboard
    private let defaults: UserDefaults
    private let panel: RewritePanel
    private let dot = SelectionDot()
    private var fnMonitor: FnMonitor?
    private var mouseMonitor: Any?
    private var keyUpMonitor: Any?
    private var keyDownMonitor: Any?
    private var appObserver: NSObjectProtocol?
    private var activeSnapshot: SelectionSnapshot?
    private var readTask: Task<Void, Never>?
    private var started = false
    private(set) var dotEnabled: Bool

    init(clipboard: Clipboard, defaults: UserDefaults = .standard) {
        self.clipboard = clipboard
        self.defaults = defaults
        dotEnabled = defaults.object(forKey: Self.dotEnabledKey) as? Bool ?? true
        panel = RewritePanel(clipboard: clipboard)
        panel.onDismiss = { [weak self] in
            self?.scheduleRecheck()
        }
        dot.onClick = { [weak self] in
            guard let self, !panel.isApplying, readTask == nil, let snapshot = activeSnapshot else { return }
            hideDot()
            panel.present(for: snapshot)
        }
    }

    func start() {
        guard !started else { return }
        started = true
        RewriteCommands.seedDefaults()
        fnMonitor = FnMonitor { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerFromFn()
            }
        }
        fnMonitor?.start()
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hideDot()
                self?.ensureFnMonitor()
            }
        }
        if dotEnabled {
            installSelectionMonitors()
        }
    }

    func stop() {
        started = false
        readTask?.cancel()
        readTask = nil
        fnMonitor?.stop()
        fnMonitor = nil
        removeSelectionMonitors()
        if let appObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appObserver)
            self.appObserver = nil
        }
        hideDot()
        panel.dismiss(hiding: false)
    }

    func setDotEnabled(_ value: Bool) {
        dotEnabled = value
        defaults.set(value, forKey: Self.dotEnabledKey)
        guard started else { return }
        if value {
            installSelectionMonitors()
        } else {
            removeSelectionMonitors()
            hideDot()
        }
    }

    private func ensureFnMonitor() {
        guard started, let fnMonitor, !fnMonitor.isRunning, AXIsProcessTrusted() else { return }
        fnMonitor.start()
    }

    private func installSelectionMonitors() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                self?.checkSelection()
            }
        }
        keyUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyUp) { [weak self] event in
            let mods = event.modifierFlags
            let shift = mods.contains(.shift)
            let cmdA = mods.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "a"
            guard shift || cmdA else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                self?.checkSelection()
            }
        }
        keyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard mods.isDisjoint(with: [.command, .control, .shift]) else { return }
            Task { @MainActor [weak self] in
                self?.hideDot()
            }
        }
    }

    private func removeSelectionMonitors() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
        mouseMonitor = nil
        keyUpMonitor = nil
        keyDownMonitor = nil
    }

    private func checkSelection() {
        guard started, dotEnabled, !panel.isVisible, !panel.isApplying, readTask == nil, AXIsProcessTrusted() else { return }
        guard let snapshot = Selection.readFocused(skippingSelf: true) else {
            hideDot()
            return
        }
        var effective = snapshot
        if effective.bounds == nil {
            effective.bounds = Selection.mouseBounds()
        }
        activeSnapshot = effective
        if let bounds = effective.bounds {
            dot.show(near: bounds)
        }
    }

    private func hideDot() {
        dot.hide()
        activeSnapshot = nil
    }

    private func scheduleRecheck() {
        guard started, dotEnabled else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.checkSelection()
        }
    }

    private func triggerFromFn() {
        guard !panel.isApplying, readTask == nil else { return }
        if panel.isVisible {
            panel.dismiss()
            return
        }
        guard Tile.granted() else { return }
        ensureFnMonitor()
        if let snapshot = Selection.readFocused(skippingSelf: true) {
            hideDot()
            panel.present(for: snapshot)
            return
        }
        readTask = Task { [weak self] in
            defer { self?.readTask = nil }
            guard let self,
                  let snapshot = await Selection.readClipboard(clipboard: clipboard, skippingSelf: true),
                  !Task.isCancelled, started, !panel.isVisible, !panel.isApplying
            else { return }
            hideDot()
            panel.present(for: snapshot)
        }
    }
}
