// SPDX-License-Identifier: PolyForm-Strict-1.0.0
// Copyright (c) 2026 ClankerFarm

import AppKit
import SwiftUI

struct ShelfRootContainerView: View {
    @ObservedObject var session: ShelfSession
    weak var controller: ShelfWindowController?

    @AppStorage(DefaultsKey.shelfColorLabelsEnabled) private var colorLabelsEnabled = true

    private var isDockedCollapsed: Bool {
        session.dockedEdge != nil && !session.isDockExpanded
    }

    var body: some View {
        ZStack {
            if isDockedCollapsed {
                dockedTabView
            } else {
                mainCardView
            }
        }
    }

    private var dockedTabView: some View {
        let edge = session.dockedEdge ?? .left
        let tint = activeTintColor
        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.ultraThickMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(tint.opacity(0.28))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                )
                .allowsHitTesting(false)

            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint == .clear ? Color.secondary.opacity(0.65) : tint)
                .frame(width: 4, height: 34)
                .offset(x: edge == .left ? 2 : -2)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(ShelfWindowDragHandle(controller: controller))
    }

    private var mainCardView: some View {
        let tint = activeTintColor
        return ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.ultraThickMaterial)
                .allowsHitTesting(false)
            if tint != .clear {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .allowsHitTesting(false)
            }
            if session.isDropTargeted {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                    .allowsHitTesting(false)
            }

            if session.isDetailOpen {
                ShelfDetailView(session: session, controller: controller)
            } else {
                compactCardContent
            }

            if session.isCommandBarOpen {
                ShelfCommandBarView(session: session)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }

            if session.isOptionHeld && !session.items.isEmpty && !session.isCommandBarOpen {
                recentActionsOverlay
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    session.isDropTargeted
                        ? Color.accentColor.opacity(0.85)
                        : (tint != .clear ? tint.opacity(0.45) : Color.white.opacity(0.20)),
                    lineWidth: session.isDropTargeted ? 2.0 : 0.75
                )
                .allowsHitTesting(false)
        )
        .popover(isPresented: $session.isCustomizeOpen, arrowEdge: .trailing) {
            ShelfCustomizePopover(session: session)
        }
    }

    private var compactCardContent: some View {
        VStack(spacing: 0) {
            compactHeader
                .frame(height: 22)
                .padding(.horizontal, 10)
                .padding(.top, 8)

            if session.items.isEmpty {
                emptyStateView
            } else {
                fannedStackView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            compactFooter
        }
        .overlay(alignment: .bottom) {
            if let message = session.statusMessage {
                Text(message)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(session.statusIsError ? .red : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 34)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    private var compactHeader: some View {
        let showControls = session.isHovered || session.isPinned || session.alwaysShowIndicator
        return HStack(spacing: 6) {
            Button {
                let clear = NSEvent.modifierFlags.contains(.option)
                ShelfService.shared.closeShelf(session, clearContents: clear)
            } label: {
                Image(systemName: session.isOptionHeld ? "trash.circle.fill" : "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(session.isOptionHeld ? .red : .secondary)
                    .frame(width: 20, height: 20)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Close the shelf (hold Option to clear shelf content)")
            .background(ShelfControlRegion())
            .opacity(session.isHovered || session.isOptionHeld ? 1 : 0)

            ZStack {
                if activeTintColor != .clear && (session.alwaysShowIndicator || session.isHovered) {
                    Circle()
                        .fill(activeTintColor)
                        .frame(width: 8, height: 8)
                        .allowsHitTesting(false)
                } else {
                    Capsule()
                        .fill(Color.primary.opacity(session.isHovered ? 0.34 : 0.18))
                        .frame(width: 28, height: 3.5)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Button {
                session.isPinned.toggle()
                if !session.isPinned, session.dockedEdge != nil, !session.isHovered {
                    controller?.collapseDocked()
                }
            } label: {
                Image(systemName: session.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(session.isPinned ? Color.accentColor : .secondary)
                    .frame(width: 20, height: 20)
                    .background(Color.primary.opacity(session.isPinned ? 0.14 : 0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Pin or unpin the shelf")
            .background(ShelfControlRegion())
            .opacity(showControls ? 1 : 0)

            Menu {
                overflowMenuContent
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Perform tasks with the files in the shelf")
            .background(ShelfControlRegion())
            .opacity(session.isHovered ? 1 : 0)
        }
        .animation(.easeInOut(duration: 0.12), value: session.isHovered)
    }

    private var emptyStateView: some View {
        let hasRecent = !ShelfService.shared.recentShelves.isEmpty
        return ZStack {
            VStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.down")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.secondary)
                Text("Drop files here")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, hasRecent ? 24 : 0)
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if hasRecent {
                VStack {
                    Spacer()
                    Button {
                        ShelfService.shared.restoreLastClosedShelf(into: session)
                    } label: {
                        Label("Restore", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Restore previous shelf")
                    .background(ShelfControlRegion())
                }
                .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fannedStackView: some View {
        let visible = Array(session.sortedItems.prefix(4))
        let angles = ShelfStackLayout.angles(numberOfItems: visible.count)
        let opacities = ShelfStackLayout.opacities(forNumberOfItems: visible.count)
        let offsets = ShelfStackLayout.offsets(forNumberOfItems: visible.count)

        return ZStack {
            ForEach(Array(visible.enumerated()), id: \.element.id) { idx, item in
                let revIdx = visible.count - 1 - idx
                let displayItem = visible[revIdx]
                let angle = angles[idx]
                let opacity = opacities[idx]
                let offset = offsets[idx]

                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.9))
                    .frame(width: 72, height: 72)
                    .overlay(
                        Image(nsImage: displayItem.icon)
                            .resizable()
                            .aspectRatio(contentMode: displayItem.hasContentThumbnail ? .fill : .fit)
                            .frame(width: 62, height: 62)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    )
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                    .opacity(opacity)
                    .rotationEffect(.degrees(angle))
                    .offset(offset)
            }

            if session.items.count > 1 {
                Text("\(session.items.count)")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
                    .offset(x: 34, y: -32)
            }
        }
        .frame(width: 96, height: 86)
        .background(ShelfControlRegion())
        .overlay(
            ShelfStackDragSourceOverlay(
                session: session,
                onOpenDetail: { session.isDetailOpen = true }
            )
        )
    }

    private var compactFooter: some View {
        VStack(spacing: 1) {
            Text(session.displayTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if !session.items.isEmpty {
                Text(session.subtitleText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .padding(.bottom, 10)
        .padding(.horizontal, 12)
    }

    private var recentActionsOverlay: some View {
        let recent = ShelfService.shared.recentActionIDs
        return VStack(spacing: 6) {
            Text("Recent Actions")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            if recent.isEmpty {
                Text("No recent actions")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(recent.prefix(4)) { action in
                    Button {
                        session.isOptionHeld = false
                        ShelfService.shared.performAction(action, on: session)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: action.systemImage)
                                .font(.system(size: 11))
                            Text(action.title)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var overflowMenuContent: some View {
        if !session.items.isEmpty {
            Button("Open Detail View") { session.isDetailOpen = true }
            Button("Open Command Bar…") { session.isCommandBarOpen = true }
            Divider()
            ForEach(ShelfService.shared.availableActions(for: session).prefix(8)) { action in
                Button(action.title) {
                    ShelfService.shared.performAction(action, on: session)
                }
            }
            Divider()
        }
        Button("Add From Clipboard") {
            ShelfService.shared.performAction(.addFromClipboard, on: session)
        }
        Menu("Sort By") {
            ForEach(ShelfSortMode.allCases) { mode in
                Button {
                    session.sortMode = mode
                } label: {
                    HStack {
                        Text(mode.title)
                        if session.sortMode == mode { Image(systemName: "checkmark") }
                    }
                }
            }
        }
        if session.dockedEdge != nil {
            Button("Undock Shelf") { controller?.undock() }
        } else {
            Button("Dock to Edge") { controller?.dockToNearestEdge() }
        }
        Button("Customize…") { session.isCustomizeOpen = true }
        if !session.items.isEmpty {
            Divider()
            Button("Clear Shelf", role: .destructive) {
                ShelfService.shared.performAction(.clearShelf, on: session)
            }
        }
    }

    private var activeTintColor: Color {
        if session.color != .none {
            return session.color.swiftUIColor
        }
        return colorLabelsEnabled ? .clear : .clear
    }
}

// MARK: - Customize Popover

private struct ShelfCustomizePopover: View {
    @ObservedObject var session: ShelfSession
    @State private var nameText: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Customize")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Name")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Shelf Name", text: $nameText)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: nameText) { _, newValue in
                        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        session.customName = trimmed.isEmpty ? nil : trimmed
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Color")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(ShelfColor.allCases) { color in
                        Button {
                            session.color = color
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(color == .none ? Color.primary.opacity(0.12) : color.swiftUIColor)
                                    .frame(width: 18, height: 18)
                                if session.color == color {
                                    Circle()
                                        .strokeBorder(Color.primary, lineWidth: 2)
                                        .frame(width: 22, height: 22)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .help(color.title)
                    }
                }
            }

            Toggle("Always show indicator", isOn: $session.alwaysShowIndicator)
            Toggle("Pin shelf", isOn: $session.isPinned)
            Toggle("Keep shelf in own space", isOn: $session.keepInOwnSpace)

            Text("These preferences apply only to this shelf.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 260)
        .onAppear {
            nameText = session.customName ?? ""
        }
    }
}

/// Measure a SwiftUI control in window coordinates without intercepting
/// the clicks or outbound file drags that belong to it.
private struct ShelfControlRegion: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            (window as? ShelfPanel)?.controlRegions.remove(self)
            super.viewWillMove(toWindow: newWindow)
            (newWindow as? ShelfPanel)?.controlRegions.add(self)
        }
    }

    func makeNSView(context: Context) -> Marker { Marker(frame: .zero) }
    func updateNSView(_ nsView: Marker, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Marker, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

// MARK: - AppKit Window Drag Handle

struct ShelfWindowDragHandle: NSViewRepresentable {
    weak var controller: ShelfWindowController?

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShelfWindowDragNSView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    func makeNSView(context: Context) -> ShelfWindowDragNSView {
        let view = ShelfWindowDragNSView()
        view.controller = controller
        return view
    }

    func updateNSView(_ nsView: ShelfWindowDragNSView, context: Context) {
        nsView.controller = controller
    }
}

final class ShelfWindowDragNSView: NSView {
    weak var controller: ShelfWindowController?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            controller?.handleDoubleClickEdge()
            return
        }
        controller?.beginInteractiveWindowDrag(with: event)
    }
}

// MARK: - AppKit Stack Outbound Drag Source

private struct ShelfStackDragSourceOverlay: NSViewRepresentable {
    let session: ShelfSession
    let onOpenDetail: () -> Void

    func makeNSView(context: Context) -> ShelfStackDragNSView {
        let view = ShelfStackDragNSView()
        view.session = session
        view.onOpenDetail = onOpenDetail
        return view
    }

    func updateNSView(_ nsView: ShelfStackDragNSView, context: Context) {
        nsView.session = session
        nsView.onOpenDetail = onOpenDetail
    }
}

private final class ShelfStackDragNSView: NSView, NSDraggingSource {
    weak var session: ShelfSession?
    var onOpenDetail: (() -> Void)?

    private var mouseDownPoint: NSPoint?
    private var didDrag = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didDrag = false
    }

    override func mouseUp(with event: NSEvent) {
        if !didDrag {
            onOpenDetail?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didDrag, let start = mouseDownPoint, let session, !session.items.isEmpty else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) > 4 else { return }
        didDrag = true

        let items = session.sortedItems
        let draggingItems = ShelfService.shared.makeNSDraggingItems(for: items, anchorPoint: current)
        guard !draggingItems.isEmpty else { return }
        ShelfService.shared.beginOutboundDrag(session: session, items: items)
        beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        if UserDefaults.standard.bool(forKey: DefaultsKey.shelfAlwaysCopyOnDrag) {
            return .copy
        }
        return context == .outsideApplication ? [.copy, .move] : [.copy, .move]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        ShelfService.shared.finishOutboundDrag(operation: operation)
    }
}
