// SPDX-License-Identifier: PolyForm-Strict-1.0.0
// Copyright (c) 2026 ClankerFarm

import AppKit

/// Passive global mouse & modifier monitor that triggers shelves on:
/// 1. Shake gesture while dragging
/// 2. Holding a configured modifier key while dragging
/// 3. Dropping files on the physical notch
///
/// Requires zero Accessibility permissions.
final class ShelfGestureMonitor {
    var onSummonAtCursor: (() -> Void)?
    var isInternalDragActive: (() -> Bool)?
    var isWindowDragActive: (() -> Bool)?
    var isExcludedApp: ((String?) -> Bool)?

    private var notchTarget: ShelfNotchTarget?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    private var lastDragPasteboardChangeCount: Int = NSPasteboard(name: .drag).changeCount
    private(set) var dragActive: Bool = false
    private var lastSummonTime: Date = .distantPast

    // Shake detection state
    private struct MotionSample {
        let time: TimeInterval
        let dx: CGFloat
        let dy: CGFloat
    }
    private var lastDragLocation: NSPoint?
    private var samples: [MotionSample] = []
    private var reversalCount: Int = 0
    private var currentDirX: CGFloat = 0
    private var currentDirY: CGFloat = 0
    private var accumulatedSegment: CGFloat = 0

    // Modifier key trigger
    private var modifierTimer: DispatchWorkItem?
    private var triggeredByModifierInCurrentDrag = false

    func start() {
        guard globalMonitor == nil, localMonitor == nil else { return }
        lastDragPasteboardChangeCount = NSPasteboard(name: .drag).changeCount

        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .flagsChanged, .mouseMoved]
        ) { [weak self] event in
            self?.handleEvent(event)
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .flagsChanged]
        ) { [weak self] event in
            self?.handleEvent(event)
            return event
        }
    }

    func stop() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        resetDragState()
        notchTarget?.dismiss()
    }

    deinit {
        stop()
    }

    private func handleEvent(_ event: NSEvent) {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: DefaultsKey.shelfEnabled) else {
            resetDragState()
            return
        }

        if isWindowDragActive?() == true || event.window is ShelfPanel {
            if dragActive {
                resetDragState()
            }
            return
        }

        switch event.type {
        case .leftMouseDragged:
            let currentChangeCount = NSPasteboard(name: .drag).changeCount
            if currentChangeCount != lastDragPasteboardChangeCount {
                lastDragPasteboardChangeCount = currentChangeCount
                dragActive = true
            } else if !dragActive {
                // Some apps start a drag slightly after mouseDragged begins.
                if let prev = lastDragLocation, hypot(event.locationInWindow.x - prev.x, event.locationInWindow.y - prev.y) > 4 {
                    if NSPasteboard(name: .drag).types?.isEmpty == false {
                        dragActive = true
                    }
                }
            }

            let mouseLocation = NSEvent.mouseLocation
            guard dragActive, !(isInternalDragActive?() ?? false) else {
                lastDragLocation = mouseLocation
                return
            }

            if NSPasteboard(name: .drag).availableType(from: ShelfService.tileDropTypes) != nil {
                updateNotchTarget(at: mouseLocation)
            }

            let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let excluded = isExcludedApp?(frontBundle) ?? false

            if !excluded {
                if defaults.bool(forKey: DefaultsKey.shelfShakeToOpen) {
                    processShakeSample(at: mouseLocation, timestamp: event.timestamp)
                }
                if defaults.bool(forKey: DefaultsKey.shelfModifierTriggerEnabled) {
                    checkModifierTrigger(flags: event.modifierFlags)
                }
            }

            lastDragLocation = mouseLocation

        case .flagsChanged:
            if dragActive,
               !(isInternalDragActive?() ?? false),
               defaults.bool(forKey: DefaultsKey.shelfModifierTriggerEnabled) {
                let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                if !(isExcludedApp?(frontBundle) ?? false) {
                    checkModifierTrigger(flags: event.modifierFlags)
                }
            }

        case .leftMouseUp, .mouseMoved:
            if dragActive && NSEvent.pressedMouseButtons & 1 == 0 {
                resetDragState()
            }

        default:
            break
        }
    }

    private func resetDragState() {
        // The global mouse-up can precede AppKit's prepare/perform callbacks.
        // Keep a targeted destination attached until the handoff finishes.
        notchTarget?.finishTracking()
        dragActive = false
        lastDragLocation = nil
        samples.removeAll()
        reversalCount = 0
        currentDirX = 0
        currentDirY = 0
        accumulatedSegment = 0
        modifierTimer?.cancel()
        modifierTimer = nil
        triggeredByModifierInCurrentDrag = false
    }

    // MARK: - Shake Detection

    private func processShakeSample(at point: NSPoint, timestamp: TimeInterval) {
        guard Date().timeIntervalSince(lastSummonTime) > 0.7 else { return }
        guard let prev = lastDragLocation else {
            lastDragLocation = point
            return
        }

        let dx = point.x - prev.x
        let dy = point.y - prev.y
        let dist = hypot(dx, dy)
        guard dist >= 2 else { return }

        let sensitivityRaw = UserDefaults.standard.string(forKey: DefaultsKey.shelfShakeSensitivity) ?? ShelfShakeSensitivity.normal.rawValue
        let sensitivity = ShelfShakeSensitivity(rawValue: sensitivityRaw) ?? .normal

        samples.append(MotionSample(time: timestamp, dx: dx, dy: dy))
        let cutoff = timestamp - sensitivity.windowDuration
        samples.removeAll { $0.time < cutoff }

        // Recompute direction reversals over the rolling window
        var reversals = 0
        var segDist: CGFloat = 0
        var dirX: CGFloat = 0
        var dirY: CGFloat = 0

        for s in samples {
            let sDist = hypot(s.dx, s.dy)
            if dirX == 0 && dirY == 0 {
                dirX = s.dx
                dirY = s.dy
                segDist = sDist
                continue
            }
            let dot = dirX * s.dx + dirY * s.dy
            if dot < 0 {
                if segDist >= sensitivity.minimumSegmentDistance {
                    reversals += 1
                    segDist = sDist
                    dirX = s.dx
                    dirY = s.dy
                } else {
                    segDist += sDist
                }
            } else {
                segDist += sDist
                dirX = s.dx
                dirY = s.dy
            }
        }

        if reversals >= sensitivity.requiredReversals {
            lastSummonTime = Date()
            samples.removeAll()
            onSummonAtCursor?()
        }
    }

    // MARK: - Modifier Key Trigger

    private func checkModifierTrigger(flags: NSEvent.ModifierFlags) {
        guard !triggeredByModifierInCurrentDrag else { return }
        let keyRaw = UserDefaults.standard.string(forKey: DefaultsKey.shelfModifierTriggerKey) ?? ShelfModifierTrigger.command.rawValue
        let trigger = ShelfModifierTrigger(rawValue: keyRaw) ?? .command
        if flags.contains(trigger.flag) {
            if modifierTimer == nil {
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.dragActive, !self.triggeredByModifierInCurrentDrag else { return }
                    guard Date().timeIntervalSince(self.lastSummonTime) > 0.6 else { return }
                    self.triggeredByModifierInCurrentDrag = true
                    self.lastSummonTime = Date()
                    self.onSummonAtCursor?()
                }
                modifierTimer = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: item)
            }
        } else {
            modifierTimer?.cancel()
            modifierTimer = nil
        }
    }

    // Install a real drag destination before the pointer reaches the notch.
    // Only AppKit's completed drops may transfer items, never a mouse-up
    // over a stale drag pasteboard or a cancelled Finder drag.
    private func updateNotchTarget(at point: NSPoint) {
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
        // Finder can report the exact top edge, which NSRect.contains excludes.
        guard let screen = NSScreen.screens.first(where: {
            let frame = $0.frame
            return $0.safeAreaInsets.top > 0 && point.x >= frame.minX && point.x < frame.maxX
                && point.y >= frame.minY && point.y <= frame.maxY
        }),
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea else {
            notchTarget?.dismiss()
            return
        }
        let width = max(120, right.minX - left.maxX) + 72
        let height = screen.safeAreaInsets.top + 44
        let frame = NSRect(x: (left.maxX + right.minX - width) / 2,
                           y: screen.frame.maxY - height, width: width, height: height)
        if notchTarget == nil { notchTarget = ShelfNotchTarget(frame: frame) }
        notchTarget?.show(in: frame)
    }
}

// Keep the receiver at the camera cutout even when AppKit would normally
// constrain a window to the area below the menu bar.
private final class ShelfNotchPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// A small highlight around the camera cutout, independent of the island.
private final class ShelfNotchTarget: NSView {
    private let panel: NSPanel
    private let outline = CALayer()
    private var mode = ShelfNotchHighlightMode.hover
    private var releaseTimer: Timer?
    private var targeted = false
    private var releasedAt: TimeInterval?

    override init(frame: NSRect) {
        panel = ShelfNotchPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init(frame: NSRect(origin: .zero, size: frame.size))
        panel.isOpaque = false
        // Keep the destination hittable even with highlighting disabled.
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.05)
        panel.ignoresMouseEvents = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        wantsLayer = true
        outline.cornerRadius = 14
        outline.borderWidth = 2
        outline.borderColor = NSColor.controlAccentColor.cgColor
        layer?.addSublayer(outline)
        registerForDraggedTypes(ShelfService.tileDropTypes)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(in frame: NSRect) {
        releasedAt = nil
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        guard !panel.isVisible else { return }
        panel.contentView = self
        needsLayout = true
        mode = ShelfNotchHighlightMode(rawValue: UserDefaults.standard.string(
            forKey: DefaultsKey.shelfNotchDropHighlight) ?? "") ?? .hover
        highlight(false)
        panel.orderFrontRegardless()
        // The drag source may consume mouse-up even when it cancels.
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if NSEvent.pressedMouseButtons & 1 == 0 { self.finishTracking() }
        }
        releaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func finishTracking() {
        guard panel.isVisible else { return }
        if targeted {
            // Only a timeout for cancelled drags with no exit callback.
            let now = ProcessInfo.processInfo.systemUptime
            if releasedAt == nil { releasedAt = now }
            if let releasedAt, now - releasedAt < 1 { return }
        }
        dismiss()
    }

    func dismiss() {
        targeted = false
        releasedAt = nil
        releaseTimer?.invalidate()
        releaseTimer = nil
        if panel.isVisible { panel.orderOut(nil) }
        panel.contentView = nil
    }

    override func layout() {
        super.layout()
        // Keep the cue small while allowing the full area below it to receive drops.
        outline.frame = bounds.insetBy(dx: 18, dy: 17).offsetBy(dx: 0, dy: 17)
    }

    private func highlight(_ active: Bool) {
        targeted = active
        outline.isHidden = mode == .never || (mode == .hover && !active)
        outline.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(active ? 0.30 : 0.12).cgColor
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let shelf = ShelfService.shared
        let operation: NSDragOperation = shelf.isInternalDragActive ? [] : shelf.inboundOperation(for: sender)
        let active = !operation.isEmpty
        if targeted != active { highlight(active) }
        return operation
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlight(false) }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !draggingUpdated(sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = panel.convertPoint(toScreen: sender.draggingLocation)
        let accepted = ShelfService.shared.acceptNotchDrop(sender.draggingPasteboard, at: point)
        highlight(false)
        DispatchQueue.main.async { [weak self] in self?.dismiss() }
        return accepted
    }
}
