import AVFoundation
import AppKit
import SkydriftCore

/// Answers `ax.query`: the actionable elements of the target app (or, only
/// in a session without a target, the frontmost app) with their frames in
/// screenshot pixels. The brain matches spoken targets ("the search field",
/// "the second result") against these before it pays for a grounding model.
public enum AXSearch {
    static let roles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXStaticText", "AXCell", "AXRow", "AXImage", "AXLink", "AXDisclosureTriangle",
    ])

    /// The app AX may read. With a target set, only that target: the process
    /// instance the capture is bound to (pid plus start time) when there is
    /// one, else the target by name, bundle id or pid; nil when it is not
    /// running. Never another app then, not even the frontmost one. Only a
    /// session without a target falls back to the frontmost app (the last one
    /// that was not Skydrift).
    public static func app(target: String?, bound: ProcessIdentity? = nil) -> NSRunningApplication? {
        if let t = target {
            if let b = bound {
                guard ProcessIdentity.stillBound(b, current: ProcessIdentity.of(b.pid)) else { return nil }
                return NSRunningApplication(processIdentifier: b.pid)
            }
            return ScreenCapturer.targetProcess(t)
        }
        return Apps.lastNonSelfFrontmostApp.flatMap { NSRunningApplication(processIdentifier: $0.pid) }
    }

    /// Password fields (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField) are never listed, so their values never leave.
    public static func isSecure(role: String, subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    public static func elements(of a: NSRunningApplication?, mapping: Mapping?) -> (String?, [AXElementInfo]) {
        let s = snapshot(of: a, mapping: mapping)
        return (s.app, s.elements)
    }

    public struct Snapshot: Sendable {
        public var app: String?
        public var elements: [AXElementInfo] = []
        /// Elements are missing: the caps were hit or the app stopped answering.
        public var truncated = false
    }

    public static let elementLimit = 300
    static let nodeLimit = 4000
    /// Total time for one snapshot, seconds.
    static let timeBudget = 1.5

    public static func snapshot(of a: NSRunningApplication?, mapping: Mapping?) -> Snapshot {
        guard let a, let m = mapping else { return Snapshot() }
        wakeAccessibility(pid: a.processIdentifier)
        let deadline = Date().addingTimeInterval(timeBudget)
        let windows = AXNode.application(pid: a.processIdentifier).allWindows
        // In a split view the tools of a drawing come before a long paper, which can use up the caps.
        var canvas: AXNode?
        if BrowserApps.isBrowser(a.localizedName ?? ""), let front = windows.first {
            let pages = webAreas(in: front)
            canvas = pages.count > 1 ? pages.first(where: isCanvasPage) : nil
        }
        var canvasRead = false
        let out = collect(roots: (canvas.map { [$0] } ?? []) + windows, mapping: m, read: { n in
            guard let canvas, CFEqual(n.element, canvas.element) else { return read(n) }
            defer { canvasRead = true }
            return canvasRead ? Read() : read(n)  // listed once
        }, value: { $0.value }, expired: { Date() >= deadline })
        return Snapshot(app: a.localizedName, elements: out.elements, truncated: out.truncated)
    }

    /// Chrome and Electron build their accessibility tree only once a client
    /// asks for it. Done once per process instance. Returns `false` when the
    /// app timed out (`.cannotComplete`), so callers can skip further AX IPCs.
    @discardableResult
    static func wakeAccessibility(pid: pid_t) -> Bool {
        guard let id = ProcessIdentity.of(pid) else { return true }
        wakeLock.lock()
        let known = woken.contains(id)
        wakeLock.unlock()
        guard !known else { return true }
        // An app that did not answer in time is asked again next time.
        let app = AXNode.application(pid: pid)
        guard app.set("AXManualAccessibility", kCFBooleanTrue) != .cannotComplete else { return false }
        // Without this one Dia reads its pages out, but gives every word the size zero,
        // so nothing can be highlighted. It answers with an error and does it anyway.
        if BrowserApps.isBrowser(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "") {
            _ = app.set("AXEnhancedUserInterface", kCFBooleanTrue)
        }
        wakeLock.lock()
        woken.append(id)
        if woken.count > 64 { woken.removeFirst() }
        wakeLock.unlock()
        return true
    }
    private static let wakeLock = NSLock()
    nonisolated(unsafe) private static var woken: [ProcessIdentity] = []

    /// What one element reports, without its value: the value is read only
    /// after the secure-field check.
    struct Read<Node> {
        var role = "", subrole = "", title = "", label = "", id = "", placeholder = ""
        var frame: CGRect?
        var children: [Node] = []
    }

    static func read(_ n: AXNode) -> Read<AXNode>? {
        guard let v = n.attrs([kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute,
                               kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]) else { return nil }
        func s(_ k: String) -> String { v[k] as? String ?? "" }
        var r = Read<AXNode>(role: s(kAXRoleAttribute), subrole: s(kAXSubroleAttribute), title: s(kAXTitleAttribute),
                             label: s(kAXDescriptionAttribute), id: s(kAXIdentifierAttribute), placeholder: s(kAXPlaceholderValueAttribute))
        if let p = v[kAXPositionAttribute], let size = v[kAXSizeAttribute] { r.frame = AXNode.rect(position: p, size: size) }
        r.children = (v[kAXChildrenAttribute] as? [AXUIElement] ?? []).map(AXNode.init)
        return r
    }

    /// The walk itself, over any tree, so the caps and the secure-field rule
    /// are testable. `read` returns nil for an element that did not answer.
    static func collect<Node>(roots: [Node], mapping m: Mapping, limit: Int = elementLimit, maxNodes: Int = nodeLimit,
                              read: (Node) -> Read<Node>?, value: (Node) -> String?, expired: () -> Bool = { false })
        -> (elements: [AXElementInfo], truncated: Bool)
    {
        var out: [AXElementInfo] = []
        var truncated = false
        var stack = Array(roots.reversed())  // the front window first: a long page behind it must not use up the caps
        var seen = 0
        while let n = stack.last {
            if seen >= maxNodes || out.count >= limit || expired() { return (out, true) }
            stack.removeLast()
            seen += 1
            guard let r = read(n) else { truncated = true; continue }
            if isSecure(role: r.role, subrole: r.subrole) { continue }  // and nothing under it
            if roles.contains(r.role), let f = r.frame, f.width > 1, f.height > 1,
               let p0 = m.toShot(f.minX, f.minY), let p1 = m.toShot(min(f.maxX, m.display.x + m.display.widthPt - 0.5),
                                                                     min(f.maxY, m.display.y + m.display.heightPt - 0.5))
            {
                let text = String((value(n) ?? "").prefix(120))
                if !(r.title.isEmpty && r.label.isEmpty && r.id.isEmpty && r.placeholder.isEmpty && text.isEmpty) {
                    out.append(AXElementInfo(role: r.role, title: r.title.nilIfEmpty, label: r.label.nilIfEmpty, placeholder: r.placeholder.nilIfEmpty,
                                             id: r.id.nilIfEmpty, value: text.nilIfEmpty,
                                             x: p0.x, y: p0.y, w: max(1, p1.x - p0.x), h: max(1, p1.y - p0.y)))
                }
            }
            // Text fields and buttons rarely hold more actionable children.
            if !AXNode.textRoles.contains(r.role) { stack.append(contentsOf: r.children.reversed()) }
        }
        return (out, truncated)
    }

    public static let selectedTextLimit = 400

    /// Clean and cap selected text to `selectedTextLimit` characters; nil when empty.
    public static func cleanSelectedText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > selectedTextLimit else { return trimmed }
        let capped = String(trimmed.prefix(selectedTextLimit)).trimmingCharacters(in: .whitespacesAndNewlines)
        return capped.isEmpty ? nil : capped
    }

    static func focusedSnapshot(role: String, subrole: String, names: [String], identifier: String = "",
                                appName: String = "", readSelectedText: () -> String?) -> FocusedElement {
        let selected = isSecure(role: role, subrole: subrole) ? nil : readSelectedText()
        return FocusedElement(role: role, subrole: subrole, names: names, identifier: identifier,
                              appName: appName, selectedText: selected)
    }

    /// The element with keyboard focus in app `pid`. Blocks on that app for
    /// up to a few `AXNode.messagingTimeout`s: call it off the main thread.
    public static func focusedTextFieldSnapshot(for pid: pid_t) -> FocusedElement {
        wakeAccessibility(pid: pid)
        guard let f = AXNode.application(pid: pid).focused,
              let v = f.attrs([kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                               kAXPlaceholderValueAttribute, kAXIdentifierAttribute])
        else { return .none }
        func s(_ k: String) -> String { v[k] as? String ?? "" }
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
        return focusedSnapshot(role: s(kAXRoleAttribute), subrole: s(kAXSubroleAttribute),
                               names: [s(kAXTitleAttribute), s(kAXDescriptionAttribute), s(kAXPlaceholderValueAttribute)],
                               identifier: s(kAXIdentifierAttribute), appName: appName,
                               readSelectedText: { f.string(kAXSelectedTextAttribute) })
    }

    /// Where keys go right now in app `pid`. Off the main thread, as above.
    static func focusedField(pid: pid_t) -> FocusedField? {
        wakeAccessibility(pid: pid)
        guard let f = AXNode.application(pid: pid).focused else { return nil }
        let e = focusedTextFieldSnapshot(for: pid)
        guard !e.role.isEmpty else { return nil }
        let secure = isSecure(role: e.role, subrole: f.subrole)
        let value = secure ? "" : f.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        let inPage = isInPage(f)
        // A field inside a page is never the browser's address bar, whatever its name says.
        // An empty box may report its placeholder as its value.
        let empty = !secure && (value.map { $0.isEmpty || $0 == f.string(kAXPlaceholderValueAttribute) } ?? false)
        return FocusedField(role: e.role, label: String(e.title.prefix(120)), addressBar: e.isAddressBar && inPage == false, empty: empty, inPage: inPage)
    }

    static let pageTextLimit = 400_000

    /// The text of the web page in front of app `pid`, the part below the screen included.
    /// `beside`: while a drawing canvas is open, of the frontmost window of that app that shows something to read.
    static func pageText(pid: pid_t, beside: Bool = false) -> String? {
        wakeAccessibility(pid: pid)
        let app = AXNode.application(pid: pid)
        guard let front = app.node(kAXFocusedWindowAttribute) ?? app.allWindows.first else { return nil }
        if beside {
            let windows = app.allWindows
            let canvas = windows.first(where: isCanvas) ?? front
            // The other half of a split view comes before other windows.
            let halves = webAreas(in: canvas)
            let near = halves.contains(where: isCanvasPage) ? halves.filter { !isCanvasPage($0) } : []
            let far = windows.lazy.filter { !CFEqual($0.element, canvas.element) }.compactMap { webAreas(in: $0).first }
            return near.lazy.compactMap(text).first { $0.count >= besideMinimum } ?? far.compactMap(text).first { $0.count >= besideMinimum }
        }
        return (webArea(above: app.focused) ?? webAreas(in: front).first).flatMap(text)
    }

    /// A browser window names the page it shows; a split view only the half with the focus.
    static func isCanvas(_ window: AXNode) -> Bool {
        isCanvas(title: window.string(kAXTitleAttribute) ?? "") || webAreas(in: window).contains(where: isCanvasPage)
    }
    static func isCanvasPage(_ page: AXNode) -> Bool {
        let url = page.attr(kAXURLAttribute) as? URL
        return url?.host?.localizedCaseInsensitiveContains("excalidraw") == true || [kAXTitleAttribute, kAXDescriptionAttribute].contains { isCanvas(title: page.string($0) ?? "") }
    }

    /// Where the drawing page of the front window of app `pid` stands, Quartz global points.
    static func canvasFrame(pid: pid_t) -> CGRect? {
        let app = AXNode.application(pid: pid)
        return (app.node(kAXFocusedWindowAttribute) ?? app.allWindows.first).flatMap { webAreas(in: $0).first(where: isCanvasPage)?.frame }
    }
    static func isCanvas(title: String) -> Bool { title.localizedCaseInsensitiveContains("excalidraw") }

    /// Bring the window with the drawing canvas to the front, when the paper beside it has the focus.
    static func raiseCanvas(pid: pid_t) -> Bool {
        let app = AXNode.application(pid: pid)
        guard let front = app.node(kAXFocusedWindowAttribute), !isCanvas(front), let canvas = app.allWindows.first(where: isCanvas) else { return false }
        _ = canvas.set(kAXMainAttribute, kCFBooleanTrue)
        return canvas.perform(kAXRaiseAction) == .success
    }

    /// Less than this is a toolbar or an empty tab, not a page someone reads.
    static let besideMinimum = 400

    private static func text(of page: AXNode) -> String? {
        let text = page.allText ?? walkedText(page, until: Date().addingTimeInterval(3))
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(pageTextLimit))
    }

    /// false only when the whole way up to the window was readable and held no page.
    private static func isInPage(_ node: AXNode) -> Bool? {
        var n = node.parent
        for _ in 0..<200 {
            guard let role = n?.role, !role.isEmpty else { return nil }
            if role == "AXWebArea" { return true }
            if role == kAXWindowRole || role == kAXApplicationRole { return false }
            n = n?.parent
        }
        return nil
    }

    static func webArea(above node: AXNode?) -> AXNode? {
        var n = node
        var found: AXNode?
        for _ in 0..<200 {
            guard let here = n else { break }
            if here.role == "AXWebArea" { found = here }  // the outermost: a frame inside is part of the page
            n = here.parent
        }
        return found
    }

    private static func walkedText(_ root: AXNode, until deadline: Date) -> String {
        var out: [String] = [], stack = [root]
        while let n = stack.popLast(), Date() < deadline {
            guard let r = read(n), !isSecure(role: r.role, subrole: r.subrole) else { continue }
            if r.role == "AXStaticText", let v = n.value, !v.isEmpty { out.append(v) }
            stack.append(contentsOf: r.children.reversed())
        }
        return out.joined(separator: "\n")
    }

    /// The app's on-screen window rectangles in frame pixels (the same
    /// rectangles the capture mask keeps), so the brain can check that a
    /// frame shows nothing outside them.
    public static func windowRects(of a: NSRunningApplication?, mapping: Mapping?) -> [[Int]] {
        guard let a, let m = mapping else { return [] }
        return CaptureSource.maskRects(windows: ScreenCapturer.windowBounds(pid: a.processIdentifier), mapping: m)
    }
}

/// What had keyboard focus when an utterance began.
public struct FocusedElement: Equatable, Sendable {
    public var isTextField: Bool
    public var isAddressBar: Bool
    public var role: String
    public var title: String
    public var selectedText: String? = nil
    public static let none = FocusedElement(isTextField: false, isAddressBar: false, role: "", title: "")

    public init(isTextField: Bool, isAddressBar: Bool = false, role: String, title: String, selectedText: String? = nil) {
        self.isTextField = isTextField
        self.isAddressBar = isAddressBar
        self.role = role
        self.title = title
        self.selectedText = selectedText
    }

    private static let omniboxPhrases = [
        "address and search",
        "search or enter website",
        "search or enter address",
        "search or type a url",
        "location bar",
        "url bar",
        "omnibox",
        "smart search field",
    ]

    private static let exactOmniboxLabels: Set<String> = [
        "url",
        "address bar",
        "web address",
    ]

    private static let formFieldExclusions = [
        "email",
        "shipping",
        "billing",
        "street",
        "home",
        "mailing",
        "postal",
        "zip",
        "ip address",
        "mac address",
    ]

    static func detectAddressBar(role: String, subrole: String, names: [String], identifier: String, appName: String) -> Bool {
        if role == "AXSearchField" || subrole == "AXSearchField" { return true }
        guard BrowserApps.isBrowser(appName), role == "AXTextField" || role == "AXComboBox" else { return false }
        let metadata = (names + [identifier]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        // Unlabelled single-line toolbar fields in browsers (e.g. Safari/Dia omnibox)
        // count as address bars, whereas labelled web <input type="text"> fields
        // (e.g. GitHub PR "Title" or form "Email address") remain normal text inputs.
        if metadata.allSatisfy(\.isEmpty) { return true }
        let nonEmpty = metadata.filter { !$0.isEmpty }
        if nonEmpty.contains(where: { field in formFieldExclusions.contains(where: { field.contains($0) }) }) {
            return false
        }
        return nonEmpty.contains { field in
            exactOmniboxLabels.contains(field) || omniboxPhrases.contains(where: { field.contains($0) })
        }
    }

    /// `names` in order of preference; the first non-empty one is the title.
    /// A password field says so in its role, so the brain never treats it as prose.
    init(role: String, subrole: String, names: [String], identifier: String = "", appName: String = "", selectedText: String? = nil) {
        let secure = AXSearch.isSecure(role: role, subrole: subrole)
        let isText = AXNode.textRoles.contains(role) && !secure
        let addressBar = !secure && Self.detectAddressBar(role: role, subrole: subrole, names: names,
                                                          identifier: identifier, appName: appName)
        let cleanedSelection = secure ? nil : AXSearch.cleanSelectedText(selectedText)
        self.init(isTextField: isText, isAddressBar: addressBar, role: secure ? "AXSecureTextField" : role,
                  title: names.first { !$0.isEmpty } ?? "", selectedText: cleanedSelection)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Plays the live agent's voice (PCM16 24 kHz mono chunks) as it streams in.
public final class VoicePlayer {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    var started = false
    public var onLevel: ((Double) -> Void)?

    public init() {}

    public func play(_ pcm: Data) {
        let n = pcm.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        var samples = [Int16](repeating: 0, count: n)
        _ = samples.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        let dst = buf.floatChannelData![0]
        for i in 0..<n { dst[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        onLevel?(AudioLevel.level(samples))
        if !started {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            do { try engine.start() } catch { return }
            node.play()
            started = true
        }
        node.scheduleBuffer(buf)
    }

    /// Barge-in: drop whatever is still queued.
    public func flush() {
        guard started else { return }
        node.stop()
        node.play()
    }

    public func stop() {
        guard started else { return }
        node.stop()
        engine.stop()
        started = false
    }
}
