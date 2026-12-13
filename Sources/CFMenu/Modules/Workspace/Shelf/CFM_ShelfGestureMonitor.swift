// SPDX-License-Identifier: PolyForm-Strict-1.0.0
// Copyright (c) 2026 ClankerFarm

import AppKit

/// Passive global mouse & modifier monitor that triggers shelves on:
/// 1. Shake gesture while dragging
/// 2. Holding a configured modifier key while dragging
///
/// Requires zero Accessibility permissions.
final class ShelfGestureMonitor {
    var onSummonAtCursor: (() -> Void)?
    var isInternalDragActive: (() -> Bool)?
    var isWindowDragActive: (() -> Bool)?
    var isExcludedApp: ((String?) -> Bool)?

    private var globalMonitor: Any?
    private var localMonitor: Any?

    private var lastDragPasteboardChangeCount: Int = NSPasteboard(name: .drag).changeCount
    private var dragActive: Bool = false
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
        stop()
        lastDragPasteboardChangeCount = NSPasteboard(name: .drag).changeCount

        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .flagsChanged, .mouseMoved]
        ) { [weak self] event in
            DispatchQueue.main.async {
                self?.handleEvent(event)
            }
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

        case .leftMouseUp:
            resetDragState()

        default:
            break
        }
    }

    private func resetDragState() {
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
}
