import AppKit
import Darwin

/// macOS Screen Sharing copies the clipboard between the two Macs, with no
/// mark on the copy. ClipKeeper recognizes those copies by two signs:
/// - On the Mac that views, the Screen Sharing app is in front when the copy
///   arrives, because the user copied in the remote window.
/// - During a session, on either Mac, the copy has the legacy format that
///   Screen Sharing writes: com.apple.traditional-mac-plain-text. It comes
///   from the old Carbon pasteboard calls that Screen Sharing uses. Current
///   apps almost never write it.
enum ScreenSharingSession {
    /// The Screen Sharing app, on the Mac that views another Mac.
    static let viewerBundleID = "com.apple.ScreenSharing"
    /// Runs on the Mac that another Mac views, and writes the copies that
    /// come from the viewer.
    static let helperProcessName = "SSPasteboardHelper"

    /// True while this Mac views another Mac, or another Mac views this one.
    static func isActive() -> Bool {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: viewerBundleID).isEmpty { return true }
        return isProcessRunning(named: helperProcessName)
    }

    /// True when a process of this user, or of the system, has this name.
    static func isProcessRunning(named name: String) -> Bool {
        let needed = proc_listallpids(nil, 0)
        guard needed > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(needed) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return false }
        var buffer = [CChar](repeating: 0, count: 256)
        for pid in pids.prefix(Int(count)) where pid > 0 {
            let length = proc_name(pid, &buffer, UInt32(buffer.count))
            if length > 0, String(cString: buffer) == name { return true }
        }
        return false
    }
}
