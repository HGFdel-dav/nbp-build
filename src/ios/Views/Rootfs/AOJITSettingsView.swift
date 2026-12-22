import SwiftUI
import Foundation

private struct AOJITModuleRuntimeRow: Identifiable {
    let path: String
    let blocks: UInt64
    let hits: UInt64
    let moved: UInt64
    var id: String { path }
    var percentage: Int? { blocks == 0 ? nil : Int((Double(hits) * 100.0 / Double(blocks)).rounded()) }
}

/// Parses only the stable, privacy-safe fields emitted by the pinned engine's
/// `/proc/ish/jit` report. A hit confirms that the current module matched an
/// image for at least one translated block; zero-hit with blocks is reported as
/// a mismatch, not as a guessed package-version comparison.
private struct AOJITRuntimeReport {
    let mode: String?
    let aotEnabled: Bool?
    let inUse: Int?
    let rejected: Int?
    let acceptedImages: [String]
    let rejectedImages: [String]
    let notLoadedImages: [String]
    let modules: [AOJITModuleRuntimeRow]

    static func parse(_ text: String) -> AOJITRuntimeReport {
        let lines = text.components(separatedBy: .newlines)
        var mode: String?
        var aotEnabled: Bool?
        var inUse: Int?
        var rejected: Int?
        var accepted: [String] = []
        var rejectedPaths: [String] = []
        var notLoaded: [String] = []
        var modules: [AOJITModuleRuntimeRow] = []
        let modulePattern = try? NSRegularExpression(
            pattern: "^\\s+(/\\S+)\\s+(\\d+)\\s+/\\s+(\\d+)\\s+/\\s+(\\d+)")
        let imagePattern = try? NSRegularExpression(pattern: "images: (\\d+) in use, (\\d+) rejected")

        for line in lines {
            if line.hasPrefix("mode: ") { mode = String(line.dropFirst("mode: ".count)) }
            if line.hasPrefix("AOT: ") {
                aotEnabled = line.hasPrefix("AOT: on")
            }
            if let match = imagePattern?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let a = Range(match.range(at: 1), in: line), let b = Range(match.range(at: 2), in: line) {
                inUse = Int(line[a]); rejected = Int(line[b])
            }
            if line.hasPrefix("  ok        ") {
                let imagePath = line.dropFirst("  ok        ".count).split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
                if !imagePath.isEmpty { accepted.append(imagePath) }
            } else if line.hasPrefix("  rejected  ") {
                rejectedPaths.append(String(line.dropFirst("  rejected  ".count).split(separator: " ", maxSplits: 1).first ?? ""))
            } else if line.hasPrefix("  "), line.contains(" not loaded by any process yet") {
                let path = line.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: " not loaded by any process yet", with: "")
                notLoaded.append(path)
            }
            if let match = modulePattern?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let pathRange = Range(match.range(at: 1), in: line),
               let blocksRange = Range(match.range(at: 2), in: line),
               let hitsRange = Range(match.range(at: 3), in: line),
               let movedRange = Range(match.range(at: 4), in: line),
               let blocks = UInt64(line[blocksRange]), let hits = UInt64(line[hitsRange]),
               let moved = UInt64(line[movedRange]) {
                modules.append(AOJITModuleRuntimeRow(path: String(line[pathRange]), blocks: blocks, hits: hits, moved: moved))
            }
        }
        return AOJITRuntimeReport(mode: mode, aotEnabled: aotEnabled, inUse: inUse, rejected: rejected,
            acceptedImages: accepted, rejectedImages: rejectedPaths, notLoadedImages: notLoaded, modules: modules)
    }
}

struct AOJITSettingsSection: View {
    @State private var enabled = ISHKernel.isAOJITEnabled()
    @State private var report = "Open the terminal, then refresh runtime status."

    private var parsed: AOJITRuntimeReport { AOJITRuntimeReport.parse(report) }

    var body: some View {
        Section {
            Toggle("AOJIT 优化", isOn: $enabled)
                .onChange(of: enabled) { value in
                    ISHKernel.setAOJITEnabled(value)
                    refreshStatus()
                }

            Button("刷新 AOJIT 运行状态") { refreshStatus() }

            if let mode = parsed.mode {
                Text("当前模式：\(mode)").font(.footnote)
            }
            if let inUse = parsed.inUse, let rejected = parsed.rejected {
                Text("镜像：\(inUse) 个已接受 · \(rejected) 个已拒绝")
                    .font(.footnote)
                if rejected > 0 {
                    ForEach(parsed.rejectedImages, id: \.self) { path in
                        Label("拒绝：\(URL(fileURLWithPath: path).lastPathComponent)", systemImage: "xmark.circle")
                            .font(.caption).foregroundColor(.red)
                    }
                }
            }

            if !parsed.modules.isEmpty {
                Text("本会话已用到的模块").font(.subheadline).bold()
                ForEach(parsed.modules) { module in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(URL(fileURLWithPath: module.path).lastPathComponent)
                                .font(.system(.caption, design: .monospaced)).lineLimit(1)
                            Spacer()
                            if let percent = module.percentage {
                                Text("\(percent)% AOT 命中").font(.caption).bold()
                                    .foregroundColor(module.hits > 0 ? .green : .orange)
                            } else {
                                Text("尚未运行").font(.caption).foregroundColor(.secondary)
                            }
                        }
                        Text("路径：\\(module.path)").font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.secondary).lineLimit(1)
                        if module.blocks > 0 && module.hits == 0 {
                            Text("模块有运行，但没有命中对应的预编译加速代码。")
                                .font(.caption2).foregroundColor(.orange)
                        } else if module.blocks > 0 {
                            Text("\(module.hits) 次 AOT 命中 / \(module.blocks) 次查询 · \(module.moved) 次重定位")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if !parsed.notLoadedImages.isEmpty {
                DisclosureGroup("已接受但尚未使用的镜像（\(parsed.notLoadedImages.count)）") {
                    ForEach(parsed.notLoadedImages, id: \.self) { path in
                        Text(URL(fileURLWithPath: path).lastPathComponent)
                            .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                    }
                }
            }
            DisclosureGroup("查看原始运行报告") {
                Text(report).font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        } header: {
            Text("AOJIT")
        } footer: {
            Text("使用预先生成的 AOJIT 镜像；运行时不会生成可执行代码。命中比例只表示本会话中已观察到的代码块命中情况，不代表完整性能测试，也不保证覆盖模块全部代码。")
        }
        .onAppear(perform: refreshStatus)
    }

    private func refreshStatus() {
        report = ISHKernel.aojitStatusReport()
    }
}
