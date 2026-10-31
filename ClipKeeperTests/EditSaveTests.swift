import AppKit
import Foundation
import Testing
@testable import ClipKeeper

/// A crop or an edit saves a new clip, and the shelf shows it.
@Suite @MainActor struct EditSaveTests {
    let store: ClipStore
    let model: ShelfViewModel

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: "EditSaveTests-\(UUID().uuidString)"))
        let prefs = Preferences(defaults: defaults)
        prefs.fetchLinkTitles = false
        store = ClipStore(database: try Database.inMemory(), blobs: .temporary(), prefs: prefs)
        model = ShelfViewModel(store: store, bindings: KeyBindingStore(defaults: defaults), prefs: prefs)
    }

    /// A PNG of the given size, in one color.
    private func png(width: Int, height: Int) throws -> Data {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemPurple.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test func cropMakesANewClipOnTop() throws {
        let original = try #require(store.ingest(.image(png: try png(width: 1090, height: 256)), sourceBundleID: nil, sourceAppName: "Edge"))
        let cropped = try #require(ImageConversion.crop(try png(width: 1090, height: 256), to: CGRect(x: 100, y: 0, width: 423, height: 256)))
        let new = try #require(store.createImageClip(png: cropped))
        #expect(new.uuid != original.uuid)
        #expect(new.imageWidth == 423)
        let clips = store.clips(in: .history, query: "")
        #expect(clips.first?.uuid == new.uuid)
        #expect(clips.count == 2)
    }

    @Test func revealSelectsTheNewClip() throws {
        store.createTextClip("older")
        let new = try #require(store.createTextClip("just saved"))
        store.createTextClip("newer")
        model.reload(keepSelection: false)
        model.reveal(uuid: new.uuid, in: .history)
        #expect(model.selectedClip?.uuid == new.uuid)
        #expect(model.toast == "Saved at the top of History")
    }

    @Test func revealClearsAFilterThatHidesTheClip() throws {
        model.filter = ClipFilter(source: .otherDevices)
        let new = try #require(store.createTextClip("made on this Mac"))
        model.reload(keepSelection: false)
        #expect(model.clips.isEmpty)
        model.reveal(uuid: new.uuid, in: .history)
        #expect(!model.filter.isActive)
        #expect(model.selectedClip?.uuid == new.uuid)
    }

    @Test func revealOpensTheCollection() throws {
        let collection = try #require(store.createCollection(named: "Drafts"))
        let new = try #require(store.createTextClip("a draft"))
        store.move([new], to: .collection(collection))
        model.reveal(uuid: new.uuid, in: .collection(collection))
        #expect(model.currentSet.id == collection.uuid)
        #expect(model.selectedClip?.uuid == new.uuid)
        #expect(model.toast == "Saved in Drafts")
    }
}
