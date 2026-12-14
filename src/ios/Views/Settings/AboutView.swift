import SwiftUI
import UIKit
import Foundation
import CryptoKit
import Combine

struct AboutView: View {
    /// App-wide state survives leaving About and also drives the Settings badge.
    @ObservedObject private var updater = UpdateChecker.shared
    @AppStorage("update.autoCheck") private var autoCheckEnabled = true
    @State private var confirmUpdateInstall = false

    /// [T-version-display] Shows ONLY the marketing version ("1.15").
    ///
    /// The build number used to be appended as "1.14 (160651)". The user's
    /// requirement: the app should read as the current release (1.15) and the
    /// internal build stamp must stay invisible — it is only needed to tell
    /// builds apart during debugging, and `buildDate` below already answers
    /// "which build is actually running?" on the device.
    private let appVersion: String = {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }()

    /// When this binary was built, from the executable's modification date.
    ///
    /// Exists because the version string alone cannot answer "is the fix I
    /// just shipped actually running on that device?" — CFBundleVersion is
    /// static across rebuilds, so an OTA install that silently didn't replace
    /// the app looks identical to one that did. That ambiguity has cost real
    /// debugging time on the test devices. Same source as the debug server's
    /// `buildDate`, but visible in Release too, where no debug server exists.
    /// [T-env-diagnostic-line] One line naming the RUNTIME environment, for
    /// bug reports.
    ///
    /// A macOS 27 rendering report cost a full round trip because nothing in
    /// the app said which environment it was: "Designed for iPad" (an
    /// unmodified iOS binary on Apple Silicon) and Mac Catalyst (UIKit bridged
    /// onto AppKit) look identical in a screenshot but share almost no
    /// rendering path, and the SDK release notes that explain a symptom apply
    /// to one and not the other. Guessing wrong sends the whole diagnosis down
    /// the wrong track.
    ///
    /// `isiOSAppOnMac` is the authoritative discriminator and is what
    /// distinguishes the two; `targetEnvironment(macCatalyst)` is resolved at
    /// COMPILE time, so it reports how this binary was built rather than where
    /// it is running — both are printed because the pair is what identifies
    /// the mode unambiguously.
    private let environmentLine: String = {
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        let os = "\(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)"
        let idiom: String = switch UIDevice.current.userInterfaceIdiom {
        case .phone: "phone"
        case .pad: "pad"
        case .mac: "mac"
        case .tv: "tv"
        case .carPlay: "carPlay"
        case .vision: "vision"
        default: "unspecified"
        }
        #if targetEnvironment(macCatalyst)
        let built = "catalyst"
        #else
        let built = "ios"
        #endif
        let onMac = ProcessInfo.processInfo.isiOSAppOnMac
        // "iOSAppOnMac" is Designed for iPad; "catalyst" built + not
        // isiOSAppOnMac is a true Catalyst run; otherwise a real device.
        let mode = onMac ? "iOSAppOnMac" : (built == "catalyst" ? "catalyst" : "device")
        return "\(mode) · \(idiom) · OS \(os) · built:\(built)"
    }()

    private let buildDate: String = {
        guard let url = Bundle.main.executableURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mod = attrs[.modificationDate] as? Date
        else { return "unknown" }
        let fmt = DateFormatter()
        // Local time, seconds included: this gets compared by eye against the
        // timestamp of a build that just finished.
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.string(from: mod)
    }()

    var body: some View {
        List {
            // MARK: - Project Info
            Section {
                VStack(spacing: 8) {
                    if let icon = UIImage(named: "AppIcon60x60") ?? UIImage(named: "AppIcon") {
                        Image(uiImage: icon)
                            .resizable()
                            .frame(width: 80, height: 80)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18)
                                    .stroke(Color(UIColor.separator), lineWidth: 0.5)
                            )
                    }
                    Text("Minis")
                        .font(.title2.bold())
                    Text("Version \(appVersion)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Built \(buildDate)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        // Selectable so it can be copied into a bug report.
                        .textSelection(.enabled)
                    // [T-env-diagnostic-line] Sits with the build date because
                    // it answers the same question — "what exactly is running?"
                    // — and gets copied into the same bug reports.
                    Text(environmentLine)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                    Text("Minis is Your Fully Local, Fully Private On-Device Agent.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color.clear)
            }

            // MARK: - Links
            Section("Links") {
                Link(destination: URL(string: "https://github.com/OpenMinis")!) {
                    Label {
                        HStack {
                            Text("GitHub Repository")
                                .foregroundStyle(Color(UIColor.label))
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "link.circle.fill")
                    }
                }
                Link(destination: URL(string: "https://github.com/OpenMinis/OpenMinis/issues")!) {
                    Label {
                        HStack {
                            Text("Report an Issue")
                                .foregroundStyle(Color(UIColor.label))
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill")
                    }
                }
            }

            // MARK: - Updates
            // [T-inapp-update-beta] One state block at a time — never a stack of
            // them. The channel row and the auto-check switch stay put so the
            // block swapping between "available" and "downloading" does not move
            // anything under the user's finger.
            Section {
                updateStateRow
                HStack {
                    Label {
                        Text("更新渠道")
                    } icon: {
                        Image(systemName: "arrow.triangle.branch")
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Text("私有测试版")
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $autoCheckEnabled) {
                    Label {
                        Text("自动检查更新")
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(.green)
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text("应用更新")
                    if updater.hasUpdate {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("需要 TrollStore 已启用 URL Scheme。覆盖安装，数据保留。")
                    Text("当前版本 \(appVersion) (build \(currentBuild))")
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            updater.autoCheckIfDue(enabled: autoCheckEnabled)
        }
        .onChange(of: autoCheckEnabled) { enabled in
            if enabled { updater.check(manual: true) }
        }
        .alert("安装更新？", isPresented: $confirmUpdateInstall) {
            Button("取消", role: .cancel) { }
            Button("交给 TrollStore") { updater.installDownloaded() }
        } message: {
            Text("将先校验安装包，再打开 TrollStore；仍需在安装器内确认。不会自动安装或删除现有数据。")
        }
    }

    /// Build stamp injected by CI; 0 when an older/local build lacks it.
    private var currentBuild: Int {
        (Bundle.main.infoDictionary?["MinisBuildNumber"] as? String).flatMap(Int.init) ?? 0
    }

    /// One row that changes with the checker's phase.
    @ViewBuilder
    private var updateStateRow: some View {
        switch updater.phase {
        case .idle:
            HStack(spacing: 11) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
                Text("尚未检查")
                Spacer()
                Button("检查更新") { updater.check(manual: true) }
                    .buttonStyle(.borderless)
            }
        case .checking:
            HStack(spacing: 11) {
                ProgressView()
                Text("正在检查…")
            }
        case .latest:
            HStack(spacing: 11) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已是最新")
                    Text("版本 \(appVersion) (build \(currentBuild))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("再次检查") { updater.check(manual: true) }
                    .buttonStyle(.borderless)
            }
        case let .available(build, version, size, notes):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 11) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("有可用更新")
                        Text("版本 \(version) (build \(build)) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !notes.isEmpty {
                    Text(notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("立即更新") { updater.downloadAndInstall() }
                        .buttonStyle(.borderless)
                        .font(.body.weight(.medium))
                    Spacer()
                }
            }
        case .restoring:
            HStack(spacing: 11) {
                ProgressView()
                Text("正在恢复后台下载…")
            }
        case let .downloading(fraction):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 11) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.green)
                    Text("正在下载… \(Int(fraction * 100))%")
                    Spacer()
                    Button("取消") { updater.cancel() }
                        .buttonStyle(.borderless)
                }
                ProgressView(value: fraction)
            }
        case let .downloadReady(version):
            HStack(spacing: 11) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("下载完成")
                    Text("版本 \(version) · 安装前将校验 SHA-256")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("安装更新") { confirmUpdateInstall = true }
                    .buttonStyle(.borderless)
            }
        case .verifying:
            HStack(spacing: 11) {
                ProgressView()
                Text("正在校验安装包…")
            }
        case .openingInstaller:
            HStack(spacing: 11) {
                ProgressView()
                Text("正在打开安装器…")
            }
        case .installing:
            HStack(spacing: 11) {
                Image(systemName: "shippingbox.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已交给 TrollStore")
                    Text("安装完成后重新打开 Minis 生效")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        case let .schemeMissing(version):
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("TrollStore 的 URL Scheme 没开")
                        Text("版本 \(version) 已可更新；先到 TrollStore 设置里启用 URL Scheme。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Spacer()
                    Button("去 TrollStore") { updater.openTrollStore() }
                        .buttonStyle(.borderless)
                }
            }
        case let .failed(title, message):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 11) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重试") { updater.retry() }
                        .buttonStyle(.borderless)
                }
                if updater.hasUpdate {
                    Text("仍有可用更新，更新提示会保留。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// This small row accessory observes the updater; progress must not invalidate
// the entire SettingsSheet (which contains unrelated providers and permissions).
struct AboutUpdateBadge: View {
    @ObservedObject private var updater = UpdateChecker.shared

    var body: some View {
        HStack(spacing: 6) {
            if updater.hasUpdate {
                Circle().fill(Color.red).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text("有更新")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
            } else if updater.isLatest {
                Text("已是最新")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Update checker
// [T-inapp-update-beta] One channel only (beta), fed by a GitHub Release that
// CI rewrites on every successful build under a fixed tag. The release carries
// `latest.json` (build/version/size/sha256/notes) plus the IPA itself; this
// checker reads the manifest, compares build numbers, downloads and hands the
// verified file to TrollStore through its URL scheme.
//
// Private repository transport reuses an explicitly allowed LOCAL credential.
// No token is shipped in the binary; IPA size/hash and user-confirmed installer
// handoff remain the original updater's responsibility.

struct UpdateManifest: Codable, Equatable {
    let build: Int
    let version: String
    let notes: String
    let ipa: String
    let sha256: String
    let size: Int64

    static func isSafeAssetName(_ name: String) -> Bool {
        // A portable, single URL path component. In particular, reject %, ?
        // and # rather than letting URLComponents reinterpret a manifest name.
        !name.isEmpty && name.utf8.count <= 200 && name != "." && name != ".."
            && name.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
    }

    var isValid: Bool {
        build > 0 && !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && version.utf8.count <= 128 && notes.utf8.count <= 32768
            && size >= 4 && size <= 1024 * 1024 * 1024 && Self.isSafeAssetName(ipa) && ipa.lowercased().hasSuffix(".ipa")
            && sha256.utf8.count == 64
            && sha256.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
}

@MainActor
final class UpdateChecker: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case latest
        case available(build: Int, version: String, size: Int64, notes: String)
        case restoring
        case downloading(Double)
        case downloadReady(String)
        case verifying
        case openingInstaller
        case installing
        case schemeMissing(String)
        case failed(title: String, message: String)
    }

    static let shared = UpdateChecker()
    nonisolated static let repository = "Niubiprass/OpenMinis"
    nonisolated static let channelTag = "beta-latest"
    static let trollStoreScheme = "apple-magnifier://install?url="
    private static let lastCheckKey = "update.lastCheck"
    private static let pendingBuildKey = "update.pendingBuild"
    private static let cachedManifestKey = "update.cachedManifest"
    private static let cachedIPAURLKey = "update.cachedIPAURL"
    private static let cachedAuthorizationKey = "update.cachedAuthorizationBinding"

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasUpdate = false
    @Published private(set) var isLatest = false

    private var manifest: UpdateManifest?
    private var ipaURL: URL?
    private var task: Task<Void, Never>?
    private var verificationTask: Task<Void, Never>?
    private var downloadObservation: AnyCancellable?
    private var authorizationObservation: AnyCancellable?
    private var lastAttempt: Date?
    private var checkID = UUID()
    private var installID = UUID()
    private var retryAction: RetryAction = .check
    private let build: Int
    private enum RetryAction { case check, download, install }
    private static let checkedBuildKey = "update.checkedBuild"
    private static let lastAttemptKey = "update.lastAttempt"
    private static let attemptBuildKey = "update.attemptBuild"
    private static let failureCountKey = "update.failureCount"
    private static let retryNotBeforeKey = "update.retryNotBefore"
    private static let serverRetryNotBeforeKey = "update.serverRetryNotBefore"

    init() {
        build = (Bundle.main.infoDictionary?["MinisBuildNumber"] as? String).flatMap(Int.init) ?? 0
        let defaults = UserDefaults.standard
        // checkedBuild is a SUCCESS marker. Using it here reset the failure
        // gate on every relaunch of a build that had never checked successfully.
        let attemptedBuild = defaults.object(forKey: Self.attemptBuildKey) as? Int
            ?? defaults.object(forKey: Self.checkedBuildKey) as? Int
        if attemptedBuild != build {
            for key in [Self.lastAttemptKey, Self.failureCountKey, Self.retryNotBeforeKey, Self.serverRetryNotBeforeKey] {
                defaults.removeObject(forKey: key)
            }
        }
        lastAttempt = defaults.object(forKey: Self.lastAttemptKey) as? Date
        if let pending = defaults.object(forKey: Self.pendingBuildKey) as? Int, build >= pending {
            defaults.removeObject(forKey: Self.pendingBuildKey)
        }
        if let credential = try? PrivateUpdateAuthorization.snapshot(),
           defaults.string(forKey: Self.cachedAuthorizationKey) == credential.binding,
           let data = defaults.data(forKey: Self.cachedManifestKey),
           let cached = try? JSONDecoder().decode(UpdateManifest.self, from: data), cached.isValid,
           let rawURL = defaults.string(forKey: Self.cachedIPAURLKey),
           let url = URL(string: rawURL), Self.isReleaseURL(url, asset: cached.ipa) {
            manifest = cached
            ipaURL = url
            showManifest()
        } else {
            // Never retain a previous credential's private cache on cold launch.
            for key in [Self.cachedManifestKey, Self.cachedIPAURLKey, Self.cachedAuthorizationKey] {
                defaults.removeObject(forKey: key)
            }
        }
        downloadObservation = UpdateDownloadCoordinator.shared.$state.sink { [weak self] state in
            self?.acceptDownloadState(state)
        }
        PrivateUpdateAuthorization.onInvalidated = { [weak self] in self?.privateAuthorizationChanged() }
        authorizationObservation = NotificationCenter.default.publisher(for: Notification.Name("com.openminis.private-update-credential.changed"))
            .receive(on: RunLoop.main).sink { _ in PrivateUpdateAuthorization.refresh() }
    }

    /// Used from launch, foreground, Settings and About. Cached results survive
    /// the daily throttle; failures retry after five minutes, not after a day.
    func autoCheckIfDue(enabled: Bool) {
        guard enabled else { return }
        let defaults = UserDefaults.standard
        let sameBuild = defaults.integer(forKey: Self.checkedBuildKey) == build
        guard UpdateCheckSchedule.shouldCheck(enabled: enabled,
            hasCachedResult: manifest != nil && sameBuild,
            lastSuccess: defaults.object(forKey: Self.lastCheckKey) as? Date,
            lastAttempt: lastAttempt, now: Date(),
            retryNotBefore: defaults.object(forKey: Self.retryNotBeforeKey) as? Date) else { return }
        check(manual: false)
    }

    func autoCheckIfEnabled() {
        guard UIApplication.shared.applicationState == .active else { return }
        let enabled = UserDefaults.standard.object(forKey: "update.autoCheck") as? Bool ?? true
        autoCheckIfDue(enabled: enabled)
    }

    func check(manual: Bool) {
        performCheck(manual: manual, downloadAfterCheck: false)
    }

    /// A download tap always refreshes the small manifest first. The old
    /// beta-latest/constant-name URL did NOT pin bytes to the cached build;
    /// retrying it after republishing repeated the same size/hash failure.
    private func performCheck(manual: Bool, downloadAfterCheck: Bool) {
        guard task == nil, !transferBusy, verificationTask == nil else { return }
        if case .downloadReady = phase { return }
        if case .openingInstaller = phase { return }
        if case .installing = phase { return }
        retryAction = downloadAfterCheck ? .download : .check
        let defaults = UserDefaults.standard
        let now = Date()
        // Automatic checks respect Retry-After; a manual tap should always
        // actually try. A stale 24h server backoff otherwise makes the update
        // button look permanently broken until one check succeeds.
        if !manual,
           let until = defaults.object(forKey: Self.serverRetryNotBeforeKey) as? Date, until > now {
            isLatest = false
            phase = .failed(title: "暂时无法更新", message: "服务器要求稍后重试，至少 \(Int(ceil(until.timeIntervalSince(now)))) 秒后重试")
            return
        }
        lastAttempt = now
        defaults.set(now, forKey: Self.lastAttemptKey)
        defaults.set(build, forKey: Self.attemptBuildKey)
        isLatest = false
        phase = .checking
        // A failed recheck must not erase a previously discovered update badge.
        let id = UUID()
        checkID = id
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.checkID == id { self.task = nil } }
            do {
                let (fresh, ipa) = try await self.fetchManifest()
                try Task.checkCancellation()
                guard self.checkID == id else { return }
                if let known = self.manifest, known.build > fresh.build {
                    throw UpdateError("更新服务器返回了较旧清单，请稍后重试")
                }
                let data = try JSONEncoder().encode(fresh)
                let defaults = UserDefaults.standard
                defaults.set(data, forKey: Self.cachedManifestKey)
                defaults.set(ipa.absoluteString, forKey: Self.cachedIPAURLKey)
                defaults.set(try PrivateUpdateAuthorization.snapshot().binding, forKey: Self.cachedAuthorizationKey)
                defaults.set(self.build, forKey: Self.checkedBuildKey)
                defaults.set(Date(), forKey: Self.lastCheckKey)
                for key in [Self.failureCountKey, Self.retryNotBeforeKey, Self.serverRetryNotBeforeKey] {
                    defaults.removeObject(forKey: key)
                }
                self.manifest = fresh
                self.ipaURL = ipa
                self.showManifest()
                PrivateUpdateDiagnostics.checked(build: fresh.build, manual: manual)
                if downloadAfterCheck, fresh.build > self.build {
                    guard self.schemeAvailable else { self.phase = .schemeMissing(fresh.version); return }
                    self.retryAction = .download
                    do { try UpdateDownloadCoordinator.shared.start(manifest: fresh, from: ipa) }
                    catch { self.phase = .failed(title: "下载失败", message: Self.errorText(error)) }
                }
            } catch {
                guard !Task.isCancelled, self.checkID == id else { return }
                self.recordFailure(error)
                self.phase = .failed(title: "检查失败", message: Self.errorText(error))
                PrivateUpdateDiagnostics.failure(stage: .check, error: error)
            }
        }
    }

    private func recordFailure(_ error: Error) {
        let defaults = UserDefaults.standard
        let now = Date()
        let failures = min(defaults.integer(forKey: Self.failureCountKey) + 1, 10)
        defaults.set(failures, forKey: Self.failureCountKey)
        defaults.set(build, forKey: Self.attemptBuildKey)
        lastAttempt = now
        defaults.set(now, forKey: Self.lastAttemptKey)
        var until = now.addingTimeInterval(UpdateCheckSchedule.retryDelay(failures: failures))
        if let server = (error as? UpdateError)?.retryAfter, server > now {
            defaults.set(server, forKey: Self.serverRetryNotBeforeKey)
            until = max(until, server)
        }
        if let server = defaults.object(forKey: Self.serverRetryNotBeforeKey) as? Date { until = max(until, server) }
        defaults.set(until, forKey: Self.retryNotBeforeKey)
    }

    private func showManifest() {
        guard let manifest else {
            hasUpdate = false
            isLatest = false
            phase = .idle
            return
        }
        hasUpdate = manifest.build > build
        isLatest = !hasUpdate
        phase = hasUpdate ? .available(build: manifest.build, version: manifest.version,
                                      size: manifest.size, notes: manifest.notes) : .latest
    }

    private var transferBusy: Bool {
        switch UpdateDownloadCoordinator.shared.state {
        case .restoring, .downloading: return true
        default: return false
        }
    }

    func downloadAndInstall() {
        guard let manifest, manifest.build > build,
              task == nil, verificationTask == nil, !transferBusy else { return }
        guard schemeAvailable else { phase = .schemeMissing(manifest.version); return }
        // Download only; installation has a separate, explicit confirmation.
        performCheck(manual: true, downloadAfterCheck: true)
    }

    private var schemeAvailable: Bool {
        guard let url = URL(string: "apple-magnifier://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    private func adoptDownload(_ download: UpdateManifest) {
        if manifest != download || ipaURL == nil {
            ipaURL = UpdateDownloadCoordinator.shared.restoredSourceURL
        }
        manifest = download
    }

    private func acceptDownloadState(_ state: UpdateDownloadCoordinator.State) {
        switch state {
        case .idle:
            if phase == .restoring {
                showManifest()
                // @Published emits before the coordinator's stored state changes.
                // Defer one turn so the initial restore cannot swallow auto-check.
                Task { @MainActor [weak self] in self?.autoCheckIfEnabled() }
            }
        case .restoring:
            phase = .restoring
        case let .downloading(download, fraction):
            adoptDownload(download)
            hasUpdate = download.build > build
            isLatest = !hasUpdate
            phase = .downloading(fraction)
        case let .downloaded(download, _):
            if download.build <= build {
                if manifest == nil { manifest = download }
                showManifest()
                Task { @MainActor in UpdateDownloadCoordinator.shared.discardDownload() }
                return
            }
            adoptDownload(download)
            hasUpdate = true
            isLatest = false
            retryAction = .install
            phase = .downloadReady(download.version)
        case let .failed(download, error):
            if let download, download.build <= build {
                if manifest == nil { manifest = download }
                showManifest()
                return
            }
            if let download { adoptDownload(download); hasUpdate = true }
            isLatest = false
            recordFailure(error)
            retryAction = manifest == nil ? .check : .download
            phase = .failed(title: "下载失败", message: error.text)
        }
    }

    /// Hash on a utility thread; foreground handoff always needs a user tap.
    func installDownloaded() {
        guard task == nil, verificationTask == nil,
              case let .downloaded(download, file) = UpdateDownloadCoordinator.shared.state,
              download.build > build else { return }
        guard schemeAvailable else { phase = .schemeMissing(download.version); return }
        let id = UUID()
        installID = id
        let credential: PrivateUpdateCredential
        do { credential = try PrivateUpdateAuthorization.snapshot() }
        catch { phase = .failed(title: "无法使用更新凭据", message: Self.errorText(error)); return }
        retryAction = .install
        phase = .verifying
        verificationTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.installID == id { self.verificationTask = nil } }
            do {
                try await PrivateUpdateAPI.verifyOwner(credential)
                guard let record = UpdateDownloadPersistence.load(), record.authorizationBinding == credential.binding else { throw UpdateError("安装包不属于当前更新授权") }
                let worker = Task.detached(priority: .utility) {
                    try Self.verifyFile(file, manifest: download)
                }
                try await withTaskCancellationHandler(operation: {
                    try await worker.value
                }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard self.installID == id else { return }
                try PrivateUpdateAuthorization.requireCurrent(credential)
            } catch {
                guard !Task.isCancelled, self.installID == id else { return }
                UpdateDownloadCoordinator.shared.discardDownload()
                self.retryAction = .download
                self.phase = .failed(title: "校验失败", message: Self.errorText(error))
                return
            }
            guard UIApplication.shared.applicationState == .active else {
                self.phase = .downloadReady(download.version)
                return
            }
            self.phase = .openingInstaller
            do {
                try await self.handToTrollStore(file: file, build: download.build)
            } catch {
                guard self.installID == id else { return }
                self.phase = .failed(title: "打开安装器失败", message: Self.errorText(error))
            }
        }
    }

    func retry() {
        switch retryAction {
        case .check: check(manual: true)
        case .download: downloadAndInstall()
        case .install:
            // Retrying a scheme/open failure must return to the labelled install
            // button, not bypass the About view's confirmation dialog.
            if case let .downloaded(download, _) = UpdateDownloadCoordinator.shared.state {
                phase = .downloadReady(download.version)
            }
        }
    }

    func privateAuthorizationChanged() {
        cancel()
        manifest = nil; ipaURL = nil; hasUpdate = false; isLatest = false
        let defaults = UserDefaults.standard
        for key in [Self.cachedManifestKey,Self.cachedIPAURLKey,Self.cachedAuthorizationKey,Self.lastCheckKey,Self.checkedBuildKey,Self.pendingBuildKey] { defaults.removeObject(forKey: key) }
        phase = .failed(title: "更新凭据已失效", message: "本机更新凭据已更改或不可用，旧下载和缓存已清理。请确认唯一且已启用的 GITHUB_TOKEN 后重新检查更新；不会匿名下载。")
    }

    func cancel() {
        checkID = UUID()
        installID = UUID()
        task?.cancel()
        verificationTask?.cancel()
        task = nil
        verificationTask = nil
        UpdateDownloadCoordinator.shared.cancel()
        showManifest()
    }

    func schemeSettingsReturned() {
        guard case .schemeMissing = phase, schemeAvailable else { return }
        if case let .downloaded(download, _) = UpdateDownloadCoordinator.shared.state {
            phase = .downloadReady(download.version)
        } else {
            showManifest()
        }
    }

    func openTrollStore() {
        if let url = URL(string: "apple-magnifier://") {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    // MARK: - Networking

    /// Canonical NON-download label for persistence and manifest binding.
    /// Actual metadata/asset access uses authenticated exact GitHub API paths;
    /// a signed CDN capability is acquired afresh and is never persisted here.
    private static func releaseAssetURL(_ name: String) -> URL? {
        guard !name.isEmpty, name == (name as NSString).lastPathComponent,
              !name.contains("\\"), !name.contains("?"), !name.contains("#"),
              let components = URLComponents(string: "https://github.com/\(repository)/releases/download/\(channelTag)/\(name)") else {
            return nil
        }
        // This is only a canonical label; all real reads are freshly authorized.
        return components.url
    }

    private static func isReleaseURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "github.com"
            && url.path.hasPrefix("/\(repository)/releases/download/")
            && url.user == nil && url.password == nil
    }

    /// Pin both the fixed tag and (when given) the exact asset. A release tag
    /// is deleted and recreated, so a stale manifest must not be trusted just
    /// because it points somewhere under releases/download.
    private static func isReleaseURL(_ url: URL, asset: String?) -> Bool {
        guard isReleaseURL(url) else { return false }
        guard let asset, !asset.isEmpty else { return true }
        let components = url.pathComponents
        guard components.count >= 7 else { return false }
        return components[5] == channelTag && components[6] == asset
    }

    private static func request(_ url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 25)
        request.setValue("OpenMinis-Updater/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private static func requireOK(_ response: URLResponse, stage: String) throws {
        // One policy for checks and downloads, including Retry-After.
        try UpdateHTTPPolicy.requireOK(response, stage: stage)
    }

    private func fetchManifest() async throws -> (UpdateManifest, URL) {
        let credential = try PrivateUpdateAuthorization.snapshot()
        let (manifest, _) = try await PrivateUpdateAPI.manifest(credential)
        try PrivateUpdateAuthorization.requireCurrent(credential, verified: true)
        // Persist only a canonical resource label, never bearer or a signed CDN URL.
        guard let ipaURL = Self.releaseAssetURL(manifest.ipa),
              Self.isReleaseURL(ipaURL, asset: manifest.ipa) else { throw UpdateError("安装包地址不合法") }
        return (manifest, ipaURL)
    }

    nonisolated static func verifyFile(_ file: URL, manifest: UpdateManifest) throws {
        guard manifest.isValid else { throw UpdateError("版本清单无效") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        var written: Int64 = 0
        while true {
            try Task.checkCancellation()
            let data = try handle.read(upToCount: 1 << 20) ?? Data()
            if data.isEmpty { break }
            written += Int64(data.count)
            guard written <= manifest.size else { throw UpdateError("包大小超出版本清单") }
            hasher.update(data: data)
        }
        guard written == manifest.size else {
            throw UpdateError("包大小不符（\(written) / \(manifest.size)）")
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest.caseInsensitiveCompare(manifest.sha256) == .orderedSame else {
            throw UpdateError("SHA-256 校验失败，请重新下载")
        }
    }

    private func handToTrollStore(file: URL, build: Int) async throws {
        guard var components = URLComponents(string: "apple-magnifier://install") else {
            throw UpdateError("无法生成安装链接")
        }
        components.queryItems = [URLQueryItem(name: "url", value: file.absoluteString)]
        guard let url = components.url else { throw UpdateError("无法生成安装链接") }
        UserDefaults.standard.set(build, forKey: Self.pendingBuildKey)
        let opened = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            UIApplication.shared.open(url, options: [:]) { accepted in
                continuation.resume(returning: accepted)
            }
        }
        guard opened else {
            UserDefaults.standard.removeObject(forKey: Self.pendingBuildKey)
            throw UpdateError("无法打开 TrollStore，请确认已启用 URL Scheme")
        }
        phase = .installing
    }

    func becameActive() {
        schemeSettingsReturned()
        PrivateUpdateAuthorization.refresh()
        if case .installing = phase,
           case let .downloaded(download, _) = UpdateDownloadCoordinator.shared.state {
            phase = .downloadReady(download.version)
        }
        autoCheckIfEnabled()
    }

    private static func errorText(_ error: Error) -> String {
        if let error = error as? UpdateError { return error.text }
        if let error = error as? PrivateUpdateError { return error.errorDescription ?? "本机更新凭据无法使用。" }
        if let error = error as? URLError {
            switch error.code {
            case .timedOut: return "网络请求超时，请重试"
            case .notConnectedToInternet: return "当前没有网络连接"
            case .networkConnectionLost: return "网络连接中断，请重试"
            case .cannotFindHost, .cannotConnectToHost: return "无法连接 GitHub，请检查网络"
            default: return "网络错误（\(error.errorCode)），请重试"
            }
        }
        return error.localizedDescription
    }
}

struct UpdateError: Error, Equatable {
    let text: String
    let retryAfter: Date?
    init(_ text: String, retryAfter: Date? = nil) {
        self.text = text
        self.retryAfter = retryAfter
    }
}

/// Pure policy, shared by manifest checks and downloads; no blanket "no beta".
enum UpdateHTTPPolicy {
    static func retryAfter(_ http: HTTPURLResponse, now: Date) -> Date? {
        var dates: [Date] = []
        if let value = http.value(forHTTPHeaderField: "Retry-After") {
            if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)), seconds.isFinite, seconds >= 0 {
                dates.append(now.addingTimeInterval(min(seconds, 24 * 3600)))
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let date = formatter.date(from: value) { dates.append(date) }
            }
        }
        if http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0",
           let raw = http.value(forHTTPHeaderField: "X-RateLimit-Reset"),
           let seconds = TimeInterval(raw), seconds.isFinite {
            dates.append(Date(timeIntervalSince1970: seconds))
        }
        guard let date = dates.max(), date > now else { return nil }
        return min(date, now.addingTimeInterval(24 * 3600))
    }

    static func requireOK(_ response: URLResponse, stage: String, now: Date = Date()) throws {
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError("\(stage)：没有收到 HTTP 响应")
        }
        guard http.statusCode == 200 else {
            let detail: String
            switch http.statusCode {
            case 404, 410: detail = "发布或文件暂时不可用（可能正在发布），请重新检查更新"
            case 403, 429:
                detail = http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
                    ? "GitHub 请求额度已用完，请稍后重试" : "GitHub 拒绝或限制了请求，请检查网络并稍后重试"
            case 500...599: detail = "GitHub 服务暂时异常，请稍后重试"
            default: detail = "服务器未能完成请求"
            }
            throw UpdateError("\(stage)：HTTP \(http.statusCode)，\(detail)", retryAfter: retryAfter(http, now: now))
        }
    }
}

// Checks and download retries share one persisted backoff across app launches.
enum UpdateCheckSchedule {
    static let successInterval: TimeInterval = 24 * 3600
    static let retryInterval: TimeInterval = 5 * 60

    static func retryDelay(failures: Int) -> TimeInterval {
        min(3600, retryInterval * pow(2, Double(min(max(failures - 1, 0), 4))))
    }

    static func shouldCheck(enabled: Bool, hasCachedResult: Bool,
                            lastSuccess: Date?, lastAttempt: Date?, now: Date,
                            retryNotBefore: Date? = nil) -> Bool {
        guard enabled else { return false }
        if let retryNotBefore, retryNotBefore > now { return false }
        if let lastAttempt, (0..<retryInterval).contains(now.timeIntervalSince(lastAttempt)) { return false }
        let failedSinceSuccess = lastAttempt.map { attempt in
            lastSuccess.map { attempt > $0 } ?? true
        } ?? false
        if hasCachedResult, !failedSinceSuccess, let lastSuccess,
           (0..<successInterval).contains(now.timeIntervalSince(lastSuccess)) { return false }
        return true
    }
}

private struct PersistedUpdateDownload: Codable {
    let transferID: String
    let manifest: UpdateManifest
    let sourceURL: String
    let relativePath: String
    let taskIdentifier: Int
    let authorizationBinding: String?

    var isValid: Bool {
        guard let authorizationBinding, authorizationBinding.count <= 256,
              authorizationBinding.contains(":"),
              manifest.isValid, UUID(uuidString: transferID) != nil,
              let url = URL(string: sourceURL), url.scheme == "https",
              url.host?.lowercased() == "github.com",
              url.port == nil, url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil else { return false }
        let components = url.pathComponents
        guard components.count == 7, components[1] == "Niubiprass", components[2] == "OpenMinis",
              components[3] == "releases", components[4] == "download",
              components[5] == UpdateChecker.channelTag,
              components[6] == manifest.ipa else { return false }
        return relativePath == "MinisUpdates/\(transferID)/\(manifest.ipa)"
    }
}

private enum UpdateDownloadPersistence {
    static let key = "update.download.pending" // migrate older local candidates
    static let rootName = "MinisUpdates"

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(rootName, isDirectory: true)
    }
    static var metadataURL: URL { root.appendingPathComponent("download.json") }

    static func load() -> PersistedUpdateDownload? {
        // Atomic disk metadata is durable before resume. UserDefaults alone can
        // still be pending in cfprefsd when the app is suspended or reclaimed.
        let data: Data?
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            data = try? Data(contentsOf: metadataURL)
        } else {
            data = UserDefaults.standard.data(forKey: key)
        }
        guard let data else { return nil }
        return try? JSONDecoder().decode(PersistedUpdateDownload.self, from: data)
    }

    static func save(_ record: PersistedUpdateDownload) throws {
        guard record.isValid else { throw UpdateError("下载记录无效") }
        try prepareDirectory(root)
        try JSONEncoder().encode(record).write(to: metadataURL, options: .atomic)
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func clear() throws {
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            try FileManager.default.removeItem(at: metadataURL)
        }
        UserDefaults.standard.removeObject(forKey: key)
    }

    static func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try url.setResourceValues(values)
    }

    static func fileURL(relativePath: String) -> URL {
        // Callers validate the exact UUID/name-derived relative path first.
        root.deletingLastPathComponent().appendingPathComponent(relativePath, isDirectory: false)
    }
}

// This delegate is used only with OperationQueue.main. Synchronous forwarding
// preserves callback order and moves the temporary file before returning.
@MainActor
private final class UpdateDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate {
    weak var owner: UpdateDownloadCoordinator?

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            guard let id = downloadTask.taskDescription else { return }
            owner?.didWrite(transferID: id, received: totalBytesWritten,
                            expected: totalBytesExpectedToWrite)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // `location` dies when this callback returns. Copy it on THIS thread,
        // before hopping to a possibly busy MainActor (the old order let the
        // system delete CFNetworkDownload_*.tmp and produced Cocoa 260).
        guard let id = downloadTask.taskDescription else { return }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("MinisUpdateStaging", isDirectory: true)
        let staged = dir.appendingPathComponent(id + ".ipa")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.removeItem(at: staged)
            do { try fm.moveItem(at: location, to: staged) }
            catch { try fm.copyItem(at: location, to: staged) }
        } catch {
            let e = error as NSError
            NSLog("[UpdateDownload] staging failed id=%@ code=%d", id, e.code)
        }
        MainActor.assumeIsolated {
            owner?.receivedStagedFile(task: downloadTask, staged: staged)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            guard let id = task.taskDescription else { return }
            owner?.didComplete(transferID: id, task: task, error: error)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Default/foreground sessions consult this method; background sessions
        // automatically redirect per Apple. They NEVER receive API Authorization
        // or cookies; signed CDN target/length are checked before and after transfer.
        completionHandler(nil)
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated { owner?.didDrainBackgroundEvents() }
    }
}

@MainActor
final class UpdateDownloadCoordinator: ObservableObject {
    enum State: Equatable {
        case idle
        case restoring
        case downloading(UpdateManifest, Double)
        case downloaded(UpdateManifest, URL)
        case failed(UpdateManifest?, UpdateError)
    }

    static let shared = UpdateDownloadCoordinator()
    nonisolated static let sessionIdentifier = "com.openminis.app.update-download"

    @Published private(set) var state: State = .idle

    var restoredSourceURL: URL? {
        guard let record = UpdateDownloadPersistence.load(), record.isValid,
              record.transferID == currentTransferID else { return nil }
        return URL(string: record.sourceURL)
    }

    private let delegate: UpdateDownloadSessionDelegate
    private let session: URLSession
    /// Fallback when the background session fails before receiving any byte
    /// (NSURLErrorUnknown on this TrollStore install). A normal session works
    /// while the About page is open.
    private lazy var foregroundSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.waitsForConnectivity = true
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: delegate,
                          delegateQueue: OperationQueue.main)
    }()
    private var fallbackAttempted = false
    private var preparationTask: Task<Void, Never>?
    private var restoreVerificationTask: Task<Void, Never>?
    private var preparationID = UUID()
    private var currentTransferID: String?
    private var currentTaskIdentifier: Int?
    private var currentManifest: UpdateManifest?
    private var lastProgressPublish = Date.distantPast
    private var backgroundCompletions: [() -> Void] = []
    private var backgroundEventsFinished = false
    private var restorationID = UUID()

    init() {
        let delegate = UpdateDownloadSessionDelegate()
        self.delegate = delegate
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsCellularAccess = true
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        self.session = URLSession(configuration: configuration, delegate: delegate,
                                   delegateQueue: OperationQueue.main)
        delegate.owner = self
        restore()
    }

    func start(manifest: UpdateManifest, from url: URL) throws {
        guard manifest.isValid else { throw UpdateError("版本清单无效") }
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com",
              url.path.hasPrefix("/Niubiprass/OpenMinis/releases/download/"),
              url.user == nil, url.password == nil else {
            throw UpdateError("下载地址不安全")
        }
        guard manifest.ipa == (manifest.ipa as NSString).lastPathComponent,
              !manifest.ipa.contains("\\") else {
            throw UpdateError("安装包文件名不安全")
        }
        switch state {
        case .restoring, .downloading:
            throw UpdateError("下载已经在进行中")
        default:
            break
        }
        guard finishAndClear(cancelTask: true) else { throw UpdateError("无法清除旧下载记录，请重试") }

        let transferID = UUID().uuidString
        let relativePath = "\(UpdateDownloadPersistence.rootName)/\(transferID)/\(manifest.ipa)"
        let destination = UpdateDownloadPersistence.fileURL(relativePath: relativePath)
        try UpdateDownloadPersistence.prepareDirectory(destination.deletingLastPathComponent())
        let credential = try PrivateUpdateAuthorization.snapshot()
        let record = PersistedUpdateDownload(transferID: transferID, manifest: manifest,
                                              sourceURL: url.absoluteString,
                                              relativePath: relativePath,
                                              taskIdentifier: 0, authorizationBinding: credential.binding)
        do { try UpdateDownloadPersistence.save(record) }
        catch {
            try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
            throw error
        }
        currentTransferID = transferID
        currentTaskIdentifier = nil
        currentManifest = manifest
        fallbackAttempted = false
        lastProgressPublish = .distantPast
        backgroundEventsFinished = false
        state = .downloading(manifest, 0)
        launchPrivateTransfer(record, foreground: false)
    }

    func cancel() {
        finishAndClear(cancelTask: true)
    }

    func discardDownload() {
        finishAndClear(cancelTask: true)
    }

    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        backgroundCompletions.append(completionHandler)
        // A finished batch from yesterday must not acknowledge today's batch.
        backgroundEventsFinished = false
        // A cold reconnection can find no tasks because all terminal callbacks
        // were delivered just before UIKit registered this handler. A one-shot
        // snapshot covers that case without a timer or prematurely acknowledging
        // an active download. File moves/terminal state writes are synchronous.
        session.getAllTasks { [weak self] tasks in
            guard tasks.isEmpty else { return }
            Task { @MainActor [weak self] in self?.finishBackgroundEventsIfIdle() }
        }
    }

    private func finishBackgroundEventsIfIdle() {
        guard !backgroundCompletions.isEmpty, currentTaskIdentifier == nil else { return }
        switch state {
        case .restoring, .downloading: return
        default: didDrainBackgroundEvents()
        }
    }

    private func currentAuthorizationMatches() -> Bool {
        guard let record = UpdateDownloadPersistence.load(), record.isValid,
              let credential = try? PrivateUpdateAuthorization.snapshot() else { return false }
        return record.authorizationBinding == credential.binding
    }

    fileprivate func didWrite(transferID: String, received: Int64, expected: Int64) {
        guard transferID == currentTransferID, let manifest = currentManifest else { return }
        guard currentAuthorizationMatches() else { _ = finishAndClear(cancelTask: true); return }
        guard received >= 0, received <= manifest.size, received <= 1024 * 1024 * 1024,
              expected <= 0 || expected == manifest.size else {
            _ = finishAndClear(cancelTask: true)
            state = .failed(manifest, UpdateError("下载大小超限或与版本清单不一致，已停止下载")); return
        }
        switch state {
        case .downloaded, .failed, .restoring: return
        default: break
        }
        let now = Date()
        guard now.timeIntervalSince(lastProgressPublish) >= 0.2 || received == expected else { return }
        lastProgressPublish = now
        let fraction = min(max(Double(received) / Double(max(manifest.size, 1)), 0), 0.99)
        state = .downloading(manifest, fraction)
    }

    fileprivate func didFinish(transferID: String, file: URL) {
        guard transferID == currentTransferID,
              let record = UpdateDownloadPersistence.load(), record.transferID == transferID else {
            return
        }
        currentTaskIdentifier = nil
        currentManifest = record.manifest
        state = .downloaded(record.manifest, file)
    }

    fileprivate func didComplete(transferID: String, task: URLSessionTask, error: Error?) {
        guard transferID == currentTransferID else { return }
        guard currentAuthorizationMatches() else { _ = finishAndClear(cancelTask: true); return }
        currentTaskIdentifier = nil
        switch state {
        case .downloaded, .failed: return
        default: break
        }
        let ns = error as NSError?
        NSLog("[UpdateDownload] task didComplete id=%@ bytes=%lld domain=%@ code=%d",
              transferID, task.countOfBytesReceived,
              ns?.domain ?? "none", ns?.code ?? 0)
        // A background session that dies before its first byte (observed as
        // NSURLErrorUnknown on this install) would otherwise fail every
        // update. Retry once on a normal session, keeping the same record,
        // destination and verification.
        if task.countOfBytesReceived == 0, !fallbackAttempted,
           let record = UpdateDownloadPersistence.load(),
           record.transferID == transferID, record.isValid {
            fallbackAttempted = true
            do {
                try startForegroundFallback(record)
                return
            } catch {
                NSLog("[UpdateDownload] foreground fallback start failed: %@", String(describing: error))
            }
        }
        let detail: String
        if let ns, ns.code != 0 || !ns.domain.isEmpty {
            detail = "私有下载连接失败，请重试（\(ns.domain) \(ns.code)）"
        } else {
            detail = "下载结束但未保存安装包，请重新下载"
        }
        state = .failed(currentManifest, UpdateError(detail))
    }

    private func launchPrivateTransfer(_ record: PersistedUpdateDownload, foreground: Bool) {
        preparationTask?.cancel()
        let id = UUID(); preparationID = id
        preparationTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.preparationID == id { self.preparationTask = nil } }
            do {
                let credential = try PrivateUpdateAuthorization.snapshot()
                guard record.authorizationBinding == credential.binding else { throw UpdateError("下载授权已更改，请重新检查更新") }
                let signedURL = try await PrivateUpdateAPI.signedDownload(manifest: record.manifest, credential: credential)
                try Task.checkCancellation()
                try PrivateUpdateAuthorization.requireCurrent(credential, verified: true)
                guard self.preparationID == id, self.currentTransferID == record.transferID else { return }
                var request = try PrivateUpdateURLPolicy.signedAssetRequest(signedURL)
                request.setValue("OpenMinis-Private-Updater/1.0", forHTTPHeaderField: "User-Agent")
                let task = (foreground ? self.foregroundSession : self.session).downloadTask(with: request)
                task.taskDescription = record.transferID
                let updated = PersistedUpdateDownload(transferID: record.transferID, manifest: record.manifest,
                    sourceURL: record.sourceURL, relativePath: record.relativePath,
                    taskIdentifier: task.taskIdentifier, authorizationBinding: credential.binding)
                do { try UpdateDownloadPersistence.save(updated) }
                catch { task.cancel(); throw error }
                self.currentTaskIdentifier = task.taskIdentifier
                self.currentManifest = record.manifest
                self.state = .downloading(record.manifest, 0)
                task.resume()
            } catch {
                guard !Task.isCancelled, self.preparationID == id, self.currentTransferID == record.transferID else { return }
                self.state = .failed(record.manifest, UpdateError("私有下载准备失败，请确认本机授权、仓库权限和网络后重试。"))
            }
        }
    }

    private func startForegroundFallback(_ record: PersistedUpdateDownload) throws {
        guard let url = URL(string: record.sourceURL), url.host == "github.com" else {
            throw UpdateError("下载地址不合法")
        }
        launchPrivateTransfer(record, foreground: true)
        NSLog("[UpdateDownload] background failed before first byte; reauthorizing foreground transfer")
    }

    fileprivate func didDrainBackgroundEvents() {
        backgroundEventsFinished = true
        finishBackgroundCompletions()
    }

    private func finishBackgroundCompletions() {
        guard backgroundEventsFinished, !backgroundCompletions.isEmpty else { return }
        let handlers = backgroundCompletions
        backgroundCompletions.removeAll()
        handlers.forEach { $0() }
    }

    @discardableResult
    private func finishAndClear(cancelTask: Bool) -> Bool {
        preparationID = UUID(); preparationTask?.cancel(); preparationTask = nil
        restoreVerificationTask?.cancel(); restoreVerificationTask = nil
        let transferID = currentTransferID
        let record = UpdateDownloadPersistence.load()
        currentTransferID = nil
        currentTaskIdentifier = nil
        currentManifest = nil
        restorationID = UUID()
        if cancelTask, let transferID {
            session.getAllTasks { tasks in
                tasks.filter { $0.taskDescription == transferID }.forEach { $0.cancel() }
            }
            foregroundSession.getAllTasks { tasks in
                tasks.filter { $0.taskDescription == transferID }.forEach { $0.cancel() }
            }
        }
        fallbackAttempted = false
        do {
            try UpdateDownloadPersistence.clear()
            if let record, record.isValid {
                let path = UpdateDownloadPersistence.fileURL(relativePath: record.relativePath)
                if FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path) {
                    try FileManager.default.removeItem(at: path.deletingLastPathComponent())
                }
            }
            state = .idle
            return true
        } catch {
            state = .failed(record?.manifest, UpdateError("清除旧下载失败：\(error.localizedDescription)"))
            return false
        }
    }

    private func restore() {
        let saved = UpdateDownloadPersistence.load()
        let record = saved?.isValid == true ? saved : nil
        if saved != nil && record == nil { try? UpdateDownloadPersistence.clear() }
        currentTransferID = record?.transferID
        currentManifest = record?.manifest
        state = .restoring
        let restoreID = UUID()
        restorationID = restoreID
        restoreVerificationTask?.cancel()
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor [weak self] in
                guard let self, self.restorationID == restoreID else { return }
                self.restoreVerificationTask = self.finishRestore(tasks, record: record, restoreID: restoreID)
            }
        }
    }

    private func finishRestore(_ tasks: [URLSessionTask], record: PersistedUpdateDownload?, restoreID: UUID) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
                guard let self, self.restorationID == restoreID else { return }
                guard self.currentTransferID == record?.transferID else { return }
                let file = record.map { UpdateDownloadPersistence.fileURL(relativePath: $0.relativePath) }
                let fileExists = file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                // `taskIdentifier` is local to the process/session instance;
                // after a relaunch it can differ. The stable transfer id in
                // taskDescription is the reliable identity. Matching on the
                // old identifier made restore CANCEL its own live download
                // whenever the app had been relaunched (crash/foreground kill),
                // leaving an empty directory and a permanent failed record.
                let matching = record.flatMap { saved in
                    tasks.first { $0.taskDescription == saved.transferID }
                }
                // This session identifier belongs exclusively to app updates.
                tasks.filter { fileExists || $0 !== matching }.forEach { $0.cancel() }
                guard case .restoring = self.state else { return }
                defer { if tasks.isEmpty { self.finishBackgroundEventsIfIdle() } }
                guard let record else { self.state = .idle; return }
                let authorizationOK = self.currentAuthorizationMatches()
                // snapshot may synchronously invalidate/cancel this transfer.
                guard !Task.isCancelled, self.restorationID == restoreID,
                      self.currentTransferID == record.transferID else { return }
                guard case .restoring = self.state else { return }
                guard authorizationOK else {
                    tasks.forEach { $0.cancel() }
                    self.state = .failed(record.manifest, UpdateError("后台下载授权已失效，请重新允许私有更新后下载")); return
                }
                if let matching { matching.suspend() }
                do {
                    let credential = try PrivateUpdateAuthorization.snapshot()
                    try await PrivateUpdateAPI.verifyOwner(credential)
                    guard !Task.isCancelled, self.restorationID == restoreID,
                          self.currentTransferID == record.transferID else { return }
                    guard case .restoring = self.state else { return }
                    guard record.authorizationBinding == credential.binding,
                          PrivateUpdateAuthorization.isCurrent(credential) else { throw UpdateError("恢复授权已更改") }
                } catch {
                    guard !Task.isCancelled, self.restorationID == restoreID,
                          self.currentTransferID == record.transferID else { return }
                    guard case .restoring = self.state else { return }
                    matching?.cancel(); self.state = .failed(record.manifest, UpdateError("恢复下载前无法核验私有仓库权限，请重试")); return
                }
                if fileExists, let file {
                    self.currentTaskIdentifier = nil
                    self.state = .downloaded(record.manifest, file)
                } else if let matching {
                    self.currentTaskIdentifier = matching.taskIdentifier
                    let expected = max(record.manifest.size, 1)
                    let fraction = min(max(Double(matching.countOfBytesReceived) / Double(expected), 0), 0.99)
                    self.state = .downloading(record.manifest, fraction)
                    if matching.state == .suspended { matching.resume() }
                } else {
                    self.state = .failed(record.manifest, UpdateError("后台下载未完成，请重新下载"))
                }
        }
    }

    fileprivate func receivedStagedFile(task: URLSessionDownloadTask, staged: URL) {
        let location = staged
        defer { try? FileManager.default.removeItem(at: staged) }
        guard let id = task.taskDescription, id == currentTransferID,
              let record = UpdateDownloadPersistence.load(), record.transferID == id,
              record.isValid else { return }
        do {
            guard currentAuthorizationMatches() else { throw UpdateError("更新授权已失效，不能保留或安装此下载") }
            guard let http = task.response as? HTTPURLResponse,
                  let responseURL = http.url,
                  // A transfer started before expiry may finish afterwards.
                  PrivateUpdateURLPolicy.isCDN(responseURL, assetName: record.manifest.ipa, requireUnexpired: false) else {
                throw UpdateError("下载没有收到有效的私有资源响应")
            }
            guard http.statusCode == 200 else {
                throw UpdateError("下载失败：HTTP \(http.statusCode)，请重试")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == record.manifest.size else {
                throw UpdateError("下载包大小不符，请重新检查更新")
            }
            let destination = UpdateDownloadPersistence.fileURL(relativePath: record.relativePath)
            try UpdateDownloadPersistence.prepareDirectory(destination.deletingLastPathComponent())
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            didFinish(transferID: id, file: destination)
        } catch {
            // Authorization checks can synchronously revoke and clear the old
            // transfer; never write its failed record into a new/idle context.
            guard id == currentTransferID else { return }
            let ns = error as NSError
            let message = (error as? UpdateError)
                ?? UpdateError("无法保存安装包：\(error.localizedDescription)（\(ns.domain) \(ns.code)）")
            currentTaskIdentifier = nil
            state = .failed(record.manifest, message)
        }
    }
}

private extension UpdateChecker.Phase {
    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

// BEGIN PRIVATE UPDATE AUTHORIZATION
// Append this whole file to AboutView.swift, or add it as an app target source.
import Foundation
import Security
import CryptoKit

// No URL wildcard, cookies, browser session, OAuth registration, or network I/O.
enum PrivateUpdateURLPolicy {
    typealias Failure = PrivateUpdateError
    static let owner = "Niubiprass"
    static let repositoryID: Int64 = 1_392_495_730
    static let repository = "Niubiprass/OpenMinis"
    static let repo = "OpenMinis"
    static let repoID = repositoryID
    static let releaseAPI = URL(string: "https://api.github.com/repos/Niubiprass/OpenMinis/releases/tags/beta-latest")!
    static let userAPI = URL(string: "https://api.github.com/user")!
    static let repositoryAPI = URL(string: "https://api.github.com/repos/Niubiprass/OpenMinis")!

    static func assetURL(id: Int64) -> URL? { try? Endpoint.asset(id).url() }
    static func assetURL(_ id: Int64) -> URL? { assetURL(id: id) }
    static func isAssetAPI(_ url: URL) -> Bool {
        guard let value = url.path.split(separator: "/").last, let id = Int64(value), id > 0 else { return false }
        return allowsAPI(url, endpoint: .asset(id))
    }
    static func isAPIMetadata(_ url: URL) -> Bool {
        [Endpoint.user, .repository, .release].contains { allowsAPI(url, endpoint: $0) }
    }
    static func isCDN(_ url: URL, assetName: String? = nil, requireUnexpired: Bool = true) -> Bool {
        allowsSignedAsset(url, assetName: assetName, requireUnexpired: requireUnexpired)
    }

    enum Endpoint: Equatable, Sendable {
        case user, repository, release, asset(Int64)
        var path: String {
            switch self {
            case .user: return "/user"
            case .repository: return "/repos/Niubiprass/OpenMinis"
            case .release: return "/repos/Niubiprass/OpenMinis/releases/tags/beta-latest"
            case .asset(let id): return "/repos/Niubiprass/OpenMinis/releases/assets/\(id)"
            }
        }
        func url() throws -> URL {
            if case .asset(let id) = self, id <= 0 { throw Failure.address }
            guard let url = URL(string: "https://api.github.com" + path) else { throw Failure.address }
            return url
        }
    }


    static func allowsAPI(_ url: URL, endpoint: Endpoint) -> Bool {
        guard let expected = try? endpoint.url(), let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "https", c.host == "api.github.com", c.user == nil, c.password == nil,
              c.port == nil, c.query == nil, c.fragment == nil else { return false }
        // Exact canonical spelling also rejects encoded path separators/dot segments.
        return url.absoluteString == expected.absoluteString
    }

    static let signedFields: Set<String> = ["sp", "sv", "sr", "spr", "se", "st", "skoid", "sktid",
        "skt", "ske", "sks", "skv", "sig", "jwt", "rsct", "rscd",
        "response-content-disposition", "response-content-type"]

    enum SignedAssetRejection: Equatable {
        case address, query, duplicate(String), unknownField, signature, expiry, field(String), resource
        var code: String {
            switch self {
            case .address: return "address"
            case .query: return "query"
            case .duplicate: return "duplicate-field"
            case .unknownField: return "unknown-field"
            case .signature: return "signature"
            case .expiry: return "expiry"
            case .field: return "response-field"
            case .resource: return "resource-mismatch"
            }
        }
        var fieldName: String {
            let name: String
            switch self {
            case .duplicate(let value), .field(let value): name = value
            case .signature: name = "sig"
            case .expiry: name = "se"
            case .resource: name = "response-content-disposition"
            default: return "none"
            }
            // A hostile query NAME can itself contain a secret. Never echo it.
            return signedFields.contains(name) ? name : "unknown"
        }
    }

    private static func dispositionFilename(_ value: String) -> String? {
        guard value.utf8.count <= 256, value.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        // GitHub uses a single attachment filename. '+' is the form-encoded
        // separator in some SAS rscd values; it cannot be a safe asset-name byte.
        let parts = value.replacingOccurrences(of: "+", with: " ").split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "attachment" else { return nil }
        let parameter = parts[1].trimmingCharacters(in: .whitespaces)
        guard parameter.hasPrefix("filename=") else { return nil }
        var name = String(parameter.dropFirst("filename=".count))
        if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
        return UpdateManifest.isSafeAssetName(name) ? name : nil
    }

    static func signedAssetRejection(_ url: URL, assetName: String? = nil, now: Date = Date(),
                                     requireUnexpired: Bool = true) -> SignedAssetRejection? {
        guard url.absoluteString.utf8.count <= 16384,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "https", c.host == "release-assets.githubusercontent.com",
              c.user == nil, c.password == nil, c.port == nil, c.fragment == nil,
              c.percentEncodedPath.hasPrefix("/github-production-release-asset/\(repositoryID)/"),
              !c.percentEncodedPath.contains("%"), !c.percentEncodedPath.contains("\\"),
              !c.percentEncodedPath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return .address }
        let path = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 4, path[0].isEmpty, UpdateManifest.isSafeAssetName(String(path[3])) else { return .address }
        guard let query = c.percentEncodedQuery, !query.isEmpty,
              let items = c.queryItems, !items.isEmpty, items.count <= 32 else { return .query }
        if Set(items.map(\.name)).count != items.count {
            let name = items.first { item in items.filter { $0.name == item.name }.count > 1 }?.name ?? ""
            return .duplicate(name)
        }
        // Deliberately ONLY this host/repository, never an API bearer in query.
        guard items.allSatisfy({ signedFields.contains($0.name) }) else { return .unknownField }
        for item in items {
            guard let value = item.value, !value.isEmpty, value.utf8.count <= 4096,
                  value.utf8.allSatisfy({ (32...126).contains($0) }) else { return .field(item.name) }
        }
        let fields = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value!) })
        guard let sig = fields["sig"], sig.utf8.count <= 1024,
              sig.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [43, 47, 61, 45, 95].contains($0) }),
              fields["spr"] == "https" else { return .signature }
        guard let expiry = fields["se"], expiry.utf8.count <= 64 else { return .expiry }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime]
        var expires = format.date(from: expiry)
        if expires == nil {
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            expires = format.date(from: expiry)
        }
        guard let expires, !requireUnexpired || expires > now else { return .expiry }
        if let assetName, !UpdateManifest.isSafeAssetName(assetName) { return .resource }
        var filenames: [String] = []
        for field in ["rscd", "response-content-disposition"] {
            if let value = fields[field] {
                guard let name = dispositionFilename(value) else { return .field(field) }
                if let assetName, name != assetName { return .resource }
                filenames.append(name)
            }
        }
        guard Set(filenames).count <= 1 else { return .field("response-content-disposition") }
        let name = assetName ?? filenames.first
        var types: [String] = []
        for field in ["rsct", "response-content-type"] {
            if let value = fields[field] {
                guard value.utf8.count <= 64,
                      ["application/octet-stream", "application/json", "application/zip", "application/x-itunes-ipa"].contains(value) else { return .field(field) }
                if let name {
                    if name.lowercased().hasSuffix(".json"), !["application/json", "application/octet-stream"].contains(value) { return .field(field) }
                    if name.lowercased().hasSuffix(".ipa"), value == "application/json" { return .field(field) }
                }
                types.append(value)
            }
        }
        guard Set(types).count <= 1 else { return .field("response-content-type") }
        return nil
    }

    static func allowsSignedAsset(_ url: URL, assetName: String? = nil, now: Date = Date(),
                                  requireUnexpired: Bool = true) -> Bool {
        signedAssetRejection(url, assetName: assetName, now: now, requireUnexpired: requireUnexpired) == nil
    }

    static func signedAssetRequest(_ url: URL) throws -> URLRequest {
        guard allowsSignedAsset(url) else { throw Failure.address }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        // Fresh request: never clone API headers; no Authorization or Cookie.
        return request
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }
}

/// Only typed stages, numeric status/codes and allowlisted field names reach
/// AppLogger's persistent log. Never interpolate Error, URL, headers or bodies.
enum PrivateUpdateDiagnostics {
    enum Stage: String { case check, identity, repository, release, manifest, assetLocation = "asset-location", cdnManifest = "cdn-manifest", cdnHead = "cdn-head", transport }
    private static var logger: AppLogger { AppLogger(category: "AppUpdate") }
    static func rejectionText(stage: Stage, http: Int?, rejection: PrivateUpdateURLPolicy.SignedAssetRejection) -> String {
        "stage=\(stage.rawValue) http=\(http.map { String($0) } ?? "none") event=rejected reason=\(rejection.code) field=\(rejection.fieldName)"
    }
    static func rejected(stage: Stage, http: Int? = nil, rejection: PrivateUpdateURLPolicy.SignedAssetRejection) {
        logger.warning(rejectionText(stage: stage, http: http, rejection: rejection))
    }
    static func received(stage: Stage, http: Int) {
        let message = "stage=\(stage.rawValue) http=\(http) event=response"
        if (200..<400).contains(http) { logger.info(message) } else { logger.warning(message) }
    }
    static func failure(stage: Stage, error: Error) {
        let kind: String
        if error is CancellationError { kind = "cancelled" }
        else if let value = error as? PrivateUpdateError {
            switch value {
            case .address: kind = "address"
            case .credentialUnavailable: kind = "credential-unavailable"
            case .credentialChanged: kind = "credential-changed"
            case .unverified: kind = "unverified"
            case .account: kind = "account"
            }
        } else if error is UpdateError { kind = "update-policy" }
        else if error is URLError { kind = "network" }
        else { kind = "other" }
        // NSError's numeric code is safe; its domain/description/userInfo are not.
        logger.error("stage=\(stage.rawValue) http=none event=failed kind=\(kind) code=\((error as NSError).code)")
    }
    static func checked(build: Int, manual: Bool) {
        logger.info("stage=check http=none event=success build=\(build) manual=\(manual ? 1 : 0)")
    }
}

/// API redirect refusal belongs to PrivateUpdateHTTP and the existing download
/// delegate. Background sessions follow Apple's documented redirect behavior;
/// they only receive the bearer-free signed capability, never API headers.

enum PrivateUpdateError: Error, LocalizedError {
    case address, credentialUnavailable, credentialChanged, unverified, account
    var errorDescription: String? {
        switch self {
        case .credentialUnavailable: return "无法使用本机更新凭据：需要唯一且已启用、有效的 GITHUB_TOKEN。不会匿名下载。"
        case .credentialChanged: return "本机更新凭据已更改，旧下载已失效，请重新检查更新。"
        case .unverified: return "尚未核验更新账号及私有仓库读取权限，请重新检查更新。"
        case .account: return "更新账号或原私有仓库权限不符，已停止访问。"
        case .address: return "私有更新地址不在允许范围。"
        }
    }
}
typealias PrivateUpdateCredential = PrivateUpdateAuthorization.Snapshot

@MainActor
enum PrivateUpdateAuthorization {
    typealias Failure = PrivateUpdateError
    static let tokenKey = "GITHUB_TOKEN"
    // This update use is already authorized by the user. The saved app credential
    // is still required; legacy updater-specific consent is neither read nor written.

    struct Candidate: Equatable { let key: String; let entryID: String }
    struct Snapshot: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let token: String // Ephemeral only. Never persist, log, interpolate, or export.
        let fingerprint: String
        let entryID: String
        let generation: UUID
        let credentialRevision: String
        var description: String { "<private-update-credential redacted>" }
        var debugDescription: String { description }
    }
    private struct Binding: Equatable {
        let entryID: String
        let fingerprint: String
        let credentialRevision: String
    }
    private struct User: Decodable { let id: Int64; let login: String }
    private struct Repository: Decodable {
        struct Permissions: Decodable { let pull: Bool }
        let id: Int64
        let full_name: String
        let `private`: Bool
        let permissions: Permissions
    }

    private static var credentialRevision: String {
        UserDefaults.standard.string(forKey: "envvar.private-update.revision.v1") ?? "initial-v1"
    }
    private(set) static var generation = UUID()
    private static var verifiedGeneration: UUID?
    private static var activeBinding: Binding?
    private static var verifiedAccountID: Int64?
    /// Wire to cancel check/download Tasks AND URLSessionTasks, remove staged IPA,
    /// clear private manifests/asset IDs and any pending install context.
    static var onInvalidated: (() -> Void)?

    static func isCurrent(_ context: PrivateUpdateCredential) -> Bool {
        do { try requireCurrent(context); return true } catch { return false }
    }

    /// Metadata only; does not touch any Keychain value. Duplicate key = fail closed.
    static func candidate() -> Candidate? {
        let store = EnvVarStore.shared
        let matches = store.entries.filter { $0.key == Self.tokenKey }
        guard matches.count == 1, let entry = matches.first, store.isEnabled(id: entry.id) else { return nil }
        return Candidate(key: entry.key, entryID: entry.id)
    }

    /// Reuse only the app's one enabled credential. No second consent record and
    /// no shell environment, anonymous fallback, or automatic alternate key.
    static func snapshot() throws -> Snapshot {
        let revision = credentialRevision
        guard let chosen = candidate() else {
            invalidateContext(); throw Failure.credentialUnavailable
        }
        let token: String
        do { token = try readToken(for: chosen) }
        catch { invalidateContext(); throw Failure.credentialUnavailable }
        guard candidate() == chosen, revision == credentialRevision else {
            invalidateContext(); throw Failure.credentialChanged
        }
        let fingerprint = Self.fingerprint(token)
        let binding = Binding(entryID: chosen.entryID, fingerprint: fingerprint, credentialRevision: revision)
        if let activeBinding, activeBinding != binding { invalidateContext() }
        activeBinding = binding
        return Snapshot(token: token, fingerprint: fingerprint, entryID: chosen.entryID, generation: generation, credentialRevision: revision)
    }

    /// Re-read exactly one effective key before AND after each async boundary,
    /// before publishing a result, before CDN transfer, and before existing install.
    static func requireCurrent(_ expected: Snapshot, verified: Bool = false) throws {
        let now = try snapshot()
        guard now.generation == expected.generation, now.entryID == expected.entryID,
              now.fingerprint == expected.fingerprint, now.credentialRevision == expected.credentialRevision else { throw Failure.credentialChanged }
        if verified, verifiedGeneration != generation { throw Failure.unverified }
    }

    static func apiRequest(_ endpoint: PrivateUpdateURLPolicy.Endpoint, using context: Snapshot,
                    binary: Bool = false) throws -> URLRequest {
        let identityOnly = endpoint == .user || endpoint == .repository
        try requireCurrent(context, verified: !identityOnly)
        var request = URLRequest(url: try endpoint.url(), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + context.token, forHTTPHeaderField: "Authorization")
        request.setValue(binary ? "application/octet-stream" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    /// Parent must supply bodies ONLY from fresh 200 /user and repository API
    /// responses with allowsAPI(response.url, endpoint: ...) true, no redirects.
    /// Never feed cached JSON, a release owner, a web login, or untrusted metadata.
    static func acceptValidation(userData: Data, repositoryData: Data, for context: Snapshot) throws {
        try requireCurrent(context)
        do {
            let user = try JSONDecoder().decode(User.self, from: userData)
            let repo = try JSONDecoder().decode(Repository.self, from: repositoryData)
            guard user.id > 0, user.login == PrivateUpdateURLPolicy.owner,
                  repo.id == PrivateUpdateURLPolicy.repositoryID, repo.private,
                  repo.full_name == PrivateUpdateURLPolicy.repository, repo.permissions.pull,
                  verifiedAccountID == nil || verifiedAccountID == user.id else { throw Failure.account }
            verifiedAccountID = user.id
            verifiedGeneration = generation
        } catch {
            invalidateContext()
            throw Failure.account
        }
    }

    /// Local saves/deletes/activation and sync writes advance a persisted
    /// credential revision and notify the updater. Foreground/current checks
    /// additionally catch external Keychain replication at the next boundary.
    static func refresh() { _ = try? snapshot() }
    static func rejectServerCredential() { invalidateContext() }

    private static func readToken(for candidate: Candidate) throws -> String {
        guard Self.candidate() == candidate,
              let token = EnvVarStore.shared.value(forKey: Self.tokenKey),
              !token.isEmpty, token.utf8.count <= 4096,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.credentialUnavailable }
        return token
    }
    private static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func invalidateContext() {
        guard activeBinding != nil || verifiedGeneration != nil else { return }
        activeBinding = nil
        generation = UUID()
        verifiedGeneration = nil
        verifiedAccountID = nil
        NotificationCenter.default.post(name: Notification.Name("com.openminis.private-update-authorization.changed"), object: nil)
        onInvalidated?()
    }
}

extension PrivateUpdateAuthorization.Snapshot {
    var binding: String { entryID + ":" + fingerprint + ":" + credentialRevision }
}
// END PRIVATE UPDATE AUTHORIZATION

// BEGIN PRIVATE UPDATE NETWORK
// MARK: - Private in-app update transport
// No cookies, no credential in URL/disk, no Authorization across redirects.
private final class PrivateUpdateHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
#if PRIVATE_UPDATE_TEST
    nonisolated(unsafe) static var fixtureProtocols: [AnyClass]?
#endif
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var body = Data()
    private var response: HTTPURLResponse?
    private var cancelled = false
    private let limit: Int
    init(limit: Int) { self.limit = limit }
    func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { value in
                lock.lock()
                if cancelled { lock.unlock(); value.resume(throwing: CancellationError()); return }
                continuation = value
                let c = URLSessionConfiguration.ephemeral
#if PRIVATE_UPDATE_TEST
                c.protocolClasses = Self.fixtureProtocols
#endif
                c.httpCookieStorage = nil; c.httpShouldSetCookies = false
                c.urlCredentialStorage = nil; c.urlCache = nil
                c.timeoutIntervalForRequest = 25; c.timeoutIntervalForResource = 45
                let q = OperationQueue(); q.maxConcurrentOperationCount = 1
                let s = URLSession(configuration: c, delegate: self, delegateQueue: q)
                let t = s.dataTask(with: request); session = s; task = t
                lock.unlock(); t.resume()
            }
        }, onCancel: { self.cancel() })
    }
    private func cancel() {
        lock.lock(); cancelled = true; let t = task; lock.unlock()
        t?.cancel(); finish(.failure(CancellationError()))
    }
    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        lock.lock(); let c = continuation; continuation = nil
        let s = session; session = nil; task = nil; body.removeAll(keepingCapacity: false)
        lock.unlock(); s?.invalidateAndCancel(); c?.resume(with: result)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Caller inspects an un-followed Location and then starts an uncredentialed request.
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let h = response as? HTTPURLResponse,
              h.expectedContentLength < 0 || h.expectedContentLength <= Int64(limit) || dataTask.originalRequest?.httpMethod == "HEAD" else {
            completionHandler(.cancel); finish(.failure(UpdateError("私有更新响应超出限制"))); return
        }
        lock.lock(); self.response = h; lock.unlock(); completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard continuation != nil, body.count <= limit, data.count <= limit - body.count else {
            lock.unlock(); dataTask.cancel(); finish(.failure(UpdateError("私有更新响应超出限制"))); return
        }
        body.append(data); lock.unlock()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let r = response; let b = body; lock.unlock()
        if let error {
            let e = error as NSError
            if e.code == NSURLErrorCancelled { finish(.failure(CancellationError())) }
            else { finish(.failure(UpdateError("私有更新连接失败（\(e.domain) \(e.code)）"))) }
        } else if let r { finish(.success((b,r))) }
        else { finish(.failure(UpdateError("私有更新未收到有效响应"))) }
    }
}

@MainActor
private enum PrivateUpdateAPI {
    struct Asset: Decodable { let id: Int64; let name: String; let size: Int64; let state: String }
    struct Release: Decodable { let id: Int64; let tag_name: String; let draft: Bool; let assets: [Asset] }
    static func request(_ url: URL, credential: PrivateUpdateCredential?, accept: String,
                        head: Bool = false, limit: Int = 2 * 1024 * 1024,
                        stage: PrivateUpdateDiagnostics.Stage = .transport) async throws -> (Data, HTTPURLResponse) {
        let allowed: Bool
        if let _ = credential { allowed = PrivateUpdateURLPolicy.isAPIMetadata(url) || PrivateUpdateURLPolicy.isAssetAPI(url) }
        else { allowed = PrivateUpdateURLPolicy.isCDN(url) }
        guard allowed else {
            PrivateUpdateDiagnostics.rejected(stage: stage, rejection: credential == nil
                ? (PrivateUpdateURLPolicy.signedAssetRejection(url) ?? .address) : .address)
            throw UpdateError("私有更新地址不在允许范围")
        }
        if let credential, !PrivateUpdateAuthorization.isCurrent(credential) {
            PrivateUpdateDiagnostics.failure(stage: stage, error: PrivateUpdateError.credentialChanged)
            throw UpdateError("更新凭据已更改，请重新检查更新")
        }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 25)
        r.httpShouldHandleCookies = false
        r.httpMethod = head ? "HEAD" : "GET"
        r.setValue(accept, forHTTPHeaderField: "Accept")
        r.setValue("OpenMinis-Private-Updater/1.0", forHTTPHeaderField: "User-Agent")
        r.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let credential {
            r.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
            r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        let result: (Data, HTTPURLResponse)
        do { result = try await PrivateUpdateHTTP(limit: limit).execute(r) }
        catch { PrivateUpdateDiagnostics.failure(stage: stage, error: error); throw error }
        try Task.checkCancellation()
        PrivateUpdateDiagnostics.received(stage: stage, http: result.1.statusCode)
        if credential != nil, [401, 403, 404].contains(result.1.statusCode) {
            PrivateUpdateAuthorization.rejectServerCredential()
            throw UpdateError("更新凭据已失效或没有原私有仓库权限，已停止访问；不会匿名下载。", retryAfter: UpdateHTTPPolicy.retryAfter(result.1, now: Date()))
        }
        guard result.1.url == url else {
            PrivateUpdateDiagnostics.rejected(stage: stage, http: result.1.statusCode, rejection: .address)
            throw UpdateError("私有更新响应地址已变化")
        }
        if let credential, !PrivateUpdateAuthorization.isCurrent(credential) {
            PrivateUpdateDiagnostics.failure(stage: stage, error: PrivateUpdateError.credentialChanged)
            throw UpdateError("更新凭据已更改，请重新检查更新")
        }
        return result
    }
    static func checkedJSON<T: Decodable>(_ url: URL, credential: PrivateUpdateCredential, as type: T.Type) async throws -> T {
        let (b,r) = try await request(url, credential: credential, accept: "application/vnd.github+json", stage: .release)
        try UpdateHTTPPolicy.requireOK(r, stage: "读取私有更新")
        do { return try JSONDecoder().decode(T.self, from: b) }
        catch { throw UpdateError("私有更新接口返回格式无效") }
    }
    static func verifyOwner(_ c: PrivateUpdateCredential) async throws {
        let (user,ur) = try await request(PrivateUpdateURLPolicy.userAPI, credential: c, accept: "application/vnd.github+json", stage: .identity)
        try UpdateHTTPPolicy.requireOK(ur, stage: "验证更新账号")
        let (repo,rr) = try await request(PrivateUpdateURLPolicy.repositoryAPI, credential: c, accept: "application/vnd.github+json", stage: .repository)
        try UpdateHTTPPolicy.requireOK(rr, stage: "验证私有仓库")
        guard ur.url == PrivateUpdateURLPolicy.userAPI, rr.url == PrivateUpdateURLPolicy.repositoryAPI else { throw UpdateError("更新身份响应地址不匹配") }
        try PrivateUpdateAuthorization.acceptValidation(userData: user, repositoryData: repo, for: c)
    }
    static func release(_ c: PrivateUpdateCredential) async throws -> Release {
        try PrivateUpdateAuthorization.requireCurrent(c, verified: true)
        let r = try await checkedJSON(PrivateUpdateURLPolicy.releaseAPI, credential: c, as: Release.self)
        guard r.id > 0, r.tag_name == "beta-latest", !r.draft, r.assets.count <= 1000 else { throw UpdateError("私有更新通道无效") }
        return r
    }
    static func unique(_ name: String, in r: Release) throws -> Asset {
        let rows = r.assets.filter { $0.name == name }
        guard rows.count == 1, let a = rows.first, a.id > 0, a.state == "uploaded", a.size > 0 else {
            throw UpdateError("私有更新资源缺失或不唯一")
        }
        return a
    }
    static func location(_ response: HTTPURLResponse, credential: PrivateUpdateCredential,
                         assetName: String? = nil) throws -> URL {
        let stage = PrivateUpdateDiagnostics.Stage.assetLocation
        guard [301,302,303,307,308].contains(response.statusCode),
              let text = response.value(forHTTPHeaderField: "Location"), text.utf8.count <= 16384,
              !text.contains(credential.token),
              !(text.removingPercentEncoding ?? text).contains(credential.token),
              let url = URL(string: text) else {
            PrivateUpdateDiagnostics.rejected(stage: stage, http: response.statusCode, rejection: .address)
            throw UpdateError("未取得安全的私有安装包下载地址")
        }
        if let rejection = PrivateUpdateURLPolicy.signedAssetRejection(url, assetName: assetName) {
            PrivateUpdateDiagnostics.rejected(stage: stage, http: response.statusCode, rejection: rejection)
            throw UpdateError("未取得安全的私有安装包下载地址")
        }
        return url
    }
    static func assetData(_ id: Int64, credential: PrivateUpdateCredential, limit: Int,
                          assetName: String? = nil) async throws -> Data {
        guard let url = PrivateUpdateURLPolicy.assetURL(id: id) else { throw UpdateError("私有资源编号无效") }
        let (b,r) = try await request(url, credential: credential, accept: "application/octet-stream", limit: limit, stage: .manifest)
        if r.statusCode == 200 { return b }
        if [301,302,303,307,308].contains(r.statusCode) {
            let url = try location(r, credential: credential, assetName: assetName)
            let (data,response) = try await request(url, credential: nil, accept: "application/octet-stream", limit: limit, stage: .cdnManifest)
            try UpdateHTTPPolicy.requireOK(response, stage: "读取私有版本清单")
            guard PrivateUpdateAuthorization.isCurrent(credential) else { throw UpdateError("更新授权已失效") }
            return data
        }
        try UpdateHTTPPolicy.requireOK(r, stage: "读取私有资源"); throw UpdateError("私有资源状态无效")
    }
    static func manifest(_ c: PrivateUpdateCredential) async throws -> (UpdateManifest, Asset) {
        try await verifyOwner(c)
        let r = try await release(c)
        let list = try unique("latest.json", in: r)
        guard list.size <= 65536 else { throw UpdateError("私有版本清单过大") }
        let b = try await assetData(list.id, credential: c, limit: 65536, assetName: list.name)
        guard Int64(b.count) == list.size, let m = try? JSONDecoder().decode(UpdateManifest.self, from: b), m.isValid else { throw UpdateError("私有版本清单格式无效") }
        let ipa = try unique(m.ipa, in: r)
        guard ipa.size == m.size else { throw UpdateError("私有安装包大小与版本清单不符") }
        return (m,ipa)
    }
    static func signedDownload(manifest: UpdateManifest, credential: PrivateUpdateCredential) async throws -> URL {
        let (fresh,asset) = try await self.manifest(credential)
        guard fresh == manifest else { throw UpdateError("私有更新版本已变化，请重新检查后下载") }
        guard let url = PrivateUpdateURLPolicy.assetURL(id: asset.id) else { throw UpdateError("私有资源编号无效") }
        let (_,r) = try await request(url, credential: credential, accept: "application/octet-stream", head: true, limit: 65536, stage: .assetLocation)
        if r.statusCode == 401 || r.statusCode == 403 || r.statusCode == 404 {
            try UpdateHTTPPolicy.requireOK(r, stage: "授权私有安装包")
        }
        let signedURL = try location(r, credential: credential, assetName: asset.name)
        // Apple background sessions follow redirects without consulting their
        // delegate. Before handing over a token-free capability, require the
        // official CDN HEAD to be 200 with exact size; recheck final response too.
        let (_,cdn) = try await request(signedURL, credential: nil, accept: "application/octet-stream", head: true, limit: 0, stage: .cdnHead)
        try UpdateHTTPPolicy.requireOK(cdn, stage: "验证私有安装包下载")
        guard cdn.expectedContentLength == manifest.size else { throw UpdateError("私有下载长度与版本清单不符") }
        try PrivateUpdateAuthorization.requireCurrent(credential, verified: true)
        return signedURL
    }
}
// END PRIVATE UPDATE NETWORK
