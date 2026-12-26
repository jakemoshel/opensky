import AppKit
import ApplicationServices

/// Thin, fail-soft wrapper over the Accessibility API. Every call returns nil
/// or false instead of throwing, so the executor can fall back to events.
public struct AXNode: CustomStringConvertible {
    public let element: AXUIElement

    public init(_ element: AXUIElement) { self.element = element }

    /// Longest wait for one answer from another app, in seconds.
    public static let messagingTimeout: Float = 0.25

    /// Set once on the system-wide element, which is the default for every
    /// element of this process. A timeout set on an app element does not
    /// carry over to its children.
    private static let globalTimeout: Void = {
        _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), messagingTimeout)
    }()

    public static func application(pid: pid_t) -> AXNode {
        _ = globalTimeout
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        return AXNode(app)
    }
    public static var systemWide: AXNode { AXNode(AXUIElementCreateSystemWide()) }

    public func attr(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return err == .success ? value : nil
    }

    /// Several attributes in one round trip, returning the underlying AXError
    /// so callers can short-circuit immediately on `.cannotComplete` / timeout.
    func attrsWithError(_ names: [String]) -> (values: [String: CFTypeRef]?, error: AXError) {
        var out: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &out)
        guard err == .success, let values = out as? [CFTypeRef], values.count == names.count else {
            return (nil, err)
        }
        var dict: [String: CFTypeRef] = [:]
        dict.reserveCapacity(names.count)
        for (name, v) in zip(names, values) {
            // Missing attributes come back as an AXValue wrapping an AXError, or as null.
            if !(CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetType(v as! AXValue) == .axError) && CFGetTypeID(v) != CFNullGetTypeID() {
                dict[name] = v
            }
        }
        return (dict, .success)
    }

    /// Several attributes in one round trip. Attributes the element lacks are
    /// left out; nil when the app did not answer.
    public func attrs(_ names: [String]) -> [String: CFTypeRef]? {
        attrsWithError(names).values
    }

    static func stringValue(_ v: CFTypeRef?) -> String? {
        guard let v else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    public func string(_ name: String) -> String? {
        Self.stringValue(attr(name))
    }

    public var role: String { string(kAXRoleAttribute) ?? "" }
    public var subrole: String { string(kAXSubroleAttribute) ?? "" }
    public var title: String { string(kAXTitleAttribute) ?? "" }
    public var identifier: String { string(kAXIdentifierAttribute) ?? "" }
    public var label: String { string(kAXDescriptionAttribute) ?? "" }
    public var value: String? { string(kAXValueAttribute) }
    public var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(element, &p)
        return p
    }

    public var children: [AXNode] {
        guard let arr = attr(kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        return arr.map(AXNode.init)
    }

    public var parent: AXNode? {
        guard let v = attr(kAXParentAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    public var focused: AXNode? {
        guard let v = attr(kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    public var windows: [AXNode] {
        guard let arr = attr(kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return arr.map(AXNode.init)
    }

    func node(_ name: String) -> AXNode? {
        guard let v = attr(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    /// Every window we can reach. `AXWindows` can come back empty (for example
    /// while the app's windows sit on another Space), so also try the main and
    /// focused window, the focused element's window, and window children.
    public var allWindows: [AXNode] {
        guard let v = attrs([
            kAXWindowsAttribute,
            kAXMainWindowAttribute,
            kAXFocusedWindowAttribute,
            kAXFocusedUIElementAttribute,
            kAXChildrenAttribute,
        ]) else { return [] }
        var out = (v[kAXWindowsAttribute] as? [AXUIElement] ?? []).map(AXNode.init)
        func appendUnique(_ w: AXNode) {
            if !out.contains(where: { CFEqual($0.element, w.element) }) { out.append(w) }
        }
        if let main = v[kAXMainWindowAttribute], CFGetTypeID(main) == AXUIElementGetTypeID() {
            appendUnique(AXNode(main as! AXUIElement))
        }
        if let fw = v[kAXFocusedWindowAttribute], CFGetTypeID(fw) == AXUIElementGetTypeID() {
            appendUnique(AXNode(fw as! AXUIElement))
        }
        if let fe = v[kAXFocusedUIElementAttribute], CFGetTypeID(fe) == AXUIElementGetTypeID() {
            let focusedNode = AXNode(fe as! AXUIElement)
            if let fv = focusedNode.attrs([kAXWindowAttribute, kAXRoleAttribute]) {
                if let win = fv[kAXWindowAttribute], CFGetTypeID(win) == AXUIElementGetTypeID() {
                    appendUnique(AXNode(win as! AXUIElement))
                }
                if Self.stringValue(fv[kAXRoleAttribute]) == "AXWindow" {
                    appendUnique(focusedNode)
                }
            }
        }
        if let kids = v[kAXChildrenAttribute] as? [AXUIElement] {
            for raw in kids {
                let c = AXNode(raw)
                if !out.contains(where: { CFEqual($0.element, c.element) }), c.role == "AXWindow" {
                    out.append(c)
                }
            }
        }
        return out
    }

    /// All text of a web page in one question. Browsers answer it, native apps do not.
    var allText: String? {
        guard let start = attr("AXStartTextMarker"), let end = attr("AXEndTextMarker"),
              let range = attr("AXTextMarkerRangeForUnorderedTextMarkers", of: [start, end] as CFArray),
              let text = attr("AXStringForTextMarkerRange", of: range) as? String, !text.isEmpty
        else { return nil }
        return text
    }

    private func attr(_ name: String, of parameter: CFTypeRef) -> CFTypeRef? {
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &out) == .success else { return nil }
        return out
    }

    /// Frame in Quartz global points (top-left origin).
    public var frame: CGRect? {
        guard let v = attrs([kAXPositionAttribute, kAXSizeAttribute]),
              let p = v[kAXPositionAttribute], let s = v[kAXSizeAttribute] else { return nil }
        return Self.rect(position: p, size: s)
    }

    static func rect(position p: CFTypeRef, size s: CFTypeRef) -> CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    public var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let arr = names as? [String] else { return [] }
        return arr
    }

    public func isSettable(_ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    /// `.cannotComplete` means the app may or may not have done it.
    public func perform(_ action: String) -> AXError { AXUIElementPerformAction(element, action as CFString) }

    public func set(_ name: String, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(element, name as CFString, value)
    }

    func elementWithError(at point: CGPoint) -> (node: AXNode?, error: AXError) {
        var out: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &out)
        guard err == .success, let e = out else { return (nil, err) }
        return (AXNode(e), .success)
    }

    /// Hit test. On an application element the app itself answers, so this
    /// works even when other windows cover the point.
    public func element(at point: CGPoint) -> AXNode? {
        elementWithError(at: point).node
    }

    func elementOrDeepestWithTimeout(at p: CGPoint) -> (node: AXNode?, timedOut: Bool) {
        let (rawHit, err) = elementWithError(at: p)
        if err == .cannotComplete { return (nil, true) }

        // Inactive apps can answer with an element that does not hold the point
        // (often their menu bar); ignore such hits.
        var hit: (node: AXNode, role: String)?
        if let h = rawHit {
            let (v, attrErr) = h.attrsWithError([kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute])
            if attrErr == .cannotComplete { return (nil, true) }
            let role = Self.stringValue(v?[kAXRoleAttribute]) ?? ""
            if role == "AXApplication" {
                hit = (h, role)
            } else if let pos = v?[kAXPositionAttribute], let size = v?[kAXSizeAttribute],
                      Self.rect(position: pos, size: size)?.contains(p) == true {
                hit = (h, role)
            }
        }
        // A hit on a leaf is final; a hit on a container (window, group) is
        // refined by walking down, because some apps answer coarse hit tests
        // when their window is not on the current Space.
        let containers: Set<String> = ["AXApplication", "AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea"]
        if let h = hit, !containers.contains(h.role) { return (h.node, false) }
        var best: (AXNode, CGFloat)?
        let roots = hit.map { $0.role == "AXApplication" ? allWindows : [$0.node] } ?? allWindows
        var stack: [AXNode] = []
        for root in roots {
            let (rv, rErr) = root.attrsWithError([kAXPositionAttribute, kAXSizeAttribute])
            if rErr == .cannotComplete { return (best?.0, true) }
            if let pos = rv?[kAXPositionAttribute], let size = rv?[kAXSizeAttribute],
               Self.rect(position: pos, size: size)?.contains(p) == true {
                stack.append(root)
            }
        }
        var seen = 0
        while let n = stack.popLast(), seen < 3000 {
            seen += 1
            let (nv, nErr) = n.attrsWithError([kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute])
            if nErr == .cannotComplete { return (best?.0, true) }
            guard let pos = nv?[kAXPositionAttribute], let size = nv?[kAXSizeAttribute],
                  let f = Self.rect(position: pos, size: size), f.contains(p) else { continue }
            let area = f.width * f.height
            if best == nil || area <= best!.1 { best = (n, area) }
            if let kids = nv?[kAXChildrenAttribute] as? [AXUIElement] {
                stack.append(contentsOf: kids.map(AXNode.init))
            }
        }
        return (best?.0, false)
    }

    /// Hit test with a fallback: when the app does not answer the hit test
    /// (seen right after launch), walk its windows for the smallest element
    /// whose frame holds the point.
    public func elementOrDeepest(at p: CGPoint) -> AXNode? {
        elementOrDeepestWithTimeout(at: p).node
    }

    /// Depth-first search, bounded so a huge tree cannot stall the executor.
    public func first(maxNodes: Int = 4000, where match: (AXNode) -> Bool) -> AXNode? {
        var stack = [self]
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if match(n) { return n }
            stack.append(contentsOf: n.children.reversed())
        }
        return nil
    }

    public static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    public static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
        "AXLink", "AXDisclosureTriangle", "AXMenuBarItem", "AXTab",
    ]

    public var isText: Bool { Self.textRoles.contains(role) }
    public var isPressable: Bool { Self.pressRoles.contains(role) || actions.contains(kAXPressAction) && role != "AXWindow" }

    /// A password field (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField). Its value is never read back or reported.
    public var isSecure: Bool {
        guard let v = attrs([kAXRoleAttribute, kAXSubroleAttribute]) else { return false }
        return AXSearch.isSecure(role: Self.stringValue(v[kAXRoleAttribute]) ?? "",
                                 subrole: Self.stringValue(v[kAXSubroleAttribute]) ?? "")
    }

    static func buildSummary(from attrs: [String: CFTypeRef]?, fetchValue: () -> String?) -> [String: String] {
        guard let attrs else { return ["role": ""] }
        let role = stringValue(attrs[kAXRoleAttribute]) ?? ""
        let subrole = stringValue(attrs[kAXSubroleAttribute]) ?? ""
        var d = ["role": role]
        if let t = stringValue(attrs[kAXTitleAttribute]), !t.isEmpty { d["title"] = t }
        if let id = stringValue(attrs[kAXIdentifierAttribute]), !id.isEmpty { d["id"] = id }
        if let l = stringValue(attrs[kAXDescriptionAttribute]), !l.isEmpty { d["label"] = l }
        // Invariant: NEVER fetch kAXValueAttribute before checking role/subrole is not a secure text field.
        if !AXSearch.isSecure(role: role, subrole: subrole), let v = fetchValue(), !v.isEmpty {
            d["value"] = String(v.prefix(200))
        }
        return d
    }

    public var summary: [String: String] {
        let v = attrs([
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXTitleAttribute,
            kAXIdentifierAttribute,
            kAXDescriptionAttribute,
        ])
        return Self.buildSummary(from: v, fetchValue: { self.value })
    }

    public var description: String {
        guard let v = attrs([
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXIdentifierAttribute,
        ]) else { return "" }
        let role = Self.stringValue(v[kAXRoleAttribute]) ?? ""
        let subrole = Self.stringValue(v[kAXSubroleAttribute]) ?? ""
        let title = Self.stringValue(v[kAXTitleAttribute]) ?? ""
        let label = Self.stringValue(v[kAXDescriptionAttribute]) ?? ""
        let identifier = Self.stringValue(v[kAXIdentifierAttribute]) ?? ""
        let name = [title, label, identifier].first(where: { !$0.isEmpty }) ?? ""
        let val = AXSearch.isSecure(role: role, subrole: subrole) ? nil : value
        return "\(role)\(name.isEmpty ? "" : " '\(name)'")\(val.map { " value='\($0.prefix(60))'" } ?? "")"
    }
}

public enum AXPermission {
    public static var trusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt only when `prompt` is true.
    public static func check(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }
}

/// The app an utterance or command is about.
public struct BoundApp: Equatable, Sendable {
    public var pid: pid_t
    public var name: String
    public init(pid: pid_t, name: String) {
        self.pid = pid
        self.name = name
    }
}

/// Remembers the last frontmost app that is not Skydrift. Readable from any thread.
public final class FrontmostTracker: @unchecked Sendable {
    public static let shared = FrontmostTracker()
    private let lock = NSLock()
    private var last: BoundApp?
    let ownPID: pid_t
    let frontmost: () -> BoundApp?
    let alive: (pid_t) -> Bool
    private var observer: NSObjectProtocol?

    init(ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
         frontmost: @escaping () -> BoundApp? = { Apps.frontmost.map { BoundApp(pid: $0.processIdentifier, name: $0.localizedName ?? "") } },
         alive: @escaping (pid_t) -> Bool = { NSRunningApplication(processIdentifier: $0).map { !$0.isTerminated } ?? false }) {
        self.ownPID = ownPID
        self.frontmost = frontmost
        self.alive = alive
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { [weak self] _ in _ = self?.current() }
        _ = current()
    }

    deinit { if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) } }

    public func current() -> BoundApp? {
        let front = frontmost()
        lock.lock()
        defer { lock.unlock() }
        if let front, front.pid != ownPID { last = front }
        if let l = last, !alive(l.pid) { last = nil }
        return last
    }
}

/// Finding running apps by name or bundle id.
public enum Apps {
    public static func find(_ nameOrBundle: String) -> NSRunningApplication? {
        let q = nameOrBundle.lowercased()
        let apps = NSWorkspace.shared.runningApplications
        return apps.first { $0.bundleIdentifier?.lowercased() == q }
            ?? apps.first { $0.localizedName?.lowercased() == q }
            ?? apps.first { $0.executableURL?.lastPathComponent.lowercased() == q }
    }

    public static var frontmost: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

    /// The app the user works in: the frontmost one, or the last one that was
    /// while one of our own windows is in front.
    public static var lastNonSelfFrontmostApp: BoundApp? { FrontmostTracker.shared.current() }

    /// The app that owns the on-screen window under a global point.
    public static func pidAt(_ p: CGPoint, excluding: Set<pid_t> = []) -> pid_t? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in info {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = w[kCGWindowOwnerPID as String] as? pid_t, !excluding.contains(pid),
                let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return pid }
        }
        return nil
    }
}
