import AppKit
import Foundation
import SwiftUI

/// An item in a keyboard-driven picker overlay.
struct PickerItem: Identifiable, Hashable {
    var id: String
    var title: String
    var subtitle: String?
    var symbol: String?
}

/// State for the shelf. All keyboard actions resolve here.
@MainActor
final class ShelfViewModel: ObservableObject {
    enum Overlay: Identifiable {
        case picker(title: String, items: [PickerItem], onChoose: (PickerItem) -> Void)
        case prompt(title: String, placeholder: String, initial: String, onCommit: (String) -> Void)
        case confirm(title: String, message: String, confirmTitle: String, onConfirm: () -> Void)
        /// The fingerprint comparison before the first send to a device.
        case verify(title: String, message: String, code: String, onConfirm: () -> Void)
        /// A result that must not vanish, such as a failed send. Return or Escape closes it.
        case message(title: String, message: String)
        /// Work in progress, such as a send. Escape cancels it.
        case progress(title: String, onCancel: () -> Void)

        var id: String {
            switch self {
            case .picker(let t, _, _): return "picker-\(t)"
            case .prompt(let t, _, _, _): return "prompt-\(t)"
            case .confirm(let t, _, _, _): return "confirm-\(t)"
            case .verify(let t, _, _, _): return "verify-\(t)"
            case .progress(let t, _): return "progress-\(t)"
            case .message(let t, _): return "message-\(t)"
            }
        }
    }

    let store: ClipStore
    let bindings: KeyBindingStore
    let prefs: Preferences
    /// Phone transfer. Nil in tests and before launch finishes.
    var transfer: TransferService?
    /// The send in progress, so Escape can cancel it.
    var sendTask: Task<Void, Never>?

    @Published var query: String = "" {
        didSet { if query != oldValue { reload(keepSelection: false) } }
    }
    @Published private(set) var currentSetIndex: Int = 0
    @Published private(set) var clips: [Clip] = []
    @Published var selectedIndex: Int = 0
    /// Checked clips. Bulk actions apply to these when any are checked.
    @Published var selectedUUIDs: Set<String> = []
    @Published var showFullPreview: Bool = false
    @Published var overlay: Overlay?
    @Published var overlaySelection: Int = 0
    @Published var promptText: String = ""
    @Published var toast: String?
    @Published var scrollTarget: String?
    @Published var searchFocused: Bool = true
    /// Search order: newest first, or best match first. Remembered in Preferences.
    @Published var searchNewestFirst: Bool = Preferences.shared.searchNewestFirst {
        didSet {
            prefs.searchNewestFirst = searchNewestFirst
            if !query.isEmpty { reload(keepSelection: false) }
        }
    }
    /// The source and personal-data filter from the filter menu. It stays
    /// until the user clears it. Search words such as `from:pixel` add to it
    /// for one search.
    @Published var filter = ClipFilter() {
        didSet { if filter != oldValue { reload(keepSelection: false) } }
    }
    /// The counts in the filter menu. Refreshed when the shelf opens and when the store changes.
    @Published private(set) var sourceSummaries: [SourceSummary] = []
    @Published private(set) var thisMacCount = 0
    @Published private(set) var personalCount = 0
    /// Pinned: the shelf stays open after a paste and when it loses focus.
    @Published var pinned: Bool = Preferences.shared.shelfPinned {
        didSet { prefs.shelfPinned = pinned }
    }

    var requestClose: () -> Void = {}
    var requestPaste: (Clip, PasteVariant) -> Void = { _, _ in }
    var requestCopyOnly: (Clip, PasteVariant) -> Void = { _, _ in }
    var requestEdit: (Clip) -> Void = { _ in }
    /// Opens an empty editor. Saving makes a new text clip in the given set.
    var requestNewClip: (ClipSet) -> Void = { _ in }
    var requestSaveAs: ([Clip]) -> Void = { _ in }
    var requestOpenSettings: () -> Void = {}
    /// Opens the window that lists the clips from other devices.
    var requestAudit: () -> Void = {}
    /// Opens a file panel and imports the chosen files into the current set.
    var requestImportFiles: (ClipSet) -> Void = { _ in }
    /// Imports these files as separate clips into the given set, and reports the outcome.
    var requestImport: ([URL], ClipSet) -> Void = { _, _ in }
    /// Shares clips: the share menu, or AirDrop directly when the flag is true.
    var requestShare: ([Clip], Bool) -> Void = { _, _ in }
    /// Called while the left-edge handle is dragged, with the mouse x in screen coordinates.
    var requestResize: (CGFloat) -> Void = { _ in }
    var requestResizeEnd: () -> Void = {}

    private var toastTask: Task<Void, Never>?
    private var storeObservation: Any?

    init(store: ClipStore, bindings: KeyBindingStore, prefs: Preferences = .shared) {
        self.store = store
        self.bindings = bindings
        self.prefs = prefs
        storeObservation = store.$changeToken
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.isActive {
                    self.reload(keepSelection: true)
                    self.refreshFilterCounts()
                } else {
                    self.needsReload = true
                }
            }
        reload(keepSelection: false)
    }

    /// True while the shelf is on screen. A hidden shelf does not reload or
    /// render, so captures never wait on the interface.
    var isActive = false
    private var needsReload = false

    // MARK: Derived state

    var sets: [ClipSet] { store.sets }

    var currentSet: ClipSet {
        let s = sets
        guard !s.isEmpty else { return .history }
        return s[min(currentSetIndex, s.count - 1)]
    }

    var selectedClip: Clip? {
        guard !clips.isEmpty else { return nil }
        return clips[max(0, min(selectedIndex, clips.count - 1))]
    }

    /// Clips an action applies to: the checked clips when any are checked, else the selected clip.
    var actionTargets: [Clip] {
        if !selectedUUIDs.isEmpty {
            let checked = clips.filter { selectedUUIDs.contains($0.uuid) }
            if !checked.isEmpty { return checked }
        }
        return selectedClip.map { [$0] } ?? []
    }

    var canPasteIntoApp: Bool { prefs.pasteIntoApp && Accessibility.isTrusted }

    // MARK: Lifecycle

    func prepareForShow() {
        isActive = true
        needsReload = false
        // A send that waits for the user survives a close and a reopen: the
        // shelf comes back to the same step.
        if !holdsShelfOpenForTransfer { overlay = nil }
        showFullPreview = false
        selectedUUIDs = []
        toast = nil
        if !query.isEmpty { query = "" } else { reload(keepSelection: false) }
        refreshFilterCounts()
        selectedIndex = 0
        searchFocused = true
        scrollTarget = clips.first?.uuid
    }

    func reload(keepSelection: Bool) {
        let previous = keepSelection ? selectedClip?.uuid : nil
        if currentSetIndex >= sets.count { currentSetIndex = max(0, sets.count - 1) }
        let search = SearchTokens.parse(query)
        clips = store.clips(in: currentSet, query: search.text, newestFirst: searchNewestFirst, filter: filter.adding(search.filter))
        if let previous, let idx = clips.firstIndex(where: { $0.uuid == previous }) {
            selectedIndex = idx
        } else {
            selectedIndex = min(selectedIndex, max(0, clips.count - 1))
            if !keepSelection { selectedIndex = 0 }
        }
        let present = Set(clips.map(\.uuid))
        selectedUUIDs = selectedUUIDs.intersection(present)
    }

    // MARK: Filter

    /// The filter in effect: the menu's filter plus the search words.
    var effectiveFilter: ClipFilter { filter.adding(SearchTokens.parse(query).filter) }

    func refreshFilterCounts() {
        sourceSummaries = store.sourceSummaries()
        thisMacCount = store.thisMacCount()
        personalCount = store.personalDataCount()
    }

    /// "From Pixel · Possible personal data", or nil when no filter is in effect.
    var filterLabel: String? {
        let f = effectiveFilter
        guard f.isActive else { return nil }
        var parts: [String] = []
        switch f.source {
        case .all: break
        case .thisMac: parts.append("Copied on this Mac")
        case .otherDevices: parts.append("From other devices")
        case .device(let key):
            let name = sourceSummaries.first { $0.key == key }?.name ?? key.deviceName ?? "a device"
            parts.append("From \(name)")
        case .deviceNamed(let text): parts.append("From devices named \u{201C}\(text)\u{201D}")
        }
        if f.personalOnly { parts.append("Possible personal data") }
        return parts.joined(separator: " · ")
    }

    /// Clears the menu's filter and removes the filter words from the search.
    func clearFilter() {
        filter = ClipFilter()
        let text = SearchTokens.parse(query).text
        if text != query { query = text }
    }

    func selectSet(index: Int) {
        guard index >= 0, index < sets.count, index != currentSetIndex else { return }
        currentSetIndex = index
        selectedUUIDs = []
        reload(keepSelection: false)
        scrollTarget = clips.first?.uuid
    }

    func select(index: Int) {
        guard !clips.isEmpty else { return }
        selectedIndex = max(0, min(index, clips.count - 1))
        scrollTarget = clips[selectedIndex].uuid
    }

    func toggleChecked(_ clip: Clip) {
        if selectedUUIDs.contains(clip.uuid) { selectedUUIDs.remove(clip.uuid) } else { selectedUUIDs.insert(clip.uuid) }
    }

    /// Selects a clip that the user just saved, and says where it went. A
    /// different tab or a filter can hide the clip, so this opens its set and
    /// clears the filter when necessary.
    func reveal(uuid: String, in set: ClipSet) {
        if !clips.contains(where: { $0.uuid == uuid }) {
            if let index = sets.firstIndex(where: { $0.id == set.id }) { currentSetIndex = index }
            filter = ClipFilter()
            reload(keepSelection: false)
        }
        if let index = clips.firstIndex(where: { $0.uuid == uuid }) { select(index: index) }
        if case .collection(let c) = set {
            showToast("Saved in \(c.name)")
        } else {
            showToast("Saved at the top of History")
        }
    }

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    // MARK: Key handling

    /// Returns true when the event was consumed.
    func handle(event: NSEvent) -> Bool {
        if PasteboardMonitor.debug, event.modifierFlags.contains(.command) {
            // Raw, before any parsing, so a press that cannot be parsed still shows.
            NSLog("key raw: keyCode %d, flags 0x%lx, chars %@", Int(event.keyCode), event.modifierFlags.rawValue,
                  (event.charactersIgnoringModifiers ?? "nil").unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " "))
        }
        guard let combo = KeyCombo(event: event) else { return false }
        if let overlay { return handleOverlay(overlay, combo: combo) }
        if showFullPreview {
            if let action = bindings.resolve(event: event, searchHasText: false) {
                switch action {
                case .close, .togglePreview: showFullPreview = false; return true
                case .moveUp, .moveDown, .paste, .pastePlain, .copyOnly, .pasteAs, .saveAs, .edit, .pin: return perform(action)
                default: return true
                }
            }
            return true
        }
        let resolved = bindings.resolve(event: event, searchHasText: !query.isEmpty)
        if PasteboardMonitor.debug, resolved != nil || combo.modifiers.contains(.command) || combo.modifiers.contains(.control) {
            // Keys that match an action, and any key with Command or Control,
            // which is never typed text. Never clip content.
            NSLog("key: %@ (keyCode %d, chars %@) -> %@", combo.description, Int(event.keyCode),
                  (event.charactersIgnoringModifiers ?? "").unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " "),
                  resolved.map { "\($0)" } ?? "none")
        }
        guard let action = resolved else { return false }
        return perform(action)
    }

    private func handleOverlay(_ overlay: Overlay, combo: KeyCombo) -> Bool {
        switch overlay {
        case .picker(_, let items, let onChoose):
            if let action = bindings.action(for: combo) {
                switch action {
                case .moveUp: overlaySelection = max(0, overlaySelection - 1); return true
                case .moveDown: overlaySelection = min(items.count - 1, overlaySelection + 1); return true
                case .close: self.overlay = nil; return true
                case .paste:
                    if items.indices.contains(overlaySelection) { let item = items[overlaySelection]; self.overlay = nil; onChoose(item) }
                    return true
                default: break
                }
            }
            if combo.key == "escape" { self.overlay = nil; return true }
            if combo.isEnter, combo.modifiers.isEmpty { if items.indices.contains(overlaySelection) { let item = items[overlaySelection]; self.overlay = nil; onChoose(item) }; return true }
            if combo.modifiers.isEmpty, let n = Int(combo.key), n >= 1, n <= items.count { let item = items[n - 1]; self.overlay = nil; onChoose(item); return true }
            return true
        case .prompt(_, _, _, let onCommit):
            if combo.key == "escape" { self.overlay = nil; return true }
            if combo.isEnter, combo.modifiers.isEmpty {
                let text = promptText
                self.overlay = nil
                onCommit(text)
                return true
            }
            return false // let the text field edit
        case .confirm(_, _, _, let onConfirm):
            if combo.key == "escape" || combo.key == "n" { self.overlay = nil; return true }
            if combo.isEnter || combo.key == "y" || combo.key == "delete" { self.overlay = nil; onConfirm(); return true }
            return true
        case .verify(_, _, _, let onConfirm):
            // Only Return confirms. No single letter does, so a stray key cannot verify a device.
            if combo.key == "escape" {
                NSLog("send: verify: the user said the characters differ")
                self.overlay = nil
                return true
            }
            if combo.isEnter, combo.modifiers.isEmpty { self.overlay = nil; onConfirm(); return true }
            return true
        case .progress(_, let onCancel):
            if combo.key == "escape" { self.overlay = nil; onCancel(); return true }
            return true
        case .message:
            if combo.key == "escape" || combo.isEnter { self.overlay = nil }
            return true
        }
    }

    // MARK: Actions

    @discardableResult
    func perform(_ action: KeyAction) -> Bool {
        switch action {
        case .moveUp: select(index: selectedIndex - 1); return true
        case .moveDown: select(index: selectedIndex + 1); return true
        case .previousSet: selectSet(index: (currentSetIndex - 1 + sets.count) % max(1, sets.count)); return true
        case .nextSet: selectSet(index: (currentSetIndex + 1) % max(1, sets.count)); return true
        case .close:
            if showFullPreview { showFullPreview = false } else { requestClose() }
            return true
        case .togglePreview:
            if selectedClip != nil { showFullPreview.toggle() }
            return true
        case .paste:
            guard let clip = selectedClip else { return true }
            requestPaste(clip, .original)
            return true
        case .pastePlain:
            guard let clip = selectedClip else { return true }
            requestPaste(clip, plainVariant(for: clip))
            return true
        case .copyOnly:
            guard let clip = selectedClip else { return true }
            requestCopyOnly(clip, .original)
            return true
        case .pasteAs:
            guard let clip = selectedClip else { return true }
            showPasteAsPicker(for: clip)
            return true
        case .slot1, .slot2, .slot3, .slot4, .slot5, .slot6, .slot7, .slot8, .slot9:
            if let n = action.slotNumber, clips.indices.contains(n - 1) { requestPaste(clips[n - 1], .original) }
            return true
        case .newClip:
            requestNewClip(currentSet)
            return true
        case .edit:
            guard let clip = selectedClip else { return true }
            requestEdit(clip)
            return true
        case .saveAs:
            let targets = actionTargets
            if !targets.isEmpty { requestSaveAs(targets) }
            return true
        case .pin:
            guard let clip = selectedClip else { return true }
            store.togglePin(clip)
            showToast(clip.pinned ? "Unpinned" : "Pinned")
            return true
        case .duplicate:
            guard let clip = selectedClip else { return true }
            if let dup = store.duplicate(clip) { showToast("Duplicated"); scrollTarget = dup.uuid; select(index: clips.firstIndex(of: dup) ?? 0) }
            return true
        case .moveToCollection:
            let targets = actionTargets
            if !targets.isEmpty { showMovePicker(for: targets) }
            return true
        case .delete:
            let targets = actionTargets
            guard !targets.isEmpty else { return true }
            if prefs.confirmDelete {
                let title = targets.count == 1 ? "Delete this clip?" : "Delete \(targets.count) clips?"
                overlay = .confirm(title: title, message: "This cannot be undone.", confirmTitle: "Delete") { [weak self] in
                    self?.deleteNow(targets)
                }
            } else {
                deleteNow(targets)
            }
            return true
        case .toggleSelectMode:
            if let c = selectedClip { toggleChecked(c) }
            return true
        case .selectAll:
            let all = Set(clips.map(\.uuid))
            selectedUUIDs = selectedUUIDs == all ? [] : all
            return true
        case .extendSelectionUp, .extendSelectionDown:
            guard !clips.isEmpty else { return true }
            selectedUUIDs.insert(clips[selectedIndex].uuid)
            let next = action == .extendSelectionUp ? selectedIndex - 1 : selectedIndex + 1
            select(index: next)
            selectedUUIDs.insert(clips[selectedIndex].uuid)
            return true
        case .newCollection:
            promptText = ""
            overlay = .prompt(title: "New Collection", placeholder: "Name", initial: "") { [weak self] name in
                guard let self, let c = self.store.createCollection(named: name) else { return }
                if let idx = self.sets.firstIndex(where: { $0.id == c.uuid }) { self.selectSet(index: idx) }
                self.showToast("Created \(c.name)")
            }
            return true
        case .renameCollection:
            if case .collection = currentSet { renameCurrentCollection() } else { showToast("History cannot be renamed") }
            return true
        case .deleteCollection:
            if case .collection = currentSet { deleteCurrentCollection() } else { showToast("History cannot be deleted") }
            return true
        case .openSettings:
            requestOpenSettings()
            return true
        case .openLink:
            guard let clip = selectedClip else { return true }
            openLink(of: clip)
            return true
        case .importFiles:
            requestImportFiles(currentSet)
            return true
        case .importContents:
            guard let clip = selectedClip else { return true }
            if clip.kind == .files {
                requestImport(clip.filePaths.map { URL(fileURLWithPath: $0) }, currentSet)
            } else {
                showToast("Select a Files clip first")
            }
            return true
        case .keepShelfOpen:
            pinned.toggle()
            showToast(pinned ? "Shelf stays open. Press Esc to close it." : "Shelf closes after a paste again")
            return true
        case .share, .airDrop:
            let targets = actionTargets
            if targets.isEmpty { showToast("Select a clip first") } else { requestShare(targets, action == .airDrop) }
            return true
        case .sendToDevice:
            let targets = actionTargets
            if targets.isEmpty { showToast("Select a clip first") } else { showSendPicker(for: targets) }
            return true
        }
    }

    /// Opens a link clip in the default browser, or reveals file clips in Finder.
    func openLink(of clip: Clip) {
        switch clip.kind {
        case .link:
            if let url = URL(string: clip.text) { NSWorkspace.shared.open(url); requestClose() }
        case .files:
            let urls = clip.filePaths.map { URL(fileURLWithPath: $0) }
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls); requestClose() }
        default:
            // Any URL inside the text opens too.
            if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue),
               let match = detector.firstMatch(in: clip.text, range: NSRange(clip.text.startIndex..., in: clip.text)),
               let url = match.url {
                NSWorkspace.shared.open(url)
                requestClose()
            } else {
                showToast("No link in this clip")
            }
        }
    }

    /// Drop target: files from Finder become separate clips in the given set.
    func dropFiles(_ urls: [URL], onto set: ClipSet) {
        guard !urls.isEmpty else { return }
        requestImport(urls, set)
    }

    /// Drag and drop target: a clip dragged onto a set tab moves there.
    func dropClip(uuid: String, onto set: ClipSet) {
        guard let clip = store.clip(uuid: uuid), clip.collectionID != set.collectionID else { return }
        store.move([clip], to: set)
        showToast("Moved to \(set.name)")
    }

    private func deleteNow(_ targets: [Clip]) {
        let idx = selectedIndex
        store.delete(targets)
        selectedUUIDs = []
        select(index: idx)
        showToast(targets.count == 1 ? "Deleted" : "Deleted \(targets.count) clips")
    }

    private func plainVariant(for clip: Clip) -> PasteVariant {
        switch clip.kind {
        case .link: return .url
        case .color: return .colorHex
        case .files: return .filePaths
        case .image: return .original
        default: return .plainText
        }
    }

    func showPasteAsPicker(for clip: Clip) {
        let snapshot = store.snapshot(for: clip)
        let variants = PasteVariant.variants(for: clip, snapshot: snapshot)
        let items = variants.map { PickerItem(id: $0.id, title: $0.title) }
        overlaySelection = 0
        overlay = .picker(title: canPasteIntoApp ? "Paste as…" : "Copy as…", items: items) { [weak self] item in
            guard let variant = variants.first(where: { $0.id == item.id }) else { return }
            self?.requestPaste(clip, variant)
        }
    }

    func showMovePicker(for targets: [Clip]) {
        var items: [PickerItem] = []
        for (i, set) in sets.enumerated() where set.id != currentSet.id {
            items.append(PickerItem(id: set.id, title: set.name, symbol: i == 0 ? "clock" : "folder"))
        }
        items.append(PickerItem(id: "__new__", title: "New Collection…", symbol: "plus"))
        overlaySelection = 0
        let count = targets.count
        overlay = .picker(title: count == 1 ? "Move to…" : "Move \(count) clips to…", items: items) { [weak self] item in
            guard let self else { return }
            if item.id == "__new__" {
                self.promptText = ""
                self.overlay = .prompt(title: "New Collection", placeholder: "Name", initial: "") { [weak self] name in
                    guard let self, let c = self.store.createCollection(named: name) else { return }
                    self.store.move(targets, to: .collection(c))
                    self.selectedUUIDs = []
                    self.showToast("Moved to \(c.name)")
                }
                return
            }
            guard let set = self.sets.first(where: { $0.id == item.id }) else { return }
            self.store.move(targets, to: set)
            self.selectedUUIDs = []
            self.showToast("Moved to \(set.name)")
        }
    }

    func renameCurrentCollection() {
        guard case .collection(let c) = currentSet else { return }
        promptText = c.name
        overlay = .prompt(title: "Rename Collection", placeholder: "Name", initial: c.name) { [weak self] name in
            self?.store.renameCollection(c, to: name)
        }
    }

    func deleteCurrentCollection() {
        guard case .collection(let c) = currentSet else { return }
        overlay = .confirm(title: "Delete “\(c.name)”?", message: "Its clips move back to History.", confirmTitle: "Delete") { [weak self] in
            guard let self else { return }
            self.store.deleteCollection(c)
            self.selectSet(index: 0)
        }
    }
}
