import AppKit
import Foundation
import SkydriftCore
import ImageIO
import UniformTypeIdentifiers

/// Commands the client runs itself instead of posting input events:
/// `copy_region`, `tile`, `open_app`, `open_url`, `open_beside`, `highlight` and `paste_drawing`.
extension Executor {
    /// Nil for every other command.
    func native(_ cmd: Command, mapping: Mapping?) -> ExecOutcome? {
        switch cmd {
        case .copyRegion(let x, let y, let w, let h):
            return copyRegion(CGRect(x: x, y: y, width: w, height: h), mapping: mapping)
        case .tile(let name):
            guard let layout = TileLayout(rawValue: name) else { return failed("bad_layout") }
            return tile(layout)
        case .openApp(let name):
            return openApp(name)
        case .openURL(let url, let app):
            return openURL(url, app: app)
        case .openBeside(let url):
            return openBeside(url)
        case .pasteDrawing(let text):
            return pasteDrawing(text)
        case .highlight(let text, let note):
            return highlight(text, note: note)
        default:
            return nil
        }
    }

    private func failed(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }

    /// `rect` is in pixels of the frame the model saw; the newest frame may
    /// show another area (the target window moved), so it is mapped across.
    private func copyRegion(_ rect: CGRect, mapping: Mapping?) -> ExecOutcome {
        guard let frame = latestFrame.get() else { return failed("no_frame") }
        guard let crop = RegionCopy.crop(frame.image, rect: rect, from: mapping ?? frame.mapping, to: frame.mapping) else {
            return failed("region_outside_frame")
        }
        guard let png = RegionCopy.png(crop) else { return failed("encode_failed") }
        pasteboard.clearContents()
        guard pasteboard.setData(png, forType: .png) else { return failed("clipboard_failed") }
        return ExecOutcome(ok: true, via: "clipboard", postedAt: clock.now(), observed: ["size": "\(crop.width)x\(crop.height)"])
    }

    /// Where in the drawing page the canvas is clicked: below the welcome text in its
    /// middle, above the buttons at its bottom edge.
    static let canvasPoint = (x: 0.4, y: 0.8)
    /// Excalidraw ignores a paste unless its canvas has the pointer and the focus.
    static let pasteSettle = 0.35

    /// The user's own clipboard is back when this returns.
    private func pasteDrawing(_ text: String) -> ExecOutcome {
        guard let pid = targetPID(at: nil) else { return failed("no_window") }
        if AXSearch.raiseCanvas(pid: pid) { pause(Self.pasteSettle) }
        guard let window = frontWindow(pid), let display = DisplayPicker.owner(of: window, displays: displays()) else { return failed("no_window") }
        let mapping = Displays.mapping(for: display)
        // In a split view the drawing has only a part of the window.
        let canvas = canvasFrame(pid).map { $0.intersection(window) }.flatMap { $0.isEmpty ? nil : $0 } ?? window
        guard let at = mapping.toShot(canvas.minX + canvas.width * Self.canvasPoint.x, canvas.minY + canvas.height * Self.canvasPoint.y) else {
            return failed("no_window")
        }
        let epoch = self.epoch
        if cancelled { return cancelledOutcome([]) }
        let before = ClipboardCopy(pasteboard)
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return failed("clipboard_failed") }
        defer { before.restore(to: pasteboard) }
        let t = clock.now()
        // Clear the canvas (cmd+z brings the old drawing back), paste, fit the
        // new shapes (still selected) to the window, and let go of them.
        let steps: [Command] = [.click(x: at.x, y: at.y, button: .left, count: 1), .press(keys: ["cmd", "a"]), .press(keys: ["delete"]),
                                .press(keys: ["cmd", "v"]),
                                .press(keys: ["shift", "2"]), .press(keys: ["escape"])]
        for step in steps {
            let out = execute(step, mapping: mapping, epoch: epoch)
            guard out.ok else { return out }
            pause(Self.pasteSettle)
        }
        return ExecOutcome(ok: true, via: "clipboard", postedAt: t)
    }

    private func openBeside(_ urlString: String) -> ExecOutcome {
        guard let url = SafeURL.validate(urlString) else { return failed("bad_url") }
        guard let pid = targetPID(at: nil) else { return failed("no_target_app") }
        let epoch = self.epoch
        if cancelled { return cancelledOutcome([]) }
        let t = clock.now()
        guard splitOpen(pid) == true else { return failed("no_split: this app cannot open a split view now") }
        let start = uptime()
        while !splitReady(pid) {
            if cancelled { return cancelledOutcome([]) }
            guard uptime() - start < SplitView.fieldWait else { return failed("no_split: the split view showed no empty address field") }
            pause(Self.windowPoll)
        }
        for step in [Command.type(text: url.absoluteString), .press(keys: ["return"])] {
            let out = execute(step, mapping: nil, epoch: epoch)
            guard out.ok else { return out }
            pause(Self.addressSettle)
        }
        return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: ["url": url.absoluteString])
    }

    /// The suggestions under an address field follow the typed text this late, seconds.
    static let addressSettle = 0.3

    /// Several highlights in a row read the page once.
    static let wordsFresh = 5.0
    /// The page moves to the first words; the next ones stay where they are.
    static let scrollSettle = 0.35
    /// A browser asked for the first time needs about two seconds to work out where its words stand.
    static let placesWait = 4.0
    static let placesPoll = 0.2

    private func highlight(_ text: String, note: String?) -> ExecOutcome {
        guard let pid = targetPID(at: nil) else { return failed("no_target_app") }
        var found: (TextMark, TextMark.Shape)?
        if let p = pages, p.pid == pid, uptime() - p.read < Self.wordsFresh {
            found = find(text, in: p.pages, pid: pid, note: note)
            if let (mark, shape) = found, !mark.isInFront(shape) { found = nil }  // the user went to another tab
        }
        if found == nil {
            let now = AXSearch.pageWords(pid: pid)
            pages = (pid, uptime(), now)
            found = find(text, in: now, pid: pid, note: note)
            if found == nil, now.contains(where: { !$0.words.places(of: text).isEmpty }) {
                let start = uptime()
                while found == nil, !cancelled, uptime() - start < Self.placesWait {
                    pause(Self.placesPoll)
                    found = find(text, in: now, pid: pid, note: note)
                }
                if cancelled { return cancelledOutcome([]) }
                if found == nil { return failed("no_word_places: this browser does not tell where its words stand, so nothing on this page can be highlighted") }
            }
        }
        guard let (mark, shape) = found else { return failed("text_not_found: the page in front does not show these exact words; copy 4 to 15 words from it") }
        if cancelled { return cancelledOutcome([]) }
        var place = shape
        if shape.lines.isEmpty, uptime() - lastMark > Self.wordsFresh {
            mark.scrollIntoView()
            pause(Self.scrollSettle)
            place = mark.shape() ?? shape
        }
        lastMark = uptime()
        onHighlight?(mark, place)
        return ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), observed: ["in_view": String(!place.lines.isEmpty)])
    }

    /// Words that stand in view win over the same words further away.
    private func find(_ text: String, in pages: [(page: AXNode, words: PageWords<AXNode>)], pid: pid_t, note: String?) -> (TextMark, TextMark.Shape)? {
        var first: (TextMark, TextMark.Shape)?
        for p in pages {
            for spans in p.words.places(of: text).prefix(12) {
                let mark = TextMark(spans: spans, page: p.page, pid: pid, note: note)
                guard let shape = mark.shape() else { continue }
                if !shape.lines.isEmpty { return (mark, shape) }
                first = first ?? (mark, shape)
            }
        }
        return first
    }

    private func tile(_ layout: TileLayout) -> ExecOutcome {
        guard let pid = targetPID(at: nil) else { return failed("no_target_app") }
        let app = AXNode.application(pid: pid)
        guard let window = app.node(kAXFocusedWindowAttribute) ?? app.node(kAXMainWindowAttribute) ?? app.allWindows.first,
              let frame = window.frame else { return failed("no_window") }
        guard let target = WindowTiler.frame(for: layout, window: frame, screens: screens()) else { return failed("no_screen") }
        if cancelled { return cancelledOutcome([]) }
        var origin = target.origin, size = target.size
        guard let p = AXValueCreate(.cgPoint, &origin), let s = AXValueCreate(.cgSize, &size) else { return failed("tile_failed") }
        let t = clock.now()
        // Size first so the window fits its new place, and again afterwards:
        // the old screen may have limited the first one.
        let errors = [window.set(kAXSizeAttribute, s), window.set(kAXPositionAttribute, p), window.set(kAXSizeAttribute, s)]
        if let out = errors.lazy.compactMap({ Self.uncertain($0, via: "ax-window", planned: []) }).first { return out }
        guard errors[1] == .success else { return failed("tile_failed") }
        let now = window.frame ?? target
        var observed = ["window": "\(Int(now.minX)),\(Int(now.minY)) \(Int(now.width))x\(Int(now.height))"]
        observed["display"] = display(of: now)
        return ExecOutcome(ok: true, via: "ax-window", postedAt: t, observed: observed)
    }

    private func openApp(_ name: String) -> ExecOutcome {
        guard AppName.isSafe(name) else { return failed("bad_app_name") }
        let apps = installedApps()
        let match = AppName.match(name, in: apps.map(\.name))
        guard let app = apps.first(where: { $0.name == match }) ?? registeredApp(name) else {
            return failed("app_not_installed")
        }
        if cancelled { return cancelledOutcome([]) }
        let t = clock.now()
        let wasRunning = isRunning(app.url)
        let launch = launchApp?(app.url) ?? AppCatalog.launch(app.url, cancelled: { self.cancelled })
        switch launch {
        case .success(let pid):
            let current = stateLock.withLock { () -> Bool in
                guard !cancelled else { return false }  // the next request is bound to its own app
                if targetApp == nil { bind(to: pid) }  // "open Notes and type hello" types into Notes
                return true
            }
            guard current else { return cancelledOutcome([]) }
            let window = waitForWindow(of: pid, limit: wasRunning ? Self.runningAppWait : Self.launchedAppWait)
            if cancelled { return cancelledOutcome([]) }
            var observed = ["app": launchedAppName(pid, fallback: app.name), "window_visible": String(window != nil)]
            observed["display"] = window.flatMap(display)
            return ExecOutcome(ok: true, via: "workspace", postedAt: t, observed: observed)
        case .failure(let e):
            return cancelled || e == .cancelled ? cancelledOutcome([]) : failed(e.rawValue)
        }
    }

    private func openURL(_ urlString: String, app appName: String?) -> ExecOutcome {
        guard let url = SafeURL.validate(urlString) else { return failed("bad_url") }
        if cancelled { return cancelledOutcome([]) }
        let browser: AppCatalog.Entry?
        if let rawApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawApp.isEmpty {
            guard AppName.isSafe(rawApp) else { return failed("bad_app_name") }
            guard let entry = installedBrowser(named: rawApp) else { return failed("app_not_installed") }
            browser = entry
        } else if let pid = targetPID(at: nil),
                  let currentName = appNameForPID(pid),
                  BrowserApps.isBrowser(currentName),
                  let entry = installedBrowser(named: currentName) {
            browser = entry
        } else if let defaultAppURL = defaultBrowserURL(url) {
            // LaunchServices already supplies the exact default bundle.
            // Don't enumerate Applications when no name needs resolving.
            browser = AppCatalog.Entry(name: defaultAppURL.deletingPathExtension().lastPathComponent, url: defaultAppURL)
        } else {
            browser = nil
        }

        let t = clock.now()
        guard let browser else {
            guard openURLFallback(url) else { return failed("open_failed") }
            return ExecOutcome(ok: true, via: "workspace", postedAt: t,
                               observed: ["url": url.absoluteString, "window_visible": "false"])
        }

        let wasRunning = isRunning(browser.url)
        let launch = openURLInApp?(url, browser.url)
            ?? AppCatalog.openURL(url, withAppAt: browser.url, cancelled: { self.cancelled })
        switch launch {
        case .success(let pid):
            let current = stateLock.withLock { () -> Bool in
                guard !cancelled else { return false }
                if targetApp == nil { bind(to: pid) }
                return true
            }
            guard current else { return cancelledOutcome([]) }
            let window = waitForWindow(of: pid, limit: wasRunning ? Self.runningAppWait : Self.launchedAppWait)
            if cancelled { return cancelledOutcome([]) }
            var observed = [
                "app": launchedAppName(pid, fallback: browser.name),
                "url": url.absoluteString,
                "window_visible": String(window != nil),
            ]
            observed["display"] = window.flatMap(display)
            return ExecOutcome(ok: true, via: "workspace", postedAt: t, observed: observed)
        case .failure(let e):
            return cancelled || e == .cancelled ? cancelledOutcome([]) : failed(e.rawValue)
        }
    }

    private func installedBrowser(named name: String) -> AppCatalog.Entry? {
        let apps = installedApps()
        guard let match = AppName.match(name, in: apps.map(\.name)) else { return nil }
        return apps.first { $0.name == match }
    }

    /// Compare launches with the frontmost app using the running process’s
    /// name, not a possibly renamed .app bundle filename.
    private func launchedAppName(_ pid: pid_t, fallback: String) -> String {
        guard let name = appNameForPID(pid)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return fallback }
        return name
    }

    /// Window polling happens before the command is acknowledged. Give the
    /// process a short head start without holding the input queue through a
    /// long startup. A launch can succeed without a window; subsequent
    /// commands still use the normal capture and target checks.
    static let runningAppWait = 0.9
    static let launchedAppWait = 1.0
    static let windowPoll = 0.05
    /// Without a window for this long, look for a minimized one.
    static let minimizedAfter = 0.5

    /// The app's front window once it is on screen. The process exists before
    /// its window does. Nil when none shows up in time or on a cancel.
    private func waitForWindow(of pid: pid_t, limit: Double) -> CGRect? {
        let start = uptime()
        let deadline = start + limit
        var looked = false
        while !cancelled {
            let window = frontWindow(pid)
            guard !cancelled else { return nil }
            if let window { return window }
            let now = uptime()
            guard now < deadline else { return nil }
            if !looked, now - start >= Self.minimizedAfter {
                looked = true
                if let unminimize {
                    if !cancelled { unminimize(pid) }
                } else {
                    Self.restoreMinimizedWindow(of: pid, cancelled: { self.cancelled })
                }
            } else {
                pause(min(Self.windowPoll, deadline - now))
            }
        }
        return nil
    }

    static func restoreMinimizedWindow(of pid: pid_t, cancelled: () -> Bool) {
        guard !cancelled() else { return }
        let app = AXNode.application(pid: pid)
        for window in app.allWindows {
            guard !cancelled() else { return }
            guard (window.attr(kAXMinimizedAttribute) as? Bool) == true else { continue }
            _ = issueWindowRestore(cancelled: cancelled,
                                   unminimize: { _ = window.set(kAXMinimizedAttribute, kCFBooleanFalse) },
                                   raise: { _ = window.perform(kAXRaiseAction) },
                                   frontmost: { _ = app.set(kAXFrontmostAttribute, kCFBooleanTrue) })
            return
        }
    }

    /// Recheck the launch epoch before each mutation and after the final
    /// call. Never hold the executor lock across AX: an already-issued call
    /// may finish after Stop, but it must not schedule another mutation.
    @discardableResult
    static func issueWindowRestore(cancelled: () -> Bool, unminimize: () -> Void,
                                   raise: () -> Void, frontmost: () -> Void) -> Bool {
        guard !cancelled() else { return false }
        unminimize()
        guard !cancelled() else { return false }
        raise()
        guard !cancelled() else { return false }
        frontmost()
        return !cancelled()
    }

    /// The id of the display that shows most of `window`, as `observed` reports it.
    private func display(of window: CGRect) -> String? {
        DisplayPicker.owner(of: window, displays: displays()).map { String($0.id) }
    }

    /// Where a scroll without a place of its own goes: the window in front of
    /// the app the request is about, with the mapping of that window's display.
    /// Nil when there is no such window.
    func scrollTarget(maxEdge: Int, requiredPID: pid_t? = nil) -> (x: Int, y: Int, mapping: Mapping)? {
        if let requiredPID, foregroundPID() != requiredPID { return nil }
        guard let pid = requiredPID ?? targetPID(at: nil), let window = frontWindow(pid),
              let display = DisplayPicker.owner(of: window, displays: displays()),
              let p = DisplayPicker.scrollPoint(window: window, on: display, isTarget: { windowOwner($0) == pid }) else { return nil }
        let mapping = Displays.mapping(for: display, maxEdge: maxEdge)
        return mapping.toShot(p.x, p.y).map { ($0.x, $0.y, mapping) }
    }
}

/// The newest captured frame. Written from main, read from the input queue.
public final class LatestFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: (image: CGImage, mapping: Mapping)?

    public func set(_ image: CGImage, mapping: Mapping) { lock.withLock { frame = (image, mapping) } }
    public func clear() { lock.withLock { frame = nil } }
    public func get() -> (image: CGImage, mapping: Mapping)? { lock.withLock { frame } }
}

/// Everything on a clipboard, to put back later.
struct ClipboardCopy {
    private let items: [[(NSPasteboard.PasteboardType, Data)]]

    init(_ pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
    }
}

enum RegionCopy {
    /// `rect` (pixels of a `from` frame) cut out of `image`, a `to` frame.
    /// Nil when none of it is in the image.
    static func crop(_ image: CGImage, rect: CGRect, from: Mapping, to: Mapping) -> CGImage? {
        let a = from.display, b = to.display
        let sx = a.widthPt / Double(from.shotW), sy = a.heightPt / Double(from.shotH)
        let kx = Double(to.shotW) / b.widthPt, ky = Double(to.shotH) / b.heightPt
        let r = CGRect(x: (a.x + rect.minX * sx - b.x) * kx, y: (a.y + rect.minY * sy - b.y) * ky,
                       width: rect.width * sx * kx, height: rect.height * sy * ky)
        let x0 = r.minX.rounded(), y0 = r.minY.rounded()
        let whole = CGRect(x: x0, y: y0, width: r.maxX.rounded() - x0, height: r.maxY.rounded() - y0)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !whole.isNull, whole.width >= 1, whole.height >= 1 else { return nil }
        return image.cropping(to: whole)
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

/// One screen in Quartz global points; `visible` leaves out the menu bar and Dock.
public struct ScreenArea: Equatable, Sendable {
    public var frame: CGRect
    public var visible: CGRect

    /// All screens, the primary one (with the menu bar) first.
    public static func current() -> [ScreenArea] {
        onMain {
            let height = NSScreen.screens.first?.frame.height ?? 0
            func quartz(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: height - r.maxY, width: r.width, height: r.height) }
            return NSScreen.screens.map { ScreenArea(frame: quartz($0.frame), visible: quartz($0.visibleFrame)) }
        }
    }
}

enum WindowTiler {
    /// Where `window` goes. Halves and `max` use the screen it is on; `main`
    /// centers it on the primary screen, shrunk only if it does not fit.
    static func frame(for layout: TileLayout, window: CGRect, screens: [ScreenArea]) -> CGRect? {
        guard let primary = screens.first else { return nil }
        let center = CGPoint(x: window.midX, y: window.midY)
        let v = (screens.first { $0.frame.contains(center) } ?? primary).visible
        let half = (v.width / 2).rounded(.down)
        switch layout {
        case .left: return CGRect(x: v.minX, y: v.minY, width: half, height: v.height)
        case .right: return CGRect(x: v.minX + half, y: v.minY, width: v.width - half, height: v.height)
        case .max: return v
        case .main:
            let m = primary.visible
            let w = min(window.width, m.width), h = min(window.height, m.height)
            return CGRect(x: (m.midX - w / 2).rounded(), y: (m.midY - h / 2).rounded(), width: w, height: h)
        }
    }
}

/// Installed apps, found by listing folders. Nothing the model writes is ever
/// used as a path: a name either equals an entry here or is refused.
public enum AppCatalog {
    public struct Entry: Equatable, Sendable {
        public var name: String
        public var url: URL
    }

    public enum LaunchError: String, Error {
        case failed = "open_failed", timedOut = "open_timeout", cancelled
    }

    /// Safari lives on the cryptex; `/Applications/Safari.app` is a hidden link to it.
    static var folders: [URL] {
        [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
         URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications"),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    }

    static let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")

    private struct DirStamp: Equatable {
        let sec: Int
        let nsec: Int
        let ino: UInt64
    }

    private struct CachedListing {
        let watchedDirs: [(path: String, stamp: DirStamp?)]
        let entries: [Entry]
    }

    private static let cacheLock = NSLock()
    private static var listingCache: [[String]: CachedListing] = [:]

    private static func dirStamp(_ path: String) -> DirStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return DirStamp(sec: st.st_mtimespec.tv_sec, nsec: st.st_mtimespec.tv_nsec, ino: st.st_ino)
    }

    static func invalidateCache() {
        cacheLock.withLock { listingCache.removeAll() }
    }

    /// Every app `open_app` can open. Finder is listed on its own: the rest of
    /// its folder is system helpers.
    static func installed() -> [Entry] {
        var entries = installed(in: folders)
        if dirStamp(finder.path) != nil {
            entries.append(entry(finder))
        }
        return entries
    }

    static func voiceAppTarget(_ target: String, in apps: [Entry]) -> String? {
        guard let name = AppName.match(target, in: apps.map(\.name)) else { return nil }
        let matches = apps.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard let app = matches.first,
              Set(matches.map { $0.url.resolvingSymlinksInPath() }).count == 1,
              Bundle.main.bundleIdentifier == nil || Bundle(url: app.url)?.bundleIdentifier != Bundle.main.bundleIdentifier
        else { return nil }
        // The brain verifies the spoken target against the utterance before sending it to the same matcher.
        return target
    }

    private static func entry(_ url: URL) -> Entry { Entry(name: url.deletingPathExtension().lastPathComponent, url: url) }

    /// `.app` bundles in `folders` and one level below (`Utilities`).
    /// Cached by directory mtime + inode across all watched folders and
    /// subdirectories, so any add/remove/rename invalidates immediately.
    static func installed(in folders: [URL]) -> [Entry] {
        let key = folders.map(\.path)
        let cached: CachedListing? = cacheLock.withLock { listingCache[key] }
        if let cached, cached.watchedDirs.allSatisfy({ dirStamp($0.path) == $0.stamp }) {
            return cached.entries
        }

        // Only dotfiles are skipped: macOS flags the Safari link as hidden.
        func list(_ dir: URL) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") }
        }
        func isApp(_ u: URL) -> Bool { u.pathExtension.lowercased() == "app" }

        var watchedDirs: [(path: String, stamp: DirStamp?)] = []
        watchedDirs.reserveCapacity(folders.count * 2)
        var entries: [Entry] = []

        for folder in folders {
            let folderPath = folder.path
            watchedDirs.append((folderPath, dirStamp(folderPath)))
            let top = list(folder)
            var subdirs: [URL] = []
            for item in top {
                if isApp(item) {
                    entries.append(entry(item))
                } else if item.hasDirectoryPath {
                    subdirs.append(item)
                }
            }
            for sub in subdirs {
                let subPath = sub.path
                watchedDirs.append((subPath, dirStamp(subPath)))
                for item in list(sub) where isApp(item) {
                    entries.append(entry(item))
                }
            }
        }

        cacheLock.withLock {
            if listingCache.count >= 16, listingCache[key] == nil {
                listingCache.removeAll()
            }
            listingCache[key] = CachedListing(watchedDirs: watchedDirs, entries: entries)
        }
        return entries
    }

    /// Resolve an explicitly named bundle outside the usual Applications folders.
    static func registered(_ name: String) -> Entry? {
        guard AppName.isSafe(name),
              let path = NSWorkspace.shared.fullPath(forApplication: name) else { return nil }
        return registered(name, at: URL(fileURLWithPath: path))
    }

    static func registered(_ name: String, at url: URL) -> Entry? {
        guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
              let identifier = bundle.bundleIdentifier, identifier != Bundle.main.bundleIdentifier else { return nil }
        let app = entry(url)
        let labels = [app.name, bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
                      bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String]
        return labels.compactMap { $0 }.contains { $0.caseInsensitiveCompare(name) == .orderedSame } ? app : nil
    }

    static func isRunning(_ url: URL) -> Bool {
        guard let id = Bundle(url: url)?.bundleIdentifier else { return false }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
    }

    typealias LaunchResult = Result<pid_t, LaunchError>
    typealias LaunchReply = @Sendable (LaunchResult) -> Void

    private final class PendingLaunch: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: (reply: LaunchResult, received: DispatchTime)?
        private var abandoned = false

        func finish(_ reply: LaunchResult) {
            let received = DispatchTime.now()
            let first = lock.withLock {
                guard !abandoned, result == nil else { return false }
                result = (reply, received)
                return true
            }
            if first { done.signal() }
        }

        func response(by deadline: DispatchTime) -> LaunchResult {
            lock.withLock {
                guard let result, result.received <= deadline else { return .failure(.timedOut) }
                return result.reply
            }
        }

        func abandon() {
            lock.withLock {
                abandoned = true
                result = nil
            }
        }
    }

    /// The OS may still honor the submitted request after cancellation. Only
    /// the wait is canceled, so the serial executor can take new work promptly.
    static func waitForLaunch(timeout: DispatchTimeInterval = .seconds(5),
                              poll: DispatchTimeInterval = .milliseconds(20),
                              cancelled: () -> Bool, request: (@escaping LaunchReply) -> Void) -> LaunchResult {
        guard !cancelled() else { return .failure(.cancelled) }
        let pending = PendingLaunch()
        let deadline = DispatchTime.now() + timeout
        request { pending.finish($0) }
        while !cancelled() {
            if pending.done.wait(timeout: min(.now() + poll, deadline)) == .success {
                if cancelled() {
                    pending.abandon()
                    return .failure(.cancelled)
                }
                return pending.response(by: deadline)
            }
            if DispatchTime.now() >= deadline {
                pending.abandon()
                return cancelled() ? .failure(.cancelled) : .failure(.timedOut)
            }
        }
        pending.abandon()
        return .failure(.cancelled)
    }

    /// Open the bundle through NSWorkspace and wait briefly for its process.
    static func launch(_ url: URL, cancelled: () -> Bool) -> LaunchResult {
        waitForLaunch(cancelled: cancelled) { reply in
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
                reply(app.map { .success($0.processIdentifier) } ?? .failure(.failed))
            }
        }
    }

    /// Open the URL in its chosen browser via NSWorkspace without AppleScript.
    static func openURL(_ url: URL, withAppAt appURL: URL, cancelled: () -> Bool) -> LaunchResult {
        waitForLaunch(cancelled: cancelled) { reply in
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
                reply(app.map { .success($0.processIdentifier) } ?? .failure(.failed))
            }
        }
    }
}
