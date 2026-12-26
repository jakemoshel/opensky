import CoreImage
import CoreMedia
import Foundation
import SkydriftCore
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One encoded screen frame, ready for the wire.
public struct CapturedFrame: Sendable {
    public var jpeg: Data
    public var seq: UInt32
    public var ts: Double
    public var width: Int
    public var height: Int
    /// The screen area this frame shows: the whole display, or (when cropped
    /// to the target app) the app's windows, as a display-like geometry so
    /// `Mapping` works unchanged.
    public var display: DisplayGeometry
    public var changedRect: [Int]?
    var isSnapshot = false
    var reviewID: String?
    public var cropped = false
    /// Target-app capture: how many of the app's windows the frame shows.
    public var windows: Int?
    /// The pixels behind `jpeg` (already masked), for `copy_region`. Stays on this Mac.
    public var image: CGImage?

    public var mapping: Mapping { Mapping(shotW: width, shotH: height, display: display) }
    public var meta: FrameMeta {
        var meta = FrameMeta(seq: seq, width: width, height: height, display: display.id, scale: display.scale,
                             changedRect: changedRect,
                             region: cropped ? [display.x, display.y, display.widthPt, display.heightPt] : nil, windows: windows)
        meta.review_id = reviewID
        return meta
    }
}

public struct CaptureOptions: Sendable {
    public var maxFPS: Double = 4
    public var maxEdge: Int = 1280
    public var jpegQuality: Double = 0.7
    /// Send at least one frame this often even when nothing changed (s).
    public var heartbeat: Double = 1.0
    /// Let the model see Skydrift's own windows (overlay, popover).
    public var includeOwnWindows = false
    /// Capture only this app's windows (name, bundle id or pid), at their screen positions.
    public var targetApp: String?
    /// How long a just-launched target app gets to appear on screen.
    public var targetWait: Double = 5
    /// With a target app, crop frames to the bounding box of its windows
    /// instead of sending the whole display with everything else black.
    /// Fewer pixels to encode and upload, fewer image tokens, and larger
    /// targets for the model to point at. The window mask still applies.
    public var cropToTarget = true
    public var displayID: CGDirectDisplayID = CGMainDisplayID()
    public init() {}
}

/// Continuous ScreenCaptureKit capture of one display at a time, change-gated
/// by SCFrameStatus plus a cheap luma diff, downscaled, JPEG, session-clock
/// timestamped, with increasing sequence numbers. `follow` moves it to
/// another display.
///
/// Unchecked because the compiler cannot see it: stream state changes on
/// `queue` only; what other threads read is behind `lock`. Never wait for
/// `queue` while holding `lock`.
public final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let options: CaptureOptions
    let clock: SessionClock
    let onFrame: (CapturedFrame) -> Void
    public var onError: ((String) -> Void)?
    /// Diagnostics (target window changes, region switches), logged only,
    /// never sent to the brain.
    public var onLog: ((String) -> Void)?
    /// The stream whose frames are sent (capture queue).
    var stream: SCStream?
    /// The stream for the display capture moves to. It takes over with its
    /// first complete frame (capture queue).
    private var pending: Pending?
    let queue = DispatchQueue(label: "skydrift.capture")
    var gate = FrameGate()
    var seq: UInt32 = 0
    var lastSent: Double = -1
    private var freshFrameRequest: FreshCaptureRequest?  // capture queue only
    static let freshFrameWait = 0.5
    let ci = CIContext(options: [.cacheIntermediates: false])
    /// What the frames of `stream` show (capture queue): all of `fullDisplay`, or a crop of it.
    var display: DisplayGeometry
    var fullDisplay: DisplayGeometry
    private struct CachedFrame {
        var image: CGImage
        var jpeg: Data
        var windows: Int?
        var width: Int
        var height: Int
        var area: DisplayGeometry
        var maskRects: [[Int]]?
    }
    /// Last encoded frame (capture queue), reused on idle heartbeats while
    /// pixels, geometry, and target-app mask rectangles stay unchanged.
    private var cachedFrame: CachedFrame?
    var heartbeatCacheHits = 0
    /// Replaceable in tests.
    var displays: () -> [DisplayGeometry] = Displays.all
    var windowBounds: (pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] = ScreenCapturer.windowBounds(pid:)
    var isBoundAlive: (ProcessIdentity) -> Bool = { ProcessIdentity.stillBound($0, current: ProcessIdentity.of($0.pid)) }
    public private(set) var framesSeen = 0
    public private(set) var framesSent = 0

    public init(options: CaptureOptions, clock: SessionClock, onFrame: @escaping (CapturedFrame) -> Void) {
        self.options = options
        self.clock = clock
        self.onFrame = onFrame
        self.display = Displays.geometry(for: options.displayID)
        self.fullDisplay = display
    }

    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// The running process for `targetApp`: a pid, or the same lookup the
    /// executor uses (bundle id, then name), so capture and input agree on
    /// one process even when a second instance of the app is running.
    static func targetProcess(_ target: String) -> NSRunningApplication? {
        if let pid = Int32(target) { return NSRunningApplication(processIdentifier: pid) }
        return Apps.find(target)
    }

    /// The target's SCRunningApplication, matched by pid, when that process
    /// has a normal window on screen (all of its windows are searched).
    static func capturableApp(pid: pid_t, in content: SCShareableContent) -> SCRunningApplication? {
        let wins = content.windows.compactMap { w in
            w.owningApplication.map { CaptureSource.Window(pid: $0.processID, onScreen: w.isOnScreen, layer: w.windowLayer) }
        }
        guard CaptureSource.capturable(pid: pid, windows: wins) else { return nil }
        return content.applications.first { $0.processID == pid }
    }

    /// Start on the display `follow` asked for last, else on the target app's,
    /// else on `options.displayID`. A failed capturer stays stopped.
    public func start() async throws {
        do { try await open() } catch {
            stop()
            throw error
        }
    }

    private func open() async throws {
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // A just-launched app can take a moment to appear in the shareable
        // content. Wait for it; never fall back to the whole display, or the
        // model would see everything else on screen.
        var targetApp: SCRunningApplication?
        var running: NSRunningApplication?
        if let target = options.targetApp {
            let deadline = Date().addingTimeInterval(options.targetWait)
            while true {
                running = Self.targetProcess(target)
                if let pid = running?.processIdentifier { targetApp = Self.capturableApp(pid: pid, in: content) }
                if targetApp != nil || Date() >= deadline { break }
                try await Task.sleep(nanoseconds: 250_000_000)
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            }
        }
        if stopped { throw Self.stoppedError }  // stop() during the startup wait
        let plan = CaptureSource.choose(targetApp: options.targetApp, appCapturable: targetApp != nil)
        if plan == .refuse {
            throw NSError(domain: "Skydrift", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "target app '\(options.targetApp ?? "")' has no capturable window; not capturing anything else",
            ])
        }
        var home: CGDirectDisplayID?
        if let app = targetApp {
            // Bind to this process instance (pid + start time) for the whole
            // capture; a later owner of the same pid is never captured.
            guard let id = ProcessIdentity.of(app.processID) else { throw Self.stoppedError }
            bound = id
            home = Displays.frontWindow(of: id.pid).flatMap { DisplayPicker.owner(of: $0, displays: displays()) }?.id
        }
        let wanted = lock.withLock { switcher.takeStart(fallback: home ?? options.displayID) }
        guard let scDisplay = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first else {
            throw Self.failure(1, "no display to capture")
        }
        let shown = shown(on: Displays.geometry(for: scDisplay.displayID))
        let (filter, ownPending) = try filter(for: scDisplay, in: content, app: targetApp)
        if let pid = bound?.pid, options.cropToTarget {
            onLog?("capture region \(Self.describe(shown.area)); windows: \(Self.regionWindows(pid: pid))")
        }
        let s = try makeStream(filter, shown)
        // Registered before it starts: its first frame can arrive before
        // `startCapture` returns.
        let registered = queue.sync { () -> Bool in
            guard !stopped else { return false }  // stop() during the startup
            take(s, shown, ownPending: ownPending)
            return true
        }
        guard registered else { throw Self.stoppedError }
        try await s.startCapture()
        guard queue.sync(execute: { stream === s }) else {  // stop() raced the asynchronous start
            try? await s.stopCapture()
            throw Self.stoppedError
        }
        let late = lock.withLock { () -> DisplaySwitch.Action in
            let action = switcher.started(on: shown.full.id)
            pendingShown = nil
            return action
        }
        // A display asked for while the first stream started still wins.
        if case .start(let g) = late, let id = lock.withLock({ switcher.pending }) {
            let next = self.shown(on: Displays.geometry(for: id))
            lock.withLock { if switcher.isPending(g) { pendingShown = next } }
            launch(g, next)
        }
    }

    /// What a stream may show on `display`. With a target app that is only the
    /// app, and without one the whole display minus this app. `ownPending`:
    /// this app has no window yet and has to be excluded once it has one.
    private func filter(for display: SCDisplay, in content: SCShareableContent, app: SCRunningApplication?) throws
        -> (filter: SCContentFilter, ownPending: Bool)
    {
        let me = ProcessInfo.processInfo.processIdentifier
        if options.targetApp != nil {
            guard let app, app.processID != me || options.includeOwnWindows else { throw Self.stoppedError }
            return (SCContentFilter(display: display, including: [app], exceptingWindows: []), false)
        }
        if options.includeOwnWindows { return (SCContentFilter(display: display, excludingWindows: []), false) }
        // By app: our windows stay visible to the user's own screenshots and
        // recordings, so `sharingType` can't keep them out of the planner's frames.
        let own = content.applications.filter { $0.processID == me }
        return (SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), own.isEmpty)
    }

    private func makeStream(_ filter: SCContentFilter, _ shown: Shown) throws -> SCStream {
        let s = SCStream(filter: filter, configuration: configuration(for: shown.area, in: shown.full), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        return s
    }

    /// Frames of `s` are the ones sent from now on (capture queue).
    private func take(_ s: SCStream, _ shown: Shown, ownPending: Bool) {
        stream = s
        freshFrameRequest = nil
        fullDisplay = shown.full
        display = shown.area
        lock.withLock { currentShown = shown }
        ownAppPending = ownPending
        gate.reset()
        cachedFrame = nil
        lastSent = -1
        regionPending = false
        regionSince = 0
        stray = StrayCheck()
        lastRegionCheck = clock.now()
    }

    // MARK: - Moving to another display

    /// A display and the part of it the frames show.
    private struct Shown: Equatable, Sendable {
        var full: DisplayGeometry
        var area: DisplayGeometry
    }

    private struct Pending {
        var generation: Int
        var stream: SCStream
        var shown: Shown
        var ownPending: Bool
    }

    /// Longest wait for the first frame of another display, seconds.
    static let switchTimeout = 1.0

    private let lock = NSLock()
    private var switcher = DisplaySwitch()
    private var currentShown: Shown?
    private var pendingShown: Shown?
    private var _bound: ProcessIdentity?

    /// The target process instance this capture is bound to (nil without a target app).
    var bound: ProcessIdentity? {
        get { lock.withLock { _bound } }
        set { lock.withLock { _bound = newValue } }
    }

    /// Set once by stop() (or when the bound process goes away); no frame is
    /// emitted afterwards.
    var stopped: Bool { lock.withLock { switcher.isStopped } }

    /// Read only while holding `lock`.
    private var upcoming: Shown? { switcher.isStopped ? nil : pendingShown ?? currentShown }

    /// The display capture shows or is moving to. Nil while none is known.
    public var captured: DisplayGeometry? { lock.withLock { upcoming?.full } }

    var needsDisplayRecovery: Bool {
        lock.withLock { !switcher.isStopped && switcher.current == nil && switcher.pending == nil }
    }

    /// The mapping the next frames will have: that of the display capture is
    /// moving to, else the current one.
    public var expectedMapping: Mapping? {
        lock.withLock { upcoming }.map { Displays.mapping(for: $0.area, maxEdge: options.maxEdge) }
    }

    /// Show display `id` from now on. The current display keeps coming until
    /// the new one has a complete frame, and stays when it never gets one.
    /// `force` starts over on a display whose geometry changed. False when
    /// there is no such display.
    @discardableResult
    public func follow(_ id: CGDirectDisplayID, force: Bool = false) -> Bool {
        guard let full = displays().first(where: { $0.id == id }) else {
            onLog?("capture: display \(id) is not active")
            return false
        }
        let next = shown(on: full)
        let action = lock.withLock { () -> DisplaySwitch.Action in
            let action = switcher.request(id, force: force)
            switch action {
            case .start: pendingShown = next
            case .cancel: pendingShown = nil
            // Before the first stream the target app's crop is not known yet.
            case .none: if switcher.isStarting, options.targetApp == nil { pendingShown = next }
            }
            return action
        }
        switch action {
        case .none: break
        case .cancel: queue.async { self.dropReplacedStream() }
        case .start(let g): launch(g, next)
        }
        return true
    }

    /// Favor one already-arriving complete frame after a native open or
    /// deliberate speech. If the display is switching or only idle samples
    /// arrive, the usual capture feed continues.
    func requestFreshFrame(on id: CGDirectDisplayID) {
        let after = mach_absolute_time()
        let deadline = clock.now() + Self.freshFrameWait
        queue.async { [weak self] in
            guard let self, !self.stopped, self.clock.now() < deadline,
                  self.lock.withLock({ self.switcher.pending == nil }),
                  self.pending == nil, !self.regionPending,
                  let stream = self.stream, self.fullDisplay.id == id else { return }
            self.freshFrameRequest = FreshCaptureRequest(stream: ObjectIdentifier(stream), display: id,
                                                         afterHostTime: after, deadline: deadline)
        }
    }

    /// Use the same scope and size as the active whole-display stream.
    func snapshot(on id: CGDirectDisplayID) async -> CapturedFrame? {
        guard options.targetApp == nil, let current = queue.sync(execute: { snapshotStream(on: id) }) else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let screen = content.displays.first(where: { $0.displayID == id }) else { return nil }
            let geometry = Displays.geometry(for: id)
            let (filter, _) = try filter(for: screen, in: content, app: nil)
            guard !Task.isCancelled else { return nil }
            let timestamp = clock.now()
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: configuration(for: geometry, in: geometry)
            )
            guard !Task.isCancelled, queue.sync(execute: { snapshotStream(on: id) === current }),
                  Displays.geometry(for: id) == geometry,
                  let jpeg = Self.jpeg(image, quality: options.jpegQuality) else { return nil }
            return CapturedFrame(jpeg: jpeg, seq: 0, ts: timestamp, width: image.width, height: image.height,
                                 display: geometry, changedRect: nil, isSnapshot: true, image: image)
        } catch {
            return nil
        }
    }

    private func snapshotStream(on id: CGDirectDisplayID) -> SCStream? {
        guard !stopped, fullDisplay.id == id, display == fullDisplay, pending == nil,
              lock.withLock({ switcher.pending == nil }) else { return nil }
        return stream
    }

    private func shown(on full: DisplayGeometry) -> Shown {
        guard options.targetApp != nil, options.cropToTarget, let pid = bound?.pid,
              let crop = Self.appRegion(pid: pid, in: full) else { return Shown(full: full, area: full) }
        return Shown(full: full, area: crop)
    }

    private func launch(_ g: Int, _ next: Shown) {
        queue.async { self.dropReplacedStream() }
        queue.asyncAfter(deadline: .now() + Self.switchTimeout) { [weak self] in
            self?.switchFailed(g, "no frame within \(Int(Self.switchTimeout)) s")
        }
        Task { [weak self] in await self?.openPending(g, next) }
    }

    private func openPending(_ g: Int, _ next: Shown) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard isPending(g) else { return }
            // Exactly this display. Another one would come with a wrong mapping.
            guard let d = content.displays.first(where: { $0.displayID == next.full.id }) else {
                throw Self.failure(1, "display \(next.full.id) cannot be captured")
            }
            var app: SCRunningApplication?
            if options.targetApp != nil {
                guard let id = bound, boundAlive(id) else { return }
                app = Self.capturableApp(pid: id.pid, in: content)
                guard app != nil else { throw Self.failure(2, "the target app has no window on screen") }
            }
            let (filter, ownPending) = try filter(for: d, in: content, app: app)
            let s = try makeStream(filter, next)
            let registered = queue.sync { () -> Bool in
                guard isPending(g) else { return false }
                if let old = pending { Self.halt(old.stream) }
                pending = Pending(generation: g, stream: s, shown: next, ownPending: ownPending)
                return true
            }
            guard registered else { return }
            try await s.startCapture()
            // Replaced or stopped meanwhile: stopping a stream that was still
            // starting may not have worked.
            if queue.sync(execute: { s !== stream && s !== pending?.stream }) { try? await s.stopCapture() }
        } catch {
            switchFailed(g, error.localizedDescription)
        }
    }

    private func isPending(_ g: Int) -> Bool { lock.withLock { switcher.isPending(g) } }

    /// `p` delivered a complete frame: it is the stream now (capture queue).
    private func commit(_ p: Pending) -> Bool {
        let current = lock.withLock { () -> Bool in
            guard switcher.commit(p.generation) else { return false }
            pendingShown = nil
            return true
        }
        pending = nil
        guard current else {
            Self.halt(p.stream)
            return false
        }
        let old = stream
        take(p.stream, p.shown, ownPending: p.ownPending)
        if let old { Self.halt(old) }
        onLog?("capture moved to display \(p.shown.full.id), \(Self.describe(p.shown.area))")
        return true
    }

    private func switchFailed(_ g: Int, _ why: String) {
        queue.async {
            let wanted = self.lock.withLock { () -> Bool in
                guard self.switcher.fail(g) else { return false }
                self.pendingShown = nil
                return true
            }
            guard wanted else { return }
            self.dropReplacedStream()
            self.onLog?("capture: moving to another display failed: \(why)")
            if self.stream == nil { self.scheduleRestart(why) }
        }
    }

    /// Stop the pending stream unless it is still wanted (capture queue).
    private func dropReplacedStream() {
        guard let p = pending, !isPending(p.generation) else { return }
        pending = nil
        Self.halt(p.stream)
    }

    private static func halt(_ s: SCStream) {
        Task { try? await s.stopCapture() }
    }

    // MARK: - Recovery

    static let maxRestarts = 5
    static let restartDelay = 0.5
    /// Restarts since the last complete frame (capture queue).
    private var restarts = 0

    /// The stream died: start again, on a display that is there (capture queue).
    private func scheduleRestart(_ why: String) {
        guard !stopped else { return }
        guard restarts < Self.maxRestarts else {
            onError?("capture stopped: \(why)")
            return
        }
        restarts += 1
        queue.asyncAfter(deadline: .now() + Self.restartDelay) { [weak self] in
            guard let self, !self.stopped, self.stream == nil, self.lock.withLock({ self.switcher.pending }) == nil else { return }
            guard let display = self.restartDisplay(), self.follow(display) else {
                self.scheduleRestart(why)
                return
            }
        }
    }

    private func restartDisplay() -> CGDirectDisplayID? {
        let active = displays()
        guard !active.isEmpty else { return nil }
        if options.targetApp == nil, active.contains(where: { $0.id == fullDisplay.id }) { return fullDisplay.id }
        let pid = options.targetApp != nil ? bound?.pid : Apps.lastNonSelfFrontmostApp?.pid
        return Displays.target(window: pid.flatMap(Displays.frontWindow), displays: active).id
    }

    /// Whole-display capture started before this app had any window, so the
    /// filter does not exclude it yet (capture queue after start).
    var ownAppPending = false

    /// Once this app shows a window, switch to a filter that excludes it.
    func excludeOwnAppIfDue() {
        guard ownAppPending, let s = stream, clock.now() - lastRegionCheck >= 1 else { return }
        lastRegionCheck = clock.now()
        let me = ProcessInfo.processInfo.processIdentifier
        let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        guard windows.contains(where: { ($0[kCGWindowOwnerPID as String] as? pid_t) == me }) else { return }
        ownAppPending = false
        let id = fullDisplay.id
        let updated = ObjectIdentifier(s)
        Task { [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let own = content.applications.filter { $0.processID == me }
                guard let d = content.displays.first(where: { $0.displayID == id }), !own.isEmpty else { throw Self.stoppedError }
                try await s.updateContentFilter(SCContentFilter(display: d, excludingApplications: own, exceptingWindows: []))
            } catch {
                guard let self else { return }
                self.queue.async { if self.stream.map(ObjectIdentifier.init) == updated { self.ownAppPending = true } }  // try again in a second
            }
        }
    }

    private static func failure(_ code: Int, _ text: String) -> NSError {
        NSError(domain: "Skydrift", code: code, userInfo: [NSLocalizedDescriptionKey: text])
    }

    static let stoppedError = failure(3, "capture stopped")

    var lastRegionCheck: Double = 0

    func configuration(for area: DisplayGeometry, in full: DisplayGeometry) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        let (w, h) = Mapping.frameSize(widthPt: area.widthPt, heightPt: area.heightPt, scale: area.scale, maxEdge: options.maxEdge)
        cfg.width = w
        cfg.height = h
        if area != full {
            cfg.sourceRect = CGRect(x: area.x - full.x, y: area.y - full.y, width: area.widthPt, height: area.heightPt)
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, options.maxFPS.rounded())))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        cfg.queueDepth = 3
        return cfg
    }

    /// The crop for `pid`: the bounding box of exactly the windows the mask
    /// keeps (on-screen, layer 0; `windowBounds`), padded and clipped to the
    /// display. Nil when the app shows no such window there.
    ///
    /// It used to take every window of the process in any state and most
    /// layers, so a popup opened by typing, the capture indicator or a window
    /// on another Space could stretch the crop (872x776, 1280x439 seen live)
    /// while the mask still blacked those windows out.
    public static func appRegion(pid: pid_t, in display: DisplayGeometry, pad: Double = 8) -> DisplayGeometry? {
        CaptureSource.cropRegion(windows: windowBounds(pid: pid), display: display, pad: pad)
    }

    private var stray = StrayCheck()

    /// Follow the target app's windows (moved, resized, a dialog opened,
    /// dragged to another display). Runs on the capture queue at most once a second.
    func refreshRegionIfDue() {
        guard options.targetApp != nil, let pid = bound?.pid, let s = stream, !regionPending, clock.now() - lastRegionCheck >= 1 else { return }
        lastRegionCheck = clock.now()
        if let onLog {
            // Diagnostics: every change in the process's windows (any layer,
            // on screen or not), even when the crop does not move.
            let wins = Self.regionWindows(pid: pid)
            if wins != lastWindowsLogged {
                lastWindowsLogged = wins
                onLog("capture windows: \(wins)")
            }
        }
        let home = Displays.frontWindow(of: pid).flatMap { DisplayPicker.owner(of: $0, displays: displays()) }
        if let id = stray.feed(home: home?.id, shown: fullDisplay.id) {
            onLog?("capture: the target window is on display \(id) now")
            follow(id)
            return
        }
        guard options.cropToTarget else { return }
        // No window to crop to (closed, minimised, screen locked): keep the
        // current crop instead of widening to the whole display. The mask
        // drops frames that show no window anyway.
        guard let next = Self.appRegion(pid: pid, in: fullDisplay), next != display else { return }
        onLog?("capture region \(Self.describe(display)) -> \(Self.describe(next))")
        // Until the new configuration is live, frames are dropped; afterwards
        // only frames captured after the switch (and of the new size) are
        // used, so no frame is masked or mapped with the other geometry.
        regionPending = true
        freshFrameRequest = nil
        cachedFrame = nil
        s.updateConfiguration(configuration(for: next, in: fullDisplay)) { [weak self] error in
            guard let self else { return }
            let applied = mach_absolute_time()
            self.queue.async {
                guard self.stream === s else { return }  // moved to another display meanwhile
                if error == nil {
                    self.display = next
                    self.lock.withLock { self.currentShown?.area = next }
                    self.regionSince = applied
                    self.gate.reset()
                    self.cachedFrame = nil
                }
                self.regionPending = false
            }
        }
    }

    static func describe(_ g: DisplayGeometry) -> String {
        "\(Int(g.x)),\(Int(g.y)) \(Int(g.widthPt))x\(Int(g.heightPt))pt"
    }

    var lastWindowsLogged = ""

    /// Diagnostics: every window of `pid` (any layer, on screen or not), with
    /// the fields that decide whether the mask and crop (windowBounds) count it.
    static func regionWindows(pid: pid_t) -> String {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return "?" }
        return list.compactMap { w -> String? in
            guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 8, r.height >= 8 else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            let on = w[kCGWindowIsOnscreen as String] as? Bool ?? false
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            return "[layer \(layer) onscreen \(on) alpha \(alpha) \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))]"
        }.joined(separator: " ")
    }

    /// Capture-queue state for region switches (see refreshRegionIfDue).
    var regionPending = false
    var regionSince: UInt64 = 0

    /// The geometry `pb` was captured with, or nil when the frame may belong
    /// to a configuration other than the current one.
    func geometry(of pb: CVPixelBuffer, displayTime: UInt64?) -> DisplayGeometry? {
        if regionPending { return nil }
        if let t = displayTime, t < regionSince { return nil }
        guard Self.size(of: display, maxEdge: options.maxEdge) == (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)) else { return nil }
        return display
    }

    private static func size(of area: DisplayGeometry, maxEdge: Int) -> (Int, Int) {
        Mapping.frameSize(widthPt: area.widthPt, heightPt: area.heightPt, scale: area.scale, maxEdge: maxEdge)
    }

    public func stop() {
        lock.withLock {
            switcher.stop()
            currentShown = nil
            pendingShown = nil
        }
        queue.async {
            for s in [self.stream, self.pending?.stream] { s.map(Self.halt) }
            self.stream = nil
            self.pending = nil
            self.freshFrameRequest = nil
            self.cachedFrame = nil
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let why = error.localizedDescription
        let byUser = (error as? SCStreamError)?.code == .userStopped
        queue.async {
            let isPending = stream === self.pending?.stream
            guard isPending || stream === self.stream, !self.stopped else { return }
            if byUser {  // "Stop sharing" in the menu bar is final
                self.stop()
                self.onError?("capture stopped: \(why)")
                return
            }
            if isPending, let p = self.pending { return self.switchFailed(p.generation, why) }
            self.stream = nil
            self.freshFrameRequest = nil
            self.cachedFrame = nil
            self.lock.withLock { self.switcher.lost() }
            self.onLog?("capture interrupted: \(why)")
            // A move to another display that is under way replaces it anyway.
            if self.lock.withLock({ self.switcher.pending }) == nil { self.scheduleRestart(why) }
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let status = (info?[.status] as? Int).flatMap(SCFrameStatus.init)
        if let p = pending, stream === p.stream {
            guard status == .complete, let pb = sb.imageBuffer,
                  Self.size(of: p.shown.area, maxEdge: options.maxEdge) == (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)),
                  commit(p) else { return }
        } else if stream !== self.stream {
            return  // a stream that was replaced
        }
        // Before the image is needed: a still display sends idle samples
        // without one, and a target window dragged away leaves a still display.
        refreshRegionIfDue()
        excludeOwnAppIfDue()
        guard let pb = sb.imageBuffer else { return }
        // This frame's own geometry: masking and mapping never use another config's.
        let displayTime = (info?[.displayTime] as? NSNumber)?.uint64Value
        guard let area = geometry(of: pb, displayTime: displayTime) else { return }
        // Only complete frames carry new pixels; idle/blank/suspended do not.
        if let status, status != .complete {
            if status != .idle { return }
            heartbeatIfDue(pb, area: area)
            return
        }
        framesSeen += 1
        restarts = 0
        cachedFrame = nil
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let grid = CVPixelBufferGetBaseAddress(pb).map {
            FrameGate.grid(bytes: $0, width: w, height: h, bytesPerRow: CVPixelBufferGetBytesPerRow(pb))
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        guard let grid else { return }
        let changed = gate.feed(grid, width: w, height: h)
        let now = clock.now()
        if let request = freshFrameRequest, now >= request.deadline { freshFrameRequest = nil }
        let requested = freshFrameRequest != nil && lock.withLock({ switcher.pending == nil })
            && freshFrameRequest?.take(complete: status == .complete, stream: ObjectIdentifier(stream),
                                       display: area.id, displayTime: displayTime,
                                       hostNow: mach_absolute_time(), now: now) == true
        if changed != nil || requested || now - lastSent >= options.heartbeat {
            // Publication priority never changes the measured damage.
            emit(pb, width: w, height: h, changed: changed ?? [], area: area)
        }
    }

    func heartbeatIfDue(_ pb: CVPixelBuffer, area: DisplayGeometry) {
        guard !stopped, !regionPending, clock.now() - lastSent >= options.heartbeat else { return }
        let width = CVPixelBufferGetWidth(pb), height = CVPixelBufferGetHeight(pb)
        if options.targetApp != nil {
            guard let id = bound, boundAlive(id) else {
                cachedFrame = nil
                return
            }
            let rects = CaptureSource.maskRects(windows: windowBounds(id.pid), mapping: Mapping(shotW: width, shotH: height, display: area))
            guard !rects.isEmpty else {
                cachedFrame = nil
                return
            }
            if let cached = cachedFrame, cached.width == width, cached.height == height, cached.area == area, cached.maskRects == rects {
                heartbeatCacheHits += 1
                send((cached.image, cached.jpeg), width: width, height: height, changed: [], area: area, windows: cached.windows)
                return
            }
            emit(pb, width: width, height: height, changed: [], area: area, precomputedMaskRects: rects)
            return
        }
        if let cached = cachedFrame, cached.width == width, cached.height == height, cached.area == area, cached.maskRects == nil {
            heartbeatCacheHits += 1
            send((cached.image, cached.jpeg), width: width, height: height, changed: [], area: area, windows: cached.windows)
            return
        }
        emit(pb, width: width, height: height, changed: [], area: area)
    }

    func emit(_ pb: CVPixelBuffer, width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, precomputedMaskRects: [[Int]]? = nil) {
        cachedFrame = nil
        guard !stopped else { return }
        let picture: (image: CGImage, jpeg: Data)?
        var windows: Int?
        var maskRects: [[Int]]?
        if options.targetApp != nil {
            // Target-app capture: only while the bound process instance is
            // alive, and only the pixels inside its own window rectangles,
            // whatever the capture filter returned. No window here: send nothing.
            guard let id = bound, boundAlive(id) else { return }
            let rects = precomputedMaskRects ?? CaptureSource.maskRects(
                windows: windowBounds(id.pid), mapping: Mapping(shotW: width, shotH: height, display: area)
            )
            guard !rects.isEmpty,
                  let out = Self.encode(Self.masked(CIImage(cvPixelBuffer: pb), rects: rects, height: height),
                                        quality: options.jpegQuality, context: ci)
            else { return }
            windows = rects.count
            maskRects = rects
            picture = out
            // The process may have exited while encoding: drop the frame.
            guard boundAlive(id) else { return }
        } else {
            picture = Self.encode(CIImage(cvPixelBuffer: pb), quality: options.jpegQuality, context: ci)
        }
        guard let picture, !stopped else { return }
        cachedFrame = CachedFrame(image: picture.image, jpeg: picture.jpeg, windows: windows,
                                  width: width, height: height, area: area, maskRects: maskRects)
        send(picture, width: width, height: height, changed: changed, area: area, windows: windows)
    }

    /// True while the bound process still runs under its pid. Once it exits
    /// (or the pid now belongs to another process) capture stops for good:
    /// a relaunch needs an explicit new session.
    func boundAlive(_ id: ProcessIdentity) -> Bool {
        if isBoundAlive(id) { return true }
        stop()
        onError?("capture stopped: the target app exited")
        return false
    }

    /// On-screen normal windows of one process, Quartz global points.
    static func windowBounds(pid: pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return (Double(b["X"] ?? 0), Double(b["Y"] ?? 0), Double(b["Width"] ?? 0), Double(b["Height"] ?? 0))
        }
    }

    /// The pure part of emit() for target-app capture: black out everything
    /// outside the app's window rectangles (Quartz points) in a frame showing
    /// `area`, then encode. Nil when no window is in the frame (send nothing).
    static func maskedJPEG(_ img: CIImage, windows: [(x: Double, y: Double, w: Double, h: Double)], width: Int, height: Int,
                           area: DisplayGeometry, quality: Double, context: CIContext) -> (image: CGImage, jpeg: Data, windows: Int)? {
        let rects = CaptureSource.maskRects(windows: windows, mapping: Mapping(shotW: width, shotH: height, display: area))
        guard !rects.isEmpty, let out = encode(masked(img, rects: rects, height: height), quality: quality, context: context) else {
            return nil
        }
        return (out.image, out.jpeg, rects.count)
    }

    /// Black frame with only `rects` (frame pixels, top-left origin) copied in.
    static func masked(_ img: CIImage, rects: [[Int]], height: Int) -> CIImage {
        var out = CIImage(color: .black).cropped(to: img.extent)
        for r in rects {
            let ci = CGRect(x: r[0], y: height - r[1] - r[3], width: r[2], height: r[3])  // CI is bottom-left
            out = img.cropped(to: ci).composited(over: out)
        }
        return out
    }

    func send(_ picture: (image: CGImage, jpeg: Data), width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, windows: Int?) {
        seq &+= 1
        let ts = clock.now()
        lastSent = ts
        framesSent += 1
        onFrame(CapturedFrame(jpeg: picture.jpeg, seq: seq, ts: ts, width: width, height: height, display: area, changedRect: changed,
                              cropped: area != fullDisplay, windows: windows, image: picture.image))
    }

    static func encode(_ img: CIImage, quality: Double, context: CIContext) -> (image: CGImage, jpeg: Data)? {
        guard let cg = context.createCGImage(img, from: img.extent), let data = jpeg(cg, quality: quality) else { return nil }
        return (cg, data)
    }

    static func jpeg(_ cg: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
