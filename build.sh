#!/bin/zsh
# SPDX-License-Identifier: PolyForm-Strict-1.0.0
# Copyright (c) 2026 ClankerFarm

# Builds CF-Menu, assembles the .app bundle, signs it and (with --install)
# installs it into /Applications.
#
# The bundle is staged in a temporary directory outside ~/Documents: folders synced
# by File Provider gain xattrs (com.apple.provenance etc.) that invalidate codesign.
set -euo pipefail
cd "$(dirname "$0")"

# The icon catalog and the bundle are staged in temp dirs; sweep both however
# the script ends.
ICON_TMP=""
STAGE_TMP=""

cleanup() {
    [[ -n "$ICON_TMP" ]] && rm -rf "$ICON_TMP"
    [[ -n "$STAGE_TMP" ]] && rm -rf "$STAGE_TMP"
    return 0
}
trap cleanup EXIT
# zsh runs the EXIT trap when the script is hung up, but not when it is
# interrupted or terminated; route those through exit so a Ctrl-C partway
# into the build sweeps like any other ending.
trap 'exit 1' INT TERM HUP

# Flags: --dev builds the local-only "CF-Menu (Developer)" variant (its own
# bundle id, so it coexists with the official app); --install puts it in /Applications.
DEV=0
INSTALL=0
TEST=0
TEST_ARGS=()
for arg in "$@"; do
    case "$arg" in
        --dev)     DEV=1 ;;
        --install) INSTALL=1 ;;
        --test)    TEST=1 ;;
        --test-suite=*) TEST=1; TEST_ARGS+=("--suite=${arg#*=}") ;;
        --list-tests) TEST=1; TEST_ARGS+=(--list) ;;
    esac
done

if (( DEV )); then
    APP_NAME="ClankerBar (Developer)"
    EXECUTABLE="CFMenuDeveloper"
    APP_BUNDLE_ID="com.clankerfarm.cfmenu.dev"
    BUILD_VARIANT_FLAGS=(-D CFMENU_DEVELOPMENT)
    APP_OPTIMIZATION_FLAGS=(-Onone)
    BUILD_CONFIGURATION="debug"
else
    APP_NAME="ClankerBar"
    EXECUTABLE="CFMenu"
    APP_BUNDLE_ID="com.clankerfarm.cfmenu"
    BUILD_VARIANT_FLAGS=()
    APP_OPTIMIZATION_FLAGS=(-O)
    BUILD_CONFIGURATION="release"
fi
# Now Playing is read through /usr/bin/perl loading this library; see
# Sources/CFMenuMediaBridge. Staged under Contents/Frameworks, signed on its own.
NOW_PLAYING_ADAPTER_ID="$APP_BUNDLE_ID.now-playing"
NOW_PLAYING_ADAPTER="libCFMenuNowPlaying.dylib"
TARGET="arm64-apple-macosx14.0"
ENTITLEMENTS="Resources/CFMenu.entitlements"
LEGACY_IDENTITY="CF-Menu Local Signing"

developer_id_identity() {
    security find-identity -v -p codesigning 2>/dev/null \
        | grep 'Developer ID Application' \
        | head -1 \
        | sed -E 's/.*"(.*)".*/\1/' || true
}

# A find-identity listing also names certificates codesign then rejects (an
# expired one fails the build with errSecInternalComponent), and -v excludes
# every self-signed one; ask codesign itself with a throwaway copy of /bin/echo.
legacy_identity_installed() {
    local probe signed=1
    # A locked keychain still lists its identities but cannot sign with them,
    # and this one is locked after every reboot; unlock it before asking.
    security unlock-keychain -p cfmenu-signing \
        "$HOME/Library/Keychains/cfmenu-signing.keychain-db" 2>/dev/null || true
    probe="$(mktemp)"
    cp /bin/echo "$probe"
    /usr/bin/codesign --force --strip-disallowed-xattrs --sign "$LEGACY_IDENTITY" "$probe" \
        >/dev/null 2>&1 && signed=0
    rm -f "$probe"
    return $signed
}

# Any build that lands in /Applications needs a stable signature, not just the
# Developer one: macOS ties Accessibility and Screen Recording grants to the
# exact binary hash, so an ad-hoc rebuild orphans them while System Settings
# keeps showing them as granted, and no new prompt ever appears. A plain
# --install strands them under the released bundle id, on the app the user
# actually relies on. When no identity is installed, create the stable local one
# up front instead of falling through to ad-hoc — setup-signing.sh is free,
# offline and idempotent. Gating on the install rather than the variant keeps
# this off CI, where neither ci.yml nor release.yml passes --install.
if (( DEV || INSTALL )) && [[ -z "$(developer_id_identity)" ]] \
    && ! legacy_identity_installed; then
    echo "▸ No signing identity installed; creating the stable local one…"
    if ! ./Tools/setup-signing.sh; then
        echo "  ⚠ Tools/setup-signing.sh failed; signing ad-hoc instead." >&2
        echo "    Accessibility and Screen Recording grants will not survive rebuilds:" >&2
        echo "    System Settings will show them as granted while the app is not trusted." >&2
        echo "    After fixing the identity, clear the stale grant once with:" >&2
        echo "      tccutil reset Accessibility $APP_BUNDLE_ID" >&2
    fi
fi

codesign_with_timestamp_retry() {
    local attempt
    for attempt in 1 2 3; do
        if /usr/bin/codesign "$@"; then
            return 0
        fi
        if (( attempt < 3 )); then
            echo "  Developer ID signing failed; retrying ($((attempt + 1))/3)"
            sleep "$attempt"
        fi
    done
    return 1
}

write_swift_output_file_map() {
    local output_file="$1"
    local object_dir="$2"
    shift 2
    local source artifact

    {
        print -r -- "{"
        print -r -- "  \"\": {"
        print -r -- "    \"swift-dependencies\": \"$object_dir/master.swiftdeps\""
        print -r -- "  }"
        for source in "$@"; do
            artifact="${source//\//__}"
            artifact="${artifact%.swift}"
            print -r -- ","
            print -r -- "  \"$source\": {"
            print -r -- "    \"object\": \"$object_dir/$artifact.o\","
            print -r -- "    \"swift-dependencies\": \"$object_dir/$artifact.swiftdeps\""
            print -r -- "  }"
        done
        print -r -- "}"
    } > "$output_file"
}

sign_finder_new_file_extension() {
    local extension="$1/Contents/PlugIns/CFMenuFinderNewFile.appex"
    local identity="$2"
    [[ -d "$extension" ]] || return 0
    local options=(--force --strip-disallowed-xattrs
        --entitlements "$extension/Contents/Resources/Signing.entitlements" --sign "$identity")
    if [[ "${3:-0}" == "1" ]]; then
        codesign_with_timestamp_retry "${options[@]}" --options runtime --timestamp "$extension"
    else
        /usr/bin/codesign "${options[@]}" "$extension"
    fi
    /usr/bin/codesign --verify --strict "$extension"
}

finalize_installed_bundle_after_child() {
    local bundle="$1"
    local adapter="$bundle/Contents/Frameworks/$NOW_PLAYING_ADAPTER"
    local devid
    devid="$(developer_id_identity)"

    echo "▸ Finalizing installed signature…"
    sleep 3
    if [[ -n "$devid" ]]; then
        sign_finder_new_file_extension "$bundle" "$devid" 1
        [[ -f "$adapter" ]] && codesign_with_timestamp_retry --force --strip-disallowed-xattrs \
            --options runtime --timestamp --identifier "$NOW_PLAYING_ADAPTER_ID" --sign "$devid" "$adapter"
        codesign_with_timestamp_retry --force --strip-disallowed-xattrs --options runtime --timestamp \
            --entitlements "$bundle/Contents/Resources/Signing.entitlements" --sign "$devid" "$bundle"
    elif legacy_identity_installed; then
        sign_finder_new_file_extension "$bundle" "$LEGACY_IDENTITY"
        [[ -f "$adapter" ]] && /usr/bin/codesign --force --strip-disallowed-xattrs \
            --identifier "$NOW_PLAYING_ADAPTER_ID" --sign "$LEGACY_IDENTITY" "$adapter"
        /usr/bin/codesign --force --strip-disallowed-xattrs --sign "$LEGACY_IDENTITY" "$bundle"
    else
        sign_finder_new_file_extension "$bundle" -
        [[ -f "$adapter" ]] && /usr/bin/codesign --force --strip-disallowed-xattrs \
            --identifier "$NOW_PLAYING_ADAPTER_ID" --sign - "$adapter"
        /usr/bin/codesign --force --strip-disallowed-xattrs --sign - "$bundle"
    fi
    [[ -f "$adapter" ]] && /usr/bin/codesign --verify --strict "$adapter"
    /usr/bin/codesign --verify --deep --strict "$bundle"
    echo "✓ Signature ready: $bundle"
}

if (( INSTALL && ! TEST )) && [[ "${CFMENU_INSTALL_CHILD:-0}" != "1" ]]; then
    CFMENU_INSTALL_CHILD=1 "$0" "$@"
    child_status=$?
    if (( child_status != 0 )); then
        exit "$child_status"
    fi
    finalize_installed_bundle_after_child "/Applications/$APP_NAME.app"
    exit 0
fi

# Prefer the macOS 26 SDK when present: the 27 SDK turns SwiftUI property wrappers
# into macros (SwiftUIMacros plugin) that the Command Line Tools cannot load yet.
PINNED_SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk"
if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    SDK="$(xcrun --show-sdk-path)"
elif [[ -d "$PINNED_SDK" ]]; then
    SDK="$PINNED_SDK"
else
    SDK="$(xcrun --show-sdk-path)"
fi
SDK_COMPAT_FLAGS=()
VM_STATISTICS_COMPAT_FLAGS=(-I Sources/CFMenuSystemShims/VMStats)
HID_EVENT_SYSTEM_FLAGS=(-I Sources/CFMenuSystemShims/HIDEvent)
CORE_AUDIO_TAP_FLAGS=(-I Sources/CFMenuSystemShims/AudioTap)
GIF_CODEC_FLAGS=(-I Sources/CFMenuGIFCodec)
GIF_CODEC_OBJECTS=(build/objects/recorder-gif-codec/RecorderGIFCodec.o
                   build/objects/recorder-gif-codec/cgif_raw.o)
if [[ "$SDK" == "$PINNED_SDK" ]]; then
    # Swift 6.4 can read the SDK 26 interfaces when given their compiler version.
    SDK_COMPAT_FLAGS=(-Xfrontend -interface-compiler-version -Xfrontend 6.3.2)
fi

# The defaults migrations under test need a real UserDefaults suite, and every
# suite leaves an empty plist in ~/Library/Preferences. The tests already clear
# the domains, but cfprefsd writes the emptied file back out around the time the
# process that owned it exits, so only a caller that outlives the run can remove
# them. `PreferenceNamespaceTests` scans every compiled Swift test file against
# these namespaces, which keeps this sweep complete without a second list.
discard_test_preferences() {
    local preferences="${1:-$HOME/Library/Preferences}" name attempt
    local survivors=0 quiet_passes=0
    # cfprefsd can recreate an emptied domain after the first removal. Require
    # two quiet checks, but keep a hard limit so persistent failures still fail CI.
    for attempt in {1..10}; do
        for name in "com.cfmenu.tests."; do
            rm -f "$preferences"/$name*.plist(N)
        done
        rm -f "$preferences/metrics-tests.plist"
        sleep 0.2
        survivors=$(find "$preferences" -maxdepth 1 \
            \( -name "com.cfmenu.tests.*.plist" \
               -o -name "metrics-tests.plist" \) 2>/dev/null | wc -l | tr -d ' ')
        if [[ "$survivors" == "0" ]]; then
            quiet_passes=$((quiet_passes + 1))
            if (( quiet_passes == 2 )); then return 0; fi
        else
            quiet_passes=0
        fi
    done
    echo "✗ test preferences did not settle in $preferences ($survivors remaining)" >&2
    return 1
}

# Standalone automated tests: pure contracts plus isolated disk, subprocess,
# keyboard-data and media fixtures. No application windows or device capture.
mkdir -p "${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" build/objects/recorder-gif-codec
xcrun clang -O3 -std=c99 -target "$TARGET" -isysroot "$SDK" \
    -c Sources/CFMenuGIFCodec/RecorderGIFCodec.c -o "$GIF_CODEC_OBJECTS[1]"
xcrun clang -O3 -std=c99 -target "$TARGET" -isysroot "$SDK" \
    -c Sources/CFMenuGIFCodec/vendor/cgif/cgif_raw.c -o "$GIF_CODEC_OBJECTS[2]"

if (( TEST )); then
    python3 Tests/generate_sources.py
    TEST_OBJECT_DIR="build/objects/tests"
    mkdir -p "$TEST_OBJECT_DIR"
    TEST_SOURCES=(
        Sources/CFMenu/Modules/Media/MediaSupport.swift
        Sources/CFMenu/Modules/EventTapSupport.swift
        Sources/CFMenu/Modules/EventTap.swift
        Sources/CFMenu/Core/CFM_QuitProtectionSupport.swift
        Sources/CFMenu/Core/CFM_QuitProtectionStrings.swift
        Sources/CFMenu/Core/CFM_CalendarPermissionReader.swift
        Sources/CFMenu/Core/CFM_Defaults.swift
        Sources/CFMenu/Core/CFM_NotchStrings.swift
        Sources/CFMenu/Core/CFM_NotchTourStrings.swift
        Sources/CFMenu/Core/CFM_NotchEditorStrings.swift
        Sources/CFMenu/Views/Settings/NotchSettingsTabRow.swift
        Sources/CFMenu/Core/CFM_NotchActivityStrings.swift
        Sources/CFMenu/Modules/Notch/NotchTimerSupport.swift
        Sources/CFMenu/Modules/Notch/NotchAppFullscreen.swift
        Sources/CFMenu/Modules/Notch/NotchTimerAlert.swift
        Sources/CFMenu/Views/Notch/NotchIslandAlert.swift
        Sources/CFMenu/Modules/Notch/NotchAccessorySupport.swift
        Sources/CFMenu/Modules/Notch/NotchAccessoryConnectionMonitor.swift
        Sources/CFMenu/Modules/QuickTools/CameraPreviewSupport.swift
        Sources/CFMenu/Core/CFM_NotchMusicExtrasStrings.swift
        Sources/CFMenu/Core/CFM_NotchClipboardSizeStrings.swift
        Sources/CFMenu/Modules/Notch/NotchLyricsSupport.swift
        Sources/CFMenu/Modules/Notch/NotchQueueSupport.swift
        Sources/CFMenu/Modules/Notch/NotchPreferredPlayer.swift
        Sources/CFMenu/Core/CFM_NotchFilesStrings.swift
        Sources/CFMenu/Core/CFM_NotchWatchStrings.swift
        Sources/CFMenu/Modules/Notch/NotchWatchSupport.swift
        Sources/CFMenu/Core/CFM_NotchMascotStrings.swift
        Sources/CFMenu/Modules/Notch/NotchMascotSupport.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarDropletMotion.swift
        Sources/CFMenu/Modules/Notch/NotchDownloadSupport.swift
        Sources/CFMenu/Modules/Notch/NotchDownloadProgressObserver.swift
        Sources/CFMenu/Core/CFM_NotchCalendarStrings.swift
        Sources/CFMenu/Core/CFM_NotchNotificationStrings.swift
        Sources/CFMenu/Core/CFM_NotchGestureStrings.swift
        Sources/CFMenu/Core/CFM_NotchAgentStrings.swift
        Sources/CFMenu/Core/CFM_CodexAccountStrings.swift
        Sources/CFMenu/Core/CFM_ClaudeAccountStrings.swift
        Sources/CFMenu/Modules/Notch/NotchAgentSupport.swift
        Sources/CFMenu/Core/CFM_NotchLockScreenStrings.swift
        Sources/CFMenu/Modules/Notch/NotchLockScreenSupport.swift
        Sources/CFMenu/Modules/AgentUsage/AgentUsageModels.swift
        Sources/CFMenu/Modules/AgentUsage/AgentPricing.swift
        Sources/CFMenu/Modules/AgentUsage/AgentLogObject.swift
        Sources/CFMenu/Modules/AgentUsage/AgentLogParser.swift
        Sources/CFMenu/Modules/AgentUsage/Harness/AgentHarnessReader.swift
        Sources/CFMenu/Modules/AgentUsage/Harness/ClaudeReader.swift
        Sources/CFMenu/Modules/AgentUsage/Harness/CodexReader.swift
        Sources/CFMenu/Modules/AgentUsage/Harness/OpenCodeReader.swift
        Sources/CFMenu/Modules/AgentUsage/Harness/CopilotReader.swift
        Sources/CFMenu/Modules/AgentUsage/Harness/CursorReader.swift
        Sources/CFMenu/Modules/AgentUsage/Harness/CursorTranscriptAccess.swift
        Sources/CFMenu/Modules/AgentUsage/AgentUsageSummary.swift
        Sources/CFMenu/Modules/AgentUsage/AgentUsageStore.swift
        Sources/CFMenu/Modules/AgentUsage/AgentUsageArchive.swift
        Sources/CFMenu/Modules/AgentUsage/AgentClaudeAppUsage.swift
        Sources/CFMenu/Modules/AgentUsage/AgentCLIConversation.swift
        Sources/CFMenu/Modules/AgentUsage/AgentClaudeServer.swift
        Sources/CFMenu/Modules/AgentUsage/ClaudeAccountProfile.swift
        Sources/CFMenu/Modules/AgentUsage/AgentCodexServer.swift
        Sources/CFMenu/Modules/AgentUsage/CodexAccountLimits.swift
        Sources/CFMenu/Modules/AgentUsage/CodexProfileLimitsService.swift
        Sources/CFMenu/Modules/AgentUsage/AgentOpenCodeReader.swift
        Sources/CFMenu/Modules/Notch/NotchGestureSupport.swift
        Sources/CFMenu/Modules/Notch/NotchSectionPaging.swift
        Sources/CFMenu/Modules/Notch/NotchSliderEditing.swift
        Sources/CFMenu/Modules/Notch/NotchNotificationSupport.swift
        Sources/CFMenu/Modules/Notch/NotchNotificationReaderCore.swift
        Sources/CFMenu/Modules/Notch/NotchCalendarSupport.swift
        Sources/CFMenu/Modules/Notch/NotchKeepAwakeSupport.swift
        Sources/CFMenu/Modules/Notch/NotchSupport.swift
        Sources/CFMenu/Modules/Notch/NotchMenuBarSpace.swift
        Sources/CFMenu/Modules/Notch/NotchAudioLevelSupport.swift
        Sources/CFMenu/Modules/Notch/NotchVolumeKeyGate.swift
        Sources/CFMenu/Modules/Notch/NotchMusicSupport.swift
        Sources/CFMenu/Views/Notch/NotchDecorativeClock.swift
        Sources/CFMenu/Modules/Notch/NotchBrowserArtworkSupport.swift
        Sources/CFMenu/Views/Notch/NotchEqualizerBars.swift
        Sources/CFMenu/Views/Notch/NotchScrollEdgeFade.swift
        Sources/CFMenu/Views/Notch/NotchAgentComponents.swift
        Sources/CFMenu/Views/Notch/NotchAgentAnimationView.swift
        Sources/CFMenu/Views/CFM_WindowVisibilityReader.swift
        Sources/CFMenu/Modules/Notch/NotchMusicAutomationSupport.swift
        Sources/CFMenu/Modules/Notch/NotchMusicAutomation.swift
        Sources/CFMenu/Modules/MediaAudio/Notch/CFM_NotchPlaybackSource.swift
        Sources/CFMenu/Modules/MediaAudio/Notch/CFM_NotchPlaybackCommand.swift
        Sources/CFMenu/Modules/Notch/NotchMusicCommandWriter.swift
        Sources/CFMenu/Core/CFM_FeatureCatalog.swift
        Sources/CFMenu/Core/CFM_FeaturePresets.swift
        Sources/CFMenu/Core/CFM_FeatureHubStrings.swift
        Sources/CFMenu/Core/CFM_MixerScreenSharingStrings.swift
        Sources/CFMenu/Core/CFM_ShortcutSettingsStrings.swift
        Sources/CFMenu/Core/CFM_SwitcherShortcutStrings.swift
        Sources/CFMenu/Core/CFM_SettingsBackupSupport.swift
        Sources/CFMenu/Core/CFM_BackupStrings.swift
        Sources/CFMenu/Core/CFM_SnippetStrings.swift
        Sources/CFMenu/Core/CFM_AlertSoundStrings.swift
        Sources/CFMenu/Core/CFM_BrightnessStrings.swift
        Sources/CFMenu/Core/CFM_MediaImageStrings.swift
        Sources/CFMenu/Core/CFM_QuickToggleStrings.swift
        Sources/CFMenu/Core/CFM_ScreenshotStrings.swift
        Sources/CFMenu/Core/CFM_RecentCaptureStrings.swift
        Sources/CFMenu/Core/CFM_RecorderStrings.swift
        Sources/CFMenu/Core/CFM_RecorderShareStrings.swift
        Sources/CFMenu/Core/CFM_CameraPreviewStrings.swift
        Sources/CFMenu/Core/CFM_WallpaperStrings.swift
        Sources/CFMenu/Modules/Wallpaper/WallpaperSupport.swift
        Sources/CFMenu/Views/MenuPanel/WallpaperThumbnailView.swift
        Sources/CFMenu/Core/CFM_ScratchpadStrings.swift
        Sources/CFMenu/Core/CFM_FinderRenameStrings.swift
        Sources/CFMenu/Core/CFM_FinderNewFileStrings.swift
        Sources/CFMenu/Core/CFM_FinderNewFileSupport.swift
        Sources/CFMenuFinderExt/CFM_FinderNewFileExtension.swift
        Sources/CFMenu/Modules/Finder/FinderNewFileCreator.swift
        Sources/CFMenu/Core/CFM_CommandBarStrings.swift
        Sources/CFMenu/Core/CFM_FeedbackStrings.swift
        Sources/CFMenu/Core/CFM_RadialMenuStrings.swift
        Sources/CFMenu/Core/CFM_MenuBarAppearanceStrings.swift
        Sources/CFMenu/Core/CFM_AppAppearance.swift
        Sources/CFMenu/Core/CFM_AppearanceStrings.swift
        Sources/CFMenu/Core/CFM_GeneralSettingsStrings.swift
        Sources/CFMenu/Core/CFM_SettingsPageStrings.swift
        Sources/CFMenu/Core/CFM_BatteryTimeStrings.swift
        Sources/CFMenu/Core/CFM_CPUCoreStrings.swift
        Sources/CFMenu/Core/CFM_MonitorLayoutStrings.swift
        Sources/CFMenu/Core/CFM_KeepAwakeStrings.swift
        Sources/CFMenu/Core/CFM_BluetoothSleepStrings.swift
        Sources/CFMenu/Core/CFM_PermissionGuideStrings.swift
        Sources/CFMenu/Core/CFM_ConnectedDevicesStrings.swift
        Sources/CFMenu/Modules/Snippets/TextSnippetSupport.swift
        Sources/CFMenu/Modules/RadialMenu/RadialMenuSupport.swift
        Sources/CFMenu/Modules/QuickTools/ScratchpadSupport.swift
        Sources/CFMenu/Modules/QuickTools/ScratchpadStore.swift
        Sources/CFMenu/Modules/KillProcess/KillProcessSupport.swift
        Sources/CFMenu/Modules/Recorder/RecorderSupport.swift
        Sources/CFMenu/Modules/Recorder/RecorderSampleTiming.swift
        Sources/CFMenu/Modules/Recorder/RecorderWriter.swift
        Sources/CFMenu/Modules/Recorder/RecorderCaptureEngine.swift
        Sources/CFMenu/Core/CFM_RecorderExportStrings.swift
        Sources/CFMenu/Core/CFM_RecorderExportFormatStrings.swift
        Sources/CFMenu/Modules/Recorder/RecorderComposer.swift
        Sources/CFMenu/Modules/Recorder/RecorderComposerPlan.swift
        Sources/CFMenu/Modules/Recorder/RecorderCursorSprite.swift
        Sources/CFMenu/Modules/Recorder/RecorderTextRenderer.swift
        Sources/CFMenu/Modules/Recorder/RecorderImageRenderer.swift
        Sources/CFMenu/Modules/Recorder/RecorderExporter.swift
        Sources/CFMenu/Modules/Recorder/RecorderGIFClipboard.swift
        Sources/CFMenu/Modules/Recorder/RecorderGIFWriter.swift
        Sources/CFMenu/Modules/Recorder/RecorderFastGIFWriter.swift
        Sources/CFMenu/Modules/Recorder/RecorderGIFWorkspace.swift
        Sources/CFMenu/Modules/Recorder/RecorderComposition.swift
        Sources/CFMenu/Modules/Recorder/RecordingSharingSupport.swift
        Sources/CFMenu/Modules/PrivateFileStore.swift
        Sources/CFMenu/Modules/Recorder/RecorderTakeStore.swift
        Sources/CFMenu/Modules/Recorder/RecorderPresetImageStore.swift
        Sources/CFMenu/Modules/Recorder/RecorderMotion.swift
        Sources/CFMenu/Modules/Recorder/RecorderPointerTrack.swift
        Sources/CFMenu/Modules/Recorder/RecorderTypingTrack.swift
        Sources/CFMenu/Modules/Recorder/RecorderTimeline.swift
        Sources/CFMenu/Modules/Recorder/RecorderTextOverlay.swift
        Sources/CFMenu/Modules/Recorder/RecorderImageOverlay.swift
        Sources/CFMenu/Modules/Recorder/RecorderBlurRegion.swift
        Sources/CFMenu/Modules/Recorder/RecorderEditDocument.swift
        Sources/CFMenu/Core/CFM_AppInfo.swift
        Sources/CFMenu/Core/CFM_GlobalShortcut.swift
        Sources/CFMenu/Core/CFM_SymbolicHotKeys.swift
        Sources/CFMenu/Modules/SystemShortcutTakeoverSupport.swift
        Sources/CFMenu/Core/CFM_Localization.swift
        Sources/CFMenu/Core/Localizations/Strings+*.swift
        Sources/CFMenu/Core/CFM_FeatureStrings.swift
        Sources/CFMenu/Core/CFM_KillProcessStrings.swift
        Sources/CFMenu/Core/CFM_PortManagerStrings.swift
        Sources/CFMenu/Core/CFM_WhatsAppDownloadStrings.swift
        Sources/CFMenu/Core/CFM_WhatsAppOrganizerStrings.swift
        Sources/CFMenu/Core/CFM_ReleaseNotes.swift
        Sources/CFMenu/Core/CFM_ReleaseDigest.swift
        Sources/CFMenu/Core/CFM_ReleaseChangeAliases.swift
        Sources/CFMenu/Core/CFM_WhatsNewStrings.swift
        Sources/CFMenu/Core/CFM_URLCleaning.swift
        Sources/CFMenu/Modules/URLCleanerLinkMetadata.swift
        Sources/CFMenu/Modules/GeneralPasteboardAccess.swift
        Sources/CFMenu/Modules/Clipboard/ClipboardHistoryWrite.swift
        Sources/CFMenu/Modules/Bluetooth/BluetoothSleepSupport.swift
        Sources/CFMenu/Modules/MediaAudio/Media/Audio/CFM_BoostLimiter.swift
        Sources/CFMenu/Modules/DockPreview/DockPreviewSupport.swift
        Sources/CFMenu/Modules/DockPreview/DockAutohideHold.swift
        Sources/CFMenu/Modules/SpacesOrder/SpacesOrderHold.swift
        Sources/CFMenu/Modules/Homebrew/HomebrewSupport.swift
        Sources/CFMenu/Modules/Homebrew/HomebrewEnvironment.swift
        Sources/CFMenu/Modules/Homebrew/HomebrewManager.swift
        Sources/CFMenu/Views/MenuPanel/PanelHomebrewFilterPicker.swift
        Sources/CFMenu/Views/CFM_HomebrewOperationStatusView.swift
        Sources/CFMenu/Modules/AppUpdates/AppUpdatesSupport.swift
        Sources/CFMenu/Modules/AppUpdates/AppUpdateFeedSupport.swift
        Sources/CFMenu/Core/CFM_AppUpdateStrings.swift
        Sources/CFMenu/Core/CFM_DiskImageInstallerStrings.swift
        Sources/CFMenu/Modules/DiskImageInstaller/DiskImageInstallerSupport.swift
        Sources/CFMenu/Views/CFM_NonModalAlert.swift
        Sources/CFMenu/Modules/Clipboard/ClipboardHistorySupport.swift
        Sources/CFMenu/Modules/ThumbnailCache.swift
        Sources/CFMenu/Core/CFM_ColorValue.swift
        Sources/CFMenu/Modules/Clipboard/ClipboardAutoClearSupport.swift
        Sources/CFMenu/Modules/AutoQuit/AutoQuitSupport.swift
        Sources/CFMenu/Core/CFM_AutoQuitDockAppsStrings.swift
        Sources/CFMenu/Modules/Shelf/ShelfSupport.swift
        Sources/CFMenu/Modules/Shelf/ShelfFilePromiseTransfer.swift
        Sources/CFMenu/Core/CFM_ShelfPromiseDeliveryStrings.swift
        Sources/CFMenu/Modules/Finder/FinderRenameSupport.swift
        Sources/CFMenu/Modules/Update/UpdateInstallerSupport.swift
        Sources/CFMenu/Modules/Update/UpdateServiceSupport.swift
        Sources/CFMenu/Modules/InstalledApps.swift
        Sources/CFMenu/Modules/LaunchAtLoginSupport.swift
        Sources/CFMenu/Views/Settings/SettingsSearchSupport.swift
        Sources/CFMenu/Views/Settings/SettingsSidebarSupport.swift
        Sources/CFMenu/Views/Settings/FeatureVisibilitySupport.swift
        Sources/CFMenu/Views/Onboarding/WhatsNewSupport.swift
        Sources/CFMenu/Views/Settings/SettingsWindow.swift
        Sources/CFMenu/Core/CFM_SettingsNavigationStrings.swift
        Sources/CFMenu/Bootstrap/CFM_MenuBarSpacingSupport.swift
        Sources/CFMenu/Bootstrap/CFM_MenuBarAllowanceSupport.swift
        Sources/CFMenu/Bootstrap/CFM_ReopenRequestSupport.swift
        Sources/CFMenu/Bootstrap/CFM_StatusItemAnchorSupport.swift
        Sources/CFMenu/Modules/DockClick/DockClickSupport.swift
        Sources/CFMenu/Modules/Finder/CutPasteProgressSupport.swift
        Sources/CFMenu/Modules/Finder/CutPastePrivilegeSupport.swift
        Sources/CFMenu/Modules/Finder/FinderPasteImageSupport.swift
        Sources/CFMenu/Modules/MiddleClick/MiddleClickSupport.swift
        Sources/CFMenu/Modules/MouseNavigation/MouseNavigationSupport.swift
        Sources/CFMenu/Modules/MouseNavigation/MouseNavigationKeys.swift
        Sources/CFMenu/Modules/MouseButtons/MouseButtonShortcutSupport.swift
        Sources/CFMenu/Modules/MouseButtons/MouseSpacesGestureSupport.swift
        Sources/CFMenu/Modules/MouseClickDebounce/MouseClickDebounceSupport.swift
        Sources/CFMenu/Modules/MouseExceptions/MouseAppExceptionSupport.swift
        Sources/CFMenu/Modules/MouseExceptions/MouseAppExceptions.swift
        Sources/CFMenu/Modules/WindowServerSupport.swift
        Sources/CFMenu/Modules/WindowMaximizerSupport.swift
        Sources/CFMenu/Core/CFM_MouseButtonStrings.swift
        Sources/CFMenu/Core/CFM_MouseClickDebounceStrings.swift
        Sources/CFMenu/Core/CFM_MouseExceptionStrings.swift
        Sources/CFMenu/Core/CFM_ClipboardIgnoredAppsStrings.swift
        Sources/CFMenu/Core/CFM_ClipboardRetentionStrings.swift
        Sources/CFMenu/Core/CFM_WindowLayoutIgnoredAppsStrings.swift
        Sources/CFMenu/Modules/WindowLayout/WindowLayoutIgnoredApps.swift
        Sources/CFMenu/Core/CFM_WindowPreviewExclusionStrings.swift
        Sources/CFMenu/Core/CFM_WindowMaximizerExclusionStrings.swift
        Sources/CFMenu/Core/CFM_DiskExclusionStrings.swift
        Sources/CFMenu/Core/CFM_SwitcherAppRulesStrings.swift
        Sources/CFMenu/Modules/QuickTools/QuickToolsSupport.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarSupport.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarPreferences.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarUnitCatalog.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarExpressions.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarCalculator.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarColors.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarEmoji.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarLinks.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarDates.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarRowShortcuts.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarSystemSettingsSupport.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarFileSearchSupport.swift
        Sources/CFMenu/Modules/CommandBar/CommandBarQueryMemory.swift
        Sources/CFMenu/Modules/SpotlightNamesSupport.swift
        Sources/CFMenu/Modules/QuickTools/MicMuteSupport.swift
        Sources/CFMenu/Modules/QuickTools/QuickTogglesSupport.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotCapturePolicy.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotSupport.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotCanvasSupport.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotImageImport.swift
        Sources/CFMenu/Modules/Media/MediaImageProcessing.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotImageFile.swift
        Sources/CFMenu/Views/Settings/ScreenCaptureToolPicker.swift
        Sources/CFMenu/Views/Settings/MonitorToken.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotRenderer.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotImageLayerRendering.swift
        Sources/CFMenu/Modules/QuickTools/RecentCaptureStore.swift
        Sources/CFMenu/Modules/QuickTools/ScreenshotSharingSupport.swift
        Sources/CFMenu/Modules/QuickTools/WindowActivationPolicy.swift
        Sources/CFMenu/Modules/KeyboardDebounce/KeyboardDebounceSupport.swift
        Sources/CFMenu/Modules/SuperKey/SuperKeySupport.swift
        Sources/CFMenu/Modules/SuperKey/SuperKeyMappingGuard.swift
        Sources/CFMenu/Core/CFM_SuperKeyStrings.swift
        Sources/CFMenu/Core/CFM_InputSourceSelection.swift
        Sources/CFMenu/Modules/SessionActivity.swift
        Sources/CFMenu/Modules/SessionActivitySupport.swift
        Sources/CFMenu/Modules/EventTimestamp.swift
        Sources/CFMenu/Modules/OwnKeyEvent.swift
        Sources/CFMenu/Modules/ScrollWheelSupport.swift
        Sources/CFMenu/Modules/HorizontalWheelScrolling.swift
        Sources/CFMenu/Views/CFM_DragSelectionWheel.swift
        Sources/CFMenu/Modules/SmoothScrollSupport.swift
        Sources/CFMenu/Modules/MouseAcceleration/MouseAccelerationSupport.swift
        Sources/CFMenu/Modules/FocusFollowsMouse/FocusFollowsMouseSupport.swift
        Sources/CFMenu/Modules/AssistiveKeyboard.swift
        Sources/CFMenu/Modules/Switcher/SwitcherModels.swift
        Sources/CFMenu/Modules/Switcher/WindowServerCaptureQueue.swift
        Sources/CFMenu/Modules/Switcher/SwitcherSupport.swift
        Sources/CFMenu/Modules/Switcher/SwitcherExclusiveFullscreenWatch.swift
        Sources/CFMenu/Modules/Switcher/SpaceHopSupport.swift
        Sources/CFMenu/Modules/Switcher/WindowUseOrder.swift
        Sources/CFMenu/Modules/Switcher/WindowEnumeratorAccessibilityPrefetch.swift
        Sources/CFMenu/Modules/Metrics/MetricFormat.swift
        Sources/CFMenu/Modules/Metrics/VMStatisticsDecoder.swift
        Sources/CFMenu/Modules/KeepAwakeAutomationSupport.swift
        Sources/CFMenu/Modules/SudoersSupport.swift
        Sources/CFMenu/Modules/Metrics/BatteryTimeSupport.swift
        Sources/CFMenu/Modules/Metrics/BatteryPowerSupport.swift
        Sources/CFMenu/Modules/BoundedProcessRunner.swift
        Sources/CFMenu/Modules/DetachedProcess.swift
        Sources/CFMenu/Modules/ShellSupport.swift
        Sources/CFMenu/Modules/PortManager/PortManagerSupport.swift
        Sources/CFMenu/Modules/Metrics/NetworkProcessSupport.swift
        Sources/CFMenu/Modules/Metrics/NetworkSampler.swift
        Sources/CFMenu/Modules/Metrics/NetworkAddressService.swift
        Sources/CFMenu/Modules/Metrics/SpeedTest.swift
        Sources/CFMenu/Modules/Metrics/PeripheralBatterySampler.swift
        Sources/CFMenu/Modules/Metrics/PeripheralBatterySupport.swift
        Sources/CFMenu/Modules/Metrics/DiskSupport.swift
        Sources/CFMenu/Modules/Metrics/MonitorSamplingPolicy.swift
        Sources/CFMenu/Modules/Metrics/USBDeviceSampler.swift
        Sources/CFMenu/Modules/Metrics/CPUCoreSampler.swift
        Sources/CFMenu/Modules/Metrics/MaxCapacityProbe.swift
        Sources/CFMenu/Modules/SystemCore/Metrics/CFM_TemperatureSensorSelector.swift
        Sources/CFMenu/Modules/Metrics/SustainedAlertGate.swift
        Sources/CFMenu/Modules/WindowLayout/WindowLayoutSupport.swift
        Sources/CFMenu/Modules/WindowLayout/WindowStageManagerSupport.swift
        Sources/CFMenu/Core/CFM_WindowStageManagerStrings.swift
        Sources/CFMenu/Core/CFM_WindowEdgeSnapRestoreStrings.swift
        Sources/CFMenu/Modules/WindowLayout/WindowGestureSupport.swift
        Sources/CFMenu/Core/CFM_WindowDirectionalStrings.swift
        Sources/CFMenu/Core/CFM_PointerDisplayStrings.swift
        Sources/CFMenu/Core/CFM_GraphScaleStrings.swift
        Sources/CFMenu/Core/CFM_NotchLowBatteryStrings.swift
        Sources/CFMenu/Modules/CleaningMode/CleaningUnlockCounter.swift
        Sources/CFMenu/Modules/CleaningMode/CleaningMouseReleaseGate.swift
        Sources/CFMenu/Modules/Display/ExtraBrightnessSupport.swift
        Sources/CFMenu/Modules/Display/BrightnessSupport.swift
        Sources/CFMenu/Modules/Display/MonitorVolumeKeySettings.swift
        Sources/CFMenu/Modules/Display/LidDimmingSupport.swift
        Sources/CFMenu/Modules/Cleaner/CleanerSupport.swift
        Sources/CFMenu/Modules/Cleaner/CleanerPolicy.swift
        Sources/CFMenu/Modules/Cleaner/CleanerSchedule.swift
        Sources/CFMenu/Modules/Uninstall/UninstallerSupport.swift
        Sources/CFMenu/Modules/ManagedDownloads/WhatsAppDownloadSupport.swift
        Sources/CFMenu/Core/CFM_SecureInputSupport.swift
        Tests/*.swift
        build/generated-tests/*.swift
    )
    TEST_OUTPUT_FILE_MAP="$TEST_OBJECT_DIR/output-file-map.json"
    write_swift_output_file_map "$TEST_OUTPUT_FILE_MAP" "$TEST_OBJECT_DIR" "${TEST_SOURCES[@]}"
    echo "▸ Building & running tests against $(basename "$SDK")…"
    swiftc -Onone -incremental -enable-batch-mode -j "$(sysctl -n hw.logicalcpu)" \
        -module-name CFMenuTests -output-file-map "$TEST_OUTPUT_FILE_MAP" \
        -target "$TARGET" -sdk "$SDK" "${SDK_COMPAT_FLAGS[@]}" \
        "${VM_STATISTICS_COMPAT_FLAGS[@]}" "${CORE_AUDIO_TAP_FLAGS[@]}" "${GIF_CODEC_FLAGS[@]}" \
        "${TEST_SOURCES[@]}" "${GIF_CODEC_OBJECTS[@]}" -o build/metrics-tests
    test_status=0
    ./build/metrics-tests "${TEST_ARGS[@]}" || test_status=$?
    if (( ${#TEST_ARGS} == 0 )); then
        ./Tests/PreferenceCleanupTests.sh || test_status=1
        ./Tests/UninstallSpacesTests.sh || test_status=1
        ./Tests/FinderExtensionUninstallTests.sh || test_status=1
        ./Tests/DeveloperInstallIsolationTests.sh || test_status=1
    fi
    discard_test_preferences || test_status=1
    exit $test_status
fi

echo "▸ Compiling ($BUILD_CONFIGURATION) against $(basename "$SDK")…"
APP_SOURCES=(Sources/CFMenu/**/*.swift)
if (( ! DEV )); then
    # A release starts from an empty build directory, so nothing an earlier
    # build left behind (an old icon catalog, a staged bundle) can reach it.
    # Only the compiler's incremental records stay: they rebuild whatever
    # changed since, and a fresh checkout has none.
    find build -mindepth 1 -maxdepth 1 ! -name objects -exec rm -rf {} + 2>/dev/null || true
fi
APP_OBJECT_DIR="build/objects/$EXECUTABLE"
mkdir -p build "$APP_OBJECT_DIR"
APP_OUTPUT_FILE_MAP="$APP_OBJECT_DIR/output-file-map.json"
write_swift_output_file_map "$APP_OUTPUT_FILE_MAP" "$APP_OBJECT_DIR" "${APP_SOURCES[@]}"
# Without -j the driver compiles one file at a time, and without batch mode
# each file's compiler parses the whole module again: a clean release took a
# quarter of an hour. Batches share that work and run on every core, and the
# optimization stays per file, as before.
swiftc -module-cache-path "${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" "${APP_OPTIMIZATION_FLAGS[@]}" -incremental -enable-batch-mode -j "$(sysctl -n hw.logicalcpu)" \
    -output-file-map "$APP_OUTPUT_FILE_MAP" \
    -target "$TARGET" -sdk "$SDK" "${SDK_COMPAT_FLAGS[@]}" "${VM_STATISTICS_COMPAT_FLAGS[@]}" "${HID_EVENT_SYSTEM_FLAGS[@]}" \
    "${CORE_AUDIO_TAP_FLAGS[@]}" "${GIF_CODEC_FLAGS[@]}" \
    "${BUILD_VARIANT_FLAGS[@]}" \
    "${APP_SOURCES[@]}" "${GIF_CODEC_OBJECTS[@]}" -o "build/$EXECUTABLE"
if [[ -f Tests/AudioTapImports.awk ]]; then xcrun dyld_info -imports "build/$EXECUTABLE" | awk -f Tests/AudioTapImports.awk; fi

echo "▸ Compiling Finder New File extension…"
swiftc -module-cache-path "${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" -O -parse-as-library -application-extension -emit-executable \
    -target "$TARGET" -sdk "$SDK" "${SDK_COMPAT_FLAGS[@]}" "${BUILD_VARIANT_FLAGS[@]}" \
    Sources/CFMenuFinderExt/CFM_FinderNewFileExtension.swift \
    Sources/CFMenu/Core/CFM_FinderNewFileSupport.swift \
    Sources/CFMenu/Core/CFM_FinderNewFileStrings.swift \
    -framework AppKit -framework FinderSync -Xlinker -e -Xlinker _NSExtensionMain \
    -o build/CFMenuFinderNewFile

echo "▸ Compiling Now Playing adapter…"
swiftc -module-cache-path "${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" -O -target "$TARGET" -sdk "$SDK" "${SDK_COMPAT_FLAGS[@]}" -emit-library \
    -module-name CFMenuNowPlaying \
    Sources/CFMenuMediaBridge/CFM_NowPlayingAdapter.swift \
    Sources/CFMenuMediaBridge/CFM_NowPlayingQueue.swift \
    Sources/CFMenuMediaBridge/CFM_NowPlayingSelection.swift \
    Sources/CFMenu/Modules/MediaAudio/Notch/CFM_NotchPlaybackSource.swift \
    Sources/CFMenu/Modules/MediaAudio/Notch/CFM_NotchPlaybackCommand.swift \
    -o "build/$NOW_PLAYING_ADAPTER"

echo "▸ Generating app icon…"
# Use the same pinned SDK as the app build: the default MacOSX.sdk may be 27,
# whose Command Line Tools copy is missing Foundation headers MakeIcon needs.
swift -module-cache-path "${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" -sdk "$SDK" Tools/MakeIcon.swift build/AppIcon.iconset
xattr -c -r build/AppIcon.iconset build/AppIcon.icns build/MenuBarIcon.png build/MenuBarIcon@2x.png build/BrandMark.png 2>/dev/null || true
ACTOOL_BIN="$(xcrun --find actool 2>/dev/null || true)"
ICON_TMP="$(mktemp -d)"
ADAPTIVE_SKIP=""
if [[ -z "$ACTOOL_BIN" || ! -d "Resources/Brand/AppIcon.icon" ]]; then
    ADAPTIVE_SKIP="actool not found (adaptive icons need Xcode 26+)"
else
    echo "▸ Compiling adaptive icon catalog…"
    # actool crashes on File Provider-synced paths, so compile a local copy.
    ditto "Resources/Brand/AppIcon.icon" "$ICON_TMP/AppIcon.icon"
    # Xcode 27 beta actool requires the --compile target directory to already exist.
    mkdir -p "$ICON_TMP/catalog"
    if "$ACTOOL_BIN" "$ICON_TMP/AppIcon.icon" \
            --compile "$ICON_TMP/catalog" \
            --app-icon AppIcon \
            --platform macosx \
            --target-device mac \
            --minimum-deployment-target 14.0 \
            --enable-on-demand-resources NO \
            --output-partial-info-plist "$ICON_TMP/partial-info.plist" \
            >"$ICON_TMP/actool.log" 2>&1 && [[ -s "$ICON_TMP/catalog/Assets.car" ]]; then
        mv "$ICON_TMP/catalog/Assets.car" build/Assets.car
    else
        ADAPTIVE_SKIP="actool could not compile the catalog"
    fi
fi
if [[ -n "$ADAPTIVE_SKIP" ]]; then
    cp "$ICON_TMP/actool.log" build/actool-failure.log 2>/dev/null || true
    echo "  adaptive icon skipped: $ADAPTIVE_SKIP (Dock falls back to AppIcon.icns)"
fi
echo "▸ Assembling and signing bundle…"
STAGE_TMP="$(mktemp -d)"
STAGE="$STAGE_TMP/$APP_NAME.app"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "build/$EXECUTABLE" "$STAGE/Contents/MacOS/$EXECUTABLE"
mkdir -p "$STAGE/Contents/Frameworks"
cp "build/$NOW_PLAYING_ADAPTER" "$STAGE/Contents/Frameworks/$NOW_PLAYING_ADAPTER"
cp Resources/media-bridge.pl "$STAGE/Contents/Resources/media-bridge.pl"
cp Resources/agent-prices.json "$STAGE/Contents/Resources/agent-prices.json"
cp Resources/Info.plist "$STAGE/Contents/Info.plist"
FINDER_EXTENSION="$STAGE/Contents/PlugIns/CFMenuFinderNewFile.appex"
mkdir -p "$FINDER_EXTENSION/Contents/MacOS" "$FINDER_EXTENSION/Contents/Resources"
cp build/CFMenuFinderNewFile "$FINDER_EXTENSION/Contents/MacOS/"
cp Resources/FinderNewFileExtension/Info.plist "$FINDER_EXTENSION/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $APP_BUNDLE_ID.finder-new-file" "$FINDER_EXTENSION/Contents/Info.plist"
for lproj in Resources/FinderNewFileExtension/*.lproj(N); do
    cp -R "$lproj" "$FINDER_EXTENSION/Contents/Resources/"
done
cp -R Resources/FinderNewFileTemplates "$STAGE/Contents/Resources/"
cp CHANGELOG.md "$STAGE/Contents/Resources/CHANGELOG.md"
for lproj in Resources/*.lproj(N); do
    cp -R "$lproj" "$STAGE/Contents/Resources/"
done
if (( DEV )); then
    # A distinct identity so the Developer build installs and runs next to the
    # official app, with its own permissions, preferences and login item.
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $APP_BUNDLE_ID" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLName $APP_BUNDLE_ID.finder-new-file" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 cfmenu-dev-new-file" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $EXECUTABLE" "$STAGE/Contents/Info.plist"
    # Stamp the source commit + build time so the running dev app shows (in About)
    # exactly which code it was compiled from. Lets you verify it matches HEAD before
    # testing, instead of unknowingly running a stale build. Dev-only; never shipped.
    SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
    [[ -n "$(git status --porcelain 2>/dev/null)" ]] && SHA="$SHA-dirty"
    /usr/libexec/PlistBuddy -c "Add :CFMenuBuildCommit string '$SHA · $(date '+%Y-%m-%d %H:%M')'" "$STAGE/Contents/Info.plist"
    echo "  stamped dev build: $SHA"
fi
printf 'APPL????' > "$STAGE/Contents/PkgInfo"
cp build/AppIcon.icns "$STAGE/Contents/Resources/AppIcon.icns"
cp Sources/CFMenuGIFCodec/vendor/cgif/LICENSE "$STAGE/Contents/Resources/cgif-LICENSE.txt"
cp build/MenuBarIcon.png build/MenuBarIcon@2x.png build/BrandMark.png "$STAGE/Contents/Resources/"
if [[ -f build/Assets.car ]]; then
    cp build/Assets.car "$STAGE/Contents/Resources/Assets.car"
fi
if [[ -d Resources/Gifs ]]; then
    mkdir -p "$STAGE/Contents/Resources/Gifs"
    cp Resources/Gifs/*.gif "$STAGE/Contents/Resources/Gifs/"
    if ! cmp -s Resources/Gifs/highlights-notch.gif "$STAGE/Contents/Resources/Gifs/highlights-notch.gif"; then
        echo "Dynamic Island tour GIF is missing or differs from the bundled copy" >&2
        exit 1
    fi
fi
if [[ -d Resources/Images ]]; then
    mkdir -p "$STAGE/Contents/Resources/Images"
    cp Resources/Images/* "$STAGE/Contents/Resources/Images/"
fi
xattr -c -r "$STAGE" 2>/dev/null || true

# Signing, in order of preference:
#   1. Developer ID Application — the real, Apple-issued identity used for
#      notarized releases. Signed with the hardened runtime (required for
#      notarization), the app's entitlements and a secure timestamp. Gives a
#      stable, team-based designated requirement, so permissions persist across
#      updates AND Gatekeeper shows no "unverified developer" warning.
#   2. "CF-Menu Local Signing" — the legacy stable self-signed identity, kept
#      as a fallback so contributors without a Developer ID still get a constant
#      designated requirement across their local builds.
#   3. Ad-hoc — fresh clone with no identity at all.
DEVID="$(developer_id_identity)"
# Both builds use the same read-only domain for menu presentation; only
# the bundle identifier differs. File requests are authenticated separately.
cp "$ENTITLEMENTS" "$STAGE/Contents/Resources/Signing.entitlements"
FINDER_MENU_ENTITLEMENTS="$FINDER_EXTENSION/Contents/Resources/Signing.entitlements"
cp Resources/FinderNewFileExtension/Entitlements.plist "$FINDER_MENU_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c 'Add :com.apple.security.temporary-exception.shared-preference.read-only array' "$FINDER_MENU_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Add :com.apple.security.temporary-exception.shared-preference.read-only:0 string $APP_BUNDLE_ID.finder-new-file-menu" "$FINDER_MENU_ENTITLEMENTS"
codesign_app() {
    local target="$1"
    if [[ -n "$DEVID" ]]; then
        sign_finder_new_file_extension "$target" "$DEVID" 1
        codesign_with_timestamp_retry --force --strip-disallowed-xattrs --options runtime --timestamp \
            --entitlements "$target/Contents/Resources/Signing.entitlements" --sign "$DEVID" "$target"
    elif legacy_identity_installed; then
        sign_finder_new_file_extension "$target" "$LEGACY_IDENTITY"
        codesign --force --strip-disallowed-xattrs --sign "$LEGACY_IDENTITY" "$target"
    else
        sign_finder_new_file_extension "$target" -
        codesign --force --strip-disallowed-xattrs --sign - "$target"
    fi
}

codesign_now_playing_adapter() {
    local target="$1"
    if [[ -n "$DEVID" ]]; then
        codesign_with_timestamp_retry --force --strip-disallowed-xattrs --options runtime --timestamp \
            --identifier "$NOW_PLAYING_ADAPTER_ID" --sign "$DEVID" "$target"
    elif legacy_identity_installed; then
        codesign --force --strip-disallowed-xattrs --identifier "$NOW_PLAYING_ADAPTER_ID" \
            --sign "$LEGACY_IDENTITY" "$target"
    else
        codesign --force --strip-disallowed-xattrs --identifier "$NOW_PLAYING_ADAPTER_ID" --sign - "$target"
    fi
}

sign_bundle() {
    local bundle="$1"
    local executable="$bundle/Contents/MacOS/$EXECUTABLE"
    local adapter="$bundle/Contents/Frameworks/$NOW_PLAYING_ADAPTER"

    if [[ -n "$DEVID" ]]; then
        echo "  signing with Developer ID (hardened runtime): $DEVID"
    elif legacy_identity_installed; then
        echo "  signing with legacy self-signed identity: $LEGACY_IDENTITY"
    else
        echo "  signing ad-hoc (no identity installed — run Tools/setup-signing.sh)"
    fi
    [[ -f "$adapter" ]] && codesign_now_playing_adapter "$adapter"
    codesign_app "$bundle"

    # If local filesystem metadata invalidates the first signature, sign once
    # more. The installed Developer bundle is signed again after the final copy.
    if ! codesign --verify --deep --strict "$bundle" >/dev/null 2>&1; then
        echo "  re-signing after filesystem metadata settled"
        xattr -c -r "$bundle" 2>/dev/null || true
        [[ -f "$adapter" ]] && codesign_now_playing_adapter "$adapter"
        codesign_app "$bundle"
    fi
    [[ -f "$executable" ]] && codesign --verify --strict "$executable"
    [[ -f "$adapter" ]] && codesign --verify --strict "$adapter"
    codesign --verify --deep --strict "$bundle"
}

sign_installed_bundle() {
    local bundle="$1"
    wait_for_install_metadata "$bundle"
    sign_bundle "$bundle"
}

sign_bundle "$STAGE"

process_is_running() {
    local proc="$1"
    if (( ${#proc} > 15 )); then
        pgrep -f "/Contents/MacOS/$proc" >/dev/null 2>&1
    else
        pgrep -x "$proc" >/dev/null 2>&1
    fi
}

stop_process() {
    local proc="$1"
    if (( ${#proc} > 15 )); then
        pkill -f "/Contents/MacOS/$proc" 2>/dev/null || true
    else
        pkill -x "$proc" 2>/dev/null || true
    fi
    for _ in {1..50}; do
        if ! process_is_running "$proc"; then
            return 0
        fi
        sleep 0.1
    done
    echo "✗ $proc is still running — quit it and retry" >&2
    return 1
}

wait_for_install_metadata() {
    local bundle="$1"
    local missing
    for _ in {1..50}; do
        missing=0
        while IFS= read -r file; do
            if ! xattr -p com.apple.provenance "$file" >/dev/null 2>&1; then
                missing=1
                break
            fi
        done < <(find "$bundle/Contents" -type f ! -path "*/_CodeSignature/*")
        if (( missing == 0 )); then
            return 0
        fi
        sleep 0.1
    done
}

# Installed development builds only need the copy in /Applications. Retaining
# another app in each checkout pollutes application search with stale builds.
if (( DEV )); then
    for old_bundle in "build/stage/$APP_NAME.app" "build/stage.noindex/$APP_NAME.app"; do
        if [[ -d "$old_bundle" ]]; then
            /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
                -u "$PWD/$old_bundle" >/dev/null 2>&1 || true
            rm -rf "$old_bundle"
        fi
    done
fi

if (( !DEV || !INSTALL )); then
    STAGE_DIRECTORY="build/stage"
    (( DEV )) && STAGE_DIRECTORY="build/stage.noindex"
    mkdir -p "$STAGE_DIRECTORY"
    BUILD_STAGE="$STAGE_DIRECTORY/$APP_NAME.app"
    rm -rf "$BUILD_STAGE"
    ditto --noextattr --noqtn "$STAGE" "$BUILD_STAGE"
    xattr -c -r "$BUILD_STAGE" 2>/dev/null || true
    if ! codesign --verify --deep --strict "$BUILD_STAGE" >/dev/null 2>&1; then
        if xattr -lr "$BUILD_STAGE" 2>/dev/null | grep -Eq 'com\.apple\.(FinderInfo|ResourceFork|provenance|fileprovider)'; then
            echo "  staging copy has local filesystem metadata; temp bundle was verified"
        else
            codesign --verify --deep --strict "$BUILD_STAGE"
        fi
    fi
    echo "✓ Bundle ready: $BUILD_STAGE"
fi

if (( INSTALL )); then
    echo "▸ Installing into /Applications…"
    stop_process "$EXECUTABLE"
    # Only an official install replaces the pre-rename official apps. The
    # Developer variant must coexist with them just as it does with CF-Menu.
    if (( ! DEV )); then
        rm -rf "/Applications/CF-Menu.app"
    fi
    INSTALL_DEST="/Applications/$APP_NAME.app"
    rm -rf "$INSTALL_DEST"
    ditto --noextattr --noqtn "$STAGE" "$INSTALL_DEST"
    sign_installed_bundle "$INSTALL_DEST"
    echo "✓ Installed: $INSTALL_DEST"
fi
