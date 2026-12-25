import Carbon
import Foundation
import Testing
@testable import SkydriftClient

/// Carbon's input-source calls trap off the main thread, but only now and then
/// (when macOS rebuilds its list), so these tests record which thread reads
/// the layout instead of waiting for the trap.
@Suite struct KeyboardLayoutTests {
    /// A made-up layout that remembers the thread of every read.
    final class Source: @unchecked Sendable {
        private let lock = NSLock()
        private var reading: KeyboardLayout.Reading
        private var readsOnMain: [Bool] = []
        init(_ reading: KeyboardLayout.Reading) { self.reading = reading }
        func read() -> KeyboardLayout.Reading {
            lock.withLock {
                readsOnMain.append(Thread.isMainThread)
                return reading
            }
        }
        func change(to new: KeyboardLayout.Reading) { lock.withLock { reading = new } }
        var reads: [Bool] { lock.withLock { readsOnMain } }
        func layout() -> KeyboardLayout { KeyboardLayout(read: read) }
    }

    /// "a" and "q" trade places with US, and digits need shift.
    static let azerty = KeyboardLayout.Reading(id: "azerty", keys: ["a": 12, "q": 0, "z": 13, "w": 6])
    static let russian = KeyboardLayout.Reading(id: "russian", keys: ["ф": 0, "й": 12, ".": 44], asciiKeys: ["a": 0, "q": 12, ".": 47])

    @Test func lookupsOffMainNeverReadTheLayout() async {
        let source = Source(Self.azerty)
        let layout = source.layout()
        func lookUp() {
            #expect(!Thread.isMainThread)
            _ = layout.keyCode(for: "a")
            _ = layout.resolve("a")
            _ = layout.resolve("return")
            _ = layout.currentLayoutID
        }
        lookUp()  // cold
        await MainActor.run {}  // the read that the cold lookup asked for
        #expect(!source.reads.isEmpty && source.reads.allSatisfy { $0 })
        let cold = source.reads.count
        lookUp()  // warm
        await MainActor.run {}
        #expect(source.reads.count == cold)
        #expect(layout.currentLayoutID == "azerty")
    }

    @Test @MainActor func coldLookupsOffMainFinishWhileMainIsBlocked() async {
        let source = Source(Self.azerty)
        let layout = source.layout()
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            for _ in 0..<1000 where layout.resolve("a") != 0 || layout.resolve("return") != 36 {
                Issue.record("without a layout the US codes stand in")
            }
            finished.signal()
        }
        blockMain(until: finished)
        #expect(source.reads.isEmpty)
        // The thousand lookups asked for one read, not a thousand.
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        #expect(source.reads == [true])
        #expect(layout.resolve("a") == 12)
    }

    @MainActor private func blockMain(until finished: DispatchSemaphore) {
        #expect(finished.wait(timeout: .now() + 5) == .success, "a lookup waited for main")
    }

    @Test @MainActor func coldLookupOnMainReadsTheLayoutFirst() {
        let source = Source(Self.azerty)
        #expect(source.layout().resolve("a") == 12)
        #expect(source.reads == [true])
    }

    /// The US code for "1" or "m" would be another key here, so there is none.
    @Test func aKnownLayoutNeverUsesUSCodes() async {
        let layout = Source(Self.azerty).layout()
        await MainActor.run { layout.refresh() }
        #expect(layout.resolve("a") == 12 && layout.resolve("A") == 12)
        #expect(layout.resolve("q") == 0)
        #expect(layout.resolve("1") == nil)
        #expect(layout.resolve("return") == 36)
    }

    @Test func lettersWorkOnANonLatinLayout() async {
        let layout = Source(Self.russian).layout()
        await MainActor.run { layout.refresh() }
        #expect(layout.resolve("a") == 0)
        #expect(layout.resolve("ф") == 0)
        #expect(layout.resolve(".") == 44)  // its own keys win
    }

    /// The layouts macOS ships. Russian types ⌘Q where AZERTY has "a", so the
    /// keys of the AZERTY layout next to it must not decide what `cmd+a` presses.
    @Test @MainActor func shippedNonLatinLayoutsKeepTheirOwnCommandKeys() throws {
        func shipped(_ name: String) throws -> TISInputSource {
            let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(name)"] as CFDictionary
            let found = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
            return try #require(found?.first)
        }
        let french = try shipped("French")
        for name in ["Russian", "Greek", "Hebrew"] {
            let other = try shipped(name)
            let layout = KeyboardLayout(read: { KeyboardLayout.reading(of: other, ascii: french) })
            #expect(layout.resolve("a") == 0 && layout.resolve("q") == 12, "\(name)")
        }
        let azerty = KeyboardLayout(read: { KeyboardLayout.reading(of: french, ascii: french) })
        #expect(azerty.resolve("a") == 12 && azerty.resolve("q") == 0)
    }

    @Test @MainActor func withoutLayoutDataTheUSCodesStay() {
        let layout = Source(.init(id: "no data")).layout()
        layout.refresh()
        #expect(layout.resolve("a") == 0)
        #expect(layout.resolve("ф") == nil)
    }

    @Test @MainActor func aLayoutChangeReplacesTheTable() {
        let source = Source(Self.azerty)
        let layout = source.layout()
        layout.startObserving()
        layout.startObserving()
        #expect(layout.resolve("a") == 12)
        source.change(to: Self.russian)
        layout.perform(NSSelectorFromString("layoutChanged"))  // what the notification calls
        #expect(layout.currentLayoutID == "russian")
        #expect(layout.resolve("a") == 0)
    }

    @Test @MainActor func readsTheLayoutOfThisMac() {
        KeyboardLayout.shared.refresh()
        #expect(!KeyboardLayout.shared.currentLayoutID.isEmpty)
        #expect(KeyboardLayout.shared.resolve("a").map { $0 < 128 } == true)
    }
}
