import ApplicationServices
import CoreGraphics
import Foundation
import SkydriftCore

/// Where OS events go.
public enum PostTarget: Hashable, Sendable {
    /// The HID event stream (drive mode): moves the real pointer.
    case system
    /// One process (background mode): the real pointer does not move.
    case process(pid_t)
}

public protocol EventPoster: AnyObject {
    func post(_ e: OSEvent, to target: PostTarget) throws
    func withWindowCache<T>(_ body: () throws -> T) rethrows -> T
}

public extension EventPoster {
    func withWindowCache<T>(_ body: () throws -> T) rethrows -> T { try body() }
}

public enum PostError: Error, CustomStringConvertible, Equatable {
    case createFailed(String)
    case noPostAccess
    /// Stopped (Esc twice, a new utterance, user input) before the event went out.
    case cancelled
    case foregroundChanged
    public var description: String {
        switch self {
        case .createFailed(let k): return "could not create \(k) event"
        case .noPostAccess: return "no permission to post events (Accessibility)"
        case .cancelled: return "cancelled"
        case .foregroundChanged: return "stale_target"
        }
    }
}

/// Records events instead of posting them (dry-run and tests).
public final class RecordingPoster: EventPoster {
    public private(set) var log: [(OSEvent, PostTarget)] = []
    public init() {}
    public func post(_ e: OSEvent, to target: PostTarget) throws { log.append((e, target)) }
    public func clear() { log.removeAll() }
}

/// Builds CGEvents tagged with `Skydrift.eventTag` and posts them.
public final class CGEventPoster: EventPoster {
    let source: CGEventSource?
    /// Last position we sent to each target, used for button events without coordinates.
    var lastPoint: [PostTarget: CGPoint] = [:]
    /// Injectable window list provider for deterministic testing.
    var windowListProvider: () -> [[String: Any]]? = {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    }
    /// Active per-batch cache of normal on-screen windows keyed by pid.
    /// Guarded by `windowCacheLock` because `Executor.releaseAll()` can post
    /// from the main thread while `postAll()` exits `withWindowCache` on the exec queue.
    private let windowCacheLock = NSLock()
    private var batchWindowCache: [pid_t: [(id: CGWindowID, bounds: CGRect)]]?
    private var windowCacheDepth = 0

    public init() {
        source = CGEventSource(stateID: .privateState)
        source?.userData = Skydrift.eventTag
        // Let our events through right after real user input.
        source?.localEventsSuppressionInterval = 0
    }

    public func withWindowCache<T>(_ body: () throws -> T) rethrows -> T {
        windowCacheLock.withLock {
            if windowCacheDepth == 0 { batchWindowCache = [:] }
            windowCacheDepth += 1
        }
        defer {
            windowCacheLock.withLock {
                windowCacheDepth -= 1
                if windowCacheDepth == 0 { batchWindowCache = nil }
            }
        }
        return try body()
    }

    public static var canPost: Bool { CGPreflightPostEventAccess() }

    /// kCGMouseEventWindowUnderMousePointer(ThatCanHandleThisEvent).
    static let windowUnderPointer = CGEventField(rawValue: 91)!
    static let windowThatCanHandle = CGEventField(rawValue: 92)!

    private static func windows(for pid: pid_t, in info: [[String: Any]]) -> [(id: CGWindowID, bounds: CGRect)] {
        var result: [(id: CGWindowID, bounds: CGRect)] = []
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            result.append((id, r))
        }
        return result
    }

    private static func pickWindowID(from windows: [(id: CGWindowID, bounds: CGRect)], at p: CGPoint) -> CGWindowID? {
        for w in windows where w.bounds.contains(p) { return w.id }
        return windows.first?.id
    }

    /// The target app's on-screen window under `p`, else its frontmost normal window.
    public static func windowID(pid: pid_t, at p: CGPoint) -> CGWindowID? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        return pickWindowID(from: windows(for: pid, in: info), at: p)
    }

    func cachedWindowID(pid: pid_t, at p: CGPoint) -> CGWindowID? {
        if let cached = windowCacheLock.withLock({ batchWindowCache?[pid] }) {
            return Self.pickWindowID(from: cached, at: p)
        }
        guard let info = windowListProvider() else { return nil }
        let list = Self.windows(for: pid, in: info)
        windowCacheLock.withLock {
            if batchWindowCache != nil {
                batchWindowCache?[pid] = list
            }
        }
        return Self.pickWindowID(from: list, at: p)
    }

    func tag(_ ev: CGEvent, flags: UInt64) {
        ev.setIntegerValueField(.eventSourceUserData, value: Skydrift.eventTag)
        ev.flags = CGEventFlags(rawValue: flags)
    }

    func deliver(_ ev: CGEvent, _ target: PostTarget) {
        switch target {
        case .system: ev.post(tap: .cghidEventTap)
        case .process(let pid): ev.postToPid(pid)
        }
    }

    func mouseTypes(_ b: MouseButton) -> (down: CGEventType, up: CGEventType, drag: CGEventType, cg: CGMouseButton) {
        switch b {
        case .left: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged, .right)
        case .middle: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged, .center)
        }
    }

    func currentPoint(_ target: PostTarget) -> CGPoint {
        if let p = lastPoint[target] { return p }
        return CGEvent(source: nil)?.location ?? .zero
    }

    private var downCodes: [String: UInt16] = [:]

    public func post(_ e: OSEvent, to target: PostTarget) throws {
        let point = (e.x != nil && e.y != nil) ? CGPoint(x: e.x!, y: e.y!) : currentPoint(target)
        switch e.kind {
        case .sleep:
            if e.ms > 0 { usleep(useconds_t(e.ms) * 1000) }
        case .mouseMove, .mouseDown, .mouseUp, .mouseDrag:
            let t = mouseTypes(e.button)
            let type: CGEventType
            switch e.kind {
            case .mouseMove: type = .mouseMoved
            case .mouseDown: type = t.down
            case .mouseUp: type = t.up
            default: type = t.drag
            }
            guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: t.cg) else {
                throw PostError.createFailed(e.kind.rawValue)
            }
            if e.kind == .mouseDown || e.kind == .mouseUp {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickState))
            }
            if case .process(let pid) = target, let wid = cachedWindowID(pid: pid, at: point) {
                // Events posted to a process skip the window server's hit test;
                // without a window number AppKit cannot route the click.
                ev.setIntegerValueField(Self.windowUnderPointer, value: Int64(wid))
                ev.setIntegerValueField(Self.windowThatCanHandle, value: Int64(wid))
            }
            tag(ev, flags: e.flags)
            deliver(ev, target)
            lastPoint[target] = point
        case .keyDown, .keyUp:
            // Character keys follow the user's layout (AZERTY code 0 is "q").
            guard let key = e.key, let code = downCodes[key] ?? KeyboardLayout.shared.resolve(key),
                let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: e.kind == .keyDown)
            else { throw PostError.createFailed(e.kind.rawValue) }
            tag(ev, flags: e.flags)
            deliver(ev, target)
            downCodes[key] = e.kind == .keyDown ? code : nil
        case .unicode:
            let units = Array((e.text ?? "").utf16)
            for down in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                    throw PostError.createFailed("unicode")
                }
                units.withUnsafeBufferPointer { ev.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                tag(ev, flags: e.flags)
                deliver(ev, target)
            }
        case .scroll:
            guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(e.dy), wheel2: Int32(e.dx), wheel3: 0) else {
                throw PostError.createFailed("scroll")
            }
            ev.location = point
            tag(ev, flags: e.flags)
            deliver(ev, target)
        }
    }
}
