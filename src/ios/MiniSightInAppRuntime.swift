import Combine
import CoreFoundation
import CoreMotion
import SwiftUI
import UIKit

/// Jailbreak-free MiniSight runtime. This only renders inside Minis; the optional
/// SpringBoard tweak owns cross-app/Home Screen presentation.
struct MiniSightInAppRuntime: View {
    @AppStorage("minisight.style") private var style = 0
    @AppStorage("minisight.renderer") private var renderer = 0
    @AppStorage("minisight.mode") private var mode = 0
    @AppStorage("minisight.petSize") private var petSize = 96.0
    @AppStorage("minisight.gravity") private var gravityEnabled = false
    @AppStorage("minisight.gravity.strength") private var gravityStrength = 1.0
    @AppStorage("minisight.gravity.shake") private var gravityShakeEnabled = true
    @AppStorage("minisight.activity") private var activityMode = 0
    @AppStorage("minisight.activity.interval") private var activityInterval = 7.0
    @AppStorage("minisight.diagnostics") private var diagnosticsEnabled = false
    @AppStorage("minisight.voice.input") private var voiceInput = false
    @AppStorage("minisight.record") private var recordingEnabled = false
    @AppStorage("minisight.longPress") private var longPressEnabled = true
    @AppStorage("minisight.interaction") private var interactionEnabled = true
    @AppStorage("minisight.gesture.single") private var singleGesture = "interact"
    @AppStorage("minisight.gesture.double") private var doubleGesture = "voice"
    @AppStorage("minisight.gesture.long") private var longGesture = "menu"
    @AppStorage("minisight.dragResponse") private var dragResponse = true
    @AppStorage("minisight.keyboard.avoid") private var keyboardAvoidance = false
    @AppStorage("minisight.actions.daily") private var dailyActionsEnabled = true
    @AppStorage("minisight.petSound") private var petSoundEnabled = false
    @AppStorage("minisight.chat.height") private var chatHeight = 160.0
    @AppStorage("minisight.chat.theme") private var chatTheme = 0
    @AppStorage("minisight.chat.tintHex") private var chatTintHex = "8B5CF6"
    @AppStorage("minisight.chat.tintAlpha") private var chatTintAlpha = 0.22
    @AppStorage("minisight.pet.x") private var petX = 0.5
    @AppStorage("minisight.pet.y") private var petY = 0.86

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var lockStore = MiniSightHostState()
    @StateObject private var activity = MiniSightAppActivity()
    @StateObject private var motion = MiniSightAppMotion()
    @StateObject private var recorder = MiniSightAppRecorderModel()
    @State private var petImage: UIImage?
    @State private var petIdentity = ""
    @State private var petSpriteLayout = 0
    @State private var petVariantIndex = 0
    @State private var assetRefreshInFlight = false
    @State private var actionManifestPath: String?
    @StateObject private var music = MiniSightMusicBridge()
    @State private var preferencesLoaded = false
    @State private var toast: String?
    @State private var proactiveClient: MiniSightAI?
    @State private var lastProactive = Date()
    @State private var proactiveBusy = false

    private var visible: Bool {
        preferencesLoaded && renderer == 1 && style == 1 && activity.shown && petImage != nil && scenePhase == .active
            && !lockStore.appIsLocked && (mode == 1 || activity.active)
    }

    var body: some View {
        Group {
            if visible, let petImage {
                MiniSightPetHost(image: petImage, displaySize: CGFloat(petSize), variant: petVariantIndex,
                                 spriteLayout: petSpriteLayout,
                                 actionManifestPath: actionManifestPath,
                                 lyricsLine: music.line, musicPlaying: music.playing, musicAnchor: music.anchor,
                                 musicProgress: music.progressEvidence,
                                 musicToken: music.rhythmToken, dailyActionsEnabled: dailyActionsEnabled,
                                 keyboardAvoidance: keyboardAvoidance,
                                 dragGain: dragResponse ? 1.0 : 0.20, soundEnabled: petSoundEnabled,
                                 roll: motion.roll,
                                 activityActive: activity.active, gravityEnabled: gravityEnabled, gravityStrength: gravityStrength,
                                 activityMode: activityMode, activityInterval: activityInterval,
                                 shakeGeneration: motion.shakeGeneration,
                                 shakeDirection: motion.shakeDirection, shakeStrength: motion.shakeStrength,
                                 longPressEnabled: longPressEnabled, interactionEnabled: interactionEnabled,
                                 singleAction: singleGesture, doubleAction: doubleGesture, longAction: longGesture,
                                 centerX: $petX, centerY: $petY, onGesture: runGesture)
            .frame(width: 1, height: 1)
                    .opacity(0.001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast).font(.footnote).padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.bottom, 24).allowsHitTesting(false)
            }
        }
        .onAppear {
            // Bootstrap/migrate on asset-io BEFORE exposing a runtime selection.
            refreshPetResources(force: true)
            music.setVisible(visible)
            activity.refresh()
            preferencesLoaded = true
            setAppForeground(scenePhase == .active)
            motion.shakeEnabled = gravityShakeEnabled
            motion.configureDiagnostics(diagnosticsEnabled)
            // Install unconditionally: the switch can be off while the pet mic is
            // still the way the user starts dictation. Permission is requested on
            // first use, never at launch.
            MiniSightVoiceBridge.shared.install()
            MSDiagEvent("voice", "install", "ok", ["source": "app", "enabled": voiceInput])
            MSDiagEvent("runtime", "identity", "ok", ["source": "app", "version": MiniSightModule.version])
            traceReceivedSettings()
            traceVisibility()
            motion.setEnabled(gravityEnabled && visible)
        }
        .onChange(of: scenePhase) { phase in
            let active = phase == .active
            setAppForeground(active)
            motion.setEnabled(gravityEnabled && visible)
            if active { activity.refresh() } else { recorder.stopIfNeeded() }
        }
        .onChange(of: renderer) { _ in updateOwnershipMarker() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            traceReceivedSettings()
            music.setVisible(visible)
        }
        .onDisappear {
            music.setVisible(false)
        }
        .onChange(of: style) { _ in updateOwnershipMarker() }
        .onChange(of: mode) { _ in updateOwnershipMarker() }
        .onChange(of: activity.shown) { _ in updateOwnershipMarker() }
        .onChange(of: activity.active) { _ in updateOwnershipMarker() }
        .onChange(of: petImage != nil) { _ in updateOwnershipMarker() }
        .onChange(of: visible) { shown in
            music.setVisible(shown)
            traceVisibility()
            motion.setEnabled(gravityEnabled && shown)
            if !shown { MiniSightChatPanel.existing()?.hideForHostDeactivation() }
            MSDiagEvent("runtime", "visibility", shown ? "ok" : "skipped", ["source": "app", "visible": shown, "renderer": renderer, "mode": mode, "style": style])
        }
        .onChange(of: gravityEnabled) { enabled in motion.setEnabled(enabled && visible) }
        .onChange(of: gravityShakeEnabled) { enabled in motion.shakeEnabled = enabled }
        .onChange(of: diagnosticsEnabled) { enabled in motion.configureDiagnostics(enabled) }
        .onChange(of: voiceInput) { enabled in if enabled { MiniSightVoiceBridge.shared.install() } }
        .onChange(of: chatHeight) { _ in refreshChatPanelAppearance() }
        .onChange(of: chatTheme) { _ in refreshChatPanelAppearance() }
        .onChange(of: chatTintHex) { _ in refreshChatPanelAppearance() }
        .onChange(of: chatTintAlpha) { _ in refreshChatPanelAppearance() }
        .onChange(of: lockStore.appIsLocked) { locked in
            if locked { MiniSightChatPanel.existing()?.close() }
        }
        .onReceive(NotificationCenter.default.publisher(for: MiniSightAssetCatalog.didChange)) { _ in
            // Refresh the whole checked selection, not a mix of old/new layout.
            refreshPetResources(force: true)
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if scenePhase == .active {
                activity.refresh()
                refreshPetResources(force: false)
                proactiveTick()
            }
        }
        .onReceive(activity.$executing.dropFirst()) { executing in
            guard recordingEnabled else { recorder.stopIfNeeded(); return }
            if executing { recorder.startIfNeeded() } else { recorder.stopIfNeeded() }
        }
        .onChange(of: recordingEnabled) { enabled in
            if !enabled { recorder.stopIfNeeded() }
        }
        .onReceive(recorder.$message.compactMap { $0 }) { text in
            toast = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if toast == text { toast = nil }
            }
        }
    }

    private func refreshPetResources(force: Bool) {
        guard !assetRefreshInFlight else { return }
        assetRefreshInFlight = true
        let previous = petIdentity
        MiniSightAssetCatalog.io.async {
            if force {
                _ = try? MiniSightAssetCatalog.snapshot()
                // Same character/outfit; uses only retained authenticated parts.
                // Work and atomic commit remain serialized with catalog edits.
                MSDiagEvent("assets", "start", "pending", ["source": "app", "code": 8600])
                do {
                    let upgraded = try MSWebsiteModel.upgradeCurrentActionsIfNeeded(operation: MiniSightAssetOperation())
                    MSDiagEvent("assets", "finish", upgraded ? "ok" : "skipped",
                                ["source": "app", "code": upgraded ? 8601 : 8602, "count": upgraded ? 9 : 0])
                } catch {
                    MSDiagEvent("assets", "finish", "failed", ["source": "app", "code": 8603])
                }
            }
            let identity = MiniSightAppFiles.petIdentity
            let selection = force || identity != previous ? MiniSightAppFiles.renderSelection() : nil
            DispatchQueue.main.async {
                assetRefreshInFlight = false
                guard let selection else { return }
                petImage = selection.image
                petSpriteLayout = selection.layout
                petVariantIndex = selection.variant
                actionManifestPath = selection.manifest
                petIdentity = identity
                updateOwnershipMarker()
            }
        }
    }

    @State private var lastSettingsRevision = ""

    private func traceReceivedSettings() {
        let revision = UserDefaults.standard.string(forKey: "minisight.settings.revision") ?? "legacy"
        guard revision != lastSettingsRevision else { return }
        lastSettingsRevision = revision
        let keys = ["minisight.renderer", "minisight.style", "minisight.mode", "minisight.petSize", "minisight.gravity", "minisight.chat.height", "minisight.chat.theme", "minisight.chat.tintHex", "minisight.chat.tintAlpha", "minisight.record", "minisight.longPress"]
        var snapshot: [String: Any] = [:]
        for key in keys + ["minisight.diagnostics", "minisight.settings.revision"] {
            snapshot[key] = UserDefaults.standard.object(forKey: key)
        }
        MSDiagSettingsSnapshot("receive", "app", snapshot)
        MSDiagEvent("runtime", "configure", "pending", ["source": "app", "reason": visibilityReason, "revision": revision])
    }

    private var visibilityReason: String {
        if !preferencesLoaded { return "preferences_loading" }
        if renderer != 1 { return "plugin_renderer_selected" }
        if style != 1 { return "app_capsule_unavailable" }
        if !activity.shown { return "user_hidden" }
        if petImage == nil { return "pet_unavailable" }
        if scenePhase != .active { return "app_inactive" }
        if lockStore.appIsLocked { return "app_locked" }
        if mode != 1 && !activity.active { return "idle_call_mode" }
        return "ready"
    }

    private func traceVisibility() {
        MSDiagEvent("runtime", "visibility", visible ? "pending" : "skipped", ["source": "app", "reason": visibilityReason, "visible": visible, "renderer": renderer, "style": style, "mode": mode])
    }

    /// Proactive line: only while visible, never while a chat is open.
    private func proactiveTick() {
        guard MiniSightConfig.bool("minisight.proactive", false), visible, !proactiveBusy else { return }
        if MiniSightChatPanel.existing()?.isVisible == true { return }
        let minutes = max(10, MiniSightConfig.double("minisight.proactive.interval", 30))
        guard Date().timeIntervalSince(lastProactive) >= minutes * 60 else { return }
        proactiveBusy = true
        lastProactive = Date()
        let client = MiniSightAI(container: MiniSightAppFiles.containerPath)
        proactiveClient = client
        MSDiagEvent("ai", "request", "pending", ["source": "proactive", "reason": "timer"])
        client.send("请主动说一句很短的话，不超过 20 字，不要提问。") { reply in
            proactiveBusy = false
            proactiveClient = nil
            guard reply.isSuccess, let pet = MiniSightAppFiles.loadPet() as UIImage?, pet.size.width > 0 else { return }
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            MiniSightChatPanel.shared().containerPath = MiniSightAppFiles.containerPath
            MiniSightChatPanel.shared().appearancePreferences = MiniSightAppFiles.appearancePreferences
            MiniSightChatPanel.shared().showLocalText(reply.text, in: scene)
            MSDiagEvent("ai", "display", "ok", ["source": "proactive", "chars": reply.text.count])
        }
    }

    private func setAppForeground(_ active: Bool) {
        MiniSightAppFiles.postForegroundChanged()
        if active { activity.refresh() }
    }

    private func updateOwnershipMarker() {
        MiniSightAppFiles.postForegroundChanged()
    }

    private func refreshChatPanelAppearance() {
        guard let panel = MiniSightChatPanel.existing(), panel.isVisible else { return }
        panel.appearancePreferences = MiniSightAppFiles.appearancePreferences
    }

    private func showLocalLine(_ anchor: UIView) {
        if let panel = MiniSightChatPanel.existing(), panel.isVisible {
            panel.anchorView = anchor
            panel.revealComposerIfNeeded()
            return
        }
        let lines = ["你好呀，我在这里。", "想聊点什么？", "我听着呢。"]
        let line = lines[Int.random(in: 0..<lines.count)]
        let panel = MiniSightChatPanel.shared()
        panel.containerPath = MiniSightAppFiles.containerPath
        panel.appearancePreferences = MiniSightAppFiles.appearancePreferences
        panel.anchorView = anchor
        panel.showLocalText(line, in: anchor.window?.windowScene)
    }

    @discardableResult
    private func openChat(_ anchor: UIView) -> Bool {
        let panel = MiniSightChatPanel.shared()
        panel.containerPath = MiniSightAppFiles.containerPath
        panel.appearancePreferences = MiniSightAppFiles.appearancePreferences
        panel.anchorView = anchor
        panel.hidePetHandler = {
            MiniSightChatPanel.existing()?.hideWithoutKey()
            do {
                try MiniSightPetFile.saveShown(false) { }
                MiniSightAppFiles.postForegroundChanged()
                activity.refresh()
                MSDiagEvent("runtime", "hide", "ok", ["source": "app", "reason": "user_menu"])
            } catch {
                toast = "隐藏设置没能保存，请重试。"
                MSDiagEvent("runtime", "hide", "failed", ["source": "app", "code": (error as NSError).code])
            }
        }
        guard let scene = anchor.window?.windowScene else {
            MSDiagEvent("chat", "show", "failed", ["source": "app", "reason": "missing_host_scene"])
            toast = "聊天窗口暂不可用。"
            return false
        }
        MSDiagEvent("chat", "entry", "pending", ["source": "app_gesture"])
        let ok = panel.show(in: scene)
        if !ok { toast = "聊天窗口暂不可用。" }
        guard ok, let visible = MiniSightChatPanel.existing(), visible.isVisible else { return false }
        return true
    }

    private func runGesture(_ raw: String, anchor: UIView) {
        guard let action = MiniSightGesture(rawValue: raw), action != .none else { return }
        (anchor as? MiniSightPetView)?.requestAttentionResponse()
        switch action {
        case .none:
            break
        case .interact:
            showLocalLine(anchor)
        case .conversation:
            _ = openChat(anchor)
        case .input:
            if openChat(anchor) { MiniSightChatPanel.existing()?.showInput() }
        case .voice:
            if openChat(anchor) { MiniSightChatPanel.existing()?.beginVoiceInput() }
        case .menu:
            if openChat(anchor) { MiniSightChatPanel.existing()?.showMenu() }
        case .record:
            toggleRecording()
        }
    }

    private func toggleRecording() {
        guard longPressEnabled else {
            MSDiagEvent("recording", "skip", "skipped", ["source": "app", "reason": "long_press_disabled"])
            return
        }
        MSDiagEvent("recording", "entry", "pending", ["source": "app", "reason": "long_press", "enabled": !recorder.isRecording])
        if recorder.isRecording { recorder.stop() }
        else { recorder.start() }
    }
}

private enum MiniSightAppFiles {
    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MiniSight", isDirectory: true)
    }
    static var containerPath: String { directory.deletingLastPathComponent().deletingLastPathComponent().path }
    static var actionManifestPath: String? {
        guard let data = try? MiniSightAssetCatalog.boundedData(directory.appendingPathComponent("pet.json"), limit: 16 * 1024),
              let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        guard let path = value["actionPack"] as? String else {
            // No installation, import or selected-pet mutation. The companion
            // validates actual image bytes and its private manifest on asset-io.
            guard value["actionPack"] == nil else { return nil }
            return MiniSightResources.companionActionManifest(container: containerPath, metadata: value)
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "actionpacks", UUID(uuidString: String(parts[1])) != nil,
              parts[2] == "actions.json" else { return nil }
        return directory.appendingPathComponent(path).path
    }
    static var petIdentity: String {
        let path = directory.appendingPathComponent("pet.png").path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return "missing" }
        let variant = (try? String(contentsOf: directory.appendingPathComponent("variant"), encoding: .utf8)) ?? "0"
        return "\(attrs[.size] ?? 0)|\(attrs[.modificationDate] ?? Date.distantPast)|\(variant.trimmingCharacters(in: .whitespacesAndNewlines))|\(spriteLayout)|\(actionManifestPath ?? "")"
    }
    /// 0 pack, 1 whole static image, 2 legacy outer cell,
    /// 3 8x9 single animation sheet, 4 static 72-pose sheet.
    static var spriteLayout: Int {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("pet.json")),
              let object = try? JSONSerialization.jsonObject(with: data),
              let meta = object as? [String: Any],
              (meta["sourceKind"] as? String) == "singleImage" else { return 0 }
        let layout = (meta["layoutVersion"] as? NSNumber)?.intValue ?? 1
        if layout >= 4 { return 4 }
        if layout == 3 { return 3 }
        if layout == 2 { return 2 }
        return 1
    }
    static var variantIndex: Int {
        let text = (try? String(contentsOf: directory.appendingPathComponent("variant"), encoding: .utf8)) ?? "0"
        return min(71, max(0, Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0))
    }
    private static func flippedVertically(_ cg: CGImage) -> CGImage? {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    struct RenderSelection {
        let image: UIImage?
        let layout: Int
        let variant: Int
        let manifest: String?
    }
    /// Runs only on asset-io. Keep current user bytes/metadata untouched if they
    /// fail bounded preview/decode; the default is a render-only selection.
    static func renderSelection() -> RenderSelection {
        let file = directory.appendingPathComponent("pet.png")
        let variant = variantIndex
        if (try? MiniSightAssetCatalog.preview(at: file, variant: variant)) != nil,
           let image = loadPet() {
            return RenderSelection(image: image, layout: spriteLayout, variant: variant,
                                   manifest: actionManifestPath)
        }
        return RenderSelection(image: MiniSightDefaultAssets.runtimeImage(), layout: 3,
                               variant: 0, manifest: nil)
    }

    static func loadPet() -> UIImage? {
        guard let image = UIImage(contentsOfFile: directory.appendingPathComponent("pet.png").path) else { return nil }
        // Import stores the sheet inverted; both photo and sheet are flipped
        // back here, after any black-background keying.
        var out = image.cgImage
        if spriteLayout != 1, let cg = out, let keyed = MiniSightPetFile.keyOutBlackBackground(cg) {
            out = keyed
        }
        guard let cg = out, let upright = flippedVertically(cg) else { return image }
        return UIImage(cgImage: upright, scale: 1, orientation: .up)
    }
    static var appearancePreferences: [String: Any] {
        let defaults = UserDefaults.standard
        return [
            "minisight.chat.height": defaults.object(forKey: "minisight.chat.height") ?? 160,
            "minisight.chat.theme": defaults.object(forKey: "minisight.chat.theme") ?? 0,
            "minisight.chat.tintHex": defaults.string(forKey: "minisight.chat.tintHex") ?? "8B5CF6",
            "minisight.chat.tintAlpha": defaults.object(forKey: "minisight.chat.tintAlpha") ?? 0.22,
            "minisight.settings.revision": defaults.string(forKey: "minisight.settings.revision") ?? "legacy",
            "bubbleScale": defaults.object(forKey: "minisight.dialogue.scale") ?? 1,
            "panelScale": defaults.object(forKey: "minisight.chat.panelScale") ?? 1,
            "textScale": defaults.object(forKey: "minisight.dialogue.textScale") ?? 1,
            "dwell": defaults.object(forKey: "minisight.dialogue.dwell") ?? 1,
            "returnKey": defaults.string(forKey: "minisight.dialogue.return") ?? "send",
            "darkMode": defaults.string(forKey: "minisight.darkMode") ?? "system",
            "quick": defaults.object(forKey: "minisight.quick.enabled") ?? true,
            "quickOrder": defaults.string(forKey: "minisight.quick.order") ?? "",
            "quickLines": defaults.dictionary(forKey: "minisight.quick.lines") ?? [:],
            "sound": defaults.object(forKey: "minisight.petSound") ?? false,
        ]
    }
    static func postForegroundChanged() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName("com.openminis.minisight.app-active" as CFString), nil, nil, true)
    }
}

// BEGIN MUSIC READER POLICY
private struct MiniSightMusicAnchor: Equatable {
    let position: Double, stamp: Double
    var current: Double { position + min(5, max(0, Date().timeIntervalSince1970 - stamp)) }
}

private enum MiniSightMusicDiagnosticCodes {
    static let player: Set<String> = ["unknown", "not_applicable", "unavailable", "selected", "none"]
    static let playerDetail: Set<String> = ["unknown", "not_applicable", "no_active_player", "no_supported_player", "media_controller_unavailable", "player_bundle_missing", "unsupported_player", "player_pid_unresolved", "player_pid_nonpositive", "pid_api_unavailable", "pid_controller_unavailable", "pid_method_unavailable", "pid_signature_missing", "pid_signature_rejected", "pid_mapping_missing", "pid_resolution_exception", "pid_changed_during_sample", "netease_player_selected", "supported_player_selected", "netease_pid_selected", "supported_pid_selected"]
    static let metadata: Set<String> = ["unknown", "not_applicable", "awaiting_fresh_info", "coherent", "missing"]
    static let progress: Set<String> = ["unknown", "not_applicable", "available", "missing"]
    static let lyrics: Set<String> = ["unknown", "inactive", "media_api_unavailable", "disabled", "no_supported_player", "awaiting_fresh_identity", "metadata_missing", "progress_missing", "not_playing", "fetching", "awaiting_fetch", "no_synced_lyrics", "no_current_line", "current_line"]
    static let detail: Set<String> = ["unknown", "not_applicable", "lyrics_http", "lyrics_cooldown", "lyrics_network_error", "lyrics_response_rejected", "lyrics_not_found", "lyrics_rate_limited", "lyrics_service_unavailable", "lyrics_timeout", "lyrics_oversized", "lyrics_track_mismatch", "lyrics_instrumental", "lyrics_invalid_lrc", "lyrics_timeline", "no_synced_lyrics"]

    static func value(_ raw: Any?, allowed: Set<String>) -> String {
        guard let value = raw as? String, allowed.contains(value) else { return "unknown" }
        return value
    }
}

/// v1 writer/reader contract. JSON booleans are not interchangeable with 0/1;
/// a closed snapshot cannot paint even when inconsistent flags claim playing.
private struct MiniSightMusicSnapshot {
    let time: Double
    let allowed: Bool
    let playing: Bool
    let lyricsEnabled: Bool
    let motionEnabled: Bool
    let line: String?
    let motionTime: Double?

    static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }
    static func flag(_ raw: Any?) -> Bool? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    static func decode(_ raw: [String: Any]?) -> MiniSightMusicSnapshot? {
        guard let raw, number(raw["version"]) == 1, let time = number(raw["time"]),
              let allowed = flag(raw["allowed"]), let playing = flag(raw["playing"]),
              let lyrics = flag(raw["lyricsEnabled"]), let motion = flag(raw["motionEnabled"]),
              let line = raw["line"] as? String, line.utf16.count <= 240,
              line.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let position = number(raw["motionTime"]).flatMap { $0 >= 0 ? $0 : nil }
        return MiniSightMusicSnapshot(time: time, allowed: allowed, playing: allowed && playing,
            lyricsEnabled: lyrics, motionEnabled: motion, line: line.isEmpty ? nil : line, motionTime: position)
    }
    func fresh(at now: Double) -> Bool {
        now.isFinite && now >= time - 1 && now - time <= 5
    }
}
// END MUSIC READER POLICY

// BEGIN IMMUTABLE MUSIC PROGRESS
private struct MiniSightProgressEvidence: Equatable {
    let position: Double
    let rate: Double
    let sampleWall: Double
    static func decode(_ raw: [String: Any]?, now: Double) -> MiniSightProgressEvidence? {
        guard let raw, MiniSightMusicSnapshot.flag(raw["progressAvailable"]) == true,
              let position = MiniSightMusicSnapshot.number(raw["progressPosition"]),
              let rate = MiniSightMusicSnapshot.number(raw["motionRate"]),
              let stamp = MiniSightMusicSnapshot.number(raw["progressSampleTime"]),
              position >= 0, position <= 3600, rate > 0, rate <= 4,
              stamp > 0, now.isFinite, now >= stamp, now - stamp <= 6 else { return nil }
        return MiniSightProgressEvidence(position: position, rate: rate, sampleWall: stamp)
    }
}
// END IMMUTABLE MUSIC PROGRESS

/// Reads the tweak's already-synchronized CURRENT line; never fetches music
/// credentials or lyrics itself. Without the tweak the snapshot expires silently.
@MainActor
private final class MiniSightMusicBridge: ObservableObject {
    @Published private(set) var line: String?
    @Published private(set) var playing = false
    @Published private(set) var anchor: MiniSightMusicAnchor?
    @Published private(set) var rhythmToken: UInt = 0
    @Published private(set) var progressEvidence: MiniSightProgressEvidence?
    private var timer: Timer?
    private let io = DispatchQueue(label: "com.openminis.minisight.music.read", qos: .utility)
    private var generation = 0
    private var inFlight = false
    private var visible = false
    private var visibleSince: TimeInterval = 0
    private var lastValidAt: TimeInterval = 0
    private var lastReadAt: TimeInterval = 0
    private var lastEvidence: String?
    private var lastMusicDiagnostics: String?
    private static weak var activeBridge: MiniSightMusicBridge?
    private final class DarwinToken {
        let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let name: CFString
        init(name: CFString) {
            self.name = name
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), pointer,
                { _, _, _, _, _ in
                    Task { @MainActor in MiniSightMusicBridge.activeBridge?.refresh() }
                }, name, nil, .coalesce)
        }
        deinit {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), pointer, CFNotificationName(name), nil)
            pointer.deallocate()
        }
    }
    private var darwinToken: DarwinToken?
    private func setDarwinObserver(_ on: Bool) {
        if on {
            Self.activeBridge = self
            if darwinToken == nil {
                darwinToken = DarwinToken(name: "com.openminis.minisight.music" as CFString)
            }
        } else {
            if Self.activeBridge === self { Self.activeBridge = nil }
            darwinToken = nil
        }
    }
    private func evidence(_ reason: String, valid: Bool, present: Bool) {
        let key = "\(reason):\(valid):\(present):\(generation)"
        guard lastEvidence != key else { return }
        lastEvidence = key
        MSDiagEvent("music", "readback", valid ? "ok" : "skipped", ["source": "app", "generation": generation,
            "reason": reason, "valid": valid, "present": present, "readback": valid])
    }
    func setVisible(_ on: Bool) {
        let defaults = UserDefaults.standard
        let wanted = on && (defaults.bool(forKey: "minisight.music.lyrics") || defaults.bool(forKey: "minisight.music.motion"))
        guard visible != wanted else { if wanted { refresh() }; return }
        visible = wanted; generation &+= 1
        if wanted { visibleSince = Date().timeIntervalSince1970 }
        timer?.invalidate(); timer = nil
        if !wanted { line = nil; playing = false; anchor = nil; rhythmToken = 0; progressEvidence = nil; setDarwinObserver(false); evidence("gate_closed", valid: false, present: false); return }
        setDarwinObserver(true)
        // The visible-only 250ms read is also the lost-notification fallback.
        // Common modes keep expiration/OFF reads running during UI tracking.
        let polling = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer = polling
        RunLoop.main.add(polling, forMode: .common)
        refresh()
    }
    private func refresh() {
        guard visible else { return }
        let now = Date().timeIntervalSince1970
        if now - lastValidAt > 5 || now < lastValidAt - 1 { line = nil; playing = false; anchor = nil; rhythmToken = 0; progressEvidence = nil; evidence("music_stale", valid: false, present: false) }
        guard !inFlight else { return } // Never queue another disk read behind a stalled one.
        inFlight = true; lastReadAt = now
        let token = generation
        let file = MiniSightAppFiles.directory.appendingPathComponent("music-state.json")
        io.async { [weak self] in
            let data = try? MiniSightAssetCatalog.boundedData(file, limit: 16 * 1024)
            let value = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            let snapshot = MiniSightMusicSnapshot.decode(value)
            let diagnosticsRaw = (value?["diagnostics"] as? [String: Any]) ?? [:]
            let diagnostics = MiniSightMusicSnapshot.number(diagnosticsRaw["version"]) == 1 ? diagnosticsRaw : [:]
            let playerStage = MiniSightMusicDiagnosticCodes.value(diagnostics["player"], allowed: MiniSightMusicDiagnosticCodes.player)
            let playerDetail = MiniSightMusicDiagnosticCodes.value(diagnostics["playerDetail"], allowed: MiniSightMusicDiagnosticCodes.playerDetail)
            let metadataStage = MiniSightMusicDiagnosticCodes.value(diagnostics["metadata"], allowed: MiniSightMusicDiagnosticCodes.metadata)
            let progressStage = MiniSightMusicDiagnosticCodes.value(diagnostics["progress"], allowed: MiniSightMusicDiagnosticCodes.progress)
            let lyricsStage = MiniSightMusicDiagnosticCodes.value(diagnostics["lyrics"], allowed: MiniSightMusicDiagnosticCodes.lyrics)
            let lyricsDetail = MiniSightMusicDiagnosticCodes.value(diagnostics["lyricsDetail"], allowed: MiniSightMusicDiagnosticCodes.detail)
            let diagnosticToken = [playerStage, playerDetail, metadataStage, progressStage, lyricsStage, lyricsDetail].joined(separator: "|")
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                guard self.visible, self.generation == token else { return }
                let now = Date().timeIntervalSince1970
                guard let snapshot, snapshot.fresh(at: now) else { self.line = nil; self.playing = false; self.anchor = nil; self.rhythmToken = 0; self.progressEvidence = nil; self.evidence("music_stale", valid: false, present: false); return }
                self.lastValidAt = snapshot.time
                if let musicGeneration = MiniSightMusicSnapshot.number(value?["rhythmGeneration"] ?? value?["generation"]),
                   musicGeneration > 0, musicGeneration.rounded(.towardZero) == musicGeneration,
                   musicGeneration <= 9_007_199_254_740_991 {
                    self.rhythmToken = UInt(musicGeneration)
                } else { self.rhythmToken = 0 }
                let defaults = UserDefaults.standard
                let nextLine = snapshot.playing && snapshot.lyricsEnabled && defaults.bool(forKey: "minisight.music.lyrics") ? snapshot.line : nil
                let nextPlaying = snapshot.playing && snapshot.motionEnabled && defaults.bool(forKey: "minisight.music.motion")
                let progress = nextPlaying ? MiniSightProgressEvidence.decode(value, now: now) : nil
                if self.progressEvidence != progress { self.progressEvidence = progress }
                if self.lastMusicDiagnostics != diagnosticToken {
                    self.lastMusicDiagnostics = diagnosticToken
                    MSDiagEvent("music", "readback", "ok", ["source": "app", "generation": token,
                        "reason": "music_state", "reason_detail": ["unknown", "not_applicable"].contains(lyricsDetail) ? lyricsStage : lyricsDetail,
                        "player_stage": playerStage, "player_detail": playerDetail,
                        "metadata_stage": metadataStage, "progress_stage": progressStage,
                        "lyrics_stage": lyricsStage, "lyrics_detail": lyricsDetail,
                        "present": !(nextLine?.isEmpty ?? true), "enabled": snapshot.lyricsEnabled])
                }
                if self.line != nextLine {
                    self.line = nextLine
                    MSDiagEvent("music", "receive", "ok", ["source": "app", "generation": token,
                        "present": !(nextLine?.isEmpty ?? true), "reason": "lyrics_received"])
                }
                let anchor = snapshot.motionTime.flatMap { nextPlaying ? MiniSightMusicAnchor(position: $0, stamp: snapshot.time) : nil }
                if self.anchor != anchor { self.anchor = anchor }
                if self.playing != nextPlaying { self.playing = nextPlaying }
            }
        }
    }
    deinit { timer?.invalidate() }
}

@MainActor
private final class MiniSightAppActivity: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var executing = false
    @Published private(set) var shown = false
    private var refreshInFlight = false

    func refresh() {
        guard !refreshInFlight else { return }
        refreshInFlight = true
        let url = MiniSightAppFiles.directory.appendingPathComponent("activity.json")
        let container = MiniSightAppFiles.containerPath
        DispatchQueue.global(qos: .utility).async {
            let data = try? Data(contentsOf: url)
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let isActive = (object?["activeCount"] as? Int ?? 0) > 0 || (object?["visible"] as? Bool ?? false)
            let isExecuting = (object?["executingCount"] as? Int ?? 0) > 0
            let evidence = MiniSightResources.shownEvidence(container: container)
            DispatchQueue.main.async {
                // A queued ON read cannot paint after a menu hide/new file.
                // Exact one-byte I/O only; this does not scan or decode assets.
                let current = MiniSightResources.shownEvidence(container: container)
                let isShown = (evidence["_minisightShownKnown"] as? Bool) == true &&
                    (current["_minisightShownKnown"] as? Bool) == true &&
                    (current["_minisightShown"] as? Bool) == true &&
                    (evidence["_minisightShownIdentity"] as? String) == (current["_minisightShownIdentity"] as? String)
                if self.active != isActive || self.executing != isExecuting || self.shown != isShown {
                    MSDiagEvent("activity", "state", "ok", ["source": "app", "active": isActive, "executing": isExecuting, "visible": isShown])
                }
                self.active = isActive
                self.executing = isExecuting
                self.shown = isShown
                self.refreshInFlight = false
            }
        }
    }
}

@MainActor
private final class MiniSightAppMotion: ObservableObject {
    @Published private(set) var roll = 0.0
    @Published private(set) var shakeGeneration = 0
    @Published private(set) var shakeDirection = 1.0
    @Published private(set) var shakeStrength = 0.0

    private let manager = CMMotionManager()
    private enum Source: Equatable { case none, deviceMotion, accelerometer }
    private var source: Source = .none
    private var motionGeneration = 0
    private var firstSampleWatchdog: DispatchWorkItem?
    private var receivedSamples = 0
    private var requestedEnabled = false
    private var lastSampleTime: CFTimeInterval = 0
    private var lastDiagnosticTime: CFTimeInterval = 0
    private var lastBasicDiagnosticTime: CFTimeInterval = 0
    private var gravityX = 0.0
    private var gravityY = 0.0
    private var gravityZ = 0.0
    private var gravityEstimateReady = false
    private var shakeLatched = false
    var shakeEnabled = true {
        didSet { if !shakeEnabled { shakeLatched = false } }
    }

    func configureDiagnostics(_ enabled: Bool) {
        MSDiagConfigure(enabled, MiniSightAppFiles.containerPath)
    }

    func setEnabled(_ enabled: Bool) {
        guard requestedEnabled != enabled else { return }
        requestedEnabled = enabled
        motionGeneration &+= 1
        firstSampleWatchdog?.cancel()
        firstSampleWatchdog = nil
        manager.stopDeviceMotionUpdates()
        manager.stopAccelerometerUpdates()
        source = .none
        receivedSamples = 0
        lastSampleTime = 0
        gravityEstimateReady = false
        gravityX = 0; gravityY = 0; gravityZ = 0
        shakeLatched = false
        roll = 0
        MSDiagEvent("gravity", "state", enabled ? "pending" : "cancelled", ["source": "app", "enabled": enabled, "generation": motionGeneration])
        guard enabled else {
            MSDiagMessage("gravity app stopped reason=not-visible-or-disabled")
            return
        }
        if manager.isDeviceMotionAvailable {
            source = .deviceMotion
            let generation = motionGeneration
            manager.deviceMotionUpdateInterval = 1.0 / 30.0
            armFirstSampleWatchdog(generation: generation, source: .deviceMotion)
            manager.startDeviceMotionUpdates(to: .main) { [weak self] sample, error in
                guard let self, self.requestedEnabled, generation == self.motionGeneration,
                      self.source == .deviceMotion else { return }
                if let error {
                    MSDiagMessage("gravity app deviceMotion errorCode=\((error as NSError).code)")
                    MSDiagEvent("gravity", "error", "failed", ["source": "app", "reason": "device_motion_error", "code": (error as NSError).code, "generation": generation])
                    self.startAccelerometerFallback()
                    return
                }
                guard let sample else { return }
                self.receivedSample()
                self.apply(gravityX: sample.gravity.x, gravityY: sample.gravity.y,
                           userX: sample.userAcceleration.x, userY: sample.userAcceleration.y,
                           userZ: sample.userAcceleration.z)
            }
            MSDiagMessage("gravity app started source=deviceMotion generation=\(generation)")
            MSDiagEvent("gravity", "start", "pending", ["source": "app", "reason": "device_motion", "generation": generation])
        } else {
            startAccelerometerFallback()
        }
    }

    private func armFirstSampleWatchdog(generation: Int, source: Source) {
        firstSampleWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.requestedEnabled, self.motionGeneration == generation,
                  self.source == source, self.receivedSamples == 0 else { return }
            MSDiagMessage("gravity app first-sample-timeout generation=\(generation)")
            MSDiagEvent("gravity", "error", "failed", ["source": "app", "reason": "first_sample_timeout", "generation": generation])
            if source == .deviceMotion { self.startAccelerometerFallback() }
            else { self.failSource() }
        }
        firstSampleWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func receivedSample() {
        if receivedSamples == 0 {
            firstSampleWatchdog?.cancel()
            firstSampleWatchdog = nil
            MSDiagMessage("gravity app first-sample generation=\(motionGeneration)")
            MSDiagEvent("gravity", "sample", "ok", ["source": "app", "reason": "first_sample", "generation": motionGeneration])
        }
        receivedSamples &+= 1
    }

    private func failSource() {
        motionGeneration &+= 1
        firstSampleWatchdog?.cancel()
        firstSampleWatchdog = nil
        manager.stopDeviceMotionUpdates()
        manager.stopAccelerometerUpdates()
        source = .none
        roll = 0
        // No automatic loop. Hide/show or an explicit off/on starts a new attempt.
        MSDiagMessage("gravity app unavailable reason=sources-exhausted")
        MSDiagEvent("gravity", "finish", "failed", ["source": "app", "reason": "sources_exhausted", "generation": motionGeneration])
    }

    private func startAccelerometerFallback() {
        guard requestedEnabled, source != .accelerometer else { return }
        firstSampleWatchdog?.cancel()
        manager.stopDeviceMotionUpdates()
        motionGeneration &+= 1
        let generation = motionGeneration
        guard manager.isAccelerometerAvailable else { failSource(); return }
        source = .accelerometer
        receivedSamples = 0
        lastSampleTime = 0
        gravityEstimateReady = false
        manager.accelerometerUpdateInterval = 1.0 / 30.0
        armFirstSampleWatchdog(generation: generation, source: .accelerometer)
        manager.startAccelerometerUpdates(to: .main) { [weak self] sample, error in
            guard let self, self.requestedEnabled, generation == self.motionGeneration,
                  self.source == .accelerometer else { return }
            if let error {
                MSDiagMessage("gravity app accelerometer errorCode=\((error as NSError).code)")
                MSDiagEvent("gravity", "error", "failed", ["source": "app", "reason": "accelerometer_error", "code": (error as NSError).code, "generation": generation])
                self.failSource()
                return
            }
            guard let sample else { return }
            self.receivedSample()
            let a = sample.acceleration
            let dt = self.sampleDeltaTime()
            let alpha = 1.0 - exp(-dt / 0.8)
            if !self.gravityEstimateReady {
                self.gravityX = a.x
                self.gravityY = a.y
                self.gravityZ = a.z
                self.gravityEstimateReady = true
            } else {
                self.gravityX += alpha * (a.x - self.gravityX)
                self.gravityY += alpha * (a.y - self.gravityY)
                self.gravityZ += alpha * (a.z - self.gravityZ)
            }
            self.apply(gravityX: self.gravityX, gravityY: self.gravityY,
                       userX: a.x - self.gravityX, userY: a.y - self.gravityY,
                       userZ: a.z - self.gravityZ, deltaTime: dt)
        }
        MSDiagMessage("gravity app started source=accelerometer generation=\(generation)")
        MSDiagEvent("gravity", "start", "pending", ["source": "app", "reason": "accelerometer_fallback", "generation": generation])
    }

    private func sampleDeltaTime() -> Double {
        let now = CACurrentMediaTime()
        let dt = lastSampleTime > 0 ? min(0.2, max(0.001, now - lastSampleTime)) : 1.0 / 30.0
        lastSampleTime = now
        return dt
    }

    private func interfaceOrientation() -> Int32 {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return Int32(scene?.interfaceOrientation.rawValue ?? UIInterfaceOrientation.portrait.rawValue)
    }

    private func apply(gravityX: Double, gravityY: Double,
                       userX: Double, userY: Double, userZ: Double,
                       deltaTime suppliedDelta: Double? = nil) {
        let dt = suppliedDelta ?? sampleDeltaTime()
        let target = MiniSightGravityRollForDevice(gravityX, gravityY, interfaceOrientation())
        roll = MiniSightGravityFilterRoll(roll, target, dt)

        let magnitude = sqrt(userX * userX + userY * userY + userZ * userZ)
        if shakeEnabled && !shakeLatched && magnitude >= 0.75 {
            shakeLatched = true
            shakeDirection = abs(roll) >= 0.08 ? (roll >= 0 ? 1.0 : -1.0) : (userX >= 0 ? 1.0 : -1.0)
            shakeStrength = min(1.0, max(0.2, (magnitude - 0.35) / 1.5))
            shakeGeneration &+= 1
        } else if shakeLatched && magnitude <= 0.35 {
            shakeLatched = false
        }

        let now = CACurrentMediaTime()
        if now - lastBasicDiagnosticTime >= 10.0 {
            lastBasicDiagnosticTime = now
            MSDiagEvent("gravity", "sample", "ok", ["source": "app", "samples": receivedSamples, "generation": motionGeneration, "roll": roll])
        }
        if now - lastDiagnosticTime >= 1.0 {
            lastDiagnosticTime = now
            MSDiagMessage(String(format: "gravity app sample orientation=%d gx=%.3f gy=%.3f roll=%.3f shakeG=%.3f", interfaceOrientation(), gravityX, gravityY, roll, magnitude))
        }
    }

    deinit {
        firstSampleWatchdog?.cancel()
        manager.stopDeviceMotionUpdates()
        manager.stopAccelerometerUpdates()
    }
}

/// A zero-sized SwiftUI anchor owns a separate non-key pass-through pet window.
private struct MiniSightPetHost: UIViewRepresentable {
    let image: UIImage
    let displaySize: CGFloat
    let variant: Int
    let spriteLayout: Int
    let actionManifestPath: String?
    let lyricsLine: String?
    let musicPlaying: Bool
    let musicAnchor: MiniSightMusicAnchor?
    let musicProgress: MiniSightProgressEvidence?
    let musicToken: UInt
    let dailyActionsEnabled: Bool
    let keyboardAvoidance: Bool
    let dragGain: CGFloat
    let soundEnabled: Bool
    let roll: Double
    let activityActive: Bool
    let gravityEnabled: Bool
    let gravityStrength: Double
    let activityMode: Int
    let activityInterval: Double
    let shakeGeneration: Int
    let shakeDirection: Double
    let shakeStrength: Double
    let longPressEnabled: Bool
    let interactionEnabled: Bool
    let singleAction: String
    let doubleAction: String
    let longAction: String
    @Binding var centerX: Double
    @Binding var centerY: Double
    let onGesture: (String, UIView) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let anchor = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        anchor.isUserInteractionEnabled = false
        context.coordinator.mount(image: image, size: displaySize)
        return anchor
    }

    func updateUIView(_ anchor: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update(image: image, size: displaySize, roll: roll,
                                   active: activityActive)
    }

    static func dismantleUIView(_ anchor: UIView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MiniSightPetHost
        weak var host: MiniSightPassthroughView?
        weak var pet: MiniSightPetView?
        private var petWindow: UIWindow?
        private var panStart = CGPoint.zero
        private var panKeyboardEpoch: UInt64 = 0
        private var handledShakeGeneration = 0
        private var lastConfigured = ""
        private var lastActivityApplied = ""
        private var lastDeliveredTime: CFTimeInterval = 0

        private func recordAppliedActivity(_ pet: MiniSightPetView) {
            let signature = "\(pet.dailyActionsEnabled)|\(pet.roamPace)|\(pet.roamInterval)|\(pet.activityActive)"
            guard signature != lastActivityApplied else { return }
            lastActivityApplied = signature
            MSDiagEvent("pet", "config", "ok", ["source": "app", "reason": "activity_applied",
                "enabled": pet.dailyActionsEnabled, "value": pet.roamPace,
                "duration_ms": pet.roamInterval * 1000, "active": pet.activityActive])
        }

        init(_ parent: MiniSightPetHost) { self.parent = parent }

        func mount(image: UIImage, size: CGFloat) {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else { return }
            let window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
            window.windowLevel = .normal + 1
            window.backgroundColor = .clear
            window.isOpaque = false
            let root = MiniSightPassthroughView(frame: window.bounds)
            root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            root.normalizedCenter = CGPoint(x: parent.centerX, y: parent.centerY)
            let controller = UIViewController()
            controller.view = root
            window.rootViewController = controller
            self.petWindow = window
            self.host = root
            let pet = MiniSightPetView(sprite: image, display: CGSize(width: size, height: size))
            handledShakeGeneration = parent.shakeGeneration
            pet.isUserInteractionEnabled = true
            pet.gravityEnabled = parent.gravityEnabled
            pet.gravityStrength = CGFloat(parent.gravityStrength)
            pet.roamPace = parent.activityMode == 0 ? 0.6 : (parent.activityMode == 1 ? 3.0 : 0.0)
            pet.roamInterval = parent.activityMode == 2 ? 0 : parent.activityInterval
            pet.longPressEnabled = parent.longPressEnabled
            pet.variantIndex = parent.variant
            pet.spriteLayout = parent.spriteLayout
            pet.actionManifestPath = parent.actionManifestPath
            pet.dailyActionsEnabled = parent.dailyActionsEnabled
            pet.lyricsLine = parent.lyricsLine
            pet.musicPosition = parent.musicAnchor?.current ?? 0
            pet.musicPlaying = parent.musicPlaying
            MiniSightRhythmConfigurePetWithEvidence(pet, parent.musicPlaying, parent.musicToken,
                parent.musicProgress?.position ?? .nan, parent.musicProgress?.rate ?? .nan,
                parent.musicProgress?.sampleWall ?? .nan)
            pet.activityActive = parent.activityActive
            recordAppliedActivity(pet)
            root.keyboardAvoidance = parent.keyboardAvoidance
            root.pet = pet
            root.addSubview(pet)
            self.pet = pet
            pet.onGeometryChanged = { [weak self] in self?.refreshChatAnchor() }
            let single = UITapGestureRecognizer(target: self, action: #selector(singleTap))
            let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
            double.numberOfTapsRequired = 2
            single.require(toFail: double)
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:)))
            longPress.minimumPressDuration = 0.8
            let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
            pan.delegate = self
            pet.addGestureRecognizer(single); pet.addGestureRecognizer(double)
            pet.addGestureRecognizer(longPress); pet.addGestureRecognizer(pan)
            pet.startPlaying()
            window.isHidden = false
            root.setNeedsLayout(); root.layoutIfNeeded()
            MiniSightRhythmConfigurePetWithEvidence(pet, parent.musicPlaying, parent.musicToken,
                parent.musicProgress?.position ?? .nan, parent.musicProgress?.rate ?? .nan,
                parent.musicProgress?.sampleWall ?? .nan)
            refreshChatAnchor()
            MSDiagEvent("runtime", "show", "ok", ["source": "app", "visible": true])
        }

        func update(image: UIImage, size: CGFloat, roll: Double, active: Bool) {
            guard let host else { mount(image: image, size: size); return }
            guard let pet else { mount(image: image, size: size); return }
            if pet.frame.size != CGSize(width: size, height: size) {
                pet.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            }
            pet.gravityEnabled = parent.gravityEnabled
            pet.gravityStrength = CGFloat(parent.gravityStrength)
            pet.roamPace = parent.activityMode == 0 ? 0.6 : (parent.activityMode == 1 ? 3.0 : 0.0)
            pet.roamInterval = parent.activityMode == 2 ? 0 : parent.activityInterval
            pet.longPressEnabled = parent.longPressEnabled
            pet.variantIndex = parent.variant
            pet.spriteLayout = parent.spriteLayout
            pet.actionManifestPath = parent.actionManifestPath
            pet.dailyActionsEnabled = parent.dailyActionsEnabled
            pet.image = image
            pet.lyricsLine = parent.lyricsLine
            pet.musicPosition = parent.musicAnchor?.current ?? 0
            pet.musicPlaying = parent.musicPlaying
            pet.gravityRoll = roll
            pet.activityActive = active
            recordAppliedActivity(pet)
            pet.reducedWork = ProcessInfo.processInfo.isLowPowerModeEnabled
            MiniSightRhythmConfigurePetWithEvidence(pet, parent.musicPlaying, parent.musicToken,
                parent.musicProgress?.position ?? .nan, parent.musicProgress?.rate ?? .nan,
                parent.musicProgress?.sampleWall ?? .nan)
            if parent.shakeGeneration != handledShakeGeneration {
                handledShakeGeneration = parent.shakeGeneration
                if parent.soundEnabled { MiniSightBlip.playIfEnabled(AudioSessionCoordinator.shared.canPlayPetBlip) }
                pet.triggerGravityImpulse(withDirection: CGFloat(parent.shakeDirection),
                                          strength: CGFloat(parent.shakeStrength))
            }
            host.keyboardAvoidance = parent.keyboardAvoidance
            host.setNeedsLayout()
            host.layoutIfNeeded()
            let revision = UserDefaults.standard.string(forKey: "minisight.settings.revision") ?? "legacy"
            let configuration = "\(revision)|\(size)|\(parent.gravityEnabled)|\(parent.longPressEnabled)"
            if configuration != lastConfigured {
                lastConfigured = configuration
                for key in ["minisight.renderer", "minisight.style", "minisight.mode", "minisight.petSize", "minisight.longPress"] {
                    MSDiagEvent("settings", "configure", "ok", ["source": "app", "setting": key, "revision": revision, "reason": "pet_host_configured", "visible": true])
                }
            }
            let now = CACurrentMediaTime()
            if parent.gravityEnabled && now - lastDeliveredTime >= 10.0 {
                lastDeliveredTime = now
                MSDiagEvent("gravity", "deliver", "ok", ["source": "app", "roll": roll, "visible": true])
            }
            refreshChatAnchor()
        }

        @objc private func singleTap() {
            guard let pet, parent.interactionEnabled else { return }
            if parent.soundEnabled { MiniSightBlip.playIfEnabled(AudioSessionCoordinator.shared.canPlayPetBlip) }
            parent.onGesture(parent.singleAction, pet)
        }
        private func refreshChatAnchor() {
            guard let panel = MiniSightChatPanel.existing(), panel.isVisible, let pet else { return }
            panel.anchorView = pet
            panel.refreshAnchorLocation()
        }
        @objc private func doubleTap() {
            guard let pet, parent.interactionEnabled else { return }
            if parent.soundEnabled { MiniSightBlip.playIfEnabled(AudioSessionCoordinator.shared.canPlayPetBlip) }
            parent.onGesture(parent.doubleAction, pet)
        }
        @objc private func longPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, parent.longPressEnabled, parent.interactionEnabled else { return }
            guard let pet else { return }
            if parent.soundEnabled { MiniSightBlip.playIfEnabled(AudioSessionCoordinator.shared.canPlayPetBlip) }
            pet.requestAttentionResponse()
            pet.interactionActive = true
            parent.onGesture(parent.longAction, pet)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak pet] in pet?.interactionActive = false }
        }
        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            guard let host, let pet, parent.interactionEnabled else { return }
            switch gesture.state {
            case .began:
                panStart = pet.center
                panKeyboardEpoch = host.keyboardEpoch
                if parent.soundEnabled { MiniSightBlip.playIfEnabled(AudioSessionCoordinator.shared.canPlayPetBlip) }
                pet.beginDragging(at: gesture.location(in: pet))
                if parent.dragGain > 0.5 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                MSDiagEvent("drag", "begin", "ok", ["source": "app", "x": panStart.x, "y": panStart.y])
            case .changed:
                let delta = gesture.translation(in: host)
                let gain = parent.dragGain
                let bounds = pet.centerBounds
                let x = min(bounds.maxX, max(bounds.minX, panStart.x + delta.x * gain))
                let y = min(bounds.maxY, max(bounds.minY, panStart.y + delta.y * gain))
                pet.updateDraggingTarget(CGPoint(x: x, y: y))
            case .ended:
                let delta = gesture.translation(in: host)
                let bounds = pet.centerBounds
                pet.updateDraggingTarget(CGPoint(
                    x: min(bounds.maxX, max(bounds.minX, panStart.x + delta.x * parent.dragGain)),
                    y: min(bounds.maxY, max(bounds.minY, panStart.y + delta.y * parent.dragGain))))
                pet.endDraggingCancelled(false)
                let width = max(host.bounds.width, 1), height = max(host.bounds.height, 1)
                if host.keyboardConstraintInactive, panKeyboardEpoch == host.keyboardEpoch {
                    parent.centerX = Double(pet.center.x / width)
                    parent.centerY = Double(pet.center.y / height)
                }
                MSDiagEvent("drag", "end", "ok", ["source": "app", "x": pet.center.x, "y": pet.center.y])
            case .cancelled, .failed:
                pet.endDraggingCancelled(true)
            default: break
            }
        }

        func teardown() {
            if let panel = MiniSightChatPanel.existing(), panel.anchorView === pet {
                panel.hideForHostDeactivation()
                panel.anchorView = nil
                panel.hidePetHandler = nil
            }
            pet?.onGeometryChanged = nil
            MSDiagEvent("runtime", "hide", "ok", ["source": "app", "reason": "teardown"])
            MiniSightRhythmConfigurePet(pet, false, parent.musicToken)
            pet?.stopPlaying()
            pet = nil
            host?.pet = nil
            host = nil
            petWindow?.isHidden = true
            petWindow?.rootViewController = nil
            petWindow = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    }
}

private final class MiniSightPassthroughView: UIView {
    weak var pet: MiniSightPetView?
    var normalizedCenter = CGPoint(x: 0.5, y: 0.86)
    var keyboardAvoidance = false {
        didSet {
            if oldValue != keyboardAvoidance { keyboardEpoch &+= 1; setNeedsLayout() }
        }
    }
    private var keyboardScreenFrame = CGRect.null
    private(set) var keyboardEpoch: UInt64 = 0
    private var lastKeyboardState = 0
    private var didPlaceInitialCenter = false
    private var localKeyboardFrame: CGRect {
        guard keyboardAvoidance, let window, !keyboardScreenFrame.isNull else { return .null }
        return bounds.intersection(convert(keyboardScreenFrame, from: window.screen.coordinateSpace))
    }
    var keyboardConstraintInactive: Bool { localKeyboardFrame.isNull || localKeyboardFrame.isEmpty }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardCleared(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardCleared(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    @objc private func keyboardChanged(_ note: Notification) {
        if let screen = note.object as? UIScreen, let window, screen !== window.screen { return }
        // UIKit supplies a CGRect boxed in NSValue; reject unrelated notifications.
        guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite, keyboardScreenFrame != frame else { return }
        keyboardScreenFrame = frame
        if keyboardAvoidance { keyboardEpoch &+= 1 }
        if keyboardAvoidance { setNeedsLayout(); layoutIfNeeded() }
    }

    @objc private func keyboardCleared(_ note: Notification) {
        guard !keyboardScreenFrame.isNull else { return }
        keyboardScreenFrame = .null
        if keyboardAvoidance { keyboardEpoch &+= 1 }
        if keyboardAvoidance { setNeedsLayout(); layoutIfNeeded() }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let pet else { return }
        let body = pet.gravitySafeSize
        // The display bounds constrain the body; controls and bubbles keep
        // their own layout. Do not permanently reserve space above the pet.
        let base = MSBodyCenterBounds(Double(bounds.width), Double(bounds.height),
            MSSize(w: Double(body.width), h: Double(body.height)), 2.0)
        let frame = localKeyboardFrame
        let centers = frame.isNull ? base : MSPetKeyboardCenters(base,
            MSSize(w: Double(body.width), h: Double(body.height)),
            MSRect(x: Double(frame.minX), y: Double(frame.minY), w: Double(frame.width), h: Double(frame.height)))
        let noRoom = centers.h < 0
        pet.keyboardAvoidanceOccluded = noRoom
        if pet.isHidden != noRoom { pet.isHidden = noRoom }
        let active = !frame.isNull && !frame.isEmpty
        let state = noRoom ? 2 : active ? 1 : 0
        if state != lastKeyboardState {
            lastKeyboardState = state
            MSDiagEvent("pet", "keyboard", "ok", ["source": "app", "keyboard": active, "visible": !noRoom])
        }
        guard !noRoom else { return }
        pet.centerBounds = CGRect(x: centers.x, y: centers.y,
                                  width: centers.w, height: centers.h)
        if !didPlaceInitialCenter {
            let target = CGPoint(x: bounds.width * min(1, max(0, normalizedCenter.x)),
                                 y: bounds.height * min(1, max(0, normalizedCenter.y)))
            let range = pet.centerBounds
            pet.center = CGPoint(x: min(range.maxX, max(range.minX, target.x)),
                                 y: min(range.maxY, max(range.minY, target.y)))
            didPlaceInitialCenter = true
        } else {
            pet.center = pet.center
        }
    }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard let pet, !pet.isHidden else { return false }
        return pet.frame.insetBy(dx: -8, dy: -8).contains(point)
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard self.point(inside: point, with: event), let pet else { return nil }
        return pet.hitTest(convert(point, to: pet), with: event) ?? pet
    }
}
