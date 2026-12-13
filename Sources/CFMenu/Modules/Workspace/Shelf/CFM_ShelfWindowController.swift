// SPDX-License-Identifier: PolyForm-Strict-1.0.0
// Copyright (c) 2026 ClankerFarm

import AppKit
import Combine
import SwiftUI

final class ShelfPanel: OverlayPanel, ShelfPresentationWindow {
    let shelfPresentationID = UUID()
    weak var controller: ShelfWindowController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    let controlRegions = NSHashTable<NSView>.weakObjects()

    func canMoveShelf(at point: NSPoint) -> Bool {
        guard let session = controller?.session, !session.isDetailOpen,
              !session.isCommandBarOpen, !session.isCustomizeOpen,
              !(session.isOptionHeld && !session.items.isEmpty), attachedSheet == nil else { return false }
        return !controlRegions.allObjects.contains { view in
            view.window === self && !view.isHiddenOrHasHiddenAncestor
                && view.bounds.contains(view.convert(point, from: nil))
        }
    }

    override func keyDown(with event: NSEvent) {
        if controller?.handleKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        controller?.handleFlagsChanged(event)
        super.flagsChanged(with: event)
    }
}

final class ShelfWindowController: NSObject, NSWindowDelegate {
    static let compactSize = NSSize(width: 186, height: 186)
    static let detailSize = NSSize(width: 340, height: 380)
    static let dockedTabSize = NSSize(width: 16, height: 120)

    let session: ShelfSession
    let panel: ShelfPanel

    private var cancellables = Set<AnyCancellable>()
    private var retractWorkItem: DispatchWorkItem?
    private var dockCollapseWorkItem: DispatchWorkItem?
    private var instantActionsPanel: ShelfInstantActionsPanel?
    private var isPointerInside = false
    private var dragStartOrigin: NSPoint?
    private var isUserDraggingWindow: Bool { dragStartOrigin != nil }
    private var dragOffset = NSPoint.zero
    private var dragTimer: Timer?
    private var isSnapping = false
    private var preDockFrame: NSRect?
    private var preDetailOrigin: NSPoint?

    init(session: ShelfSession, initialFrame: NSRect) {
        self.session = session
        self.panel = ShelfPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.controller = self
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = false
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        syncCollectionBehavior()

        // Give WindowServer a painted, rounded card even when the SwiftUI
        // material is rendered by a separate behind-window effect.
        let container = NSView(frame: NSRect(origin: .zero, size: initialFrame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        container.layer?.cornerRadius = 22
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        panel.contentView = container

        let rootView = ShelfRootContainerView(session: session, controller: self)
        let hosting = ShelfHostingView(rootView: rootView)
        hosting.sizingOptions = []
        let surface = ShelfInputSurface(frame: container.bounds)
        surface.controller = self
        // The frontmost view receives drops across the entire card, including
        // the SwiftUI icon and text. Ordinary control clicks go to the host.
        for view in [hosting as NSView, surface] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                view.topAnchor.constraint(equalTo: container.topAnchor),
                view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
        }
        container.layoutSubtreeIfNeeded()

        observeSession()
    }

    func show(makeKey: Bool? = nil) {
        panel.ignoresMouseEvents = false
        session.lastActivatedAt = Date()
        syncCollectionBehavior()
        let shouldMakeKey = makeKey ?? UserDefaults.standard.bool(forKey: DefaultsKey.shelfTakesFocusWhenShown)
        if shouldMakeKey {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        session.isDropTargeted = false
        endWindowDrag(cancelled: true)
        cancelTimers()
        hideInstantActions()
        panel.orderOut(nil)
    }

    func syncCollectionBehavior() {
        var behavior: NSWindow.CollectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        if !session.keepInOwnSpace {
            behavior.insert(.canJoinAllSpaces)
        }
        panel.collectionBehavior = behavior
    }

    private func observeSession() {
        session.$keepInOwnSpace
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncCollectionBehavior()
            }
            .store(in: &cancellables)

        session.$isDetailOpen
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] isDetail in
                self?.resizeForDetailMode(isDetail)
            }
            .store(in: &cancellables)

        session.$isDropTargeted
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] targeted in
                guard let self else { return }
                if targeted {
                    self.cancelRetract()
                    self.showInstantActionsIfNeeded()
                } else {
                    self.hideInstantActionsDelayed()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Resizing & Positioning

    private func resizeForDetailMode(_ isDetail: Bool) {
        guard session.dockedEdge == nil || session.isDockExpanded else { return }
        let current = panel.frame
        let targetSize = isDetail ? Self.detailSize : Self.compactSize

        var newOrigin = current.origin
        if isDetail {
            preDetailOrigin = current.origin
            newOrigin.y -= (targetSize.height - current.height)
            newOrigin.x -= (targetSize.width - current.width) / 2
        } else if let saved = preDetailOrigin {
            newOrigin = saved
            preDetailOrigin = nil
        } else {
            newOrigin.y += (current.height - targetSize.height)
            newOrigin.x += (current.width - targetSize.width) / 2
        }

        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? .zero
        if visible != .zero {
            newOrigin.x = min(max(newOrigin.x, visible.minX + 8), visible.maxX - targetSize.width - 8)
            newOrigin.y = min(max(newOrigin.y, visible.minY + 8), visible.maxY - targetSize.height - 8)
        }

        let targetFrame = NSRect(origin: newOrigin, size: targetSize)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(targetFrame, display: true)
        }
    }

    // MARK: - Docking & Retraction

    func dock(to edge: ShelfDockEdge) {
        cancelTimers()
        if session.dockedEdge == nil {
            preDockFrame = panel.frame
        }
        session.dockedEdge = edge
        session.isDockExpanded = false
        session.isRetracted = false
        session.isDetailOpen = false

        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let occupied = ShelfService.shared.otherDockedFrames(excluding: session.id)
        let tabFrame = ShelfSlotDistributor.dockedTabFrame(on: edge, in: visible, avoiding: occupied)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(tabFrame, display: true)
        }
    }

    func dockToNearestEdge() {
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let edge: ShelfDockEdge = (panel.frame.midX < visible.midX) ? .left : .right
        dock(to: edge)
    }

    func undock() {
        guard session.dockedEdge != nil else { return }
        session.dockedEdge = nil
        session.isDockExpanded = false
        session.isRetracted = false
        let target = preDockFrame ?? ShelfService.shared.nextFloatingFrame(near: panel.frame.origin)
        preDockFrame = nil

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(target, display: true)
        }
    }

    func expandDocked(makeKey: Bool = false) {
        guard let edge = session.dockedEdge else { return }
        dockCollapseWorkItem?.cancel()
        dockCollapseWorkItem = nil
        session.isDockExpanded = true

        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = session.isDetailOpen ? Self.detailSize : Self.compactSize
        let x: CGFloat = (edge == .left) ? (visible.minX + 10) : (visible.maxX - size.width - 10)
        let y = min(max(panel.frame.midY - size.height / 2, visible.minY + 12), visible.maxY - size.height - 12)
        let expandedFrame = NSRect(origin: NSPoint(x: x, y: y), size: size)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(expandedFrame, display: true)
        }
        if makeKey {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func collapseDocked() {
        guard let edge = session.dockedEdge, !session.isPinned, !session.isDropTargeted else { return }
        session.isDockExpanded = false
        session.isDetailOpen = false

        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let occupied = ShelfService.shared.otherDockedFrames(excluding: session.id)
        let tabFrame = ShelfSlotDistributor.dockedTabFrame(on: edge, in: visible, avoiding: occupied)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(tabFrame, display: true)
        }
    }

    func handleDoubleClickEdge() {
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.shelfDoubleClickEdgeAction) ?? ShelfDoubleClickEdgeAction.dock.rawValue
        let action = ShelfDoubleClickEdgeAction(rawValue: raw) ?? .dock
        switch action {
        case .dock:
            if session.dockedEdge != nil {
                undock()
            } else {
                dockToNearestEdge()
            }
        case .retract:
            retractNow()
        case .none:
            break
        }
    }

    func scheduleRetractAfterDropIfNeeded() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.shelfRetractAfterFirstDrop),
              !session.hasDroppedOnce,
              !session.isPinned,
              session.dockedEdge == nil else {
            session.hasDroppedOnce = true
            return
        }
        session.hasDroppedOnce = true
        cancelRetract()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPointerInside, !self.session.isPinned, !self.session.isDetailOpen else { return }
            self.retractNow()
        }
        retractWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    func retractNow() {
        session.isRetracted = true
        dockToNearestEdge()
    }

    func cancelRetract() {
        retractWorkItem?.cancel()
        retractWorkItem = nil
    }

    // MARK: - Pointer, Dragging & Snapping

    func setPointerInside(_ inside: Bool) {
        guard !isUserDraggingWindow else { return }
        isPointerInside = inside
        withAnimation(.easeInOut(duration: 0.14)) {
            session.isHovered = inside
        }
        if inside {
            cancelRetract()
            dockCollapseWorkItem?.cancel()
            dockCollapseWorkItem = nil
            if session.dockedEdge != nil && !session.isDockExpanded {
                expandDocked()
            }
        } else if session.dockedEdge != nil && session.isDockExpanded && !session.isPinned && !session.isDetailOpen {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isPointerInside else { return }
                self.collapseDocked()
            }
            dockCollapseWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    func beginInteractiveWindowDrag(with initialEvent: NSEvent) {
        guard initialEvent.type == .leftMouseDown, !isUserDraggingWindow else { return }
        cancelTimers()
        hideInstantActions()

        panel.orderFrontRegardless()
        dragStartOrigin = panel.frame.origin
        dragOffset = initialEvent.locationInWindow
        ShelfService.shared.beginWindowDrag()
        NSCursor.closedHand.push()

        // A nonactivating panel can lose the drag stream to another window.
        // Sample the same absolute pointer position if AppKit misses an event.
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            _ = self.trackWindowDrag(released: NSEvent.pressedMouseButtons & 1 == 0)
        }
        dragTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    fileprivate func trackWindowDrag(released: Bool) -> Bool {
        guard let start = dragStartOrigin else { return false }
        let mouse = NSEvent.mouseLocation
        let origin = NSPoint(x: mouse.x - dragOffset.x, y: mouse.y - dragOffset.y)
        // Keep the original grab point across displays. Never animate or
        // accumulate deltas while dragging. Snap only after releasing.
        if panel.frame.origin != origin,
           panel.frame.origin != start || hypot(origin.x - start.x, origin.y - start.y) >= 2 {
            panel.setFrameOrigin(origin)
        }
        if released { endWindowDrag() }
        return true
    }

    private func endWindowDrag(cancelled: Bool = false) {
        guard let start = dragStartOrigin else { return }
        dragStartOrigin = nil
        dragTimer?.invalidate()
        dragTimer = nil
        NSCursor.pop()
        ShelfService.shared.endWindowDrag()
        guard !cancelled, panel.isVisible else { return }

        if panel.frame.origin != start {
            preDetailOrigin = nil
            if session.dockedEdge != nil {
                let wasTab = !session.isDockExpanded
                session.dockedEdge = nil
                session.isDockExpanded = false
                session.isRetracted = false
                preDockFrame = nil
                if wasTab {
                    let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
                    let size = Self.compactSize
                    panel.setFrame(NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                          width: size.width, height: size.height), display: true)
                }
            }
            finishInteractiveWindowDrag()
        }
        setPointerInside(panel.frame.contains(NSEvent.mouseLocation))
    }

    private func finishInteractiveWindowDrag() {
        guard session.dockedEdge == nil,
              UserDefaults.standard.bool(forKey: DefaultsKey.shelfSnapWindows),
              !NSEvent.modifierFlags.contains(.command),
              let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }

        let visible = screen.visibleFrame
        var frame = panel.frame
        let threshold: CGFloat = 14
        let inset: CGFloat = 12
        var snapped = false

        if abs(frame.minX - (visible.minX + inset)) < threshold {
            frame.origin.x = visible.minX + inset
            snapped = true
        } else if abs(frame.maxX - (visible.maxX - inset)) < threshold {
            frame.origin.x = visible.maxX - inset - frame.width
            snapped = true
        }

        if abs(frame.minY - (visible.minY + inset)) < threshold {
            frame.origin.y = visible.minY + inset
            snapped = true
        } else if abs(frame.maxY - (visible.maxY - inset)) < threshold {
            frame.origin.y = visible.maxY - inset - frame.height
            snapped = true
        }

        for other in ShelfService.shared.otherWindowFrames(excluding: session.id) {
            if abs(frame.minX - other.minX) < threshold {
                frame.origin.x = other.minX
                snapped = true
            }
            if abs(frame.maxY - other.maxY) < threshold {
                frame.origin.y = other.maxY - frame.height
                snapped = true
            }
        }

        if snapped {
            isSnapping = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in
                self?.isSnapping = false
            })
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard !isSnapping, !isUserDraggingWindow else { return }
        if NSEvent.pressedMouseButtons != 0 {
            preDetailOrigin = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        session.isOptionHeld = false
        if session.isDetailOpen,
           UserDefaults.standard.bool(forKey: DefaultsKey.shelfAutoCloseDetailView),
           !session.isProcessing {
            session.isDetailOpen = false
        }
        if session.isCommandBarOpen {
            session.isCommandBarOpen = false
        }
    }

    // MARK: - Instant Actions Dock

    func showInstantActionsIfNeeded() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.shelfInstantActionsEnabled),
              !session.isDetailOpen,
              session.dockedEdge == nil || session.isDockExpanded else { return }
        let ids = (UserDefaults.standard.stringArray(forKey: DefaultsKey.shelfInstantActionIDs) ?? ["airdrop", "compress", "copy", "mail", "messages"])
            .compactMap { ShelfActionID(rawValue: $0) }
        guard !ids.isEmpty else { return }

        if instantActionsPanel == nil {
            instantActionsPanel = ShelfInstantActionsPanel(session: session, parentController: self)
        }
        instantActionsPanel?.show(actions: ids, below: panel.frame)
    }

    func hideInstantActionsDelayed() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            if !self.session.isDropTargeted && !(self.instantActionsPanel?.isDropTargeted ?? false) {
                self.hideInstantActions()
            }
        }
    }

    func hideInstantActions() {
        instantActionsPanel?.orderOut(nil)
    }

    // MARK: - Keyboard Shortcuts

    func handleFlagsChanged(_ event: NSEvent) {
        let optionDown = event.modifierFlags.contains(.option)
        if session.isOptionHeld != optionDown {
            session.isOptionHeld = optionDown
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Space -> Quick Look
        if event.keyCode == 49 && mods.isEmpty {
            ShelfService.shared.performAction(.quickLook, on: session)
            return true
        }
        // Escape -> Close overlay or close shelf
        if event.keyCode == 53 && mods.isEmpty {
            if session.isCommandBarOpen {
                session.isCommandBarOpen = false
            } else if session.isDetailOpen {
                session.isDetailOpen = false
            } else {
                ShelfService.shared.closeShelf(session, clearContents: false)
            }
            return true
        }
        // Return -> Toggle detail view
        if event.keyCode == 36 && mods.isEmpty && !session.items.isEmpty {
            session.isDetailOpen.toggle()
            return true
        }

        if mods == .command {
            switch chars {
            case "k":
                session.isCommandBarOpen.toggle()
                return true
            case "c":
                ShelfService.shared.performAction(.copy, on: session)
                return true
            case "v":
                ShelfService.shared.performAction(.addFromClipboard, on: session)
                return true
            case "w":
                ShelfService.shared.closeShelf(session, clearContents: false)
                return true
            case "d":
                if session.dockedEdge != nil { undock() } else { dockToNearestEdge() }
                return true
            case "i":
                if !session.items.isEmpty { session.isDetailOpen.toggle() }
                return true
            case "a":
                if session.isDetailOpen {
                    session.selectedItemIDs = Set(session.items.map(\.id))
                    return true
                }
            default:
                break
            }
            if event.keyCode == 123 { // Left arrow
                dock(to: .left)
                return true
            }
            if event.keyCode == 124 { // Right arrow
                dock(to: .right)
                return true
            }
            if event.keyCode == 51 { // Backspace
                ShelfService.shared.performAction(.clearShelf, on: session)
                return true
            }
        }
        return false
    }

    private func cancelTimers() {
        retractWorkItem?.cancel()
        retractWorkItem = nil
        dockCollapseWorkItem?.cancel()
        dockCollapseWorkItem = nil
    }
}

private final class ShelfHostingView: NSHostingView<ShelfRootContainerView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class ShelfInputSurface: NSView {
    weak var controller: ShelfWindowController?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(ShelfService.tileDropTypes)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let panel = window as? ShelfPanel else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if controller?.session.isDropTargeted == true || ShelfService.shared.isExternalDragActive {
            return self
        }
        return panel.canMoveShelf(at: convert(local, to: nil)) ? self : nil
    }

    override func layout() {
        super.layout()
        superview?.layer?.cornerRadius = min(22, bounds.width / 2)
    }

    override func mouseDragged(with event: NSEvent) {
        _ = controller?.trackWindowDrag(released: false)
    }

    override func mouseUp(with event: NSEvent) {
        _ = controller?.trackWindowDrag(released: true)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        controller?.setPointerInside(true)
    }

    override func mouseExited(with event: NSEvent) {
        controller?.setPointerInside(false)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            controller?.handleDoubleClickEdge()
            return
        }
        controller?.beginInteractiveWindowDrag(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller else { return [] }
        if controller.session.dockedEdge != nil && !controller.session.isDockExpanded {
            controller.expandDocked()
        }
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = ShelfService.shared.inboundOperation(for: sender)
        let targeted = !operation.isEmpty
        if controller?.session.isDropTargeted != targeted {
            controller?.session.isDropTargeted = targeted
        }
        return operation
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        controller?.session.isDropTargeted = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !ShelfService.shared.inboundOperation(for: sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let controller else { return false }
        defer { controller.session.isDropTargeted = false }
        let accepted = ShelfService.shared.acceptDrop(sender.draggingPasteboard, into: controller.session)
        if accepted { controller.scheduleRetractAfterDropIfNeeded() }
        return accepted
    }
}
