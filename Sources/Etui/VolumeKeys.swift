import AppKit
import IOKit.hidsystem

@MainActor
final class VolumeKeys: NSObject {
    private var tap: CFMachPort?

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(connect(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        connect()
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
    }

    @objc private func connect(_ notification: Notification? = nil) {
        guard tap == nil, AXIsProcessTrusted() else { return }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: 1 << NSEvent.EventType.systemDefined.rawValue,
            callback: { _, type, event, context in
                if let context, type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    MainActor.assumeIsolated {
                        let keys = Unmanaged<VolumeKeys>.fromOpaque(context).takeUnretainedValue()
                        if let tap = keys.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    }
                } else if event.flags.isDisjoint(with: [.maskShift, .maskAlternate, .maskControl, .maskCommand]),
                          let key = NSEvent(cgEvent: event), key.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS {
                    let code = key.data1 >> 16
                    if code == NX_KEYTYPE_SOUND_UP || code == NX_KEYTYPE_SOUND_DOWN {
                        event.flags.formUnion([.maskAlternate, .maskShift])
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
    }
}
