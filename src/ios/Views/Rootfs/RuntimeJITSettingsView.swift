import SwiftUI
import UIKit

/// Host-side status for the iSH runtime JIT. TrollStore (or another external
/// debugger) supplies the debug flag; Minis never pretends that a local toggle
/// can grant that permission.
struct RuntimeJITSettingsSection: View {
    @State private var compiled = false
    @State private var active = false
    @State private var debugged = false
    @State private var notice = ""

    private var enabled: Bool { compiled && active && debugged }

    var body: some View {
        Section {
            Toggle("运行时 JIT", isOn: Binding(
                get: { enabled },
                set: { _ in }
            ))
            .disabled(true)

            HStack {
                Text("状态")
                Spacer()
                Text(statusText)
                    .foregroundColor(enabled ? .green : .secondary)
                    .multilineTextAlignment(.trailing)
            }

            if compiled {
                Button {
                    requestTrollStoreJIT()
                } label: {
                    Label("用 TrollStore 以 JIT 模式打开", systemImage: "bolt.circle")
                }
            }

            Button("刷新 JIT 状态") { refresh() }

            if !notice.isEmpty {
                Text(notice)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("JIT")
        } footer: {
            Text(footerText)
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private var statusText: String {
        if !compiled { return "当前构建未包含运行时 JIT" }
        if !debugged { return "未开启（请用 TrollStore 以 JIT 模式打开）" }
        return active ? "已开启（已连接调试器）" : "已连接调试器，等待 iSH 启动运行时 JIT"
    }

    private var footerText: String {
        if !compiled { return "此版本仅使用 AOJIT 预编译镜像。" }
        return "运行时 JIT 需要外部调试器先把 Minis 进程置于调试状态；没有调试状态时继续使用 AOJIT，不会伪造已开启。"
    }

    private func refresh() {
        compiled = ISHKernel.isRuntimeJITBuildEnabled()
        debugged = ISHKernel.isRuntimeJITProcessDebugged()
        active = ISHKernel.isRuntimeJITActive()
        guard compiled, debugged, !active else { return }
        // Runtime mapping is bounded but may allocate a 120 MiB virtual region;
        // never run that setup on SwiftUI's foreground transition thread.
        DispatchQueue.global(qos: .utility).async {
            _ = ISHKernel.refreshRuntimeJIT()
            let nowActive = ISHKernel.isRuntimeJITActive()
            let nowDebugged = ISHKernel.isRuntimeJITProcessDebugged()
            DispatchQueue.main.async {
                active = nowActive
                debugged = nowDebugged
            }
        }
    }

    private func requestTrollStoreJIT() {
        guard let bundleID = Bundle.main.bundleIdentifier,
              var components = URLComponents(string: "apple-magnifier://enable-jit") else {
            notice = "无法生成 TrollStore JIT 请求。"
            return
        }
        components.queryItems = [URLQueryItem(name: "bundle-id", value: bundleID)]
        guard let url = components.url else {
            notice = "无法生成 TrollStore JIT 请求。"
            return
        }
        UIApplication.shared.open(url) { accepted in
            if !accepted { notice = "未打开 TrollStore；请在 TrollStore 中选择“以 JIT 模式打开”。" }
        }
    }
}
