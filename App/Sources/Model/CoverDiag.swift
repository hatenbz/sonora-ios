import Accessibility
import CryptoKit
import Foundation
import UIKit

/// Short lines about the covers that move, kept beside the core's log and added to the log the
/// listener shares, so a cover that stays still can be read back from the phone. Covers are named
/// by a short tag of their address without what signs the listener in; no address is written.
enum CoverDiag {
    /// How much the file may hold. Past that its older half goes, as with the core's log.
    private static let limit = 48 << 10
    private static let lock = NSLock()
    private static let began = ProcessInfo.processInfo.systemUptime

    private static var file: URL { Storage.caches.appendingPathComponent("cover-diag.log") }

    /// Names the cover at `address` among the lines, without the values that sign the listener in.
    static func tag(_ address: String?) -> String {
        guard let address else { return "none" }
        return SHA256.hash(data: Data(coverKey(address: address).utf8)).prefix(3).map { String(format: "%02x", $0) }
            .joined()
    }

    /// Writes what the launch looks like to the system, once at the start.
    @MainActor
    static func launch() {
        let info = ProcessInfo.processInfo
        note(
            "launch iOS \(UIDevice.current.systemVersion) (\(info.operatingSystemVersionString)) lowPower=\(info.isLowPowerModeEnabled ? 1 : 0) reduceMotion=\(UIAccessibility.isReduceMotionEnabled ? 1 : 0) animated=\(AccessibilitySettings.animatedImagesEnabled ? 1 : 0) allowed=\(CoverMotion.allowed ? 1 : 0)"
        )
    }

    /// Adds a line to the file.
    static func note(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let stamp = String(format: "+%7.3f", ProcessInfo.processInfo.systemUptime - began)
        append("COVER \(stamp) \(line)\n")
    }

    /// Everything the file holds, for the exported log.
    static func text() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: file) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func append(_ text: String) {
        let url = file
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            manager.createFile(atPath: url.path, contents: Data(text.utf8))
            return
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
        let size = (try? handle.offset()) ?? 0
        try? handle.close()
        guard size > UInt64(limit), let whole = try? Data(contentsOf: url), whole.count > limit else { return }
        // The older half goes, from the first whole line after its middle.
        var start = whole.count / 2
        while start < whole.count, whole[start] != 0x0A { start += 1 }
        if start < whole.count { start += 1 }
        try? whole.subdata(in: start..<whole.count).write(to: url, options: .atomic)
    }
}
