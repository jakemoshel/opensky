import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// The one-click update, on a made-up app in a scratch folder: real disk image and signature, no network.
@Suite(.serialized) struct UpdaterTests {
    let root: URL
    let identifier = "dev.skydrift.update-test"

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func tool(_ path: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func makeApp(in folder: String, version: String, bundled: Bool = true) throws -> URL {
        let app = root.appendingPathComponent(folder).appendingPathComponent("OpenSkyDiver.app")
        let contents = app.appendingPathComponent("Contents")
        let files = FileManager.default
        try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try files.copyItem(atPath: "/usr/bin/true", toPath: contents.appendingPathComponent("MacOS/OpenSkyDiver").path)
        if bundled {
            let bin = contents.appendingPathComponent("Resources/python/bin")
            try files.createDirectory(at: bin, withIntermediateDirectories: true)
            try files.copyItem(atPath: "/usr/bin/true", toPath: bin.appendingPathComponent("python3").path)
        }
        let info = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version,
                    "CFBundleExecutable": "OpenSkyDiver", "CFBundlePackageType": "APPL"]
        try (info as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
        try tool("/usr/bin/codesign", "--force", "--deep", "--sign", "-", app.path)
        return app
    }

    /// A disk image holding `version`, and a release that points at it.
    private func publish(version: String, tag: String, checksum: String? = nil) throws -> (UpdateCheck.Release, Updater.Download) {
        let app = try makeApp(in: "new", version: version)
        let image = root.appendingPathComponent("OpenSkyDiver.dmg")
        try tool("/usr/bin/hdiutil", "create", "-volname", "OpenSkyDiver", "-srcfolder",
                 app.deletingLastPathComponent().path, "-format", "UDZO", image.path)
        let list = root.appendingPathComponent("OpenSkyDiver.dmg.sha256")
        try "\(checksum ?? Updater.sha256(of: image))  OpenSkyDiver.dmg\n".write(to: list, atomically: true, encoding: .utf8)
        let json = """
        {"tag_name":"\(tag)","draft":false,"assets":[
          {"name":"OpenSkyDiver.dmg","browser_download_url":"https://example.com/OpenSkyDiver.dmg"},
          {"name":"OpenSkyDiver.dmg.sha256","browser_download_url":"https://example.com/OpenSkyDiver.dmg.sha256"}]}
        """
        let release = try JSONDecoder().decode(UpdateCheck.Release.self, from: Data(json.utf8))
        let served = root.appendingPathComponent("served")
        let download: Updater.Download = { url in
            try FileManager.default.createDirectory(at: served, withIntermediateDirectories: true)
            let copy = served.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: image.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent), to: copy)
            return copy
        }
        return (release, download)
    }

    private func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    @Test func aVerifiedImageReplacesTheAppAndKeepsTheOldOne() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try makeApp(in: "Applications", version: "0.2.1")
        let (release, download) = try publish(version: "0.3.0", tag: "v0.3.0")
        let staged = try await Updater.prepare(release, replacing: old, identifier: identifier, download: download)
        #expect(version(of: old) == "0.2.1")  // nothing changes until the swap

        let backup = root.appendingPathComponent("previous/OpenSkyDiver.previous")
        try Updater.replace(old, with: staged, backup: backup)
        #expect(version(of: old) == "0.3.0")
        #expect(version(of: backup) == "0.2.1")
        #expect(!FileManager.default.fileExists(atPath: staged.app.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: old.deletingLastPathComponent().path) == ["OpenSkyDiver.app"])
    }

    @Test func aReadOnlyAppInAWritableFolderIsReplaced() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try makeApp(in: "Applications", version: "0.2.1")
        let (release, download) = try publish(version: "0.3.0", tag: "v0.3.0")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: old.path)
        let staged = try await Updater.prepare(release, replacing: old, identifier: identifier, download: download)
        let backup = root.appendingPathComponent("previous/OpenSkyDiver.previous")
        try Updater.replace(old, with: staged, backup: backup)
        #expect(version(of: old) == "0.3.0")
        #expect(version(of: backup) == "0.2.1")
    }

    @Test func aFailedSwapLeavesTheInstalledApp() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try makeApp(in: "Applications", version: "0.2.1")
        let staged = Updater.Staged(app: root.appendingPathComponent("missing.app"), folder: root.appendingPathComponent("scratch"))
        #expect(throws: (any Error).self) {
            try Updater.replace(old, with: staged, backup: root.appendingPathComponent("previous"))
        }
        #expect(version(of: old) == "0.2.1")
        #expect(try FileManager.default.contentsOfDirectory(atPath: old.deletingLastPathComponent().path) == ["OpenSkyDiver.app"])
    }

    @Test func aWrongChecksumLeavesTheAppAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try makeApp(in: "Applications", version: "0.2.1")
        let (release, download) = try publish(version: "0.3.0", tag: "v0.3.0", checksum: String(repeating: "0", count: 64))
        await #expect(throws: Updater.Failure.checksumMismatch) {
            _ = try await Updater.prepare(release, replacing: old, identifier: identifier, download: download)
        }
        #expect(version(of: old) == "0.2.1")
    }

    @Test func anImageWithAnotherVersionIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try makeApp(in: "Applications", version: "0.2.1")
        let (release, download) = try publish(version: "0.2.9", tag: "v0.3.0")
        await #expect(throws: Updater.Failure.wrongApp) {
            _ = try await Updater.prepare(release, replacing: old, identifier: identifier, download: download)
        }
        #expect(version(of: old) == "0.2.1")
    }

    @Test func onlyAnAppWithItsOwnPythonIsReplaced() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(Updater.canReplace(try makeApp(in: "installed", version: "0.2.1")))
        #expect(!Updater.canReplace(try makeApp(in: "source", version: "0.2.1", bundled: false)))
    }
}
