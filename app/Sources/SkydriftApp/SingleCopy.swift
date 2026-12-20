import AppKit

/// Keeps one OpenSkyDiver running, from a place where an update replaces it.
@MainActor
enum SingleCopy {
    /// An older copy gets this long to quit, seconds.
    private static let quitWait = 3.0

    /// False when this copy has to quit: it was opened inside the installer window.
    static func start() -> Bool {
        let url = Bundle.main.bundleURL
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        if mustMove(path: url.path, onReadOnlyDisk: readOnly) {
            askToMove(from: url)
            return false
        }
        quitOthers()
        return true
    }

    /// macOS runs a downloaded app that was never moved from a hidden "AppTranslocation" folder.
    nonisolated static func mustMove(path: String, onReadOnlyDisk: Bool) -> Bool {
        path.contains("/AppTranslocation/") || (path.hasPrefix("/Volumes/") && onReadOnlyDisk)
    }

    private static func askToMove(from url: URL) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Drag OpenSkyDiver into Applications first"
        alert.informativeText = "In the installer window, drag OpenSkyDiver onto the Applications folder. If your Mac asks, choose Replace. Then open OpenSkyDiver from Applications."
        alert.addButton(withTitle: "OK")
        alert.runModal()
        if url.path.hasPrefix("/Volumes/") { NSWorkspace.shared.open(url.deletingLastPathComponent()) }
    }

    /// The copy opened last stays: it is the update, or the relaunch after a permission.
    private static func quitOthers() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { $0 != .current }
        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(quitWait)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }
}
