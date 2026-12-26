import Foundation
import Testing
@testable import SkydriftCore

@Suite struct ProtocolTests {
    @Test func envelopeRoundTrip() throws {
        let create = SessionCreate(
            displays: [DisplayInfo(id: 1, widthPt: 1512, heightPt: 982, scale: 2, originX: 0, originY: 0)],
            mode: .background, inputBackend: "ax+pid", targetApp: "FixtureApp")
        let env = Envelope(type: EventType.sessionCreate, session: nil, ts: 0.0, data: try JSONValue.from(create))
        let text = try env.encoded()
        #expect(text.contains("\"type\":\"session.create\""))
        #expect(text.contains("\"modes\":[\"dry-run\",\"background\"]"))
        let back = try Envelope.decode(text)
        #expect(back == env)
        let p = try back.payload(SessionCreate.self)
        #expect(p.displays.first?.width_pt == 1512)
        #expect(p.mode == "background")
    }

    @Test func sessionConfigurationIsOptionalAndLimitedToKnownCategories() throws {
        let old = try Envelope.decode(#"{"type":"session.created","id":"e","ts":0,"data":{"session":"s_1","speech_previews":true}}"#)
        let oldSession = try old.payload(SessionCreated.self)
        #expect(oldSession.speech_previews == true && oldSession.modelConfiguration == nil)

        let current = try Envelope.decode(#"{"type":"session.created","id":"e","ts":0,"data":{"session":"s_1","model_configuration":{"planner":"non_loopback","text_decider":"loopback","timing":false,"vision":"unknown-provider-secret"}}}"#)
        let config = try #require(try current.payload(SessionCreated.self).modelConfiguration)
        #expect(config.planner == .nonLoopback)
        #expect(config.textDecider == .loopback)
        #expect(config.timing == .unknown)
        #expect(config.vision == .unknown)

        let malformed = try Envelope.decode(#"{"type":"session.created","id":"e","ts":0,"data":{"session":"s_1","model_configuration":42,"stop_barrier":true}}"#)
        let malformedSession = try malformed.payload(SessionCreated.self)
        #expect(malformedSession.modelConfiguration == nil && malformedSession.stop_barrier == true)
    }

    @Test func decodeBrainCommands() throws {
        let text = """
        {"type":"computer.commands","id":"evt_1","session":"s_1","ts":12.5,
         "data":{"cmds":[{"cmd_id":"c1","line":"click 10 20","target":{"x":10,"y":20,"display":1}},
                         {"cmd_id":"c2","line":"type \\"Jev\\"","frame_seq":7}]}}
        """
        let env = try Envelope.decode(text)
        let cmds = try env.payload(CommandsEvent.self)
        #expect(cmds.cmds.count == 2)
        #expect(cmds.cmds[0].target?.display == 1)
        #expect(cmds.cmds[1].frame_seq == 7)
        #expect(CommandParser.parse(cmds.cmds[1].line)?.command == .type(text: "Jev"))
    }

    @Test func taskUpdatedAcceptsIntIDsAndStringNotes() throws {
        let env = try Envelope.decode(#"{"type":"task.updated","id":"e","ts":1,"data":{"task_id":3,"state":"active","title":"Search","notes":"one"}}"#)
        let t = try env.payload(TaskUpdated.self)
        #expect(t.task_id == "3")
        #expect(t.notes == ["one"])
    }

    @Test func nackAndResultsEncode() throws {
        let nack = InputNack(scope: .escape, cmdIDs: ["c3", "c4"], released: ["shift", "mouse_left"])
        let v = try JSONValue.from(nack)
        #expect(v["scope"]?.string == "escape")
        #expect(v["released"]?.array?.count == 2)
        let r = CommandResults(results: [CommandResult(cmdID: "c1", ok: false, at: 1.25, error: "stale_target")])
        let rv = try JSONValue.from(r)
        #expect(rv["results"]?.array?.first?["error"]?.string == "stale_target")
    }

    @Test func labelKnownValues() {
        #expect(LabelUpdated(label: "Waiting for you").known == .waiting)
        #expect(LabelUpdated(label: "Something new").known == .working)
    }

    @Test func jsonValueNumbersStayIntegers() throws {
        let v: JSONValue = ["a": 3, "b": 1.5, "c": [true, nil, "x"]]
        let s = String(decoding: try JSONEncoder().encode(v), as: UTF8.self)
        #expect(s.contains("\"a\":3"))
        #expect(s.contains("1.5"))
        #expect(v["c"]?.array?.count == 3)
    }

    @Test func mediaFrameRoundTripBigEndian() throws {
        let f = MediaFrame(kind: .jpeg, ts: 1350.478, seq: 258, payload: Data([0xFF, 0xD8, 0xFF]))
        let data = f.encoded()
        #expect(data.count == 16)
        #expect(data[0] == 0x01)
        // seq 258 big-endian = 00 00 01 02 at bytes 9..12
        #expect(Array(data[9...12]) == [0, 0, 1, 2])
        // ts big-endian: first byte of 1350.478 as float64 is 0x40
        #expect(data[1] == 0x40)
        let back = try MediaFrame.decode(data)
        #expect(back == f)
        #expect(throws: MediaFrame.DecodeError.tooShort) { try MediaFrame.decode(Data([1, 2])) }
        #expect(throws: MediaFrame.DecodeError.unknownKind(9)) { try MediaFrame.decode(Data(repeating: 9, count: 13)) }
    }

    @Test func inputTextFinalSelectedTextEncoding() throws {
        let withSel = InputTextFinal(text: "explain this", focusedIsText: false, focusedRole: "AXWebArea",
                                     appName: "Dia", selectedText: "let x = 42")
        let encWith = try JSONValue.from(withSel)
        #expect(encWith["selected_text"]?.string == "let x = 42")

        let withoutSel = InputTextFinal(text: "scroll down", focusedIsText: false, focusedRole: "AXWebArea", appName: "Dia")
        let raw = String(decoding: try JSONEncoder().encode(withoutSel), as: UTF8.self)
        #expect(!raw.contains("selected_text"))
    }

    @Test func customWordsParsingFormattingAndCaps() {
        let raw = """
        # comment line
          # indented comment

        the uh = Dia
        kivi = Kivi
        Diya -> Dia
        missing separator line
        = empty key
        empty val =
        only arrow ->
        -> missing left
        spaced key   ->   spaced value = kept
        """
        let parsed = CustomWords.parse(raw)
        #expect(parsed == [
            "the uh": "Dia",
            "kivi": "Kivi",
            "Diya": "Dia",
            "spaced key": "spaced value = kept",
        ])

        // 80-char cap on both key and value
        let longKey = String(repeating: "k", count: 100)
        let longVal = String(repeating: "v", count: 100)
        let capped = CustomWords.parse("\(longKey) = \(longVal)")
        #expect(capped.count == 1)
        #expect(capped.keys.first?.count == 80)
        #expect(capped.values.first?.count == 80)

        // 50-entry cap
        let many = (1...65).map { "word\($0) = Fix\($0)" }.joined(separator: "\n")
        let bounded = CustomWords.parse(many)
        #expect(bounded.count == 50)
        #expect(bounded["word1"] == "Fix1")
        #expect(bounded["word50"] == "Fix50")
        #expect(bounded["word51"] == nil)

        // Format round-trip
        let formatted = CustomWords.format(["Diya": "Dia", "kivi": "Kivi"])
        #expect(formatted == "Diya = Dia\nkivi = Kivi")
        #expect(CustomWords.parse(formatted) == ["Diya": "Dia", "kivi": "Kivi"])
    }

    @Test func clientStateCustomWordsEncoding() throws {
        let plain = ClientState(held: [], frontmostApp: "Notes", pointerX: 10, pointerY: 20)
        let plainRaw = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(!plainRaw.contains("custom_words"))

        let withWords = ClientState(held: [], frontmostApp: "Notes", pointerX: 10, pointerY: 20,
                                    customWords: ["Diya": "Dia", "  ": "drop"])
        let encoded = try JSONValue.from(withWords)
        #expect(encoded["custom_words"] == ["Diya": "Dia"])
    }
    @Test func voiceCorrectionHasOnlyItsExplicitLiteralAndBoundContext() throws {
        let correction = SpeechCorrection(text: "scroll up", stopID: "fixture-stop", app: "Notes",
                                          pid: 92, display: 3, frame: 19)
        let data = try JSONValue.from(correction)
        #expect(EventType.inputSpeechCorrect == "input.speech.correct")
        #expect(data == .object([
            "text": .string("scroll up"), "stop_id": .string("fixture-stop"), "app_name": .string("Notes"),
            "app_pid": .number(92), "display": .number(3), "frame_seq": .number(19)
        ]))
        let state = ClientState(held: [], frontmostApp: "Notes", pointerX: 10, pointerY: 20, frontmostPID: 92)
        let payload = try JSONValue.from(state)
        #expect(payload["frontmost_pid"] == .number(92))
    }

    @Test func typedEnvelopeMatchesEnvelopeByteForByteAcrossLargePayloads() throws {
        let elements = (0..<300).map { i in
            AXElementInfo(
                role: i % 3 == 0 ? "AXButton" : (i % 3 == 1 ? "AXTextField" : "AXLink"),
                title: "Item \(i)",
                label: "Label \(i)",
                placeholder: i % 3 == 1 ? "Placeholder \(i)" : nil,
                id: "el_\(i)",
                value: i % 5 == 0 ? "v_\(i)" : nil,
                x: (i * 17) % 1280,
                y: (i * 29) % 800,
                w: 120,
                h: 28
            )
        }
        let ax = AXResult(queryID: "ax_300", app: "Safari", elements: elements,
                          windows: [[0, 0, 1280, 800]], frame: [1280, 800], truncated: false, display: 1)
        let itf = InputTextFinal(
            text: "click submit", focusedIsText: false, focusedRole: "AXWebArea", appName: "Safari",
            appPID: 42, axSnapshot: ax, display: 1, focusedIsAddressBar: false,
            heard: HeardTiming(speechMS: 900, pauseMS: 250, waitMS: 120, sttMS: 80),
            deliberate: true, utteranceID: 3
        )
        let meta = FrameMeta(seq: 77, width: 1280, height: 800, display: 1, scale: 2.0, changedRect: [0, 0, 400, 300])

        let axLegacy = try Envelope(type: EventType.axResult, id: "evt_ax", session: "s_1", ts: 12.5, data: try JSONValue.from(ax)).encoded()
        let axTyped = try TypedEnvelope(type: EventType.axResult, id: "evt_ax", session: "s_1", ts: 12.5, data: ax).encoded()
        #expect(axTyped == axLegacy)

        let itfLegacy = try Envelope(type: EventType.inputTextFinal, id: "evt_itf", session: "s_1", ts: 13.0, data: try JSONValue.from(itf)).encoded()
        let itfTyped = try TypedEnvelope(type: EventType.inputTextFinal, id: "evt_itf", session: "s_1", ts: 13.0, data: itf).encoded()
        #expect(itfTyped == itfLegacy)

        let metaLegacy = try Envelope(type: EventType.mediaFrameMeta, id: "evt_fm", session: "s_1", ts: 14.0, data: try JSONValue.from(meta)).encoded()
        let metaTyped = try TypedEnvelope(type: EventType.mediaFrameMeta, id: "evt_fm", session: "s_1", ts: 14.0, data: meta).encoded()
        #expect(metaTyped == metaLegacy)
    }

    @Test func incomingEnvelopeDecodesFiftyCommandBatchDirectly() throws {
        let cmds: [WireCommand] = (0..<50).map { i in
            let args: [String: JSONValue] = [
                "x": .number(Double(100 + i)),
                "y": .number(Double(200 + i)),
                "button": .string("left"),
            ]
            return WireCommand(cmdID: "c_\(i)", line: "click \(100 + i) \(200 + i)", frameSeq: UInt32(10 + i),
                               mode: "drive", verb: "click", args: args)
        }
        let batch = CommandsEvent(cmds: cmds, turn: "t_1", frameSeq: 10)
        let wire = try TypedEnvelope(type: EventType.commands, id: "evt_50", session: "s_1", ts: 99.5, data: batch).encoded()

        let incoming = try IncomingEnvelope.decode(wire)
        #expect(incoming.type == EventType.commands && incoming.id == "evt_50" && incoming.session == "s_1" && incoming.ts == 99.5)
        let decoded = try incoming.payload(CommandsEvent.self)
        #expect(decoded == batch)

        let materialized = try incoming.envelope()
        #expect(try materialized.payload(CommandsEvent.self) == batch)
    }

    @Test func envelopeDataMutationInvalidatesRawPayloadCache() throws {
        let wire = #"{"type":"say","id":"e1","ts":1,"data":{"text":"before"}}"#
        var env = try Envelope.decode(wire)
        #expect(try env.payload(SayEvent.self).text == "before")
        env.data = ["text": "after"]
        #expect(try env.payload(SayEvent.self).text == "after")
    }

}
