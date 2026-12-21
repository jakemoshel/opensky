import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// Native commands, cancellation and the rules that keep the agent off our own UI.
/// Nothing here posts events, opens apps or touches the real clipboard.
@Suite struct ExecutorSafetyTests {
    let m = Mapping(shotW: 1000, shotH: 1000, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 1000, scale: 1))

    func drive(_ poster: EventPoster = RecordingPoster()) -> Executor {
        let ex = Executor(mode: .drive, poster: poster)
        ex.pointerLocation = { (0, 0) }
        ex.ownControls = { [] }
        ex.onBeforeDriveKeyInput = {}
        return ex
    }

    @Test(arguments: ["same", "edited", "moved", "expired", "cancelled"])
    func onlyTheUnchangedDraftCanReceiveReturn(change: String) {
        let poster = RecordingPoster()
        let ex = drive(poster)
        let original = AXUIElementCreateApplication(11)
        let other = AXUIElementCreateApplication(12)
        var value = ""
        var element = original
        var time = 0.0
        ex.uptime = { time }
        ex.foregroundPID = { 11 }
        ex.draftField = { _ in
            if poster.log.contains(where: { $0.0.kind == .unicode }), value.isEmpty { value = "hello" }
            return (element, value)
        }
        #expect(ex.execute(.type(text: "hello"), mapping: m, requiredForegroundPID: 11, draftID: "a").ok)
        switch change {
        case "edited": value = "changed"
        case "moved": element = other
        case "expired": time = 16
        case "cancelled": ex.cancel()
        default: break
        }
        let outcome = ex.execute(.press(keys: ["return"]), mapping: m, requiredForegroundPID: 11, draftID: "a")
        #expect(outcome.ok == (change == "same"))
        #expect(poster.log.filter { $0.1 == .process(11) }.count == (change == "same" ? 2 : 0))
        #expect(!ex.execute(.press(keys: ["return"]), mapping: m, requiredForegroundPID: 11, draftID: "a").ok)
    }

    // MARK: Cancel and stop

    final class HookPoster: EventPoster {
        var sent: [OSEvent] = []
        var hook: (OSEvent) -> Void = { _ in }
        func post(_ e: OSEvent, to target: PostTarget) throws {
            sent.append(e)
            hook(e)
        }
    }

    @Test(arguments: [true, false])
    func protectedCopyRequiresNewClipboardContents(writesClipboard: Bool) {
        let poster = HookPoster()
        let ex = drive(poster)
        ex.foregroundPID = { 11 }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.setString("previous contents", forType: .string)
        ex.pasteboard = clipboard
        poster.hook = { event in
            if writesClipboard, event.kind == .keyUp, event.key == "c" {
                clipboard.clearContents()
                clipboard.setString("new contents", forType: .string)
            }
        }
        let outcome = ex.execute(.press(keys: ["cmd", "c"]), mapping: nil, requiredForegroundPID: 11)
        #expect(outcome.ok == writesClipboard)
        #expect(writesClipboard || outcome.error == "copy_not_observed")
    }

    @Test func cancelStopsAGlideBeforeTheClick() {
        let poster = HookPoster()
        let ex = drive(poster)
        ex.mouseSpeed = .slow
        poster.hook = { [unowned ex] e in if e.kind == .mouseMove, e.x! > 100 { ex.cancel() } }
        let out = ex.execute(.click(x: 500, y: 500, button: .left, count: 1), mapping: m)
        #expect(!out.ok && out.error == "cancelled")
        #expect(!poster.sent.isEmpty && !poster.sent.contains { $0.kind == .mouseDown })
    }

    @Test func cancelDuringADragReleasesTheButton() {
        let poster = HookPoster()
        let ex = drive(poster)
        poster.hook = { [unowned ex] e in if e.kind == .mouseDrag { ex.cancel() } }
        #expect(!ex.execute(.drag(x1: 10, y1: 10, x2: 400, y2: 400), mapping: m).ok)
        #expect(poster.sent.last?.kind == .mouseUp && ex.held.isEmpty)
        #expect(poster.sent.filter { $0.kind == .mouseDrag }.count == 1)
    }

    @Test func aCommandQueuedBeforeTheCancelDoesNothing() {
        let poster = RecordingPoster()
        let ex = drive(poster)
        let epoch = ex.epoch
        ex.cancel()
        #expect(ex.execute(.press(keys: ["a"]), mapping: nil, epoch: epoch).error == "cancelled")
        #expect(poster.log.isEmpty)
        #expect(ex.execute(.press(keys: ["a"]), mapping: nil).ok)
    }

    /// `launchApp` stands in for an app that does not answer.
    @MainActor @Test func stopReturnsWhileACommandHangs() async throws {
        var config = SessionConfig()
        config.mode = .background
        let s = ClientSession(config: config)
        let started = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
        s.executor.installedApps = { [.init(name: "Hung", url: URL(fileURLWithPath: "/nonexistent/Hung.app"))] }
        s.executor.launchApp = { _ in
            started.signal()
            unblock.wait()
            return .failure(.timedOut)
        }
        var done = 0
        s.events.commandDone = { _, _ in done += 1 }
        s.queue = [WireCommand(cmdID: "c", line: "open_app Hung", mode: "background")]
        s.pump()
        func hasStarted() -> Bool { started.wait(timeout: .now() + 2) == .success }
        #expect(hasStarted())
        let t0 = Date()
        s.userStop()
        #expect(Date().timeIntervalSince(t0) < 0.1)
        #expect(!s.busy && s.inFlight == nil)
        unblock.signal()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(done == 0)  // the late result is dropped
    }

    @Test func aProtectedCorrectionNeverActsOnADifferentForegroundProcess() {
        let poster = HookPoster()
        let ex = drive(poster)
        ex.foregroundPID = { 20 }
        let scroll = Command.scroll(x: 500, y: 500, dx: 0, dy: -360)
        let wrong = ex.execute(scroll, mapping: m, requiredForegroundPID: 21)
        #expect(!wrong.ok && wrong.error == "stale_target")
        #expect(poster.sent.isEmpty)

        ex.mouseSpeed = .slow
        ex.foregroundPID = { 21 }
        poster.hook = { [unowned ex] event in
            if event.kind == .mouseMove { ex.foregroundPID = { 20 } }
        }
        let moved = ex.execute(scroll, mapping: m, requiredForegroundPID: 21)
        #expect(!moved.ok && moved.error == "stale_target")
        #expect(!poster.sent.contains { $0.kind == .scroll })

        poster.hook = { _ in }
        ex.foregroundPID = { 21 }
        ex.windowOwner = { _ in 20 }
        let covered = ex.execute(scroll, mapping: m, requiredForegroundPID: 21)
        #expect(!covered.ok && !poster.sent.contains { $0.kind == .scroll })
        ex.windowOwner = { _ in 21 }
        let allowed = ex.execute(scroll, mapping: m, requiredForegroundPID: 21)
        #expect(allowed.ok && poster.sent.contains { $0.kind == .scroll })
    }

    @Test func aTimedOutAXActionIsFinalAndOthersFallBack() {
        let out = Executor.uncertain(.cannotComplete, via: "ax-press", planned: [])
        #expect(out?.ok == false && out?.error == "ax_uncertain" && out?.via == "ax-press")
        for e in [AXError.actionUnsupported, .failure, .invalidUIElement, .attributeUnsupported] {
            #expect(Executor.uncertain(e, via: "ax-press", planned: []) == nil)
        }
    }

    // MARK: Our own windows

    @Test func driveNeverPressesOurOwnStopButton() {
        let poster = RecordingPoster()
        let ex = drive(poster)
        ex.ownControls = { [CGRect(x: 100, y: 100, width: 50, height: 30)] }
        let click = Command.click(x: 110, y: 110, button: .left, count: 1)
        #expect(ex.execute(click, mapping: m).error?.hasPrefix("own_control") == true)
        ex.pointerLocation = { (120, 120) }
        #expect(ex.execute(.holdMouse(button: .left), mapping: m).error?.hasPrefix("own_control") == true)
        #expect(poster.log.isEmpty)
        ex.yieldOwnControls = { false }
        #expect(!ex.execute(click, mapping: m).ok && poster.log.isEmpty)
        // The pill steps aside: the click goes through to the app below.
        ex.yieldOwnControls = { true }
        #expect(ex.execute(click, mapping: m).ok && !poster.log.isEmpty)
        ex.yieldOwnControls = nil
        #expect(ex.execute(.click(x: 300, y: 300, button: .left, count: 1), mapping: m).ok)
    }

    @MainActor @Test func thePillYieldsExceptWhileAConfirmationWaits() {
        let o = OverlayController()
        #expect(o.yieldToAgentClick() && o.yieldUntil > BuddyModel.now)
        o.model.requestConfirm(id: "c", summary: "Send", countdown: 5)
        #expect(!o.yieldToAgentClick())
    }

    @Test func ownControlsAreKeptPerSurface() {
        let a = CGRect(x: 9001, y: 1, width: 2, height: 2), b = CGRect(x: 9005, y: 1, width: 2, height: 2)
        OwnWindows.setTakingClicks([a], owner: "test-a")
        OwnWindows.setTakingClicks([b], owner: "test-b")
        #expect(OwnWindows.snapshot().takingClicks.contains(a) && OwnWindows.snapshot().takingClicks.contains(b))
        OwnWindows.setTakingClicks([], owner: "test-a")
        #expect(!OwnWindows.snapshot().takingClicks.contains(a) && OwnWindows.snapshot().takingClicks.contains(b))
        OwnWindows.setTakingClicks([], owner: "test-b")
    }

    @Test func driveGivesUpKeyFocusBeforeItTypesAndOnlyThen() {
        let poster = RecordingPoster()
        let ex = drive(poster)
        var calls: [Int] = []
        ex.onBeforeDriveKeyInput = { calls.append(poster.log.count) }
        _ = ex.execute(.click(x: 10, y: 10, button: .left, count: 1), mapping: m)
        #expect(calls.isEmpty)
        poster.clear()
        _ = ex.execute(.type(text: "hi"), mapping: m)
        _ = ex.execute(.press(keys: ["return"]), mapping: m)
        #expect(calls == [0, 1])  // before the first key of each command
    }

    // MARK: copy_region

    func image(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: h / 2, width: w / 2, height: h - h / 2))  // top-left quarter red
        return ctx.makeImage()!
    }

    @Test func copyRegionPutsThePNGCropOnThePasteboard() throws {
        let ex = drive()
        let board = NSPasteboard(name: .init("skydrift-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        ex.pasteboard = board
        let region = Command.copyRegion(x: 10, y: 20, w: 200, h: 100)
        #expect(ex.execute(region, mapping: m).error == "no_frame")
        ex.latestFrame.set(image(1000, 1000), mapping: m)
        let out = ex.execute(region, mapping: m)
        #expect(out.ok && out.via == "clipboard" && out.observed["size"] == "200x100")
        let png = try #require(board.data(forType: .png))
        let rep = try #require(NSBitmapImageRep(data: png))
        #expect(rep.pixelsWide == 200 && rep.pixelsHigh == 100)
        #expect((rep.colorAt(x: 5, y: 5)?.redComponent ?? 0) > 0.9)  // from the top left, so not flipped
        // Dry run leaves the clipboard alone.
        let dry = Executor(mode: .dryRun)
        dry.pasteboard = board
        dry.latestFrame.set(image(1000, 1000), mapping: m)
        let before = board.changeCount
        #expect(dry.execute(region, mapping: m).via == "dry-run" && board.changeCount == before)
    }

    // MARK: paste_drawing

    @Test func aDrawingIsPastedOnTheCanvasAndTheClipboardComesBack() throws {
        let text = #"{"type":"excalidraw/clipboard","elements":[{"id":"a"}],"files":{}}"#
        let poster = RecordingPoster()
        let ex = drive(poster)
        let board = NSPasteboard(name: .init("skydrift-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("my own words", forType: .string)
        ex.pasteboard = board
        ex.displays = { [DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 1000, scale: 1)] }
        ex.frontWindow = { _ in nil }
        ex.bind(to: 4242)
        #expect(ex.execute(.pasteDrawing(text: text), mapping: nil).error == "no_window")
        ex.frontWindow = { _ in CGRect(x: 500, y: 0, width: 500, height: 1000) }
        var seen: [String] = []
        ex.pause = { _ in seen.append(board.string(forType: .string) ?? "") }
        let out = ex.execute(.pasteDrawing(text: text), mapping: nil)
        #expect(out.ok, "\(out)")
        #expect(seen.first == text && board.string(forType: .string) == "my own words")
        let down = try #require(poster.log.first { $0.0.kind == .mouseDown }?.0)
        #expect(abs((down.x ?? 0) - 700) < 2 && abs((down.y ?? 0) - 800) < 2)
        // What was there goes first.
        #expect(poster.log.filter { $0.0.kind == .keyDown && !["cmd", "shift"].contains($0.0.key) }.map(\.0.key) == ["a", "delete", "v", "2", "escape"])

        // Beside a paper, the click lands in the half with the drawing.
        ex.canvasFrame = { _ in CGRect(x: 800, y: 0, width: 200, height: 1000) }
        let half = poster.log.count
        #expect(ex.execute(.pasteDrawing(text: text), mapping: nil).ok)
        #expect(abs((poster.log[half...].first { $0.0.kind == .mouseDown }?.0.x ?? 0) - 880) < 2)
    }

    // MARK: open_beside

    @Test func aPageOpensInTheSplitViewOfTheBrowser() {
        let poster = RecordingPoster(), ex = drive(poster), page = Command.openBeside(url: "https://excalidraw.com")
        var now = 0.0, waits = 0
        ex.uptime = { now }
        ex.pause = { now += $0 }
        ex.bind(to: 4242)
        ex.splitOpen = { _ in nil }
        #expect(ex.execute(page, mapping: nil).error?.hasPrefix("no_split") == true)
        ex.splitOpen = { _ in true }
        ex.splitReady = { _ in false }
        #expect(ex.execute(page, mapping: nil).error?.hasPrefix("no_split") == true && poster.log.isEmpty)  // never types blind
        ex.splitReady = { _ in
            waits += 1
            return waits > 3
        }
        #expect(ex.execute(page, mapping: nil).ok)
        #expect(poster.log.compactMap(\.0.text).joined().contains("excalidraw.com") && poster.log.contains { $0.0.key == "return" })
    }

    @Test func onlyMenuItemsThatOpenASplitCount() {
        for yes in ["Open Split Pane", "Add Split View", "New Split View"] { #expect(SplitView.opensSplit(title: yes)) }
        for no in ["Close Split Pane", "Split", "Focus Next Split", "Open File…", "Separate Split View"] { #expect(!SplitView.opensSplit(title: no)) }
    }

    @Test func onlyExcalidrawTextIsADrawing() {
        func parse(_ text: String) -> Command? {
            if case .command(let c)? = Command.parse(verb: "paste_drawing", args: ["text": .string(text)]) { return c }
            return nil
        }
        #expect(parse(#"{"type":"excalidraw/clipboard","elements":[{}]}"#)?.isMutating == true)
        for bad in ["rm -rf /", "{}", #"{"type":"excalidraw/clipboard","elements":[]}"#, #"{"type":"other","elements":[{}]}"#] {
            #expect(parse(bad) == nil)
        }
        #expect(CommandParser.parse(#"paste_drawing "x""#) == nil)  // never from a line a model wrote
    }

    @Test func copyRegionFollowsAMovedCrop() {
        // The model saw a crop at (100, 100); the newest frame is a crop at (150, 100).
        let saw = Mapping(shotW: 400, shotH: 400, display: DisplayGeometry(id: 1, x: 100, y: 100, widthPt: 200, heightPt: 200, scale: 2))
        let now = Mapping(shotW: 400, shotH: 400, display: DisplayGeometry(id: 1, x: 150, y: 100, widthPt: 200, heightPt: 200, scale: 2))
        let img = image(400, 400)
        let c = RegionCopy.crop(img, rect: CGRect(x: 100, y: 0, width: 100, height: 100), from: saw, to: now)
        #expect(c?.width == 100 && c?.height == 100)
        // Half of it is now left of the frame; all of it would be nil.
        #expect(RegionCopy.crop(img, rect: CGRect(x: 50, y: 0, width: 100, height: 100), from: saw, to: now)?.width == 50)
        #expect(RegionCopy.crop(img, rect: CGRect(x: 0, y: 0, width: 50, height: 50), from: saw, to: now) == nil)
    }

    // MARK: tile

    @Test func tilesOnTheWindowsOwnScreenAndMainMovesToThePrimary() {
        let primary = ScreenArea(frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visible: CGRect(x: 0, y: 33, width: 1512, height: 900))
        let side = ScreenArea(frame: CGRect(x: 1512, y: 0, width: 1921, height: 1080), visible: CGRect(x: 1512, y: 25, width: 1921, height: 1055))
        let w = CGRect(x: 1700, y: 100, width: 800, height: 600)
        func at(_ l: TileLayout, _ win: CGRect) -> CGRect? { WindowTiler.frame(for: l, window: win, screens: [primary, side]) }
        let left = at(.left, w)!, right = at(.right, w)!
        #expect(left == CGRect(x: 1512, y: 25, width: 960, height: 1055))
        #expect(right.minX == left.maxX && right.maxX == side.visible.maxX)
        #expect(at(.max, w) == side.visible)
        #expect(at(.main, w) == CGRect(x: 356, y: 183, width: 800, height: 600))
        #expect(at(.main, CGRect(x: 1600, y: 0, width: 3000, height: 2000)) == primary.visible)
        #expect(at(.left, CGRect(x: -5000, y: 0, width: 10, height: 10))?.minX == 0)  // off every screen
        #expect(WindowTiler.frame(for: .left, window: w, screens: []) == nil)
    }

    // MARK: open_app

    @Test func openAppRejectsInvalidNamesAndSupportsRegisteredBundles() {
        let ex = drive()
        var launched: [String] = []
        ex.installedApps = { [.init(name: "Notes", url: URL(fileURLWithPath: "/Applications/Notes.app"))] }
        ex.registeredApp = { name in
            name == "Outside" ? .init(name: name, url: URL(fileURLWithPath: "/Other/Outside.app")) : nil
        }
        ex.launchApp = { launched.append($0.path); return .success(4242) }
        ex.frontWindow = { _ in CGRect(x: 0, y: 0, width: 500, height: 400) }
        #expect(ex.execute(.openApp(name: "Note"), mapping: nil).error == "app_not_installed")
        for bad in ["/Applications/Notes.app", "Notes; ls", "https://x", ".."] {
            #expect(ex.execute(.openApp(name: bad), mapping: nil).error == "bad_app_name")
        }
        #expect(launched.isEmpty)
        #expect(ex.execute(.openApp(name: "NOTES"), mapping: nil).ok)
        #expect(launched == ["/Applications/Notes.app"])
        #expect(ex.targetPID(at: nil) == 4242)  // what follows goes to the opened app
        #expect(ex.execute(.openApp(name: "Outside"), mapping: nil).ok)
        #expect(launched.last == "/Other/Outside.app")
        let dry = Executor(mode: .dryRun)
        dry.launchApp = { _ in launched.append("dry"); return .success(1) }
        #expect(dry.execute(.openApp(name: "Notes"), mapping: nil).ok && launched.count == 2)
    }

    @Test func catalogListsBundlesOneLevelDown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("apps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for p in ["A.app/Contents", "Utilities/B.app", "Utilities/Deep/C.app", "notes"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(p), withIntermediateDirectories: true)
        }
        #expect(Set(AppCatalog.installed(in: [root]).map(\.name)) == ["A", "B"])
        #expect(AppCatalog.installed().contains { $0.name == "Calculator" })
    }

    @Test func catalogListsLinkedAndHiddenBundlesButNoDotfiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("apps-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        for p in ["real/Linked.app", "apps/.Dot.app", "apps/Hidden.app"] {
            try fm.createDirectory(at: root.appendingPathComponent(p), withIntermediateDirectories: true)
        }
        let apps = root.appendingPathComponent("apps")
        try fm.createSymbolicLink(at: apps.appendingPathComponent("Linked.app"), withDestinationURL: root.appendingPathComponent("real/Linked.app"))
        var hidden = URLResourceValues()
        hidden.isHidden = true
        var app = apps.appendingPathComponent("Hidden.app")
        try app.setResourceValues(hidden)
        #expect(Set(AppCatalog.installed(in: [apps]).map(\.name)) == ["Linked", "Hidden"])
    }

    @Test func theAppsOfMacOSAreFound() {
        let names = AppCatalog.installed().map(\.name)
        for (said, app) in [("safari", "Safari"), ("Finder", "Finder"), ("settings", "System Settings"), ("calc", "Calculator")] {
            #expect(AppName.match(said, in: names) == app)
        }
        #expect(AppName.match("/System/Library/CoreServices/Finder.app", in: names) == nil)
    }

    // MARK: Utterance binding

    @Test func bindingAimsCommandsWithoutAPoint() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.bind(to: 111)
        #expect(ex.targetPID(at: nil) == 111)
        ex.bind(to: 222)
        #expect(ex.targetPID(at: nil) == 222)
    }

    @Test func aTypedRequestAimsAtTheAppInFront() {
        var config = SessionConfig()
        config.mode = .background
        let s = ClientSession(config: config)
        s.bargeIn(app: BoundApp(pid: 111, name: "Safari"))  // the last spoken request
        s.sendText("left half", app: BoundApp(pid: 222, name: "Notes"))
        #expect(s.executor.targetPID(at: nil) == 222)
        #expect(ClientSession.textPayload("left half", app: BoundApp(pid: 222, name: "Notes"))
            == ["text": "left half", "app_name": "Notes", "app_pid": 222])
        #expect(ClientSession.textPayload("hi", app: nil) == ["text": "hi"])
    }

    @Test func aTypedRequestDropsWhatIsLeftOfTheLastOne() {
        var config = SessionConfig()
        config.mode = .background
        let s = ClientSession(config: config)
        s.queue = [WireCommand(cmdID: "a", line: "wait 5000", mode: "background"), WireCommand(cmdID: "b", line: "press a", mode: "background")]
        s.pump()
        #expect(s.busy)
        s.sendText("left half", app: BoundApp(pid: 222, name: "Notes"))
        #expect(!s.busy && s.queue.isEmpty && s.inFlight == nil && !s.stopped && s.executor.targetPID(at: nil) == 222)
    }

    @Test func boxAndLabelBecomeCallouts() {
        let box = ClientSession.callout(.box(x: 1, y: 2, w: 3, h: 4, text: "Here"))
        #expect(box == InkDraw(shape: "box", params: ["x": 1, "y": 2, "w": 3, "h": 4, "text": "Here"], ttlMs: 7000))
        #expect(ClientSession.callout(.label(x: 1, y: 2, text: "Hi"))?.shape == "label")
        #expect(ClientSession.callout(.move(x: 1, y: 2)) == nil)
    }

    // MARK: Background axType

    @Test func axTypeAvoidsDuplicatesAndStrayLeadingNewlines() {
        let ex = Executor(mode: .background, poster: RecordingPoster())

        // 1) Empty AXTextArea reporting "\n" via AXValue fallback must NOT prepend a stray leading newline,
        //    and trailing "\n" readback must NOT trigger a nil fallback to pid-events (which duplicates text).
        #expect(Executor.appendedValue(before: "\n", inserting: "Hello") == "Hello")
        #expect(Executor.appendedValue(before: "\r\n", inserting: "Hello") == "Hello")
        #expect(Executor.appendedValue(before: "Line 1\n", inserting: "Line 2") == "Line 1\nLine 2")

        var valueSetCalls: [String] = []
        var notesBuffer = "\n"
        let notesOps = Executor.AXTextFieldOps(
            isSecure: false,
            value: { notesBuffer },
            selectedText: { nil },
            isSettable: { $0 == kAXValueAttribute },
            set: { attr, val in
                if attr == kAXValueAttribute, let s = val as? String {
                    valueSetCalls.append(s)
                    notesBuffer = s + "\n"  // rich text areas keep a trailing newline
                    return .success
                }
                return .attributeUnsupported
            },
            summary: { ["role": "AXTextArea"] }
        )
        let notesOut = ex.axType("Hello", field: notesOps, planned: [])
        #expect(notesOut?.ok == true && notesOut?.via == "ax-value")
        #expect(valueSetCalls == ["Hello"])
        #expect(notesBuffer == "Hello\n")

        // 2) AXSelectedText succeeding with smart-quote normalization must NOT fall through to AXValue
        var setLog: [String] = []
        var smartBuffer = "Say "
        let smartOps = Executor.AXTextFieldOps(
            isSecure: false,
            value: { smartBuffer },
            selectedText: { "" },
            isSettable: { $0 == kAXSelectedTextAttribute || $0 == kAXValueAttribute },
            set: { attr, val in
                setLog.append(attr)
                if attr == kAXSelectedTextAttribute, let s = val as? String {
                    smartBuffer += s.replacingOccurrences(of: "'", with: "’")
                    return .success
                }
                return .success
            },
            summary: { ["role": "AXTextArea"] }
        )
        let smartOut = ex.axType("don't", field: smartOps, planned: [])
        #expect(smartOut?.ok == true && smartOut?.via == "ax-insert")
        #expect(setLog == [kAXSelectedTextAttribute])
        #expect(smartBuffer == "Say don’t")

        // 3) Replacing an identical selection ("hello" selected, typing "hello") must NOT duplicate via AXValue
        var sameLog: [String] = []
        var sameBuffer = "hello"
        let sameOps = Executor.AXTextFieldOps(
            isSecure: false,
            value: { sameBuffer },
            selectedText: { "hello" },
            isSettable: { $0 == kAXSelectedTextAttribute || $0 == kAXValueAttribute },
            set: { attr, val in
                sameLog.append(attr)
                if attr == kAXValueAttribute, let s = val as? String { sameBuffer = s }
                return .success
            },
            summary: { ["role": "AXTextField"] }
        )
        let sameOut = ex.axType("hello", field: sameOps, planned: [])
        #expect(sameOut?.ok == true && sameOut?.via == "ax-insert")
        #expect(sameLog == [kAXSelectedTextAttribute])
        #expect(sameBuffer == "hello")

        // 4) Secure text field must succeed on AXSelectedText without reading value/selection or duplicating
        var secureRead = false
        var secureLog: [String] = []
        let secureOps = Executor.AXTextFieldOps(
            isSecure: true,
            value: { secureRead = true; return "" },
            selectedText: { secureRead = true; return "" },
            isSettable: { $0 == kAXSelectedTextAttribute || $0 == kAXValueAttribute },
            set: { attr, _ in secureLog.append(attr); return .success },
            summary: { ["role": "AXSecureTextField"] }
        )
        let secureOut = ex.axType("hunter2", field: secureOps, planned: [])
        #expect(secureOut?.ok == true && secureOut?.via == "ax-insert")
        #expect(!secureRead && secureLog == [kAXSelectedTextAttribute] && secureOut?.observed["value"] == nil)

        // 5) Silent no-op on AXSelectedText still falls back to AXValue cleanly
        var fallbackBuffer = "hi"
        let fallbackOps = Executor.AXTextFieldOps(
            isSecure: false,
            value: { fallbackBuffer },
            selectedText: { "" },
            isSettable: { $0 == kAXSelectedTextAttribute || $0 == kAXValueAttribute },
            set: { attr, val in
                if attr == kAXValueAttribute, let s = val as? String { fallbackBuffer = s }
                return .success
            },
            summary: { ["role": "AXTextField"] }
        )
        let fallbackOut = ex.axType(" there", field: fallbackOps, planned: [])
        #expect(fallbackOut?.ok == true && fallbackOut?.via == "ax-value" && fallbackBuffer == "hi there")
    }
}
