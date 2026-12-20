import AppKit
import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// Following the active window across displays, on three made-up ones. Nothing
/// here captures, posts events or opens apps, except `switchesForReal`.
@MainActor @Suite struct MultiDisplayTests {
    let d1 = DisplayGeometry(id: 9001, x: 0, y: 0, widthPt: 1710, heightPt: 1112, scale: 2)
    let d2 = DisplayGeometry(id: 9002, x: 807, y: -1080, widthPt: 1920, heightPt: 1080, scale: 1)
    let d3 = DisplayGeometry(id: 9003, x: -1753, y: -1440, widthPt: 2560, heightPt: 1440, scale: 1)
    var all: [DisplayGeometry] { [d1, d2, d3] }
    let onD2 = CGRect(x: 1000, y: -900, width: 800, height: 600)
    let leftHalfOfD3 = CGRect(x: -1753, y: -1440, width: 1280, height: 1440)

    func session(_ windows: [pid_t: CGRect] = [:], mode: InputMode = .dryRun, targetApp: String? = nil, overlay: OverlayController? = nil) -> ClientSession {
        var config = SessionConfig()
        config.mode = mode
        config.targetApp = targetApp
        config.flyBeforeActing = false
        let s = ClientSession(config: config, overlay: overlay)
        let all = all
        s.executor.displays = { all }
        s.executor.frontWindow = { windows[$0] }
        s.executor.windowOwner = { p in windows.first { $0.value.contains(p) }?.key }
        return s
    }

    /// A capturer that never starts: it records what it was asked to follow.
    func capturer(for s: ClientSession) -> ScreenCapturer {
        let c = ScreenCapturer(options: s.configCapture(), clock: s.clock) { _ in }
        let all = all
        c.displays = { all }
        s.capturer = c
        s.capturing = true
        return c
    }

    func frame(_ seq: UInt32, on d: DisplayGeometry, ts: Double = 0, changed: [Int]? = []) -> CapturedFrame {
        let m = Displays.mapping(for: d)
        return CapturedFrame(jpeg: Data(), seq: seq, ts: ts, width: m.shotW, height: m.shotH, display: d, changedRect: changed)
    }

    func run(_ s: ClientSession, _ cmds: [WireCommand]) async -> [ExecOutcome] {
        var out: [ExecOutcome] = []
        s.events.commandDone = { out.append($1) }
        s.queue = cmds
        s.pump()
        for _ in 0..<400 where out.count < cmds.count { try? await Task.sleep(nanoseconds: 5_000_000) }
        return out
    }

    // MARK: Following

    @Test func aRequestFollowsItsAppAndNamesTheDisplay() {
        let s = session([70: onD2, 71: leftHalfOfD3])
        #expect(s.captureDisplay == nil)  // nothing captured: nothing to wait for
        let c = capturer(for: s)
        s.bargeIn(app: BoundApp(pid: 70, name: "T3 Code"))
        #expect(c.captured == d2 && c.expectedMapping == Displays.mapping(for: d2) && s.captureDisplay == 9002)
        let context = VoiceContext(app: BoundApp(pid: 70, name: "T3 Code"), focused: .none)
        #expect(s.finalPayload("scroll down", context: context, ax: nil).display == 9002)
        s.sendText("scroll down", app: BoundApp(pid: 71, name: "Dia"))
        #expect(c.captured == d3)
        #expect(ClientSession.textPayload("hi", app: nil, display: s.captureDisplay) == ["text": "hi", "display": 9003])
        // Also when the request interrupts a running one.
        s.queue = [WireCommand(cmdID: "a", line: "wait 5000", mode: "dry-run")]
        s.pump()
        s.sendText("scroll down", app: BoundApp(pid: 70, name: "T3 Code"))
        #expect(c.captured == d2 && !s.busy)
        s.capturing = false  // capture failed: the brain must not wait for a display
        #expect(s.captureDisplay == nil)
    }

    @Test func speechWhileATaskRunsMovesNothingUntilItCounts() {
        let s = session([70: onD2, 71: leftHalfOfD3])
        let c = capturer(for: s)
        func label(_ l: String) { s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": .string(l)])) }
        let code = BoundApp(pid: 70, name: "T3 Code"), dia = BoundApp(pid: 71, name: "Dia")
        let context = VoiceContext(app: dia, focused: .none)
        s.speechStarted(app: code, deliberate: false)  // idle: ready before the words are
        #expect(c.captured == d2 && s.executor.targetPID(at: nil) == 70)

        label("Thinking")
        #expect(s.working)
        s.speechStarted(app: dia, deliberate: false)
        // The brain hears which display to wait for; elements of another one are no use.
        let ax = AXResult(queryID: "q", app: "Dia", elements: [], display: 9002)
        s.prefetched["q"] = Displays.mapping(for: d2)
        s.latest = Displays.mapping(for: d2)
        let p = s.payloadWhileWorking("scroll down", context: context, ax: ax)
        #expect(p.display == 9003 && p.ax_snapshot == nil && p.app_pid == 71)
        label("Working")  // said to someone else: the task goes on
        #expect(c.captured == d2 && s.executor.targetPID(at: nil) == 70)

        label("Paused")  // it was a request
        #expect(!s.working && c.captured == d3 && s.executor.targetPID(at: nil) == 71)

        // Talk the brain ignored does not move a pause with another cause.
        label("Thinking")
        _ = s.payloadWhileWorking("hm", context: VoiceContext(app: code, focused: .none), ax: nil)
        s.nextApp?.until = s.clock.now() - 1
        label("Paused")
        #expect(c.captured == d3 && s.executor.targetPID(at: nil) == 71)

        // Taking over by hand forgets it.
        label("Thinking")
        _ = s.payloadWhileWorking("hm", context: VoiceContext(app: code, focused: .none), ax: nil)
        s.userInput(.interrupt)
        label("Paused")
        #expect(c.captured == d3)
    }

    @Test func theTalkKeyInterruptsATask() {
        let s = session([70: onD2])
        let c = capturer(for: s)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        s.speechStarted(app: BoundApp(pid: 70, name: "T3 Code"), deliberate: true)
        #expect(c.captured == d2)
    }

    @Test func elementsReadDuringASwitchUseTheNewDisplay() async {
        let s = session([70: onD2])
        let c = capturer(for: s)
        s.latest = Displays.mapping(for: d1)
        let app = BoundApp(pid: 70, name: "T3 Code"), context = VoiceContext(app: BoundApp(pid: 70, name: "T3 Code"), focused: .none)
        func snapshot() async -> AXResult? {
            s.bargeIn(app: app)
            return await s.prefetchAX(app)
        }
        let first = await snapshot()
        #expect(first?.display == 9002 && first?.frame == [1280, 720])
        // Kept while D2 is on its way, and once its frames arrive.
        #expect(s.finalPayload("click ok", context: context, ax: first).ax_snapshot != nil)
        let second = await snapshot()
        s.latest = Displays.mapping(for: d2)
        c.follow(9001)
        #expect(s.finalPayload("click ok", context: context, ax: second).ax_snapshot != nil)
        // Dropped when capture ended up somewhere else.
        let third = await snapshot()
        s.latest = Displays.mapping(for: d1)
        c.follow(9003)
        #expect(s.finalPayload("click ok", context: context, ax: third).ax_snapshot == nil)
    }

    @Test func openAppAndTileMoveCaptureBeforeTheResultIsSent() {
        let s = session()
        let c = capturer(for: s)
        func done(_ display: String?, ok: Bool = true) -> ExecOutcome {
            ExecOutcome(ok: ok, via: "workspace", observed: display.map { ["display": $0] } ?? [:])
        }
        s.followResult(.openApp(name: "Dia"), done("9003"))
        #expect(c.captured == d3)
        s.followResult(.tile(layout: "main"), done("9001"))
        #expect(c.captured == d1)
        for ignored in [done(nil), done("x"), done("9002", ok: false), done("77")] {
            s.followResult(.openApp(name: "Dia"), ignored)
            #expect(c.captured == d1)
        }
        s.followResult(.press(keys: ["a"]), done("9002"))
        #expect(c.captured == d1)
    }

    @Test func aTargetSessionFollowsOnlyItsTarget() {
        let s = session([70: onD2, 71: leftHalfOfD3], targetApp: "T3 Code")
        let c = capturer(for: s)
        // Not bound yet: start() finds the window's display itself.
        s.followDisplay(of: 71)
        #expect(c.captured == nil)
        c.bound = ProcessIdentity(pid: 70, startSec: 1, startUsec: 1)
        #expect(s.followDisplay(of: 71) == 9002)
        s.followResult(.openApp(name: "Dia"), ExecOutcome(ok: true, via: "workspace", observed: ["display": "9003"]))
        #expect(s.followDisplay(of: nil) == 9002)
    }

    @Test func switchingAppsFollowsUnlessABackgroundTaskRuns() async {
        for mode in [InputMode.background, .drive, .dryRun] {
            for label in [nil, "Listening", "Paused"] as [String?] { #expect(ClientSession.followsActivation(mode: mode, label: label)) }
            for label in ["Thinking", "Working", "Waiting for you"] {
                #expect(ClientSession.followsActivation(mode: mode, label: label) == (mode == .drive))
            }
        }
        let s = session([70: onD2, 71: leftHalfOfD3], mode: .background)
        let c = capturer(for: s)
        func settle() async { try? await Task.sleep(nanoseconds: 450_000_000) }
        s.activated(71)
        s.activated(70)  // only the last one counts
        s.activated(s.executor.ownPID)
        #expect(c.captured == nil)
        await settle()
        #expect(c.captured == d2)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Working"]))
        s.activated(71)
        await settle()
        #expect(c.captured == d2)
        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Listening"]))
        s.activated(71)
        s.close()
        await settle()
        #expect(c.captured == nil)  // closed: nothing follows any more
    }

    @Test func anUnpluggedOrResizedDisplayIsReplaced() {
        let s = session()
        let c = capturer(for: s)
        c.follow(9002)
        s.screensChanged()
        #expect(c.captured == d2)  // another display changed
        var smaller = d1
        smaller.widthPt = 1000
        let left = [smaller]
        s.executor.displays = { left }
        c.displays = { left }
        s.screensChanged()
        #expect(c.captured == smaller)
        c.stop()
        s.screensChanged()
        #expect(c.captured == nil)
    }

    @Test func theCapturerIgnoresDisplaysThatAreGone() {
        let s = session()
        let c = capturer(for: s)
        #expect(c.captured == nil && c.expectedMapping == nil)
        #expect(!c.follow(77) && c.captured == nil)
        #expect(c.follow(9003) && c.expectedMapping == Mapping(shotW: 1280, shotH: 720, display: d3))
        c.stop()
        #expect(c.stopped && c.expectedMapping == nil)
        _ = c.follow(9002)
        #expect(c.captured == nil)
    }

    @Test func frameNumbersGoOnWithANewCapturer() {
        let s = session()
        let first = (1...3).map { s.numbered(frame(UInt32($0), on: d1)).seq }
        let second = (1...2).map { s.numbered(frame(UInt32($0), on: d2)).seq }  // a new capturer counts from 1
        #expect(first + second == [1, 2, 3, 4, 5])
        #expect(s.numbered(frame(1, on: d2)).meta.seq == 6)
    }

    // MARK: Commands across displays

    @Test func aClickForAnotherDisplayIsStale() async {
        let s = session()
        s.remember(frame(1, on: d1))
        s.remember(frame(2, on: d2))
        func cmd(_ line: String, _ seq: UInt32) -> WireCommand { WireCommand(cmdID: line, line: line, frameSeq: seq, mode: "dry-run") }
        let out = await run(s, [cmd("click 10 10", 1), cmd("scroll 10 10 0 400", 1), cmd("drag 1 1 9 9", 1), cmd("click 10 10", 2),
                                cmd("press a", 1), cmd("box 10 10 20 20", 1)])
        #expect(out.map(\.error) == ["stale_target", "stale_target", "stale_target", nil, nil, nil])
        #expect(out[3].cursor.map { d2.rect.contains($0) } == true)
    }

    @Test func anAnchoredScrollLandsOnTheWindow() async {
        func scroll(_ s: ClientSession, anchor: String? = "window", seq: UInt32? = 1) async -> ExecOutcome? {
            await run(s, [WireCommand(cmdID: "s", line: "scroll 640 360 0 400", frameSeq: seq, mode: "dry-run", anchor: anchor)]).first
        }
        func near(_ p: CGPoint?, _ x: Double, _ y: Double) -> Bool { p.map { abs($0.x - x) <= 2 && abs($0.y - y) <= 2 } ?? false }

        // The newest frame still shows D1; the window fills the left half of D3.
        let s = session([71: leftHalfOfD3])
        s.executor.bind(to: 71)
        s.remember(frame(1, on: d1))
        let hit = await scroll(s)
        #expect(hit?.ok == true && near(hit?.cursor, -1113, -720))
        #expect(hit?.planned.last?.kind == .scroll && hit?.planned.last?.dy == -10)

        // Its center is covered by another app: a free quarter takes it.
        let cover = CGRect(x: -1200, y: -800, width: 200, height: 200)
        s.executor.windowOwner = { [leftHalfOfD3] p in cover.contains(p) ? 5 : leftHalfOfD3.contains(p) ? 71 : nil }
        let quarter = await scroll(s)
        #expect(near(quarter?.cursor, -1433, -1080))

        // No window, or no app at all: the line's own point and frame.
        s.executor.frontWindow = { _ in nil }
        let line = await scroll(s)
        #expect(near(line?.cursor, 855, 481))

        // A frame that changed everywhere long ago is stale for a plain
        // scroll, never for an anchored one.
        s.executor.frontWindow = { [leftHalfOfD3] _ in leftHalfOfD3 }
        s.history = FrameHistory(staleMs: 1500)
        s.remember(frame(1, on: d1, ts: -100))
        s.remember(frame(2, on: d1, ts: -50, changed: [0, 0, 1280, 832]))
        #expect(await scroll(s, anchor: nil)?.error == "stale_target")
        #expect(await scroll(s)?.ok == true)
    }

    /// Finder stands in for a target app: the anchor asks only for its pid.
    @Test func anAnchoredScrollInATargetSessionUsesTheTarget() async throws {
        guard let finder = Apps.find("com.apple.finder")?.processIdentifier else { return }
        let s = session([finder: onD2, 71: leftHalfOfD3], targetApp: "com.apple.finder")
        s.executor.bind(to: 71)
        s.remember(frame(1, on: d1))
        let out = await run(s, [WireCommand(cmdID: "s", line: "scroll 1 1 0 400", frameSeq: 1, mode: "dry-run", anchor: "window")])
        let p = try #require(out.first?.cursor)
        #expect(abs(p.x - 1400) <= 2 && abs(p.y + 600) <= 2)
    }

    @Test func inkLandsOnTheDisplayOfItsFrame() throws {
        let overlay = OverlayController()
        let s = session(overlay: overlay)
        s.remember(frame(1, on: d3))
        s.remember(frame(2, on: d1))
        func drawn(_ seq: UInt32?) throws -> CGRect {
            overlay.model.clearCallouts()
            let ink = InkDraw(shape: "box", params: ["x": 100, "y": 100, "w": 50, "h": 50], frameSeq: seq)
            s.ink(ClientSession.taught(ink, kind: "box"))
            return try #require(overlay.model.ink.last).rect
        }
        #expect(try d3.rect.contains(drawn(1)))
        #expect(try d1.rect.contains(drawn(2)))
        #expect(try d1.rect.contains(drawn(nil)) && d1.rect.contains(drawn(99)))  // an old brain, or a frame long gone
    }

    // MARK: open_app

    /// `open_app Notes` on a clock that only `pause` moves. `window` gets the seconds since the launch.
    func open(wasRunning: Bool = true, window: @escaping (Double, Executor) -> CGRect?) -> (out: ExecOutcome, waited: Double, restored: [Double], ex: Executor) {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        var now = 0.0, restored: [Double] = []
        let all = all
        ex.displays = { all }
        ex.installedApps = { [.init(name: "Notes", url: URL(fileURLWithPath: "/Applications/Notes.app"))] }
        ex.isRunning = { _ in wasRunning }
        ex.launchApp = { _ in .success(4242) }
        ex.uptime = { now }
        ex.pause = { now += $0 }
        ex.unminimize = { _ in restored.append(now) }
        ex.frontWindow = { [unowned ex] _ in window(now, ex) }
        return (ex.execute(.openApp(name: "Notes"), mapping: nil), now, restored, ex)
    }

    @Test func openAppReportsWhereTheWindowIs() {
        let visible = open { _, _ in onD2 }
        #expect(visible.out.ok && visible.waited == 0 && visible.restored.isEmpty)
        #expect(visible.out.observed == ["app": "Notes", "window_visible": "true", "display": "9002"])
        let late = open { t, _ in t >= 0.4 ? leftHalfOfD3 : nil }
        #expect(late.out.observed["display"] == "9003" && late.waited < 0.5 && late.restored.isEmpty)
        // Outside every display: visible to the window server, no display to name.
        #expect(open { _, _ in CGRect(x: 9000, y: 0, width: 400, height: 400) }.out.observed == ["app": "Notes", "window_visible": "true"])
    }

    @Test func openAppBringsBackAMinimizedWindowOnce() {
        var restoredAt: Double?
        let r = open { t, _ in
            if t >= 0.5, restoredAt == nil { restoredAt = t }
            return t >= 0.8 ? onD2 : nil
        }
        #expect(r.restored.count == 1 && (0.5..<0.6).contains(r.restored[0]))
        #expect(r.out.observed["window_visible"] == "true" && r.waited < 1)
    }

    @Test func openAppStillSucceedsWithoutAWindow() {
        let running = open { _, _ in nil }
        #expect(running.out.ok && running.out.observed == ["app": "Notes", "window_visible": "false"])
        #expect((0.9...0.901).contains(running.waited) && running.restored.count == 1)
        let launched = open(wasRunning: false) { _, _ in nil }
        #expect(launched.out.ok && (1.0...1.001).contains(launched.waited))
        #expect(launched.out.observed == ["app": "Notes", "window_visible": "false"])
        #expect(launched.ex.targetPID(at: nil) == 4242)
    }

    @Test func coldLaunchReportsDisplayOnlyWhenWindowAppearsInTime() {
        let justInTime = open(wasRunning: false) { t, _ in t >= 0.94 ? leftHalfOfD3 : nil }
        #expect(justInTime.out.observed == ["app": "Notes", "window_visible": "true", "display": "9003"])
        #expect(justInTime.waited < 1.0)

        let stillLaunching = open(wasRunning: false) { t, _ in t >= 1.05 ? leftHalfOfD3 : nil }
        #expect(stillLaunching.out.ok && stillLaunching.out.observed == ["app": "Notes", "window_visible": "false"])
        #expect(stillLaunching.waited <= 1.001)
    }

    @Test func openAppStopsWaitingWhenCancelled() {
        let r = open { t, ex in
            if t >= 0.2 { ex.cancel() }
            return nil
        }
        #expect(!r.out.ok && r.out.error == "cancelled" && r.waited < 0.3 && r.restored.isEmpty)
    }

    @Test func aRequestMadeDuringTheLaunchKeepsItsApp() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.installedApps = { [.init(name: "Notes", url: URL(fileURLWithPath: "/Applications/Notes.app"))] }
        ex.isRunning = { _ in true }
        ex.launchApp = { [unowned ex] _ in  // the user speaks to app 222 meanwhile
            ex.cancel()
            ex.bind(to: 222)
            return .success(4242)
        }
        ex.frontWindow = { _ in Issue.record("no need to look for a window"); return nil }
        #expect(ex.execute(.openApp(name: "Notes"), mapping: nil).error == "cancelled")
        #expect(ex.targetPID(at: nil) == 222)
    }

    // MARK: open_url

    @Test func launchAcknowledgmentUsesTheRunningAppNameWhenAvailable() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        let appURL = URL(fileURLWithPath: "/Applications/Notes.app")
        ex.installedApps = { [.init(name: "Notes", url: appURL)] }
        ex.launchApp = { _ in .success(5050) }
        ex.isRunning = { _ in true }
        ex.frontWindow = { _ in CGRect(x: 0, y: 0, width: 500, height: 400) }
        ex.appNameForPID = { $0 == 5050 ? "Localized Notes" : nil }
        let result = ex.execute(.openApp(name: "Notes"), mapping: nil)
        #expect(result.ok && result.observed["app"] == "Localized Notes")
        #expect(result.observed["window_visible"] == "true")
        ex.appNameForPID = { _ in nil }
        let fallback = ex.execute(.openApp(name: "Notes"), mapping: nil)
        #expect(fallback.observed["app"] == "Notes")
    }

    @Test func openingURLDoesNotBlockOnAnUnconfirmedWindow() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        let browserURL = URL(fileURLWithPath: "/Applications/Safari.app")
        var now = 0.0
        ex.installedApps = { [.init(name: "Safari", url: browserURL)] }
        ex.isRunning = { _ in false }
        ex.openURLInApp = { _, _ in .success(5050) }
        ex.appNameForPID = { _ in nil }
        ex.frontWindow = { _ in nil }
        ex.unminimize = { _ in }
        ex.uptime = { now }
        ex.pause = { now += $0 }

        let result = ex.execute(.openURL(url: "https://example.com", app: "Safari"), mapping: nil)
        #expect(result.ok && (1.0...1.001).contains(now))
        #expect(result.observed == ["app": "Safari", "url": "https://example.com", "window_visible": "false"])
        #expect(ex.targetPID(at: nil) == 5050)
    }

    @Test func openURLUsesExplicitBoundOrDefaultBrowserAndReportsDisplay() {
        let chromeURL = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        let diaURL = URL(fileURLWithPath: "/Applications/Dia.app")
        let safariURL = URL(fileURLWithPath: "/Applications/Safari.app")
        let installed: [AppCatalog.Entry] = [
            .init(name: "Google Chrome", url: chromeURL),
            .init(name: "Dia", url: diaURL),
            .init(name: "Safari", url: safariURL),
            .init(name: "Notes", url: URL(fileURLWithPath: "/Applications/Notes.app")),
        ]
        let all = all

        func makeExecutor(boundPID: pid_t? = nil, appNames: [pid_t: String] = [:], defaultBrowser: URL? = safariURL,
                          launchedPID: pid_t = 5050, window: CGRect? = nil) -> (Executor, () -> [(URL, URL)]) {
            let ex = Executor(mode: .background, poster: RecordingPoster())
            var opened: [(URL, URL)] = []
            ex.displays = { all }
            ex.installedApps = { installed }
            ex.isRunning = { _ in true }
            ex.appNameForPID = { appNames[$0] }
            ex.defaultBrowserURL = { _ in defaultBrowser }
            ex.openURLInApp = { url, appURL in
                opened.append((url, appURL))
                return .success(launchedPID)
            }
            ex.openURLFallback = { _ in false }
            ex.frontWindow = { _ in window }
            ex.uptime = { 0 }
            ex.pause = { _ in }
            if let boundPID { ex.bind(to: boundPID) }
            return (ex, { opened })
        }

        // 1. Explicit app ("Chrome browser" alias -> Google Chrome)
        let (ex1, opened1) = makeExecutor(window: onD2)
        let r1 = ex1.execute(.openURL(url: "https://youtube.com", app: "Chrome browser"), mapping: nil)
        #expect(r1.ok && r1.via == "workspace")
        #expect(opened1().count == 1 && opened1()[0].1 == chromeURL)
        #expect(r1.observed == ["app": "Google Chrome", "url": "https://youtube.com", "window_visible": "true", "display": "9002"])
        #expect(ex1.targetPID(at: nil) == 5050)

        // 2. No explicit app, bound app is a browser ("Dia") -> opens directly in Dia
        let (ex2, opened2) = makeExecutor(boundPID: 88, appNames: [88: "Dia"], launchedPID: 88, window: leftHalfOfD3)
        let r2 = ex2.execute(.openURL(url: "https://example.com/docs", app: nil), mapping: nil)
        #expect(r2.ok && opened2().count == 1 && opened2()[0].1 == diaURL)
        #expect(r2.observed["app"] == "Dia" && r2.observed["display"] == "9003")

        // 3. No explicit app, bound app is NOT a browser ("Notes") -> uses default browser (Safari)
        let (ex3, opened3) = makeExecutor(boundPID: 99, appNames: [99: "Notes"], defaultBrowser: safariURL, launchedPID: 9090, window: onD2)
        let r3 = ex3.execute(.openURL(url: "https://apple.com", app: nil), mapping: nil)
        #expect(r3.ok && opened3().count == 1 && opened3()[0].1 == safariURL)
        #expect(r3.observed["app"] == "Safari" && r3.observed["display"] == "9002")
        #expect(ex3.targetPID(at: nil) == 9090)

        // 4. Rejects bad URL schemes in both background and dry-run modes
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,hi", "ssh://host"] {
            let out = ex1.execute(.openURL(url: bad, app: nil), mapping: nil)
            #expect(!out.ok && out.error == "bad_url")
            let dry = Executor(mode: .dryRun, poster: RecordingPoster()).execute(.openURL(url: bad, app: nil), mapping: nil)
            #expect(!dry.ok && dry.error == "bad_url")
        }
        #expect(opened1().count == 1)  // bad URLs never invoke NSWorkspace
    }

    @Test func defaultBrowserLaunchDoesNotScanInstalledApps() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        let browser = URL(fileURLWithPath: "/Applications/Safari.app")
        ex.bind(to: 99)
        ex.appNameForPID = { $0 == 99 ? "Notes" : nil }
        ex.installedApps = { Issue.record("Default browser lookup should not enumerate installed apps"); return [] }
        ex.defaultBrowserURL = { _ in browser }
        ex.isRunning = { _ in true }
        ex.frontWindow = { _ in CGRect(x: 0, y: 0, width: 600, height: 400) }
        ex.openURLInApp = { _, app in
            #expect(app == browser)
            return .success(5_050)
        }
        let result = ex.execute(.openURL(url: "https://example.com", app: nil), mapping: nil)
        #expect(result.ok && result.observed["app"] == "Safari")
    }

    @Test func openURLSwitchesDisplayAndHandlesStructuredWireCommand() async {
        let s = session([5050: leftHalfOfD3], mode: .background)
        let c = capturer(for: s)
        let diaURL = URL(fileURLWithPath: "/Applications/Dia.app")
        s.executor.installedApps = { [.init(name: "Dia", url: diaURL)] }
        s.executor.isRunning = { _ in true }
        s.executor.openURLInApp = { _, _ in .success(5050) }
        s.executor.appNameForPID = { _ in nil }

        let goodCmd = WireCommand(cmdID: "u1", mode: "background", verb: "open_url",
                                  args: ["url": "https://youtube.com", "app": "Dia"])
        let badCmd = WireCommand(cmdID: "u2", mode: "background", verb: "open_url",
                                 args: ["url": "javascript:alert(1)"])
        let out = await run(s, [goodCmd, badCmd])
        #expect(out.count == 2)
        #expect(out[0].ok && out[0].observed["display"] == "9003" && out[0].observed["app"] == "Dia")
        #expect(c.captured == d3)
        #expect(!out[1].ok && out[1].error == "bad_url")
    }

    // MARK: On real displays

    /// `SKYDRIFT_LIVE_DISPLAYS=1 app/scripts/test.sh --filter ForReal` with
    /// more than one display, and Screen Recording and Accessibility allowed
    /// for the terminal.
    nonisolated static let live = ProcessInfo.processInfo.environment["SKYDRIFT_LIVE_DISPLAYS"] == "1"

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [(at: Date, frame: CapturedFrame)] = []
        func add(_ f: CapturedFrame) { lock.withLock { frames.append((Date(), f)) } }
        var all: [(at: Date, frame: CapturedFrame)] { lock.withLock { frames } }
        /// Milliseconds from `since` to the first frame of display `id`; nil after `timeout` seconds.
        func first(on id: UInt32, since: Date, timeout: Double = 1.5) async -> Double? {
            while Date().timeIntervalSince(since) < timeout || since == .distantPast {
                if let hit = all.first(where: { $0.at >= since && $0.frame.display.id == id }) { return hit.at.timeIntervalSince(since) * 1000 }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return nil
        }
    }

    @Test(.enabled(if: live))
    func switchesForReal() async throws {
        let real = Displays.all()
        try #require(ScreenCapturer.hasPermission && real.count > 1)
        let log = Log()
        let c = ScreenCapturer(options: CaptureOptions(), clock: SessionClock()) { log.add($0) }
        c.onLog = { print("live:", $0) }
        c.onError = { print("live error:", $0) }
        // Asked for while the first stream starts.
        async let starting: Void = c.start()
        c.follow(real[1].id)
        try await starting
        #expect(await log.first(on: real[1].id, since: .distantPast) != nil)
        for d in (real + real + real) where d.id != c.captured?.id {
            let t = Date()
            c.follow(d.id)
            let ms = await log.first(on: d.id, since: t)
            print("live: display \(d.id) after \(ms.map { String(Int($0)) } ?? "-") ms")
            #expect(ms != nil)
            // From here on only the new display.
            try await Task.sleep(nanoseconds: 300_000_000)
            let after = log.all.filter { $0.at >= t }.map(\.frame.display.id)
            #expect(after.drop { $0 != d.id }.allSatisfy { $0 == d.id })
        }
        // Three requests in a row: the last one wins.
        for d in real.reversed() { c.follow(d.id) }
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(log.all.last?.frame.display.id == real[0].id && c.captured?.id == real[0].id)
        // There and back before the first frame: nothing changes.
        let before = log.all.count
        c.follow(real[1].id)
        c.follow(real[0].id)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        #expect(log.all.dropFirst(before).allSatisfy { $0.frame.display.id == real[0].id } && c.captured?.id == real[0].id)  // a still display sends none
        // Every frame has the size and geometry of its display.
        for f in log.all.map(\.frame) { #expect(f.mapping == real.first { $0.id == f.display.id }.map { Displays.mapping(for: $0) }) }
        // A dead stream comes back by itself.
        let dead = c.queue.sync { c.stream }
        c.stream(try #require(dead), didStopWithError: NSError(domain: "test", code: 1))
        #expect(await log.first(on: real[0].id, since: Date().addingTimeInterval(0.1)) != nil)
        c.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        let end = log.all.count
        c.follow(real[1].id)
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(log.all.count == end)
    }

    /// FixtureApp's window is dragged from display to display, minimized and brought back.
    @Test(.enabled(if: live), arguments: [true, false])
    func followsADraggedTargetForReal(crop: Bool) async throws {
        let real = Displays.all()
        try #require(ScreenCapturer.hasPermission && AXPermission.trusted && real.count > 1)
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: ".build/debug/FixtureApp")
        try fixture.run()
        defer { fixture.terminate() }
        let pid = fixture.processIdentifier
        for _ in 0..<60 where Displays.frontWindow(of: pid) == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        let window = try #require(AXNode.application(pid: pid).allWindows.first)
        func move(to d: DisplayGeometry) {
            var p = CGPoint(x: d.x + 300, y: d.y + 200)
            _ = window.set(kAXPositionAttribute, AXValueCreate(.cgPoint, &p)!)
        }
        let log = Log()
        var options = CaptureOptions()
        options.targetApp = String(pid)
        options.cropToTarget = crop
        let c = ScreenCapturer(options: options, clock: SessionClock()) { log.add($0) }
        c.onLog = { if !$0.contains("windows") { print("live:", $0) } }
        c.onError = { print("live error:", $0) }
        move(to: real[1])
        try await Task.sleep(nanoseconds: 300_000_000)
        try await c.start()
        #expect(await log.first(on: real[1].id, since: .distantPast) != nil)
        for d in [real[0]] + real.reversed() where d.id != c.captured?.id {
            let t = Date()
            move(to: d)
            let ms = await log.first(on: d.id, since: t, timeout: 3)
            print("live: crop \(crop), dragged to display \(d.id), frames after \(ms.map { String(Int($0)) } ?? "-") ms")
            #expect(ms != nil)
        }
        #expect(log.all.allSatisfy { ($0.frame.windows ?? 0) > 0 && $0.frame.cropped == crop })

        _ = window.set(kAXMinimizedAttribute, kCFBooleanTrue)
        for _ in 0..<60 where Displays.frontWindow(of: pid) != nil { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(Displays.frontWindow(of: pid) == nil)
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.installedApps = { [.init(name: "Fixture", url: URL(fileURLWithPath: "/nonexistent/Fixture.app"))] }
        ex.isRunning = { _ in true }
        ex.launchApp = { _ in .success(pid) }
        let out = await Task.detached { ex.execute(.openApp(name: "Fixture"), mapping: nil) }.value
        print("live: open_app of a minimized window:", out.observed)
        #expect(out.observed["window_visible"] == "true" && out.observed["display"] == c.captured.map { String($0.id) })
        c.stop()
    }
}
