// SPDX-License-Identifier: PolyForm-Strict-1.0.0
// Copyright (c) 2026 ClankerFarm

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shelf Enums & Configuration

enum ShelfColor: String, CaseIterable, Codable, Identifiable {
    case none
    case blue
    case purple
    case pink
    case red
    case orange
    case yellow
    case green
    case gray

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "Default"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .pink: return "Pink"
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .gray: return "Gray"
        }
    }

    var nsColor: NSColor? {
        switch self {
        case .none: return nil
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .gray: return .systemGray
        }
    }

    var swiftUIColor: Color {
        guard let nsColor else { return .clear }
        return Color(nsColor: nsColor)
    }

    static var autoPalette: [ShelfColor] {
        [.blue, .purple, .pink, .orange, .green, .red, .yellow, .gray]
    }
}

enum ShelfSortMode: String, CaseIterable, Codable, Identifiable {
    case dateAdded
    case nameAscending
    case nameDescending
    case kind
    case sizeDescending

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dateAdded: return "Date Added"
        case .nameAscending: return "Name (A-Z)"
        case .nameDescending: return "Name (Z-A)"
        case .kind: return "Kind"
        case .sizeDescending: return "Size (Largest First)"
        }
    }
}

enum ShelfDockEdge: String, Codable {
    case left
    case right
}

enum ShelfDockPlacement: String {
    case menuBar = "menuBar"
    case topCenter = "topCenter"
}

enum ShelfShakeSensitivity: String, CaseIterable, Identifiable {
    case normal
    case high
    case highest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: return "Default Sensitivity"
        case .high: return "High Sensitivity"
        case .highest: return "Highest Sensitivity"
        }
    }

    var requiredReversals: Int {
        switch self {
        case .normal: return 4
        case .high: return 3
        case .highest: return 3
        }
    }

    var minimumSegmentDistance: CGFloat {
        switch self {
        case .normal: return 22
        case .high: return 15
        case .highest: return 10
        }
    }

    var windowDuration: TimeInterval {
        switch self {
        case .normal: return 0.50
        case .high: return 0.55
        case .highest: return 0.60
        }
    }
}

enum ShelfModifierTrigger: String, CaseIterable, Identifiable {
    case command
    case control
    case shift

    var id: String { rawValue }

    var title: String {
        switch self {
        case .command: return "Using ⌘ Command key"
        case .control: return "Using ⌃ Control key"
        case .shift: return "Using ⇧ Shift key"
        }
    }

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .command: return .command
        case .control: return .control
        case .shift: return .shift
        }
    }
}

enum ShelfNotchHighlightMode: String, CaseIterable, Identifiable {
    case always
    case hover
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .always: return "Always Highlight While Dragging"
        case .hover: return "Highlight When Hovering Over Notch"
        case .never: return "No Highlighting"
        }
    }
}

enum ShelfDefaultLocation: String, CaseIterable, Identifiable {
    case cursor
    case center
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cursor: return "Near Cursor"
        case .center: return "Center"
        case .topLeft: return "Top Left Corner"
        case .topRight: return "Top Right Corner"
        case .bottomLeft: return "Bottom Left Corner"
        case .bottomRight: return "Bottom Right Corner"
        }
    }
}

enum ShelfOutboundDragBehavior: String, CaseIterable, Identifiable {
    case automatic
    case alwaysClose
    case neverClose

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Only when items are moved"
        case .alwaysClose: return "Always"
        case .neverClose: return "Never (when possible)"
        }
    }
}

enum ShelfDoubleClickAction: String, CaseIterable, Identifiable {
    case none
    case quickLook
    case open
    case reveal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "No Action"
        case .quickLook: return "Quick Look"
        case .open: return "Open Files"
        case .reveal: return "Reveal in Finder"
        }
    }
}

enum ShelfDoubleClickEdgeAction: String, CaseIterable, Identifiable {
    case dock
    case retract
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dock: return "Dock Shelf"
        case .retract: return "Retract Shelf"
        case .none: return "No Action"
        }
    }
}

enum ShelfInboundBehavior: String, CaseIterable, Identifiable {
    case newShelf
    case visibleShelf
    case lastActiveShelf

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newShelf: return "Show in New Shelf"
        case .visibleShelf: return "Add to Visible Shelf"
        case .lastActiveShelf: return "Add to Last Active Shelf"
        }
    }
}

enum ShelfDisplayMode: String, Codable {
    case grid
    case list
}

// MARK: - Shelf Item

struct ShelfItem: Identifiable, Equatable {
    let id: UUID
    indirect enum Payload: Equatable {
        case file(URL)
        case text(String)
        case link(URL)
        case batch([ShelfItem])
    }

    let payload: Payload
    let title: String
    let icon: NSImage
    let isImage: Bool
    let hasContentThumbnail: Bool
    let bookmark: Data?
    let addedAt: Date
    let fileSize: Int64
    let kindDescription: String

    init(
        id: UUID = UUID(),
        payload: Payload,
        title: String,
        icon: NSImage,
        isImage: Bool,
        hasContentThumbnail: Bool = false,
        bookmark: Data? = nil,
        addedAt: Date = Date(),
        fileSize: Int64 = 0,
        kindDescription: String = ""
    ) {
        self.id = id
        self.payload = payload
        self.title = title
        self.icon = icon
        self.isImage = isImage
        self.hasContentThumbnail = hasContentThumbnail
        self.bookmark = bookmark
        self.addedAt = addedAt
        self.fileSize = fileSize
        self.kindDescription = kindDescription
    }

    static func == (lhs: ShelfItem, rhs: ShelfItem) -> Bool { lhs.id == rhs.id }

    func hasSameContent(as other: ShelfItem, ignoringThumbnails: Bool = false) -> Bool {
        guard id == other.id, title == other.title, isImage == other.isImage,
              ignoringThumbnails || (hasContentThumbnail == other.hasContentThumbnail && icon === other.icon)
        else { return false }
        switch (payload, other.payload) {
        case let (.file(l), .file(r)): return l == r
        case let (.text(l), .text(r)): return l == r
        case let (.link(l), .link(r)): return l == r
        case let (.batch(l), .batch(r)):
            return l.count == r.count && zip(l, r).allSatisfy {
                $0.hasSameContent(as: $1, ignoringThumbnails: ignoringThumbnails)
            }
        default: return false
        }
    }

    var fileURL: URL? {
        if case let .file(url) = payload { return url }
        return nil
    }

    var isBatch: Bool {
        if case .batch = payload { return true }
        return false
    }

    var batchItems: [ShelfItem] {
        if case let .batch(items) = payload { return items }
        return []
    }

    var leafCount: Int {
        switch payload {
        case .file, .text, .link: return 1
        case let .batch(items): return items.reduce(0) { $0 + $1.leafCount }
        }
    }

    var holdsFile: Bool {
        switch payload {
        case .file: return true
        case .text, .link: return false
        case let .batch(items): return items.contains(where: \.holdsFile)
        }
    }

    var tooltipLeafKinds: [ShelfTooltipLeafKind] {
        switch payload {
        case .file: return [isImage ? .image : .file]
        case .text: return [.note]
        case .link: return [.link]
        case let .batch(items): return items.flatMap { $0.tooltipLeafKinds }
        }
    }

    var flattenedFileURLs: [URL] {
        switch payload {
        case let .file(url): return [url]
        case .text, .link: return []
        case let .batch(items): return items.flatMap { $0.flattenedFileURLs }
        }
    }
}

// MARK: - Shelf Session

final class ShelfSession: ObservableObject, Identifiable {
    let id: UUID
    let createdAt: Date

    @Published var items: [ShelfItem] = []
    @Published var selectedItemIDs: Set<UUID> = []
    @Published var customName: String?
    @Published var color: ShelfColor
    @Published var alwaysShowIndicator: Bool
    @Published var isPinned: Bool
    @Published var keepInOwnSpace: Bool
    @Published var sortMode: ShelfSortMode
    @Published var displayMode: ShelfDisplayMode
    @Published var dockedEdge: ShelfDockEdge?
    @Published var isDockExpanded: Bool = false
    @Published var isRetracted: Bool = false
    @Published var isDetailOpen: Bool = false
    @Published var isCommandBarOpen: Bool = false
    @Published var isCustomizeOpen: Bool = false
    @Published var isDropTargeted: Bool = false
    @Published var isHovered: Bool = false
    @Published var isOptionHeld: Bool = false
    @Published var isProcessing: Bool = false
    @Published var statusMessage: String?
    @Published var statusIsError: Bool = false
    @Published var hasDroppedOnce: Bool = false
    @Published var lastActivatedAt: Date = Date()

    init(
        id: UUID = UUID(),
        items: [ShelfItem] = [],
        customName: String? = nil,
        color: ShelfColor = .none,
        alwaysShowIndicator: Bool = false,
        isPinned: Bool = false,
        keepInOwnSpace: Bool = false,
        sortMode: ShelfSortMode = .dateAdded,
        displayMode: ShelfDisplayMode = .grid,
        dockedEdge: ShelfDockEdge? = nil
    ) {
        self.id = id
        self.createdAt = Date()
        self.items = items
        self.customName = customName
        self.color = color
        self.alwaysShowIndicator = alwaysShowIndicator
        self.isPinned = isPinned
        self.keepInOwnSpace = keepInOwnSpace
        self.sortMode = sortMode
        self.displayMode = displayMode
        self.dockedEdge = dockedEdge
    }

    var sortedItems: [ShelfItem] {
        switch sortMode {
        case .dateAdded:
            return items
        case .nameAscending:
            return items.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .nameDescending:
            return items.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedDescending
            }
        case .kind:
            return items.sorted {
                let l = $0.kindDescription.isEmpty ? $0.title : $0.kindDescription
                let r = $1.kindDescription.isEmpty ? $1.title : $1.kindDescription
                let cmp = l.localizedStandardCompare(r)
                return cmp == .orderedSame
                    ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                    : cmp == .orderedAscending
            }
        case .sizeDescending:
            return items.sorted { $0.fileSize > $1.fileSize }
        }
    }

    var activeItemsForAction: [ShelfItem] {
        if isDetailOpen, !selectedItemIDs.isEmpty {
            let selected = sortedItems.filter { selectedItemIDs.contains($0.id) }
            if !selected.isEmpty { return selected }
        }
        return sortedItems
    }

    var allFileURLs: [URL] {
        items.flatMap { $0.flattenedFileURLs }
    }

    var activeFileURLs: [URL] {
        activeItemsForAction.flatMap { $0.flattenedFileURLs }
    }

    var displayTitle: String {
        if let customName, !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return customName
        }
        guard !items.isEmpty else { return "Empty shelf" }
        if items.count == 1, let first = items.first {
            return first.title
        }
        return Self.smartGroupedTitle(for: items)
    }

    var totalSizeText: String? {
        let total = items.reduce(Int64(0)) { $0 + $1.fileSize }
        guard total > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    var subtitleText: String {
        let count = items.count
        if count == 0 { return "" }
        if let size = totalSizeText {
            return "\(count) \(count == 1 ? "item" : "items") · \(size)"
        }
        return "\(count) \(count == 1 ? "item" : "items")"
    }

    private static func smartGroupedTitle(for items: [ShelfItem]) -> String {
        var imageCount = 0
        var pdfCount = 0
        var folderCount = 0
        var videoCount = 0
        var audioCount = 0
        var textCount = 0
        var linkCount = 0

        for item in items {
            switch item.payload {
            case .text:
                textCount += 1
            case .link:
                linkCount += 1
            case .batch:
                break
            case let .file(url):
                if item.isImage {
                    imageCount += 1
                } else if url.hasDirectoryPath {
                    folderCount += 1
                } else if let utType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
                    if utType.conforms(to: .pdf) {
                        pdfCount += 1
                    } else if utType.conforms(to: .movie) || utType.conforms(to: .video) {
                        videoCount += 1
                    } else if utType.conforms(to: .audio) {
                        audioCount += 1
                    }
                }
            }
        }

        let total = items.count
        if imageCount == total { return "\(total) Images" }
        if pdfCount == total { return "\(total) PDFs" }
        if folderCount == total { return "\(total) Folders" }
        if videoCount == total { return "\(total) Videos" }
        if audioCount == total { return "\(total) Audio Files" }
        if textCount == total { return "\(total) Notes" }
        if linkCount == total { return "\(total) Links" }
        return "\(total) Files"
    }
}

// MARK: - Recent Shelf Persistence

struct RecentShelfRecord: Codable, Identifiable, Equatable {
    struct Entry: Codable, Equatable {
        enum Kind: String, Codable {
            case file
            case text
            case link
        }
        let kind: Kind
        let title: String
        let pathOrValue: String
        let bookmark: Data?
    }

    let id: UUID
    let title: String
    let customName: String?
    let color: ShelfColor
    let closedAt: Date
    let entries: [Entry]
}

// MARK: - Stack Visual Layout & Slot Distribution

enum ShelfStackLayout {
    /// Rotation angles (in degrees) for fanned cards in the compact stack.
    static func angles(numberOfItems count: Int) -> [Double] {
        switch min(max(count, 0), 4) {
        case 0: return []
        case 1: return [0]
        case 2: return [-5, 3]
        case 3: return [-8, 0, 7]
        default: return [-10, -3, 4, 9]
        }
    }

    static func opacities(forNumberOfItems count: Int) -> [Double] {
        switch min(max(count, 0), 4) {
        case 0: return []
        case 1: return [1.0]
        case 2: return [0.85, 1.0]
        case 3: return [0.65, 0.85, 1.0]
        default: return [0.50, 0.68, 0.85, 1.0]
        }
    }

    static func offsets(forNumberOfItems count: Int) -> [CGSize] {
        switch min(max(count, 0), 4) {
        case 0: return []
        case 1: return [.zero]
        case 2: return [CGSize(width: -5, height: 2), CGSize(width: 4, height: -2)]
        case 3: return [CGSize(width: -8, height: 3), CGSize(width: 0, height: 1), CGSize(width: 7, height: -2)]
        default: return [CGSize(width: -10, height: 4), CGSize(width: -3, height: 2), CGSize(width: 4, height: 0), CGSize(width: 9, height: -3)]
        }
    }
}

enum ShelfSlotDistributor {
    enum Anchor {
        case topLeft
        case topRight
        case bottomLeft
        case bottomRight
        case center
    }

    static func nearestSlot(
        in bounds: NSRect,
        avoiding occupied: [NSRect],
        slotSize: NSSize,
        padding: CGFloat = 14,
        preferredOrigin: NSPoint? = nil
    ) -> NSRect {
        let clampedOrigin: (NSPoint) -> NSRect = { pt in
            let x = min(max(pt.x, bounds.minX + padding), max(bounds.minX + padding, bounds.maxX - slotSize.width - padding))
            let y = min(max(pt.y, bounds.minY + padding), max(bounds.minY + padding, bounds.maxY - slotSize.height - padding))
            return NSRect(origin: NSPoint(x: x, y: y), size: slotSize)
        }

        if let preferredOrigin {
            let candidate = clampedOrigin(preferredOrigin)
            if !occupied.contains(where: { $0.insetBy(dx: -6, dy: -6).intersects(candidate) }) {
                return candidate
            }
        }

        let stepX = slotSize.width + padding
        let stepY = slotSize.height + padding
        var candidates: [NSRect] = []
        var y = bounds.maxY - padding - slotSize.height
        while y >= bounds.minY + padding - 1 {
            var x = bounds.minX + padding
            while x <= bounds.maxX - padding - slotSize.width + 1 {
                candidates.append(NSRect(origin: NSPoint(x: x, y: y), size: slotSize))
                x += stepX
            }
            y -= stepY
        }

        let free = candidates.filter { rect in
            !occupied.contains(where: { $0.insetBy(dx: -4, dy: -4).intersects(rect) })
        }

        if let preferredOrigin, !free.isEmpty {
            return free.min(by: {
                hypot($0.midX - preferredOrigin.x, $0.midY - preferredOrigin.y) <
                hypot($1.midX - preferredOrigin.x, $1.midY - preferredOrigin.y)
            }) ?? clampedOrigin(preferredOrigin)
        }

        return free.first ?? clampedOrigin(preferredOrigin ?? NSPoint(x: bounds.midX - slotSize.width / 2, y: bounds.midY - slotSize.height / 2))
    }

    static func dockedTabFrame(
        on edge: ShelfDockEdge,
        in visibleFrame: NSRect,
        avoiding occupied: [NSRect],
        tabSize: NSSize = NSSize(width: 16, height: 120)
    ) -> NSRect {
        let x: CGFloat = (edge == .left) ? visibleFrame.minX : (visibleFrame.maxX - tabSize.width)
        let centerY = visibleFrame.midY - tabSize.height / 2
        let offsets: [CGFloat] = [0, 136, -136, 272, -272, 408, -408]
        for offset in offsets {
            let y = min(max(centerY + offset, visibleFrame.minY + 24), visibleFrame.maxY - tabSize.height - 24)
            let candidate = NSRect(origin: NSPoint(x: x, y: y), size: tabSize)
            if !occupied.contains(where: { $0.intersects(candidate) }) {
                return candidate
            }
        }
        return NSRect(origin: NSPoint(x: x, y: centerY), size: tabSize)
    }
}

// MARK: - Compatibility Types for Notch & Shared Views

protocol ShelfPresentationWindow: AnyObject {
    var shelfPresentationID: UUID { get }
}

struct ShelfActionOrigin {
    let windowID: UUID?
    let screenPoint: NSPoint

    init?(_ view: NSView?) {
        guard let view, let window = view.window else { return nil }
        self.windowID = (window as? ShelfPresentationWindow)?.shelfPresentationID
        let rect = view.convert(view.bounds, to: nil)
        let screenRect = window.convertToScreen(rect)
        self.screenPoint = NSPoint(x: screenRect.midX, y: screenRect.midY)
    }
}

enum ShelfActionPresentation {
    case mediaTools
    case shareSheet
}

struct ShelfMenuApplication: Identifiable {
    let url: URL
    let name: String
    let icon: NSImage
    var id: URL { url }
}

enum ShelfTooltipLeafKind {
    case file
    case image
    case note
    case link
}

enum ShelfRevealSupport {
    static func shouldReveal(serial: Int, lastHonored: Int?) -> Bool {
        guard let lastHonored else { return true }
        return serial > lastHonored
    }
}

enum ShelfTilePresentation {
    static func isStillOnScreen(view: NSView, in window: NSWindow) -> Bool {
        view.window === window && window.isVisible
    }
}

struct ShelfTooltipStrings {
    let itemsFormat: String
    let itemsFew: String
    let imageSingular: String
    let imageFew: String
    let imagePlural: String
    let fileSingular: String
    let fileFew: String
    let filePlural: String
    let noteSingular: String
    let noteFew: String
    let notePlural: String
    let linkSingular: String
    let linkFew: String
    let linkPlural: String
    let agreement: Any
}

enum ShelfTileLayout {
    static func columnCount(contentWidth: CGFloat, tileWidth: CGFloat, spacing: CGFloat, inset: CGFloat) -> Int {
        let usable = max(0, contentWidth - inset * 2)
        return max(1, Int(floor((usable + spacing) / (tileWidth + spacing))))
    }

    static func rowCount(contentHeight: CGFloat, tileHeight: CGFloat, spacing: CGFloat, inset: CGFloat) -> Int {
        let usable = max(0, contentHeight - inset * 2)
        return max(1, Int(floor((usable + spacing) / (tileHeight + spacing))))
    }

    static func tileFrame(index: Int, columns: Int, tileSize: NSSize, spacing: CGFloat, inset: CGFloat) -> NSRect {
        let col = index % max(1, columns)
        let row = index / max(1, columns)
        let x = inset + CGFloat(col) * (tileSize.width + spacing)
        let y = inset + CGFloat(row) * (tileSize.height + spacing)
        return NSRect(origin: NSPoint(x: x, y: y), size: tileSize)
    }

    static func sidewaysTileFrame(index: Int, rows: Int, tileSize: NSSize, spacing: CGFloat, inset: CGFloat) -> NSRect {
        let safeRows = max(1, rows)
        let col = index / safeRows
        let row = index % safeRows
        let x = inset + CGFloat(col) * (tileSize.width + spacing)
        let y = inset + CGFloat(row) * (tileSize.height + spacing)
        return NSRect(origin: NSPoint(x: x, y: y), size: tileSize)
    }

    static func sidewaysDocumentSize(itemCount: Int, rows: Int, visibleSize: CGSize, tileSize: NSSize, spacing: CGFloat, inset: CGFloat) -> NSSize {
        let safeRows = max(1, rows)
        let cols = max(1, Int(ceil(Double(itemCount) / Double(safeRows))))
        let width = max(visibleSize.width, inset * 2 + CGFloat(cols) * tileSize.width + CGFloat(max(0, cols - 1)) * spacing)
        let height = inset * 2 + CGFloat(safeRows) * tileSize.height + CGFloat(max(0, safeRows - 1)) * spacing
        return NSSize(width: width, height: height)
    }
}

enum ShelfInteractionSupport {
    private static let editableImageTypes: [UTType] = [.png, .jpeg, .tiff, .heic, .bmp, .gif, .webP]

    static func editableImage(in urls: [URL]) -> URL? {
        guard urls.count == 1, let url = urls.first, !url.hasDirectoryPath else { return nil }
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return nil }
        return editableImageTypes.contains(where: { type.conforms(to: $0) }) ? url : nil
    }
}

enum ShelfTooltipSupport {
    struct PileBreakdown {
        let files: Int
        let images: Int
        let notes: Int
        let links: Int
    }

    static func text(forFileNamed name: String, resolvedKind: String?) -> String {
        guard let resolvedKind, !resolvedKind.isEmpty else { return name }
        return "\(name)\n\(resolvedKind)"
    }

    static func text(forText string: String) -> String {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }

    static func text(forLink url: URL) -> String {
        url.absoluteString
    }

    static func breakdown(of kinds: [ShelfTooltipLeafKind]) -> PileBreakdown {
        var files = 0, images = 0, notes = 0, links = 0
        for kind in kinds {
            switch kind {
            case .file: files += 1
            case .image: images += 1
            case .note: notes += 1
            case .link: links += 1
            }
        }
        return PileBreakdown(files: files, images: images, notes: notes, links: links)
    }

    static func text(forPile breakdown: PileBreakdown, strings: Any? = nil) -> String {
        var parts: [String] = []
        if breakdown.images > 0 { parts.append("\(breakdown.images) images") }
        if breakdown.files > 0 { parts.append("\(breakdown.files) files") }
        if breakdown.notes > 0 { parts.append("\(breakdown.notes) notes") }
        if breakdown.links > 0 { parts.append("\(breakdown.links) links") }
        return parts.isEmpty ? "Pile" : parts.joined(separator: ", ")
    }
}
