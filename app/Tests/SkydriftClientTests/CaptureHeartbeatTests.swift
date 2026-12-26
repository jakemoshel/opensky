import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct CaptureHeartbeatTests {
    private static func makePixelBuffer(width: Int, height: Int, seed: UInt8) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pb
        )
        precondition(status == kCVReturnSuccess && pb != nil)
        let buf = pb!
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        for y in 0..<height {
            let row = base + y * bpr
            for x in 0..<width {
                let p = row + x * 4
                p[0] = UInt8((x &+ Int(seed)) & 0xFF)
                p[1] = UInt8((y &+ Int(seed)) & 0xFF)
                p[2] = seed
                p[3] = 255
            }
        }
        return buf
    }

    @Test func idleHeartbeatReusesCachedFrameAtStandardAndRetinaSizes() {
        for (width, height, scale) in [(1280, 800, 1.0), (2560, 1600, 2.0)] {
            let area = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1280, heightPt: 800, scale: scale)
            let pb = Self.makePixelBuffer(width: width, height: height, seed: 42)
            var frames: [CapturedFrame] = []
            var opts = CaptureOptions()
            opts.maxEdge = max(width, height)
            opts.heartbeat = 1.0
            let cap = ScreenCapturer(options: opts, clock: SessionClock()) { frames.append($0) }
            cap.display = area
            cap.fullDisplay = area

            cap.emit(pb, width: width, height: height, changed: [0, 0, width, height], area: area)
            #expect(frames.count == 1)
            #expect(cap.heartbeatCacheHits == 0)

            // Before heartbeat interval elapses: no frame emitted.
            cap.heartbeatIfDue(pb, area: area)
            #expect(frames.count == 1)

            // After heartbeat interval: reuses exact cached CGImage and JPEG Data.
            cap.lastSent = -100
            cap.heartbeatIfDue(pb, area: area)
            #expect(frames.count == 2)
            #expect(cap.heartbeatCacheHits == 1)
            #expect(frames[1].seq == frames[0].seq + 1)
            #expect(frames[1].changedRect == [])
            #expect(frames[1].jpeg == frames[0].jpeg)
            #expect(frames[1].image === frames[0].image)
        }
    }

    @Test func cacheInvalidatesOnNewPixelsAreaChangeSizeChangeRegionPendingAndStop() {
        let areaA = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 320, heightPt: 200, scale: 1)
        let areaB = DisplayGeometry(id: 1, x: 40, y: 20, widthPt: 320, heightPt: 200, scale: 1)
        let pb1 = Self.makePixelBuffer(width: 320, height: 200, seed: 10)
        let pb2 = Self.makePixelBuffer(width: 320, height: 200, seed: 200)
        let pbSmall = Self.makePixelBuffer(width: 160, height: 100, seed: 200)

        var frames: [CapturedFrame] = []
        var opts = CaptureOptions()
        opts.heartbeat = 1.0
        let cap = ScreenCapturer(options: opts, clock: SessionClock()) { frames.append($0) }
        cap.display = areaA
        cap.fullDisplay = areaA

        // 1. Initial encode + idle cache hit
        cap.emit(pb1, width: 320, height: 200, changed: [0, 0, 320, 200], area: areaA)
        cap.lastSent = -100
        cap.heartbeatIfDue(pb1, area: areaA)
        #expect(cap.heartbeatCacheHits == 1)
        #expect(frames[1].image === frames[0].image)

        // 2. New pixel frame via emit() invalidates old cache and replaces it
        cap.emit(pb2, width: 320, height: 200, changed: [0, 0, 320, 200], area: areaA)
        #expect(frames[2].image !== frames[0].image)
        #expect(frames[2].jpeg != frames[0].jpeg)
        cap.lastSent = -100
        cap.heartbeatIfDue(pb2, area: areaA)
        #expect(cap.heartbeatCacheHits == 2)
        #expect(frames[3].image === frames[2].image)

        // 3. Area change invalidates cache and re-encodes
        cap.lastSent = -100
        cap.heartbeatIfDue(pb2, area: areaB)
        #expect(cap.heartbeatCacheHits == 2)
        #expect(frames.count == 5)
        #expect(frames[4].display == areaB)
        #expect(frames[4].image !== frames[3].image)

        // 4. Size change invalidates cache and re-encodes
        cap.lastSent = -100
        cap.heartbeatIfDue(pbSmall, area: areaB)
        #expect(cap.heartbeatCacheHits == 2)
        #expect(frames.count == 6)
        #expect(frames[5].width == 160 && frames[5].height == 100)

        // 5. regionPending blocks idle heartbeats
        cap.regionPending = true
        cap.lastSent = -100
        cap.heartbeatIfDue(pbSmall, area: areaB)
        #expect(frames.count == 6)
        cap.regionPending = false

        // 6. stop() prevents any further idle heartbeats
        cap.stop()
        cap.lastSent = -100
        cap.heartbeatIfDue(pbSmall, area: areaB)
        #expect(frames.count == 6)
    }

    @Test func targetAppHeartbeatReusesCacheUntilMaskRectsOrProcessChange() {
        let area = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 320, heightPt: 200, scale: 1)
        let pb = Self.makePixelBuffer(width: 320, height: 200, seed: 77)
        var frames: [CapturedFrame] = []
        var errors: [String] = []
        var opts = CaptureOptions()
        opts.targetApp = "TestApp"
        opts.heartbeat = 1.0

        var currentWindows: [(x: Double, y: Double, w: Double, h: Double)] = [(20, 20, 120, 100)]
        var alive = true

        let cap = ScreenCapturer(options: opts, clock: SessionClock()) { frames.append($0) }
        cap.onError = { errors.append($0) }
        cap.display = area
        cap.fullDisplay = area
        cap.bound = ProcessIdentity(pid: 99999, startSec: 12345, startUsec: 0)
        cap.windowBounds = { _ in currentWindows }
        cap.isBoundAlive = { _ in alive }

        // Initial emit encodes masked frame
        cap.emit(pb, width: 320, height: 200, changed: [0, 0, 320, 200], area: area)
        #expect(frames.count == 1)
        #expect(frames[0].windows == 1)

        // Idle heartbeat with unchanged window rects hits cache
        cap.lastSent = -100
        cap.heartbeatIfDue(pb, area: area)
        #expect(frames.count == 2)
        #expect(cap.heartbeatCacheHits == 1)
        #expect(frames[1].image === frames[0].image)
        #expect(frames[1].windows == 1)

        // Window moves -> maskRects change -> cache miss & re-encode
        currentWindows = [(80, 40, 140, 110)]
        cap.lastSent = -100
        cap.heartbeatIfDue(pb, area: area)
        #expect(frames.count == 3)
        #expect(cap.heartbeatCacheHits == 1)
        #expect(frames[2].image !== frames[1].image)
        #expect(frames[2].jpeg != frames[1].jpeg)

        // Subsequent idle heartbeat at new window position hits cache
        cap.lastSent = -100
        cap.heartbeatIfDue(pb, area: area)
        #expect(frames.count == 4)
        #expect(cap.heartbeatCacheHits == 2)
        #expect(frames[3].image === frames[2].image)

        // Target app has no windows -> cache cleared, nothing sent
        currentWindows = []
        cap.lastSent = -100
        cap.heartbeatIfDue(pb, area: area)
        #expect(frames.count == 4)

        // Window returns at previous coordinates -> must re-encode (cache was cleared)
        currentWindows = [(80, 40, 140, 110)]
        cap.lastSent = -100
        cap.heartbeatIfDue(pb, area: area)
        #expect(frames.count == 5)
        #expect(cap.heartbeatCacheHits == 2)

        // Bound process exits -> stops capture and emits nothing
        alive = false
        cap.lastSent = -100
        cap.heartbeatIfDue(pb, area: area)
        #expect(frames.count == 5)
        #expect(cap.stopped)
        #expect(errors.count == 1)
    }
}
