// SPDX-License-Identifier: PolyForm-Strict-1.0.0
// Copyright (c) 2026 ClankerFarm

import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Central coordinator for ClankerBar's multi-shelf workspace.
/// 100% local, zero network connections, zero telemetry.
final class ShelfService: ObservableObject {
    typealias Item = ShelfItem

    struct PreparedDrag {
        let living: [Item]
        let containsPackageContent: Bool
    }

    static let shared = ShelfService()
    static var statusItemFrameProvider: (() -> NSRect?)?

    static let tileDropTypes: [NSPasteboard.PasteboardType] = {
        var types: [NSPasteboard.PasteboardType] = [
            .fileURL,
            .URL,
            .string,
            .rtf,
            .rtfd,
            .png,
            .tiff
        ]
        types.append(contentsOf: NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        return types
    }()

    // MARK: - Multi-Shelf State

    @Published private(set) var sessions: [ShelfSession] = []
    @Published private(set) var recentShelves: [RecentShelfRecord] = []
    @Published private(set) var recentActionIDs: [ShelfActionID] = []
    @Published private(set) var automaticExclusions: [String] = []
    @Published private(set) var hotkeyRegistrationFailed = false

    // MARK: - Primary Session Mirror (MenuPanel / Screenshot Compatibility)

    @Published private(set) var items: [Item] = []
    @Published private(set) var selection: Set<UUID> = []
    @Published private(set) var expandedBatches: Set<UUID> = []
    @Published private(set) var pinnedIDs: Set<UUID> = []
    @Published private(set) var revealTargetID: UUID?
    @Published private(set) var addSerial: Int = 0
    @Published private(set) var contentRevision: Int = 0
    @Published private(set) var isInternalDragActive: Bool = false

    private var activeWindowDragCount: Int = 0
    var isExternalDragActive: Bool {
        gestureMonitor.dragActive && !isInternalDragActive && !isWindowDragActive
            && NSEvent.pressedMouseButtons & 1 != 0 && NSApp.currentEvent?.type != .leftMouseDown
    }

    var isWindowDragActive: Bool { activeWindowDragCount > 0 }

    func beginWindowDrag() {
        activeWindowDragCount += 1
    }

    func endWindowDrag() {
        activeWindowDragCount = max(0, activeWindowDragCount - 1)
    }

    var visibleItems: [Item] { items }
    var itemCount: Int { items.count }
    var hasFilesForActions: Bool { items.contains(where: \.holdsFile) }

    // MARK: - Private Infrastructure

    private var controllers: [UUID: ShelfWindowController] = [:]
    private var sessionCancellables: [UUID: AnyCancellable] = [:]
    private let gestureMonitor = ShelfGestureMonitor()
    private var activePromiseTransfers: [ShelfFilePromiseTransfer] = []
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?
    private var isHotkeySuspended = false

    private var activeOutboundSession: ShelfSession?
    private var activeOutboundItems: [Item] = []
    private var internalDraggedIDs: [UUID] = []

    private let maxRecentShelves = 15

    private init() {
        loadPreferencesAndState()
        configureGestureMonitor()
        syncWithPreferences()
    }

    // MARK: - Storage Directories

    static var temporaryStorageDirectory: URL {
        let base = PrivateFileStore.containerURL?.appendingPathComponent("ShelfFiles", isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("CFMenuShelf", isDirectory: true)
        PrivateFileStore.createDirectory(at: base)
        return base
    }

    // MARK: - Lifecycle & Preferences

    func syncWithPreferences() {
        let defaults = UserDefaults.standard
        let enabled = AppFeature.shelf.isAvailable && defaults.bool(forKey: DefaultsKey.shelfEnabled)
        automaticExclusions = defaults.stringArray(forKey: DefaultsKey.shelfAutomaticExclusions) ?? []

        if enabled {
            syncHotkey()
            // Notch drops work even when both automatic gestures are off.
            gestureMonitor.start()
        } else {
            unregisterHotkey()
            gestureMonitor.stop()
            hideAllWindows()
        }
    }

    func syncHotkey() {
        unregisterHotkey()
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: DefaultsKey.shelfEnabled),
              defaults.bool(forKey: DefaultsKey.shelfShortcutEnabled),
              !isHotkeySuspended else {
            hotkeyRegistrationFailed = false
            return
        }

        let shortcut = GlobalShortcut.saved(for: DefaultsKey.shelfShortcut, fallback: .shelfDefault)
        let keyCode = shortcut.carbonKeyCode
        let carbonModifiers = shortcut.carbonModifiers

        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr, hotKeyID.signature == 0x5655_5348, hotKeyID.id == 2 else {
                    return OSStatus(eventNotHandledErr)
                }
                let service = Unmanaged<ShelfService>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    service.handleGlobalShortcut()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &hotKeyHandlerRef
        )

        if status != noErr {
            hotkeyRegistrationFailed = true
            return
        }

        let hotKeyID = EventHotKeyID(signature: 0x5655_5348, id: 2)
        let regStatus = RegisterEventHotKey(
            UInt32(keyCode),
            UInt32(carbonModifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        hotkeyRegistrationFailed = (regStatus != noErr)
    }

    func suspendShortcut() {
        isHotkeySuspended = true
        unregisterHotkey()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.isHotkeySuspended = false
            self?.syncHotkey()
        }
    }

    private func unregisterHotkey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let hotKeyHandlerRef {
            RemoveEventHandler(hotKeyHandlerRef)
            self.hotKeyHandlerRef = nil
        }
    }

    private func configureGestureMonitor() {
        gestureMonitor.isInternalDragActive = { [weak self] in
            self?.isInternalDragActive ?? false
        }
        gestureMonitor.isWindowDragActive = { [weak self] in
            self?.isWindowDragActive ?? false
        }
        gestureMonitor.isExcludedApp = { [weak self] bundleID in
            guard let bundleID, let self else { return false }
            return self.automaticExclusions.contains(bundleID)
        }
        gestureMonitor.onSummonAtCursor = { [weak self] in
            self?.summonAtCursor()
        }
    }

    func acceptNotchDrop(_ pasteboard: NSPasteboard, at point: NSPoint) -> Bool {
        guard AppFeature.shelf.isAvailable, UserDefaults.standard.bool(forKey: DefaultsKey.shelfEnabled),
              !isInternalDragActive, !isWindowDragActive, canAcceptPasteboard(pasteboard) else { return false }
        if NotchSupport.isEnabled() { NotchService.shared.suppressHoverForExternalNotchDrop() }
        let session = createShelf(atCursor: point)
        guard acceptDrop(pasteboard, into: session) else {
            closeShelf(session, clearContents: true)
            return false
        }
        return true
    }

    // MARK: - Shelf Creation, Summoning & Closing

    @discardableResult
    func createShelf(atCursor cursorPoint: NSPoint? = nil, defaultLocation: ShelfDefaultLocation? = nil) -> ShelfSession {
        let defaults = UserDefaults.standard
        let sortRaw = defaults.string(forKey: DefaultsKey.shelfDefaultSortMode) ?? ShelfSortMode.dateAdded.rawValue
        let sortMode = ShelfSortMode(rawValue: sortRaw) ?? .dateAdded
        let keepInSpace = defaults.bool(forKey: DefaultsKey.shelfKeepInOwnSpace)
        let color = nextSessionColor()

        let session = ShelfSession(
            color: color,
            keepInOwnSpace: keepInSpace,
            sortMode: sortMode
        )

        let frame = initialFrame(atCursor: cursorPoint, overrideLocation: defaultLocation)
        let controller = ShelfWindowController(session: session, initialFrame: frame)

        sessions.append(session)
        controllers[session.id] = controller
        observeSession(session)

        controller.show()
        syncPrimaryMirrors()
        return session
    }

    func summonAtCursor() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.shelfEnabled) else { return }
        let point = NSEvent.mouseLocation
        // If there is already an empty floating shelf near the cursor, bring it forward.
        if let existingEmpty = sessions.first(where: { $0.items.isEmpty && $0.dockedEdge == nil }),
           let controller = controllers[existingEmpty.id] {
            let newFrame = initialFrame(atCursor: point, overrideLocation: .cursor)
            controller.panel.setFrame(newFrame, display: true)
            controller.show()
            return
        }
        createShelf(atCursor: point, defaultLocation: .cursor)
    }

    func summon() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.shelfEnabled) else { return }
        if let visible = sessions.last(where: { controllers[$0.id]?.panel.isVisible == true }) {
            controllers[visible.id]?.expandDocked(makeKey: true)
            controllers[visible.id]?.show()
        } else {
            createShelf()
        }
    }

    func toggle() {
        let anyVisible = sessions.contains { controllers[$0.id]?.panel.isVisible == true }
        if anyVisible {
            hideAllWindows()
        } else {
            summon()
        }
    }

    func expandDocked() {
        if let docked = sessions.first(where: { $0.dockedEdge != nil }),
           let controller = controllers[docked.id] {
            controller.show()
            controller.expandDocked(makeKey: true)
        } else {
            summon()
        }
    }

    private func handleGlobalShortcut() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.shelfEnabled) else { return }
        let pb = NSPasteboard(name: .drag)
        let addsFinder = UserDefaults.standard.bool(forKey: DefaultsKey.shelfShortcutAddsFinderSelection)
        if addsFinder {
            let urls = captureFinderSelectionURLs()
            if !urls.isEmpty {
                let target = targetSessionForInboundItems()
                addFiles(urls, to: target)
                return
            }
        }
        if canAcceptPasteboard(pb), NSEvent.pressedMouseButtons != 0 {
            summonAtCursor()
        } else {
            toggle()
        }
    }

    func createShelfFromClipboard() {
        let session = createShelf()
        _ = acceptDrop(NSPasteboard.general, into: session)
    }

    func closeShelf(_ session: ShelfSession, clearContents: Bool) {
        if !clearContents, !session.items.isEmpty {
            recordRecentShelf(from: session)
        }
        if clearContents || UserDefaults.standard.bool(forKey: DefaultsKey.shelfClearOnClose) {
            session.items.removeAll()
        }
        controllers[session.id]?.hide()
        controllers.removeValue(forKey: session.id)
        sessionCancellables.removeValue(forKey: session.id)
        sessions.removeAll { $0.id == session.id }
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func closeAllShelves() {
        for session in sessions {
            if !session.items.isEmpty {
                recordRecentShelf(from: session)
            }
            controllers[session.id]?.hide()
        }
        controllers.removeAll()
        sessionCancellables.removeAll()
        sessions.removeAll()
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func dockAllShelves() {
        let allDocked = !sessions.isEmpty && sessions.allSatisfy { $0.dockedEdge != nil }
        for session in sessions {
            if allDocked {
                controllers[session.id]?.undock()
            } else {
                controllers[session.id]?.dockToNearestEdge()
            }
        }
    }

    func restoreLastClosedShelf(into existingSession: ShelfSession? = nil) {
        guard let record = recentShelves.first else { return }
        recentShelves.removeFirst()
        saveRecentShelves()

        let session = existingSession ?? createShelf()
        session.customName = record.customName
        session.color = record.color

        var restored: [ShelfItem] = []
        for entry in record.entries {
            switch entry.kind {
            case .file:
                var url = URL(fileURLWithPath: entry.pathOrValue)
                if let bookmark = entry.bookmark {
                    var stale = false
                    if let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) {
                        url = resolved
                    }
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    restored.append(makeFileItem(url: url, existingBookmark: entry.bookmark))
                }
            case .text:
                restored.append(makeTextItem(entry.pathOrValue))
            case .link:
                if let url = URL(string: entry.pathOrValue) {
                    restored.append(makeLinkItem(url))
                }
            }
        }
        session.items.append(contentsOf: restored)
        controllers[session.id]?.show()
        syncPrimaryMirrors()
        persistAllShelves()
    }

    private func hideAllWindows() {
        for controller in controllers.values {
            controller.hide()
        }
    }

    // MARK: - Positioning Helpers

    func otherWindowFrames(excluding id: UUID) -> [NSRect] {
        controllers.compactMap { key, controller in
            guard key != id, controller.panel.isVisible else { return nil }
            return controller.panel.frame
        }
    }

    func otherDockedFrames(excluding id: UUID) -> [NSRect] {
        controllers.compactMap { key, controller in
            guard key != id,
                  controller.panel.isVisible,
                  controller.session.dockedEdge != nil,
                  !controller.session.isDockExpanded else { return nil }
            return controller.panel.frame
        }
    }

    func nextFloatingFrame(near origin: NSPoint? = nil) -> NSRect {
        initialFrame(atCursor: origin, overrideLocation: origin == nil ? nil : .cursor)
    }

    private func initialFrame(atCursor cursorPoint: NSPoint?, overrideLocation: ShelfDefaultLocation?) -> NSRect {
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.shelfDefaultLocation) ?? ShelfDefaultLocation.cursor.rawValue
        let location = overrideLocation ?? ShelfDefaultLocation(rawValue: raw) ?? .cursor
        let size = ShelfWindowController.compactSize

        let refPoint = cursorPoint ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(refPoint) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let preferred: NSPoint
        switch location {
        case .cursor:
            preferred = NSPoint(x: refPoint.x - size.width / 2, y: refPoint.y - size.height / 2)
        case .center:
            preferred = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        case .topLeft:
            preferred = NSPoint(x: visible.minX + 20, y: visible.maxY - size.height - 20)
        case .topRight:
            preferred = NSPoint(x: visible.maxX - size.width - 20, y: visible.maxY - size.height - 20)
        case .bottomLeft:
            preferred = NSPoint(x: visible.minX + 20, y: visible.minY + 20)
        case .bottomRight:
            preferred = NSPoint(x: visible.maxX - size.width - 20, y: visible.minY + 20)
        }

        let occupied = controllers.values.filter { $0.panel.isVisible }.map { $0.panel.frame }
        return ShelfSlotDistributor.nearestSlot(in: visible, avoiding: occupied, slotSize: size, preferredOrigin: preferred)
    }

    private func nextSessionColor() -> ShelfColor {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.shelfColorLabelsEnabled) else { return .none }
        let used = Set(sessions.map(\.color))
        return ShelfColor.autoPalette.first(where: { !used.contains($0) }) ?? .blue
    }

    private func targetSessionForInboundItems() -> ShelfSession {
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.shelfInboundBehavior) ?? ShelfInboundBehavior.visibleShelf.rawValue
        let behavior = ShelfInboundBehavior(rawValue: raw) ?? .visibleShelf
        switch behavior {
        case .newShelf:
            return createShelf()
        case .visibleShelf:
            if let visible = sessions.last(where: { controllers[$0.id]?.panel.isVisible == true }) {
                return visible
            }
            return createShelf()
        case .lastActiveShelf:
            if let recent = sessions.max(by: { $0.lastActivatedAt < $1.lastActivatedAt }) {
                controllers[recent.id]?.show()
                return recent
            }
            return createShelf()
        }
    }

    // MARK: - Pasteboard & Drop Acceptance

    // Negotiate a non-destructive operation. Finder can offer links for
    // application bundles. Defer reading the payload until the drop.
    func inboundOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        guard !isWindowDragActive,
              sender.draggingPasteboard.availableType(from: Self.tileDropTypes) != nil else { return [] }
        let mask = sender.draggingSourceOperationMask
        if mask.contains(.copy) { return .copy }
        if mask.contains(.link) { return .link }
        if mask.contains(.generic) { return .generic }
        return []
    }

    func canAcceptPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.availableType(from: [.fileURL]) != nil { return true }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
            return true
        }
        if let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil), !receivers.isEmpty {
            return true
        }
        if pasteboard.canReadObject(forClasses: [NSImage.self, NSString.self], options: nil) {
            return true
        }
        return false
    }

    @discardableResult
    func accept(pasteboard: NSPasteboard) -> Bool {
        let target = targetSessionForInboundItems()
        return acceptDrop(pasteboard, into: target)
    }

    @discardableResult
    func acceptDrop(pasteboard: NSPasteboard) -> Bool {
        let target = sessions.first ?? createShelf()
        return acceptDrop(pasteboard, into: target)
    }

    @discardableResult
    func accept(draggingInfo: NSDraggingInfo) -> Bool {
        acceptDrop(pasteboard: draggingInfo.draggingPasteboard)
    }

    @discardableResult
    func acceptDrop(_ pasteboard: NSPasteboard, into session: ShelfSession) -> Bool {
        var addedAny = false

        // 1. File URLs
        let files = fileURLs(from: pasteboard)
        if !files.isEmpty {
            addFiles(files, to: session)
            addedAny = true
        }

        // 2. File Promises
        if let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
           !receivers.isEmpty {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CFMenuShelfPromises", isDirectory: true)
            let storeDir = Self.temporaryStorageDirectory.appendingPathComponent("Promises", isDirectory: true)
            if let transfer = ShelfFilePromiseTransfer(temporaryDirectory: tempDir, storeDirectory: storeDir, completion: { [weak self, weak session] result in
                guard let self, let session else { return }
                if !result.urls.isEmpty {
                    self.addFiles(result.urls, to: session)
                }
            }) {
                activePromiseTransfers.append(transfer)
                transfer.receive(receivers)
            }
            addedAny = true
        }

        // 3. Web URLs (if no file URLs were found)
        if !addedAny,
           let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            let webURLs = urls.filter { !$0.isFileURL }
            if !webURLs.isEmpty {
                for url in webURLs {
                    appendUniqueItem(makeLinkItem(url), to: session)
                }
                addedAny = true
            }
        }

        // 4. Raw Images
        if !addedAny,
           let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let first = images.first,
           let tiff = first.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            let filename = "Image-\(Int(Date().timeIntervalSince1970)).png"
            let url = Self.temporaryStorageDirectory.appendingPathComponent(filename)
            if (try? png.write(to: url, options: .atomic)) != nil {
                appendUniqueItem(makeFileItem(url: url), to: session)
                addedAny = true
            }
        }

        // 5. Text
        if !addedAny,
           let strings = pasteboard.readObjects(forClasses: [NSString.self], options: nil) as? [String],
           let first = strings.first,
           !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let plain = UserDefaults.standard.bool(forKey: DefaultsKey.shelfConvertTextToPlainText)
            let value = plain ? first.trimmingCharacters(in: .whitespacesAndNewlines) : first
            appendUniqueItem(makeTextItem(value), to: session)
            addedAny = true
        }

        if addedAny {
            addSerial &+= 1
            syncPrimaryMirrors()
            persistAllShelves()
        }
        return addedAny
    }

    @discardableResult
    func addFiles(_ urls: [URL], to targetSession: ShelfSession? = nil) -> Bool {
        let session = targetSession ?? sessions.first ?? createShelf()
        for url in urls {
            appendUniqueItem(makeFileItem(url: url), to: session)
        }
        addSerial &+= 1
        syncPrimaryMirrors()
        persistAllShelves()
        return !urls.isEmpty
    }

    @discardableResult
    func shelveGeneratedFile(_ data: Data, named filename: String) -> UUID? {
        let targetURL = ShelfFileOperations.uniqueOutputURL(named: filename, in: Self.temporaryStorageDirectory)
        do {
            try data.write(to: targetURL, options: .atomic)
        } catch {
            return nil
        }
        let session = targetSessionForInboundItems()
        let item = makeFileItem(url: targetURL)
        appendUniqueItem(item, to: session)
        addSerial &+= 1
        syncPrimaryMirrors()
        persistAllShelves()
        return item.id
    }

    private func appendUniqueItem(_ item: Item, to session: ShelfSession) {
        if let url = item.fileURL {
            let alreadyPresent = session.items.contains { $0.fileURL?.standardizedFileURL == url.standardizedFileURL }
            if alreadyPresent {
                showStatus("Already in shelf", isError: false, on: session)
                return
            }
        }
        session.items.append(item)
        revealTargetID = item.id
    }

    private func showStatus(_ message: String, isError: Bool, on session: ShelfSession) {
        session.statusMessage = message
        session.statusIsError = isError
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak session] in
            if session?.statusMessage == message {
                session?.statusMessage = nil
            }
        }
    }

    // MARK: - Item Creation

    private func makeFileItem(url: URL, existingBookmark: Data? = nil) -> Item {
        let title = url.lastPathComponent
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 128, height: 128)

        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .localizedTypeDescriptionKey])
        let contentType = values?.contentType
        let isImage = contentType?.conforms(to: .image) ?? false
        let fileSize = Int64(values?.fileSize ?? 0)
        let kindDesc = values?.localizedTypeDescription ?? ""

        var finalIcon = icon
        var hasContentThumbnail = false
        if isImage, let img = NSImage(contentsOf: url) {
            finalIcon = img
            hasContentThumbnail = true
        }

        let bookmark = existingBookmark ?? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))

        return Item(
            payload: .file(url),
            title: title,
            icon: finalIcon,
            isImage: isImage,
            hasContentThumbnail: hasContentThumbnail,
            bookmark: bookmark,
            fileSize: fileSize,
            kindDescription: kindDesc
        )
    }

    private func makeTextItem(_ text: String) -> Item {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.count > 36 ? String(trimmed.prefix(36)) + "…" : trimmed
        let icon = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil) ?? NSImage()
        return Item(
            payload: .text(text),
            title: title.isEmpty ? "Text Snippet" : title,
            icon: icon,
            isImage: false,
            fileSize: Int64(text.utf8.count),
            kindDescription: "Text"
        )
    }

    private func makeLinkItem(_ url: URL) -> Item {
        let title = url.host ?? url.absoluteString
        let icon = NSImage(systemSymbolName: "link", accessibilityDescription: nil) ?? NSImage()
        return Item(
            payload: .link(url),
            title: title,
            icon: icon,
            isImage: false,
            kindDescription: "Link"
        )
    }

    // MARK: - Actions & Operations

    func availableActions(for session: ShelfSession) -> [ShelfActionID] {
        let urls = session.activeFileURLs
        let images = ShelfFileOperations.imageURLs(from: urls)
        let pdfs = ShelfFileOperations.pdfURLs(from: urls)

        var list: [ShelfActionID] = []
        if !urls.isEmpty {
            list.append(contentsOf: [.quickLook, .open, .revealInFinder, .copy, .compress])
            list.append(contentsOf: [.airdrop, .mail, .messages])
            if urls.count == 1 { list.append(.rename) }
            if !images.isEmpty {
                list.append(contentsOf: [.compressImage, .stripImageMetadata, .extractTextOCR, .imagesToPDF])
                if images.count >= 2 {
                    list.append(contentsOf: [.stitchImagesHorizontal, .stitchImagesVertical])
                }
                if images.count == 1 {
                    list.append(.setDesktopPicture)
                }
            }
            if pdfs.count >= 2 {
                list.append(.mergePDFs)
            }
            list.append(.moveToTrash)
        } else if !session.items.isEmpty {
            list.append(.copy)
        }
        list.append(.addFromClipboard)
        list.append(contentsOf: [.dockNearest, .dockLeft, .dockRight])
        if !session.items.isEmpty {
            list.append(.clearShelf)
        }
        return list
    }

    func performAction(_ action: ShelfActionID, on session: ShelfSession, isInstantAction: Bool = false) {
        recordRecentAction(action)
        let activeItems = session.activeItemsForAction
        let urls = session.activeFileURLs

        switch action {
        case .quickLook:
            ShelfQuickLookController.shared.preview(urls)

        case .open:
            for url in urls { NSWorkspace.shared.open(url) }

        case .revealInFinder:
            if !urls.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }

        case .copy:
            ShelfFileOperations.copyItemsToPasteboard(activeItems)
            showStatus("Copied to clipboard", isError: false, on: session)

        case .addFromClipboard:
            _ = acceptDrop(NSPasteboard.general, into: session)

        case .clearShelf:
            session.items.removeAll()
            session.selectedItemIDs.removeAll()
            syncPrimaryMirrors()
            persistAllShelves()

        case .dockNearest:
            controllers[session.id]?.dockToNearestEdge()
        case .dockLeft:
            controllers[session.id]?.dock(to: .left)
        case .dockRight:
            controllers[session.id]?.dock(to: .right)

        case .airdrop, .mail, .messages:
            let ok = ShelfFileOperations.performSystemShare(action, urls: urls)
            if !ok {
                showStatus("Could not perform action", isError: true, on: session)
            } else if isInstantAction {
                closeAfterInstantActionIfNeeded(session)
            }

        case .compress:
            runAsyncOperation(on: session, isInstantAction: isInstantAction) {
                let zipURL = try ShelfFileOperations.zipFiles(urls)
                return ([zipURL], "Compressed")
            }

        case .compressImage:
            runAsyncOperation(on: session, isInstantAction: isInstantAction) {
                let out = try ShelfFileOperations.compressImages(urls)
                return (out, out.isEmpty ? "No images" : "Compressed")
            }

        case .stripImageMetadata:
            runAsyncOperation(on: session, isInstantAction: isInstantAction) {
                let out = try ShelfFileOperations.stripImageMetadata(urls)
                return (out, out.isEmpty ? "No images" : "Metadata removed")
            }

        case .extractTextOCR:
            session.isProcessing = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak session] in
                let text = ShelfFileOperations.extractTextOCR(urls)
                DispatchQueue.main.async {
                    guard let self, let session else { return }
                    session.isProcessing = false
                    if text.isEmpty {
                        self.showStatus("No text found", isError: true, on: session)
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        self.showStatus("Text copied to clipboard", isError: false, on: session)
                        if isInstantAction { self.closeAfterInstantActionIfNeeded(session) }
                    }
                }
            }

        case .imagesToPDF:
            runAsyncOperation(on: session, isInstantAction: isInstantAction) {
                if let out = ShelfFileOperations.convertImagesToPDF(urls) {
                    return ([out], "Created PDF")
                }
                return ([], "Failed")
            }

        case .stitchImagesHorizontal:
            runAsyncOperation(on: session, isInstantAction: isInstantAction) {
                if let out = ShelfFileOperations.stitchImages(urls, horizontal: true) {
                    return ([out], "Stitched")
                }
                return ([], "Need 2+ images")
            }

        case .stitchImagesVertical:
            runAsyncOperation(on: session, isInstantAction: isInstantAction) {
                if let out = ShelfFileOperations.stitchImages(urls, horizontal: false) {
                    return ([out], "Stitched")
                }
                return ([], "Need 2+ images")
            }

        case .setDesktopPicture:
            if let first = ShelfFileOperations.imageURLs(from: urls).first,
               ShelfFileOperations.setDesktopPicture(first) {
                showStatus("Desktop updated", isError: false, on: session)
                if isInstantAction { closeAfterInstantActionIfNeeded(session) }
            }

        case .mergePDFs:
            runAsyncOperation(on: session, isInstantAction: isInstantAction) {
                if let out = ShelfFileOperations.mergePDFs(urls) {
                    return ([out], "Merged PDFs")
                }
                return ([], "Need 2+ PDFs")
            }

        case .moveToTrash:
            trashItems(activeItems, from: session)

        case .rename, .batchRename, .resizeImage, .convertImage, .protectPDF:
            session.isDetailOpen = true
        }
    }

    private func runAsyncOperation(
        on session: ShelfSession,
        isInstantAction: Bool,
        work: @escaping () throws -> ([URL], String)
    ) {
        session.isProcessing = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak session] in
            do {
                let (newURLs, label) = try work()
                DispatchQueue.main.async {
                    guard let self, let session else { return }
                    session.isProcessing = false
                    if !newURLs.isEmpty {
                        self.addFiles(newURLs, to: session)
                        self.showStatus(label, isError: false, on: session)
                        if isInstantAction {
                            self.closeAfterInstantActionIfNeeded(session)
                        }
                    } else {
                        self.showStatus(label, isError: true, on: session)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, let session else { return }
                    session.isProcessing = false
                    self.showStatus(error.localizedDescription, isError: true, on: session)
                }
            }
        }
    }

    private func closeAfterInstantActionIfNeeded(_ session: ShelfSession) {
        if UserDefaults.standard.bool(forKey: DefaultsKey.shelfInstantActionCloseAfterSuccess),
           !session.isPinned {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak session] in
                guard let self, let session else { return }
                self.closeShelf(session, clearContents: false)
            }
        }
    }

    func performDoubleClick(on item: ShelfItem, in session: ShelfSession) {
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.shelfDoubleClickAction) ?? ShelfDoubleClickAction.quickLook.rawValue
        let action = ShelfDoubleClickAction(rawValue: raw) ?? .quickLook
        let urls = item.flattenedFileURLs
        guard !urls.isEmpty else { return }
        switch action {
        case .none: break
        case .quickLook: ShelfQuickLookController.shared.preview(urls)
        case .open: urls.forEach { NSWorkspace.shared.open($0) }
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    func renameItem(_ item: ShelfItem, to newName: String, in session: ShelfSession) -> String? {
        guard let url = item.fileURL else { return "File URL missing." }
        let dest = url.deletingLastPathComponent().appendingPathComponent(newName)
        if FileManager.default.fileExists(atPath: dest.path) {
            return "A file with this name already exists."
        }
        do {
            try FileManager.default.moveItem(at: url, to: dest)
            if let idx = session.items.firstIndex(where: { $0.id == item.id }) {
                session.items[idx] = makeFileItem(url: dest)
                syncPrimaryMirrors()
                persistAllShelves()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func moveItemsToNewShelf(_ items: [ShelfItem], from source: ShelfSession) {
        let newSession = createShelf()
        newSession.items.append(contentsOf: items)
        removeItems(items, from: source)
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func copyItemsToNewShelf(_ items: [ShelfItem]) {
        let newSession = createShelf()
        newSession.items.append(contentsOf: items)
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func removeItems(_ items: [ShelfItem], from session: ShelfSession) {
        let ids = Set(items.map(\.id))
        session.items.removeAll { ids.contains($0.id) }
        session.selectedItemIDs.subtract(ids)
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func trashItems(_ items: [ShelfItem], from session: ShelfSession) {
        for item in items {
            if let url = item.fileURL {
                try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        }
        removeItems(items, from: session)
    }

    // MARK: - Outbound Dragging

    func makeNSDraggingItems(for items: [ShelfItem], anchorPoint: NSPoint) -> [NSDraggingItem] {
        items.enumerated().map { idx, item in
            let writer = pasteboardWriter(for: item)
            let draggingItem = NSDraggingItem(pasteboardWriter: writer)
            let offset = CGFloat(idx) * 3
            let frame = NSRect(x: anchorPoint.x - 28 + offset, y: anchorPoint.y - 28 - offset, width: 56, height: 56)
            draggingItem.setDraggingFrame(frame, contents: item.icon)
            return draggingItem
        }
    }

    func beginOutboundDrag(session: ShelfSession, items: [ShelfItem]) {
        activeOutboundSession = session
        activeOutboundItems = items
        isInternalDragActive = true
    }

    func finishOutboundDrag(operation: NSDragOperation) {
        defer {
            activeOutboundSession = nil
            activeOutboundItems = []
            isInternalDragActive = false
        }
        guard operation != [], let session = activeOutboundSession else { return }

        let removeAfter = UserDefaults.standard.bool(forKey: DefaultsKey.shelfRemoveAfterDrop)
        if removeAfter {
            let ids = Set(activeOutboundItems.map(\.id))
            session.items.removeAll { ids.contains($0.id) }
            session.selectedItemIDs.subtract(ids)
        }

        let behaviorRaw = UserDefaults.standard.string(forKey: DefaultsKey.shelfOutboundDragBehavior) ?? ShelfOutboundDragBehavior.automatic.rawValue
        let behavior = ShelfOutboundDragBehavior(rawValue: behaviorRaw) ?? .automatic

        let shouldClose: Bool
        switch behavior {
        case .alwaysClose:
            shouldClose = !session.isPinned
        case .neverClose:
            shouldClose = false
        case .automatic:
            shouldClose = !session.isPinned && (operation == .move || session.items.isEmpty)
        }

        if shouldClose {
            closeShelf(session, clearContents: false)
        } else {
            syncPrimaryMirrors()
            persistAllShelves()
        }
    }

    // MARK: - Compatibility Facade for Screenshot, MenuPanel & ShelfTilesView

    func removeItem(_ item: Item) {
        removeItem(item.id)
    }

    func removeItem(_ id: UUID) {
        for session in sessions {
            session.items.removeAll { $0.id == id }
            session.selectedItemIDs.remove(id)
        }
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func removeItems(_ ids: [UUID]) {
        let idSet = Set(ids)
        for session in sessions {
            session.items.removeAll { idSet.contains($0.id) }
            session.selectedItemIDs.subtract(idSet)
        }
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func clear() {
        sessions.first?.items.removeAll()
        sessions.first?.selectedItemIDs.removeAll()
        syncPrimaryMirrors()
        persistAllShelves()
    }

    func fileURLs(from targetItems: [Item]) -> [URL] {
        targetItems.flatMap { $0.flattenedFileURLs }
    }

    func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls
        }
        return pasteboard.pasteboardItems?.compactMap { item in
            guard let raw = item.string(forType: .fileURL), let url = URL(string: raw), url.isFileURL else { return nil }
            return url
        } ?? []
    }

    func resolveActionFiles(_ presentation: ShelfActionPresentation, from origin: ShelfActionOrigin, completion: @escaping ([URL]) -> Void) {
        let sourceItems = selection.isEmpty ? items : items.filter { selection.contains($0.id) }
        completion(fileURLs(from: sourceItems))
    }

    func resolveTileMenu(startingAt item: Item, from origin: ShelfActionOrigin, event: NSEvent, present: @escaping ([URL], [ShelfMenuApplication], NSEvent) -> Void) {
        let urls = item.flattenedFileURLs
        let apps = ShelfFileOperations.openWithApplications(for: urls)
        present(urls, apps, event)
    }

    func toggleItemPin(_ id: UUID) {
        if pinnedIDs.contains(id) {
            pinnedIDs.remove(id)
        } else {
            pinnedIDs.insert(id)
        }
    }

    func toggleSelection(_ id: UUID) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    func extendSelection(to id: UUID) {
        selection.insert(id)
    }

    func selectAllVisibleItems() {
        selection = Set(items.map(\.id))
    }

    func clearSelection() {
        selection.removeAll()
    }

    func toggleBatchExpansion(_ id: UUID) {
        if expandedBatches.contains(id) {
            expandedBatches.remove(id)
        } else {
            expandedBatches.insert(id)
        }
    }

    func dragItemsForTile(_ item: Item) -> [Item] {
        dragItemsForTile(item.id)
    }

    func dragItemsForTile(_ id: UUID) -> [Item] {
        if selection.contains(id) {
            let selected = items.filter { selection.contains($0.id) }
            if !selected.isEmpty { return selected }
        }
        if let match = items.first(where: { $0.id == id }) {
            return [match]
        }
        return []
    }

    func prepareDrag(_ dragItems: [Item], completion: @escaping (PreparedDrag) -> Void) -> DispatchWorkItem {
        let living = dragItems.filter { item in
            if let url = item.fileURL {
                return FileManager.default.fileExists(atPath: url.path)
            }
            return true
        }
        let work = DispatchWorkItem {
            completion(PreparedDrag(living: living, containsPackageContent: false))
        }
        DispatchQueue.main.async(execute: work)
        return work
    }

    func finishPreparingDrag(_ prepared: PreparedDrag) {}

    func pasteboardWriter(for item: Item) -> any NSPasteboardWriting {
        switch item.payload {
        case let .file(url): return url as NSURL
        case let .link(url): return url as NSURL
        case let .text(text): return text as NSString
        case let .batch(children):
            if let first = children.first?.fileURL { return first as NSURL }
            return item.title as NSString
        }
    }

    func beginInternalDrag(items: [Item], from source: NSWindow?, containsPackageContent: Bool) {
        internalDraggedIDs = items.map(\.id)
        isInternalDragActive = true
    }

    func completeInternalDrag(dropAccepted: Bool) {
        if dropAccepted, UserDefaults.standard.bool(forKey: DefaultsKey.shelfRemoveAfterDrop) {
            removeItems(internalDraggedIDs)
        }
        internalDraggedIDs.removeAll()
        isInternalDragActive = false
    }

    func absorbOwnDrag() {
        isInternalDragActive = false
    }

    func sourceOperationMask(for context: NSDraggingContext) -> NSDragOperation {
        if UserDefaults.standard.bool(forKey: DefaultsKey.shelfAlwaysCopyOnDrag) {
            return .copy
        }
        return context == .outsideApplication ? [.copy, .move] : [.copy, .move]
    }

    func canMergePasteboard(_ pasteboard: NSPasteboard, into targetID: UUID) -> Bool {
        !isInternalDragActive && canAcceptPasteboard(pasteboard)
    }

    func merge(draggingInfo: NSDraggingInfo, into targetID: UUID) -> Bool {
        accept(draggingInfo: draggingInfo)
    }

    func beginInteraction() {}
    func endInteraction() {}
    func noteInteraction() {}
    func setDropTargeted(_ targeted: Bool) {}

    // MARK: - Automatic Exclusions

    func addAutomaticExclusion(_ bundleID: String) {
        guard !automaticExclusions.contains(bundleID) else { return }
        automaticExclusions.append(bundleID)
        UserDefaults.standard.set(automaticExclusions, forKey: DefaultsKey.shelfAutomaticExclusions)
    }

    func removeAutomaticExclusion(_ bundleID: String) {
        automaticExclusions.removeAll { $0 == bundleID }
        UserDefaults.standard.set(automaticExclusions, forKey: DefaultsKey.shelfAutomaticExclusions)
    }

    // MARK: - Storage Management

    func temporaryDataSize() -> Int64 {
        directorySize(at: Self.temporaryStorageDirectory)
    }

    func actionsOutputSize() -> Int64 {
        directorySize(at: ShelfFileOperations.actionsOutputDirectory)
    }

    func clearTemporaryData() {
        clearDirectory(at: Self.temporaryStorageDirectory)
    }

    func clearActionsOutput() {
        clearDirectory(at: ShelfFileOperations.actionsOutputDirectory)
    }

    func revealTemporaryData() {
        NSWorkspace.shared.activateFileViewerSelecting([Self.temporaryStorageDirectory])
    }

    func revealActionsOutput() {
        NSWorkspace.shared.activateFileViewerSelecting([ShelfFileOperations.actionsOutputDirectory])
    }

    private func directorySize(at url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            total += Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    private func clearDirectory(at url: URL) {
        guard let contents = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return }
        for item in contents {
            try? FileManager.default.removeItem(at: item)
        }
    }

    // MARK: - Persistence & Observation

    private func observeSession(_ session: ShelfSession) {
        sessionCancellables[session.id] = session.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncPrimaryMirrors()
                self?.persistAllShelves()
            }
    }

    private func syncPrimaryMirrors() {
        let primaryItems = sessions.first?.items ?? []
        if primaryItems.count != items.count || !zip(primaryItems, items).allSatisfy({ $0.hasSameContent(as: $1) }) {
            items = primaryItems
            contentRevision &+= 1
        }
    }

    private func recordRecentAction(_ action: ShelfActionID) {
        recentActionIDs.removeAll { $0 == action }
        recentActionIDs.insert(action, at: 0)
        if recentActionIDs.count > 5 {
            recentActionIDs = Array(recentActionIDs.prefix(5))
        }
        UserDefaults.standard.set(recentActionIDs.map(\.rawValue), forKey: DefaultsKey.shelfRecentActionIDs)
    }

    private func recordRecentShelf(from session: ShelfSession) {
        let entries: [RecentShelfRecord.Entry] = session.items.compactMap { item in
            switch item.payload {
            case let .file(url):
                return .init(kind: .file, title: item.title, pathOrValue: url.path, bookmark: item.bookmark)
            case let .text(text):
                return .init(kind: .text, title: item.title, pathOrValue: text, bookmark: nil)
            case let .link(url):
                return .init(kind: .link, title: item.title, pathOrValue: url.absoluteString, bookmark: nil)
            case .batch:
                return nil
            }
        }
        guard !entries.isEmpty else { return }
        let record = RecentShelfRecord(
            id: UUID(),
            title: session.displayTitle,
            customName: session.customName,
            color: session.color,
            closedAt: Date(),
            entries: entries
        )
        recentShelves.insert(record, at: 0)
        if recentShelves.count > maxRecentShelves {
            recentShelves = Array(recentShelves.prefix(maxRecentShelves))
        }
        saveRecentShelves()
    }

    private func loadPreferencesAndState() {
        let defaults = UserDefaults.standard
        automaticExclusions = defaults.stringArray(forKey: DefaultsKey.shelfAutomaticExclusions) ?? []

        if let rawActions = defaults.stringArray(forKey: DefaultsKey.shelfRecentActionIDs) {
            recentActionIDs = rawActions.compactMap { ShelfActionID(rawValue: $0) }
        }

        if let data = defaults.data(forKey: DefaultsKey.shelfRecentShelves),
           let decoded = try? JSONDecoder().decode([RecentShelfRecord].self, from: data) {
            recentShelves = decoded
        }

        if let data = defaults.data(forKey: DefaultsKey.shelfItems),
           let entries = try? JSONDecoder().decode([RecentShelfRecord.Entry].self, from: data),
           !entries.isEmpty {
            let session = ShelfSession(color: .blue)
            for entry in entries {
                switch entry.kind {
                case .file:
                    let url = URL(fileURLWithPath: entry.pathOrValue)
                    if FileManager.default.fileExists(atPath: url.path) {
                        session.items.append(makeFileItem(url: url, existingBookmark: entry.bookmark))
                    }
                case .text:
                    session.items.append(makeTextItem(entry.pathOrValue))
                case .link:
                    if let url = URL(string: entry.pathOrValue) {
                        session.items.append(makeLinkItem(url))
                    }
                }
            }
            if !session.items.isEmpty {
                sessions.append(session)
                observeSession(session)
                syncPrimaryMirrors()
            }
        }
    }

    private func persistAllShelves() {
        let entries: [RecentShelfRecord.Entry] = sessions.flatMap { session in
            session.items.compactMap { item in
                switch item.payload {
                case let .file(url):
                    return RecentShelfRecord.Entry(kind: .file, title: item.title, pathOrValue: url.path, bookmark: item.bookmark)
                case let .text(text):
                    return RecentShelfRecord.Entry(kind: .text, title: item.title, pathOrValue: text, bookmark: nil)
                case let .link(url):
                    return RecentShelfRecord.Entry(kind: .link, title: item.title, pathOrValue: url.absoluteString, bookmark: nil)
                case .batch:
                    return nil
                }
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.shelfItems)
        }
    }

    private func saveRecentShelves() {
        if let data = try? JSONEncoder().encode(recentShelves) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.shelfRecentShelves)
        }
    }

    private func captureFinderSelectionURLs() -> [URL] {
        let scriptSource = """
        tell application "Finder"
            set theItems to selection
            set paths to {}
            repeat with anItem in theItems
                set end of paths to POSIX path of (anItem as alias)
            end repeat
            return paths
        end tell
        """
        guard let script = NSAppleScript(source: scriptSource) else { return [] }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        guard errorDict == nil, descriptor.numberOfItems > 0 else { return [] }
        var urls: [URL] = []
        for idx in 1...descriptor.numberOfItems {
            if let path = descriptor.atIndex(idx)?.stringValue {
                urls.append(URL(fileURLWithPath: path))
            }
        }
        return urls
    }
}
