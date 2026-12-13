// SPDX-License-Identifier: PolyForm-Strict-1.0.0
// Copyright (c) 2026 ClankerFarm

import SwiftUI

struct ShelfSettings: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var shelf = ShelfService.shared

    @AppStorage(DefaultsKey.shelfEnabled) private var enabled = false

    // Activation
    @AppStorage(DefaultsKey.shelfShortcutEnabled) private var shortcutEnabled = true
    @AppStorage(DefaultsKey.shelfShortcutAddsFinderSelection) private var shortcutAddsFinderSelection = false
    @AppStorage(DefaultsKey.shelfShakeToOpen) private var shakeEnabled = true
    @AppStorage(DefaultsKey.shelfShakeSensitivity) private var shakeSensitivity = ShelfShakeSensitivity.normal.rawValue
    @AppStorage(DefaultsKey.shelfModifierTriggerEnabled) private var modifierEnabled = false
    @AppStorage(DefaultsKey.shelfModifierTriggerKey) private var modifierKey = ShelfModifierTrigger.command.rawValue
    @AppStorage(DefaultsKey.shelfNotchDropHighlight) private var notchDropHighlight = ShelfNotchHighlightMode.hover.rawValue
    @AppStorage(DefaultsKey.shelfDefaultLocation) private var defaultLocation = ShelfDefaultLocation.cursor.rawValue

    // Interaction
    @AppStorage(DefaultsKey.shelfOutboundDragBehavior) private var outboundBehavior = ShelfOutboundDragBehavior.automatic.rawValue
    @AppStorage(DefaultsKey.shelfAlwaysCopyOnDrag) private var alwaysCopyOnDrag = false
    @AppStorage(DefaultsKey.shelfRemoveAfterDrop) private var removeAfterDrop = true
    @AppStorage(DefaultsKey.shelfRetractAfterFirstDrop) private var retractAfterFirstDrop = false
    @AppStorage(DefaultsKey.shelfSnapWindows) private var snapWindows = true
    @AppStorage(DefaultsKey.shelfDoubleClickAction) private var doubleClickAction = ShelfDoubleClickAction.quickLook.rawValue
    @AppStorage(DefaultsKey.shelfDoubleClickEdgeAction) private var doubleClickEdgeAction = ShelfDoubleClickEdgeAction.dock.rawValue
    @AppStorage(DefaultsKey.shelfDefaultSortMode) private var defaultSortMode = ShelfSortMode.dateAdded.rawValue
    @AppStorage(DefaultsKey.shelfInboundBehavior) private var inboundBehavior = ShelfInboundBehavior.visibleShelf.rawValue
    @AppStorage(DefaultsKey.shelfColorLabelsEnabled) private var colorLabelsEnabled = true
    @AppStorage(DefaultsKey.shelfKeepInOwnSpace) private var keepInOwnSpace = false
    @AppStorage(DefaultsKey.shelfConvertTextToPlainText) private var convertTextToPlainText = false
    @AppStorage(DefaultsKey.shelfAutoCloseDetailView) private var autoCloseDetailView = true
    @AppStorage(DefaultsKey.shelfTakesFocusWhenShown) private var takesFocusWhenShown = false

    // Instant Actions
    @AppStorage(DefaultsKey.shelfInstantActionsEnabled) private var instantActionsEnabled = true
    @AppStorage(DefaultsKey.shelfInstantActionCloseAfterSuccess) private var closeAfterInstantAction = true

    @State private var selectedInstantIDs: Set<String> = []
    @State private var showingAppPicker = false
    @State private var tempSizeText = "…"
    @State private var outputSizeText = "…"

    var body: some View {
        Form {
            Section {
                Toggle(l10n.s.shelfEnable, isOn: $enabled)
                    .onChange(of: enabled) { _, _ in
                        shelf.syncWithPreferences()
                    }
                Text("Floating shelves let you collect, organize, process, and share files with drag and drop.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !(shortcutEnabled && shortcutAddsFinderSelection) {
                    Label(l10n.s.shelfNoPermission, systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if enabled {
                    HStack(spacing: 8) {
                        Button("New Shelf") { shelf.createShelf() }
                        Button("From Clipboard") { shelf.createShelfFromClipboard() }
                        Button("Restore Last") { shelf.restoreLastClosedShelf() }
                            .disabled(shelf.recentShelves.isEmpty)
                        Spacer()
                        Button("Dock All") { shelf.dockAllShelves() }
                            .disabled(shelf.sessions.isEmpty)
                        Button("Close All") { shelf.closeAllShelves() }
                            .disabled(shelf.sessions.isEmpty)
                    }
                    .controlSize(.small)
                }
            }

            if enabled {
                activationSection
                interactionSection
                instantActionsSection
                exclusionsSection
                storageSection
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loadInstantActionIDs()
            refreshStorageSizes()
        }
        .sheet(isPresented: $showingAppPicker) {
            appPickerSheet
        }
    }

    // MARK: - Sections

    private var activationSection: some View {
        Section("Shelf Activation") {
            Toggle(l10n.s.shelfShortcutToggle, isOn: $shortcutEnabled)
                .onChange(of: shortcutEnabled) { _, _ in shelf.syncHotkey() }
            ShortcutPreferenceRow(role: .shelf, isEnabled: shortcutEnabled) {
                shelf.syncHotkey()
            }
            if shortcutEnabled, shelf.hotkeyRegistrationFailed {
                Text(l10n.s.shortcutUnavailable)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if shortcutEnabled {
                Toggle(l10n.s.shelfShortcutFinderSelection, isOn: $shortcutAddsFinderSelection)
            }

            Toggle("Activate with shake gesture", isOn: $shakeEnabled)
            if shakeEnabled {
                Picker("Shake sensitivity", selection: $shakeSensitivity) {
                    ForEach(ShelfShakeSensitivity.allCases) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
            }

            Toggle("Activate with modifier key", isOn: $modifierEnabled)
            if modifierEnabled {
                Picker("Modifier key", selection: $modifierKey) {
                    ForEach(ShelfModifierTrigger.allCases) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
            }

            Picker("Notch highlight", selection: $notchDropHighlight) {
                ForEach(ShelfNotchHighlightMode.allCases) { item in
                    Text(item.title).tag(item.rawValue)
                }
            }
            Text("Drop files on the MacBook notch to create a floating shelf. Drag the shelf by its background to move it.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Default shelf location", selection: $defaultLocation) {
                ForEach(ShelfDefaultLocation.allCases) { item in
                    Text(item.title).tag(item.rawValue)
                }
            }
        }
    }

    private var interactionSection: some View {
        Section("Shelf Interaction") {
            Picker("Close on drag out", selection: $outboundBehavior) {
                ForEach(ShelfOutboundDragBehavior.allCases) { item in
                    Text(item.title).tag(item.rawValue)
                }
            }
            Toggle("Remove items when dragged out", isOn: $removeAfterDrop)
            Toggle("Always copy items when dragging out", isOn: $alwaysCopyOnDrag)
            Toggle("Retract after first drop", isOn: $retractAfterFirstDrop)
            Toggle("Snap into place", isOn: $snapWindows)

            Picker("Double-click files", selection: $doubleClickAction) {
                ForEach(ShelfDoubleClickAction.allCases) { item in
                    Text(item.title).tag(item.rawValue)
                }
            }
            Picker("Double-click shelf edge", selection: $doubleClickEdgeAction) {
                ForEach(ShelfDoubleClickEdgeAction.allCases) { item in
                    Text(item.title).tag(item.rawValue)
                }
            }
            Picker("Default sort order", selection: $defaultSortMode) {
                ForEach(ShelfSortMode.allCases) { item in
                    Text(item.title).tag(item.rawValue)
                }
            }
            Picker("Adding files behavior", selection: $inboundBehavior) {
                ForEach(ShelfInboundBehavior.allCases) { item in
                    Text(item.title).tag(item.rawValue)
                }
            }

            Toggle("Use color to distinguish shelves", isOn: $colorLabelsEnabled)
            Toggle("Restrict to current Space", isOn: $keepInOwnSpace)
            Toggle("Convert text to plain text", isOn: $convertTextToPlainText)
            Toggle("Close detail view when clicking outside", isOn: $autoCloseDetailView)
            Toggle("Shelf takes focus when shown", isOn: $takesFocusWhenShown)
        }
    }

    private var instantActionsSection: some View {
        Section("Instant Actions") {
            Toggle("Enable Instant Actions", isOn: $instantActionsEnabled)
            if instantActionsEnabled {
                Picker("After a successful action", selection: $closeAfterInstantAction) {
                    Text("Close shelf").tag(true)
                    Text("Keep shelf open").tag(false)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Shown during drag:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(ShelfActionID.instantActionCandidates) { action in
                            Toggle(action.title, isOn: Binding(
                                get: { selectedInstantIDs.contains(action.rawValue) },
                                set: { isOn in
                                    if isOn {
                                        selectedInstantIDs.insert(action.rawValue)
                                    } else {
                                        selectedInstantIDs.remove(action.rawValue)
                                    }
                                    saveInstantActionIDs()
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .font(.callout)
                        }
                    }
                }
            }
        }
    }

    private var exclusionsSection: some View {
        Section(l10n.s.shelfExclusionsTitle) {
            if sortedExclusions.isEmpty {
                Text(l10n.s.shelfExclusionsEmpty)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(sortedExclusions, id: \.self) { bundleID in
                    HStack(spacing: 9) {
                        Image(nsImage: InstalledApps.icon(for: bundleID))
                            .resizable()
                            .frame(width: 20, height: 20)
                        Text(InstalledApps.name(for: bundleID))
                        Spacer()
                        Button {
                            shelf.removeAutomaticExclusion(bundleID)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Button {
                showingAppPicker = true
            } label: {
                Label(l10n.s.autoQuitAddApp, systemImage: "plus")
            }
            Text(l10n.s.shelfExclusionsCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var storageSection: some View {
        Section("Application Data") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Temporary Folder")
                    Text(tempSizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reveal") { shelf.revealTemporaryData() }
                Button("Clear") {
                    shelf.clearTemporaryData()
                    refreshStorageSizes()
                }
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Actions Output Folder")
                    Text(outputSizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reveal") { shelf.revealActionsOutput() }
                Button("Clear") {
                    shelf.clearActionsOutput()
                    refreshStorageSizes()
                }
            }
        }
    }

    // MARK: - Helpers

    private var sortedExclusions: [String] {
        shelf.automaticExclusions.sorted {
            InstalledApps.name(for: $0)
                .localizedCaseInsensitiveCompare(InstalledApps.name(for: $1)) == .orderedAscending
        }
    }

    private var appPickerSheet: some View {
        let excluded = Set(shelf.automaticExclusions)
        return AppPickerView {
            showingAppPicker = false
        } onSelect: { url in
            showingAppPicker = false
            guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
            shelf.addAutomaticExclusion(bundleID)
        } loadApps: {
            InstalledApps.installedBundleApplications(excluding: excluded)
        }
    }

    private func loadInstantActionIDs() {
        let raw = UserDefaults.standard.stringArray(forKey: DefaultsKey.shelfInstantActionIDs)
            ?? ["airdrop", "compress", "copy", "mail", "messages"]
        selectedInstantIDs = Set(raw)
    }

    private func saveInstantActionIDs() {
        let ordered = ShelfActionID.instantActionCandidates
            .map(\.rawValue)
            .filter { selectedInstantIDs.contains($0) }
        UserDefaults.standard.set(ordered, forKey: DefaultsKey.shelfInstantActionIDs)
    }

    private func refreshStorageSizes() {
        DispatchQueue.global(qos: .utility).async {
            let tempBytes = ShelfService.shared.temporaryDataSize()
            let outBytes = ShelfService.shared.actionsOutputSize()
            let fmt = ByteCountFormatter()
            fmt.countStyle = .file
            let t = fmt.string(fromByteCount: tempBytes)
            let o = fmt.string(fromByteCount: outBytes)
            DispatchQueue.main.async {
                tempSizeText = t
                outputSizeText = o
            }
        }
    }
}
