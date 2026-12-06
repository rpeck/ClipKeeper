import AppKit
import Darwin
import Foundation
import Testing
@testable import ClipKeeper

/// Copies that the shared clipboard of Screen Sharing brings from the other
/// Mac are recorded, and marked with their source.
@Suite @MainActor struct ScreenSharingTests {
    let store: ClipStore
    let prefs: Preferences
    let pasteboard: NSPasteboard
    let monitor: PasteboardMonitor

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: "ScreenSharingTests-\(UUID().uuidString)"))
        prefs = Preferences(defaults: defaults)
        prefs.fetchLinkTitles = false
        store = ClipStore(database: try Database.inMemory(), blobs: .temporary(), prefs: prefs)
        pasteboard = NSPasteboard(name: NSPasteboard.Name("ScreenSharingTests-\(UUID().uuidString)"))
        monitor = PasteboardMonitor(store: store, prefs: prefs, pasteboard: pasteboard)
        monitor.screenLocked = false
    }

    /// A copy as Screen Sharing writes it: UTF-8 text and the legacy text format.
    private func screenSharingCopy(_ text: String) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(text.utf8), forType: NSPasteboard.PasteboardType(PBType.traditionalMacText))
        pasteboard.writeObjects([item])
    }

    private func capture() {
        monitor.check()
        monitor.check()
    }

    @Test func copyDuringASessionIsRecordedAndMarked() throws {
        monitor.screenSharingActive = { true }
        screenSharingCopy("from the home Mac")
        capture()
        let clip = try #require(store.clips(in: .history, query: "").first)
        #expect(clip.isFromScreenSharing)
        #expect(clip.sourceDeviceName == "Screen Sharing")
        #expect(store.clips(in: .history, query: "", filter: ClipFilter(source: .otherDevices)).count == 1)
    }

    @Test func onlyScreenSharingCopiesCallTheWarning() {
        var calls = 0
        monitor.onScreenSharingCopy = { _ in calls += 1 }
        pasteboard.clearContents()
        pasteboard.setString("typed here", forType: .string)
        capture()
        #expect(calls == 0)
        monitor.screenSharingActive = { true }
        screenSharingCopy("from the home Mac")
        capture()
        #expect(calls == 1)
    }

    @Test func theWarningFilterFindsTheClips() {
        monitor.screenSharingActive = { true }
        screenSharingCopy("from the home Mac")
        capture()
        let key = SourceKey(origin: Clip.screenSharingOrigin, deviceID: nil, deviceName: Clip.screenSharingDeviceName)
        #expect(store.clips(in: .history, query: "", filter: ClipFilter(source: .device(key))).map(\.text) == ["from the home Mac"])
    }

    @Test func legacyFormatWithoutASessionIsALocalCopy() throws {
        monitor.screenSharingActive = { false }
        screenSharingCopy("an old app wrote this")
        capture()
        let clip = try #require(store.clips(in: .history, query: "").first)
        #expect(!clip.isFromOtherDevice)
    }

    @Test func plainCopyDuringASessionIsALocalCopy() throws {
        monitor.screenSharingActive = { true }
        pasteboard.clearContents()
        pasteboard.setString("typed here", forType: .string)
        capture()
        let clip = try #require(store.clips(in: .history, query: "").first)
        #expect(!clip.isFromOtherDevice)
    }

    @Test func screenSharingInFrontMarksAnyCopy() {
        let source = PasteboardMonitor.origin(types: [PBType.string], frontBundleID: ScreenSharingSession.viewerBundleID, screenSharingActive: { false })
        #expect(source?.origin == Clip.screenSharingOrigin)
    }

    @Test func universalClipboardMarkComesFirst() {
        let types: Set<String> = [PBType.string, PBType.remoteClipboard, PBType.traditionalMacText]
        let source = PasteboardMonitor.origin(types: types, frontBundleID: ScreenSharingSession.viewerBundleID, screenSharingActive: { true })
        #expect(source?.origin == Clip.handoffOrigin)
    }

    @Test func sameTextFromHereAndFromTheOtherMacStaysTwoClips() {
        pasteboard.clearContents()
        pasteboard.setString("same", forType: .string)
        capture()
        monitor.screenSharingActive = { true }
        screenSharingCopy("same")
        capture()
        let clips = store.clips(in: .history, query: "")
        #expect(clips.count == 2)
        #expect(clips.filter(\.isFromScreenSharing).count == 1)
    }

    @Test func backfillMarksCopiesMadeInTheRemoteWindow() throws {
        store.ingest(.plainText("copied in the remote window"), sourceBundleID: ScreenSharingSession.viewerBundleID, sourceAppName: "Screen Sharing")
        store.ingest(.plainText("copied here"), sourceBundleID: "org.gnu.Emacs", sourceAppName: "Emacs")
        store.backfillScreenSharingOrigins()
        let marked = store.clips(in: .history, query: "", filter: ClipFilter(source: .otherDevices))
        #expect(marked.map(\.text) == ["copied in the remote window"])
        let row = try #require(store.sourceSummaries().first)
        #expect(row.isScreenSharing)
        #expect(row.name == "Screen Sharing")
    }

    @Test func findsARunningProcessByName() throws {
        var buffer = [CChar](repeating: 0, count: 256)
        #expect(proc_name(getpid(), &buffer, UInt32(buffer.count)) > 0)
        let own = String(cString: buffer)
        #expect(ScreenSharingSession.isProcessRunning(named: own))
        #expect(!ScreenSharingSession.isProcessRunning(named: "NoSuchProcess-\(UUID().uuidString.prefix(8))"))
    }
}
