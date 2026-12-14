//
//  PluginDevView.swift
//  Minis
//
//  [T-plugin-dev] One place for tweak projects. The work happens in chat —
//  this screen only lists projects, their target and their last build, so a
//  half-finished tweak is never "lost". New projects are created from a single
//  effect description; the agent decides the target itself.
//

import Foundation
import SwiftUI
import UIKit

/// [T-host-access-master-switch] One gate for every jailbreak MCP command.
/// Default OFF does NOT mean "all MCP blocked": read-only calls (screenshots,
/// app lists, logs, file reads) still work, because that is what the agent
/// needs to inspect and explain. The switch only unlocks the calls that can
/// change the device — terminal commands, file writes, install/uninstall and
/// touch control. The per-command approval dialog sits on top of this; MCP
/// run_command may skip only that prompt when its separate opt-in is enabled.
enum HostAccessPermission {
    static let key = "permissions.hostAccess"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        if !on {
            UserDefaults.standard.set(false, forKey: commandExecutionAlwaysAllowKey)
        }
    }

    /// Per-command auto-approval is deliberately limited to MCP run_command.
    /// It never overrides the master host-access switch or other risky tools.
    static let commandExecutionAlwaysAllowKey = "permissions.mcpRunCommandAlwaysAllow"
    static let commandExecutionWarningAcknowledgedKey = "permissions.mcpRunCommandWarningAcknowledged"

    static var isCommandExecutionAlwaysAllowed: Bool {
        UserDefaults.standard.bool(forKey: commandExecutionAlwaysAllowKey)
    }

    static var hasAcknowledgedCommandExecutionWarning: Bool {
        UserDefaults.standard.bool(forKey: commandExecutionWarningAcknowledgedKey)
    }

    static func setCommandExecutionAlwaysAllowed(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: commandExecutionAlwaysAllowKey)
    }

    static func confirmCommandExecutionAlwaysAllowed() {
        guard isEnabled else { return }
        UserDefaults.standard.set(true, forKey: commandExecutionWarningAcknowledgedKey)
        UserDefaults.standard.set(true, forKey: commandExecutionAlwaysAllowKey)
    }

    static func shouldSkipCommandExecutionConfirmation(for command: String) -> Bool {
        isEnabled && isCommandExecutionAlwaysAllowed && hasAcknowledgedCommandExecutionWarning
            && MiniSightSignal.isMCPRunCommandOnly(command)
    }

    /// Dangerous tool names still require the host-access master switch.
    /// MCP run_command can skip its per-call prompt only via the separate opt-in;
    /// write_file and uninstall_app remain individually confirmed.
    static let dangerousTools = ["run_command", "write_file", "uninstall_app"]

    static func isDangerous(_ command: String) -> Bool {
        MiniSightSignal.requiresHostApproval(command)
    }

    /// Preserve the legacy single-reader shortcut; opt-in is a separate rule.
    /// Incomplete analysis never establishes that the outer execution is safe.
    static func needsApproval(for command: String) -> Bool {
        isDangerous(command) && !isReadOnlyShell(command)
    }

    /// Re-read settings after asynchronous approval/delay. Revoking an opt-in
    /// is not individual consent, and master OFF revokes either permission.
    static func permitsExecutionAfterApproval(for command: String, individuallyApproved: Bool) -> Bool {
        guard needsApproval(for: command) else { return true }
        return isEnabled && (individuallyApproved || shouldSkipCommandExecutionConfirmation(for: command))
    }

    /// Conservative syntax classification. Only a command made entirely of
    /// known readers skips the confirmation. Anything unknown still asks.
    static func isReadOnlyShell(_ raw: String) -> Bool {
        // Only classify the payload after the outer invocation is unambiguous.
        guard MiniSightSignal.isStandaloneMCPRunCommand(raw) else { return false }
        guard raw.contains("run_command"), !raw.contains("write_file"), !raw.contains("uninstall_app") else { return false }
        let pattern = #""command"\s*:\s*"((?:\\.|[^"\\])*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let range = Range(match.range(at: 1), in: raw) else { return false }
        let literal = "\"" + String(raw[range]) + "\""
        guard let data = literal.data(using: .utf8),
              let inner = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String else { return false }
        // The old reader shortcut must never infer effects of expansions,
        // heredocs or shell scripts. Explicit run_command opt-in is separate.
        guard MiniSightSignal.isSupportedMCPCommandChain(inner) else { return false }
        if inner.isEmpty || inner.contains("`") { return false }
        if inner.range(of: #"(?<![0-9&])>>?(?!\s*/dev/null)(?!&1)"#, options: .regularExpression) != nil { return false }
        // Split and quote by raw UTF-8 bytes. ";&#x0301;" is one Swift
        // Character but the shell still sees a separator, and "\r\n" is one
        // Character too. A CR is never needed for a read-only shortcut, so a
        // CRLF chain is refused here instead of being silently flattened.
        let bytes = Array(inner.utf8)
        if bytes.contains(0x0D) { return false }
        var scanBytes: [UInt8] = []
        var quote: UInt8?
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if let q = quote {
                scanBytes.append(b)
                if b == q { quote = nil }
            } else if b == 0x27 || b == 0x22 {
                quote = b
                scanBytes.append(b)
            } else if b == 0x26 && i + 1 < bytes.count && bytes[i + 1] == 0x26 {
                scanBytes.append(0x0A); i += 1
            } else if b == 0x7C {
                scanBytes.append(0x0A)
                if i + 1 < bytes.count && bytes[i + 1] == 0x7C { i += 1 }
            } else if b == 0x3B || b == 0x0A {
                scanBytes.append(0x0A)
            } else {
                scanBytes.append(b)
            }
            i += 1
        }
        let scan = String(decoding: scanBytes, as: UTF8.self)
        let readers: Set<String> = ["ls","find","grep","egrep","fgrep","rg","cat","head","tail","sed","awk",
            "cut","sort","uniq","wc","stat","file","readlink","realpath","printf","echo","pwd","whoami",
            "id","uname","date","ps","pgrep","du","df","md5sum","sha256sum","shasum","basename","dirname",
            "test","[","true","jq","plutil","otool","nm","strings","readelf","objdump","cd"]
        for rawLine in scan.split(separator: "\n") {
            var words = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            while let first = words.first, ["do","done","then","fi","else","{","}"].contains(first) { words.removeFirst() }
            if words.isEmpty { continue }
            if words[0] == "for" { return false }
            var command = (words.first! as NSString).lastPathComponent
            var args = Array(words.dropFirst())
            if command == "timeout" { command = args.first.map { ($0 as NSString).lastPathComponent } ?? ""; args = Array(args.dropFirst()) }
            if command == "env" { command = args.first.map { ($0 as NSString).lastPathComponent } ?? ""; args = Array(args.dropFirst()) }
            if command == "git" {
                let sub = args.first ?? ""
                guard ["status","diff","log","show","rev-parse","branch","ls-files","describe"].contains(sub) else { return false }
            } else if command == "defaults" {
                guard args.first == "read" else { return false }
            } else if command == "sed" {
                guard !args.contains("-i") else { return false }
            } else if command == "find" {
                guard !args.contains("-delete") && !args.contains("-exec") else { return false }
            } else if command.hasPrefix("$") || command.hasPrefix("{") || command.contains("=") {
                return false
            } else if !readers.contains(command) {
                return false
            }
        }
        return true
    }
}

enum PluginProjectStatus: String, Codable, CaseIterable, Hashable {
    case planning, analysis, coding, building, testing, done

    var label: String {
        switch self {
        case .planning: return "待开始"
        case .analysis: return "逆向分析"
        case .coding:   return "写源码"
        case .building: return "编译中"
        case .testing:  return "测试中"
        case .done:     return "已完成"
        }
    }

    var color: Color {
        switch self {
        case .planning: return .gray
        case .analysis: return .purple
        case .coding:   return .blue
        case .building: return .indigo
        case .testing:  return .orange
        case .done:     return .green
        }
    }
}

/// 逆向分析是插件项目中的一个阶段，不再单独占设置入口。
enum PluginAnalysisKind: String, Codable, CaseIterable, Hashable {
    case app, ipa, deb, dylib, macho, system

    var label: String {
        switch self {
        case .app:   return "已安装 App"
        case .ipa:   return "IPA"
        case .deb:   return "DEB 插件包"
        case .dylib: return "dylib / Mach-O"
        case .macho: return "裸 Mach-O"
        case .system:return "系统组件"
        }
    }
}

struct PluginProject: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var effect: String
    var target: String
    var status: PluginProjectStatus
    var createdAt = Date()
    var updatedAt = Date()

    // These fields are deliberately plain text: the actual analysis happens
    // in the conversation/MCP workflow, while the project keeps the handoff.
    var analysisKind: PluginAnalysisKind = .app
    var analysisMaterial: String = ""
    /// [Plugin-workbench] Ready-to-paste analyzer commands derived from the
    /// material above. Stored so the handoff prompt carries real commands
    /// instead of "请分析" prose.
    var analysisCommands: String = ""
    var analysisQuestion: String = ""
    var analysisResult: String = ""
    var artifact: String = ""
    var lastError: String = ""

    private enum CodingKeys: String, CodingKey {
        case id, name, effect, target, status, createdAt, updatedAt
        case analysisKind, analysisMaterial, analysisCommands, analysisQuestion, analysisResult
        case artifact, lastError
    }

    init(id: UUID = UUID(), name: String, effect: String, target: String,
         status: PluginProjectStatus, createdAt: Date = Date(), updatedAt: Date = Date(),
         analysisKind: PluginAnalysisKind = .app, analysisMaterial: String = "",
         analysisCommands: String = "", analysisQuestion: String = "", analysisResult: String = "",
         artifact: String = "", lastError: String = "") {
        self.id = id
        self.name = name
        self.effect = effect
        self.target = target
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.analysisKind = analysisKind
        self.analysisMaterial = analysisMaterial
        self.analysisCommands = analysisCommands
        self.analysisQuestion = analysisQuestion
        self.analysisResult = analysisResult
        self.artifact = artifact
        self.lastError = lastError
    }

    // Existing plugin-projects.json files predate the analysis fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "未命名"
        effect = try c.decodeIfPresent(String.self, forKey: .effect) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? "自动判断"
        status = try c.decodeIfPresent(PluginProjectStatus.self, forKey: .status) ?? .planning
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        analysisKind = try c.decodeIfPresent(PluginAnalysisKind.self, forKey: .analysisKind) ?? .app
        analysisMaterial = try c.decodeIfPresent(String.self, forKey: .analysisMaterial) ?? ""
        analysisCommands = try c.decodeIfPresent(String.self, forKey: .analysisCommands) ?? ""
        analysisQuestion = try c.decodeIfPresent(String.self, forKey: .analysisQuestion) ?? ""
        analysisResult = try c.decodeIfPresent(String.self, forKey: .analysisResult) ?? ""
        artifact = try c.decodeIfPresent(String.self, forKey: .artifact) ?? ""
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
    }
}

extension PluginProject {
    /// Analyzer commands for the handoff prompt. Paths are shell-quoted so a
    /// name with spaces survives; the tool root is the one installed on device.
    static func analyzerCommands(for material: String) -> String {
        let root = "/opt/twork-analyzer/0.9.1-rz-ghidra-0.9.0"
        let quoted = "\"" + material.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        return [
            "A=\(root)",
            "export LD_LIBRARY_PATH=\"$A/lib:$A/lib/rizin/plugins\"",
            "file \(quoted)",
            "\"$A/bin/rz-bin\" -I \(quoted)",
            "\"$A/bin/rz-bin\" -zz \(quoted) | head -80",
            "\"$A/bin/rizin\" -q -c 'aaa; afl' \(quoted) | head -120",
            "\"$A/bin/rizin\" -q -c 'aaa; s <函数地址>; pdg' \(quoted)"
        ].joined(separator: "\n") + "\n# DEB 先解包：dpkg-deb -x <deb> /tmp/x，再对 /tmp/x/**/Foo.dylib 跑上面的命令"
    }

    /// The single handoff used by chat, MCP and the future background runner.
    /// Keeping it on the project prevents the old standalone reverse-analysis
    /// prompt from drifting away from the plugin-development workflow.
    var workflowPrompt: String {
        var lines = [
            "继续做插件项目「\(name)」。",
            "目标：\(target)。",
            "效果：\(effect)。",
            "当前阶段：\(status.label)。",
            "请遵循 tweak-workflow：先本地分析和写源码，推送或安装前分别征得同意。"
        ]
        if !analysisMaterial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines += [
                "这是项目内的逆向分析阶段，不要把它当成独立工具：",
                "分析类型：\(analysisKind.label)。",
                "分析对象/资料：\(analysisMaterial)。"
            ]
            let cmds = analysisCommands.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? PluginProject.analyzerCommands(for: analysisMaterial)
                : analysisCommands
            lines.append("先用本机分析器取证，命令可直接跑（装好即用）：\n\(cmds)")
        }
        if !analysisQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("逆向问题：\(analysisQuestion)。")
        }
        if !analysisResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("已有分析结果（请在此基础上继续核对，不要丢失）：\n\(analysisResult)")
        }
        lines.append("请把分析结论直接用于 Hook 点、源码、静态检查和后续取证；不要另开一个孤立的逆向项目。")
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class PluginProjectStore: ObservableObject {
    static let shared = PluginProjectStore()

    @Published private(set) var projects: [PluginProject] = []

    private let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Minis", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("plugin-projects.json")
    }()

    private init() { load() }

    var activeCount: Int { projects.filter { $0.status != .done }.count }

    @discardableResult
    func add(effect: String, target: String, analysisKind: PluginAnalysisKind,
             analysisMaterial: String, analysisQuestion: String) -> PluginProject {
        let trimmed = effect.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PluginProject(name: "未命名", effect: "", target: "", status: .planning)
        }
        let firstLine = trimmed.split(separator: "\n").first.map(String.init) ?? trimmed
        let name = firstLine.count > 14 ? String(firstLine.prefix(14)) + "…" : firstLine
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let material = analysisMaterial.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = analysisQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = PluginProject(name: name, effect: trimmed,
                                    target: t.isEmpty ? "自动判断" : t,
                                    status: .planning,
                                    analysisKind: analysisKind,
                                    analysisMaterial: material,
                                    analysisQuestion: question)
        projects.insert(project, at: 0)
        save()
        return project
    }

    func update(_ project: PluginProject) {
        guard let idx = projects.firstIndex(where: { $0.id == project.id }) else { return }
        var copy = project
        copy.updatedAt = Date()
        projects[idx] = copy
        save()
    }

    func delete(_ project: PluginProject) {
        projects.removeAll { $0.id == project.id }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([PluginProject].self, from: data) else { return }
        projects = decoded
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(projects)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AppLogger(category: "PluginDev").error("[PluginDev] save failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - List

struct PluginDevView: View {
    @ObservedObject private var store = PluginProjectStore.shared

    private var active: [PluginProject] { store.projects.filter { $0.status != .done } }
    private var finished: [PluginProject] { store.projects.filter { $0.status == .done } }

    var body: some View {
        List {
            if !active.isEmpty {
                Section("进行中") {
                    ForEach(active) { project in
                        NavigationLink {
                            PluginProjectDetailView(project: project)
                        } label: {
                            row(project)
                        }
                    }
                }
            }

            if !finished.isEmpty {
                Section("已完成") {
                    ForEach(finished) { project in
                        NavigationLink {
                            PluginProjectDetailView(project: project)
                        } label: {
                            row(project)
                        }
                    }
                }
            }
        }
        .navigationTitle("插件开发")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ project: PluginProject) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(project.status.color)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.body)
                Text("\(project.target) · \(project.status.label)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Detail

struct PluginProjectDetailView: View {
    @State var project: PluginProject
    @ObservedObject private var store = PluginProjectStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var saved = false

    var body: some View {
        List {
            Section("效果") {
                Text(project.effect)
                    .font(.body)
            }
            Section("目标") {
                Text(project.target)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("资料类型", selection: Binding(
                    get: { project.analysisKind },
                    set: { project.analysisKind = $0; saveProject() }
                )) {
                    ForEach(PluginAnalysisKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                TextField("分析对象 / 文件路径 / Bundle ID", text: Binding(
                    get: { project.analysisMaterial },
                    set: { project.analysisMaterial = $0; saved = false }
                ))
                if !project.analysisMaterial.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("分析命令（本机分析器已安装，可直接跑）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(project.analysisCommands.isEmpty
                             ? PluginProject.analyzerCommands(for: project.analysisMaterial)
                             : project.analysisCommands)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                        HStack(spacing: 14) {
                            Button("生成 / 刷新命令") {
                                project.analysisCommands = PluginProject.analyzerCommands(for: project.analysisMaterial)
                                saveProject()
                            }
                            Button("复制命令") {
                                UIPasteboard.general.string = project.analysisCommands.isEmpty
                                    ? PluginProject.analyzerCommands(for: project.analysisMaterial)
                                    : project.analysisCommands
                                copied = true
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
                TextEditor(text: Binding(
                    get: { project.analysisQuestion },
                    set: { project.analysisQuestion = $0; saved = false }
                ))
                .frame(minHeight: 72)
                if !project.analysisResult.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("已有分析结果")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(project.analysisResult)
                            .font(.footnote)
                    }
                }
                Button {
                    project.status = .analysis
                    saveProject()
                    // Stage for the next draft's composer (one-shot); the
                    // pasteboard copy stays as a fallback only.
                    UIPasteboard.general.string = project.workflowPrompt
                    QuickActionRouter.shared.stageProjectHandoff(prompt: project.workflowPrompt, projectID: project.id)
                    copied = true
                    QuickActionRouter.shared.postNewChat()
                } label: {
                    Label("在当前对话开始 / 继续逆向分析",
                          systemImage: "magnifyingglass.circle.fill")
                }
            } header: {
                Text("逆向分析（项目内阶段）")
            } footer: {
                Text("逆向分析属于这个插件项目：分析 App、IPA、DEB 或 dylib 后，结论直接用于 Hook 点和源码，不再另开孤立的逆向工具页面。")
            }

            Section("流水线状态") {
                Picker("当前阶段", selection: Binding(
                    get: { project.status },
                    set: { project.status = $0; saveProject() }
                )) {
                    ForEach(PluginProjectStatus.allCases, id: \.self) { status in
                        Text(status.label).tag(status)
                    }
                }
                if !project.artifact.isEmpty {
                    TextField("产物", text: Binding(
                        get: { project.artifact },
                        set: { project.artifact = $0; saved = false }
                    ))
                }
                if !project.lastError.isEmpty {
                    Text(project.lastError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Button {
                    saveProject()
                } label: {
                    Label(saved ? "项目资料已保存" : "保存项目资料",
                          systemImage: saved ? "checkmark.circle.fill" : "externaldrive")
                }
            }

            Section {
                Button {
                    saveProject()
                    UIPasteboard.general.string = project.workflowPrompt
                    copied = true
                } label: {
                    Label(copied ? "已复制，去对话里粘贴" : "复制完整工作流指令",
                          systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                }
            } footer: {
                Text("对话负责实际分析、写源码和取证；这里保存项目阶段、分析对象和结果交接，避免换会话后丢失。")
            }
        }
        .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        store.delete(project)
                        dismiss()
                    } label: {
                        Label("删除项目", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onDisappear {
            store.update(project)
        }
    }

    private func saveProject() {
        let material = project.analysisMaterial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !material.isEmpty {
            project.analysisCommands = PluginProject.analyzerCommands(for: material)
        } else {
            project.analysisCommands = ""
        }
        store.update(project)
        saved = true
    }
}

// MARK: - New project

private struct NewPluginProjectSheet: View {
    let onCreate: (String, String, PluginAnalysisKind, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var effect = ""
    @State private var target = ""
    @State private var analysisKind: PluginAnalysisKind = .app
    @State private var analysisMaterial = ""
    @State private var analysisQuestion = ""

    var body: some View {
        NavigationView {
            Form {
                Section("你想要什么效果？") {
                    TextEditor(text: $effect)
                        .frame(minHeight: 110)
                }
                Section {
                    TextField("可留空，AI 自己判断", text: $target)
                } header: {
                    Text("指定目标（可选）")
                } footer: {
                    Text("比如 SpringBoard、控制中心，或某个 App 的名称。")
                }
                Section {
                    Picker("资料类型", selection: $analysisKind) {
                        ForEach(PluginAnalysisKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    TextField("App 名、Bundle ID、IPA/DEB/dylib 路径或链接", text: $analysisMaterial)
                    TextEditor(text: $analysisQuestion)
                        .frame(minHeight: 72)
                } header: {
                    Text("项目内逆向分析（可选）")
                } footer: {
                    Text("填了资料后，创建项目会把逆向分析作为第一阶段交给同一个插件项目，不再打开独立逆向页面。")
                }
            }
            .navigationTitle("新建插件项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建并开始") {
                        onCreate(effect, target, analysisKind, analysisMaterial, analysisQuestion)
                        dismiss()
                    }
                    .disabled(effect.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
