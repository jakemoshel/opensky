import AppKit
import Carbon
import SkydriftClient
import SwiftUI

/// A key with modifiers, or the standalone Control + Option chord.
struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    /// The key alone, as it is shown ("Space", "K").
    var key: String
    var modifiers: UInt

    static let standard = Shortcut(keyCode: UInt32(kVK_Space), key: "Space", modifiers: NSEvent.ModifierFlags.control.rawValue)
    static let controlOption = Shortcut(keyCode: UInt32(kVK_Control), key: "", modifiers: controlOptionFlags.rawValue)
    static let controlOptionFlags: NSEvent.ModifierFlags = [.control, .option]
    static let shortcutFlags: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    private static let order: [(NSEvent.ModifierFlags, String, Int)] = [
        (.control, "⌃", controlKey), (.option, "⌥", optionKey), (.shift, "⇧", shiftKey), (.command, "⌘", cmdKey),
    ]
    private static let names: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    init(keyCode: UInt32, key: String, modifiers: UInt) {
        self.keyCode = keyCode
        self.key = key
        self.modifiers = modifiers
    }

    /// Nil without ⌃, ⌥ or ⌘: the key alone must keep working in every app.
    init?(_ e: NSEvent) {
        let flags = e.modifierFlags.intersection(Self.shortcutFlags)
        guard !flags.isDisjoint(with: [.control, .option, .command]),
              let key = Self.names[Int(e.keyCode)] ?? e.charactersIgnoringModifiers?.uppercased(), !key.isEmpty else { return nil }
        self.init(keyCode: UInt32(e.keyCode), key: key, modifiers: flags.rawValue)
    }

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }
    /// "⌃Space".
    var text: String { Self.order.filter { flags.contains($0.0) }.map(\.1).joined() + key }
    var carbonModifiers: UInt32 { UInt32(Self.order.filter { flags.contains($0.0) }.reduce(0) { $0 | $1.2 }) }
    /// For showing it in a menu; empty when a menu cannot show the key.
    var menuKey: String { key == "Space" ? " " : key.count == 1 ? key.lowercased() : "" }
}

/// Carbon handles key combinations. AppKit monitors modifier-only shortcuts.
final class Hotkey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let id: EventHotKeyID
    private var monitors: [Any] = []
    private var pressed = false
    private let down: () -> Void
    private let up: () -> Void

    /// Nil when macOS or another app holds the shortcut.
    init?(_ shortcut: Shortcut, down: @escaping () -> Void, up: @escaping () -> Void) {
        self.down = down
        self.up = up
        id = EventHotKeyID(signature: OSType(0x4646_4C4C), id: (shortcut.carbonModifiers << 16) | shortcut.keyCode)
        if shortcut == .controlOption {
            guard let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
                self?.updateModifiers(event)
            }) else { return nil }
            monitors.append(global)
            if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
                self?.updateModifiers(event)
                return event
            }) {
                monitors.append(local)
            }
            return
        }
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let data, let event else { return OSStatus(eventNotHandledErr) }
            let hotkey = Unmanaged<Hotkey>.fromOpaque(data).takeUnretainedValue()
            var received = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &received) == noErr,
                  received.signature == hotkey.id.signature, received.id == hotkey.id.id else {
                return OSStatus(eventNotHandledErr)
            }
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            if down != hotkey.pressed {
                hotkey.pressed = down
                if down { hotkey.down() } else { hotkey.up() }
            }
            return noErr
        }, 2, &types, me, &handler) == noErr else { return nil }
        guard RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, id, GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref) == noErr else { return nil }
    }

    private func updateModifiers(_ event: NSEvent) {
        // Let the shortcut recorder receive the chord without activating SkyDrift.
        guard pressed || !ShortcutRecorder.isRecording else { return }
        let active = event.modifierFlags.intersection(Shortcut.shortcutFlags) == Shortcut.controlOptionFlags
        guard active != pressed else { return }
        pressed = active
        if active { down() } else { up() }
    }

    deinit {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

/// Click, then press the new shortcut. Esc keeps the old one.
struct ShortcutRecorder: View {
    let shortcut: Shortcut
    let onChange: (Shortcut) -> Void
    @State private var candidate: Shortcut?
    @State private var monitor: Any?

    var body: some View {
        Button(monitor == nil ? shortcut.text : "Press the new shortcut") { monitor == nil ? record() : stop() }
            .accessibilityLabel("Shortcut, \(shortcut.text)")
            .onDisappear(perform: stop)
    }

    private func record() {
        Self.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { e in
            if e.type == .flagsChanged {
                let flags = e.modifierFlags.intersection(Shortcut.shortcutFlags)
                if flags == Shortcut.controlOptionFlags, candidate == nil {
                    candidate = .controlOption
                } else if candidate == .controlOption, flags != Shortcut.controlOptionFlags, flags.isSubset(of: Shortcut.controlOptionFlags) {
                    stop()
                    onChange(.controlOption)
                } else if candidate == .controlOption, flags != Shortcut.controlOptionFlags {
                    candidate = nil
                }
                return e
            }
            if e.type == .keyUp {
                guard let candidate, candidate.keyCode == UInt32(e.keyCode) else { return e }
                stop()
                onChange(candidate)
                return nil
            }
            if e.isARepeat { return nil }
            if candidate == .controlOption { candidate = nil }
            if Int(e.keyCode) == kVK_Escape {
                stop()
            } else if let new = Shortcut(e) {
                candidate = new
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    fileprivate static var isRecording = false

    private func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            Self.isRecording = false
        }
        monitor = nil
        candidate = nil
    }
}
