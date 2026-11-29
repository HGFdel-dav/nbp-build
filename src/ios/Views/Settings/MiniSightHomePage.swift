import Foundation
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// Settings overview mirroring the reference layout: pet header, identity,
/// AI, palette/costume/download, feel, size. Rhythm + permissions live one
/// level deeper. Every row edits MiniSightConfigStore only.
struct MiniSightHomeView: View {
    // [T-minisight-page-no-envobject] Read the shared store directly: the pages
    // are pushed from several hosts and an un-injected EnvironmentObject traps
    // at body evaluation (SIGTRAP in MiniSightPermissionsPage.body, 2026-11-06).
    @StateObject private var config = MiniSightConfigStore.shared
    @State private var petImage: UIImage?

    var body: some View {
        List {
            VStack(spacing: 8) {
                if let petImage {
                    // Fixed width too: an unconstrained scaledToFit keeps the
                    // 2304pt atlas ideal width and makes List reflow forever.
                    Image(uiImage: petImage).resizable().scaledToFit()
                        .frame(width: 128, height: 139)
                }
                Text(config.nickname.isEmpty ? "我的桌宠" : config.nickname)
                    .font(.title3.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            Section {
                Toggle("启用桌宠", isOn: $config.shown)
                Toggle("允许触摸互动", isOn: $config.interaction)
                Picker("单击手势", selection: $config.singleTap) {
                    ForEach(MiniSightGesture.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("双击手势", selection: $config.doubleTap) {
                    ForEach(MiniSightGesture.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("长按手势", selection: $config.longPress) {
                    ForEach(MiniSightGesture.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("样式", selection: $config.style) {
                    Text("桌宠").tag(1)
                    Text("胶囊").tag(0)
                }
                Picker("显示方式", selection: $config.mode) {
                    Text("仅调用时").tag(0)
                    Text("常驻").tag(1)
                }
                Picker("显示端", selection: $config.renderer) {
                    Text("越狱插件").tag(0)
                    Text("App 内").tag(1)
                }
                Picker("深浅色", selection: $config.darkMode) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
            } footer: {
                Text("在主屏幕和 App 内显示；锁屏临时暂停，解锁恢复；隐藏时不显示。双击默认语音输入。")
            }

            Section {
                NavigationLink("AI 连接（服务商 / 自定义链接）") { MiniSightAIPage() }
            } header: { Text("AI") }

            Section {
                NavigationLink("素材与服装") { MiniSightCostumePage() }
            } header: { Text("素材") } footer: {
                Text("未导入时可直接使用随包原创基础角色，不需要下载或另找素材。保留原有图片和 8×9 图集；GIF 按自己的帧时长播放，多动作素材可从动作文件夹导入。缺少专用姿态时使用原画面和轻柔受力反馈，不会凭空生成肢体动作。素材不绑定某个角色，也不覆盖旧文件。")
            }

            Section {
                Toggle("丰富日常动作", isOn: $config.dailyActionsEnabled)
                Toggle("自动键盘避让", isOn: $config.keyboardAvoidance)
                NavigationLink("巡游 · \(config.activity.title)") {
                    MiniSightActivityPage()
                }
                Toggle("增强拖动响应", isOn: $config.dragResponse)
                Toggle("动作音效", isOn: $config.petSound)
                Toggle("重力感应", isOn: $config.gravity)
                Toggle("摇晃触发失衡", isOn: $config.gravityShake)
                LabeledContent("倾斜强度 \(String(format: "%.1f", config.gravityStrength))") {
                    Slider(value: $config.gravityStrength, in: 0.4...1.6, step: 0.1)
                }
            } header: { Text("动作与手感") } footer: {
                Text("丰富日常动作与巡游分开控制：没有额外动作包也使用当前角色已有的观察、呼吸/眨眼、挥手基础姿态；关闭巡游不关闭这些日常姿态。8×9 图集继续使用原帧，不会换成单个 GIF。没有专用画面就不冒充伸懒腰、哈欠等肢体动作。动作音效只在互动和自主活动时响。")
            }

            Section {
                Toggle("自动显示在线歌词", isOn: $config.lyricsEnabled)
                Toggle("跟随真实节奏强弱", isOn: $config.musicMotion)
                if config.musicMotion {
                    Text(MiniSightRhythmLiveTransportCompiled()
                        ? "音乐接收已编译，仍需配套服务安装并加载；播放时此开关会请求系统输出混音分析，可能包含提示音。只接收可信节奏才摇摆、走跳；没有有效输入则保留日常，不用普通动作冒充合拍。"
                        : "实时节奏接收尚未启用，当前不能真实跟拍；播放音乐时仍保留普通活动。开启采音和安装服务需另行授权。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("音乐与歌词") } footer: {
                Text("开启歌词后，插件先将歌名、歌手和时长发给 LRCLIB。那里没有匹配的同步歌词时，才用歌名和歌手查 QQ 音乐（c.y.qq.com），选中同一版本后用歌曲编号取词。歌词查询不读取音乐账号、不录音。气泡只显示当前这一句；查不到或暂停时隐藏，聊天与审批优先。歌词与节奏开关互不依赖。音乐跟拍只接受可信的实时节奏强弱输入，不用定时摇摆伪装合拍；没有输入时保留普通活动。启用服务和音频读取需另行授权，本开关不会安装服务；配套服务已获准安装并加载后，开关开启且音乐在播时会请求本机系统输出分析，不读取麦克风、不外传音频，可能混入提示音。需插件配合，播放器或曲目未匹配时不会硬显示。")
            }

            Section {
                LabeledContent("角色大小 \(Int(config.petSize))") {
                    Slider(value: $config.petSize, in: 36...140, step: 2)
                }
                LabeledContent("底部额外间隙 \(Int(config.bottomGap))") {
                    Slider(value: $config.bottomGap, in: 0...40, step: 2)
                }
                Button("重置到安全位置") {
                    UserDefaults.standard.removeObject(forKey: "minisight.pet.x")
                    UserDefaults.standard.removeObject(forKey: "minisight.pet.y")
                    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                        CFNotificationName("com.openminis.minisight.position" as CFString), nil, nil, true)
                }
            } header: { Text("大小与位置") } footer: {
                Text("底部留白参考 10–40；数值越大离 Dock 越远，自动限制在安全区内。")
            }

            Section {
                NavigationLink("聊天、语音与录屏") { MiniSightDialoguePage() }
                Button("清除桌宠聊天记录", role: .destructive) {
                    MiniSightChatPanel.existing()?.clearConversation()
                }
            } header: { Text("聊天与录屏") }

            Section {
                if let error = config.lastError { Text(error).font(.caption).foregroundStyle(.red) }
            }
        }
        .navigationTitle("桌宠")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshPreview()
            config.reloadShownFromFile()
        }
        .onReceive(NotificationCenter.default.publisher(for: MiniSightAssetCatalog.didChange)) { _ in refreshPreview() }
        .onDisappear { config.persistAll() }
    }
    private func refreshPreview() {
        MiniSightAssetCatalog.io.async {
            // Also migrates a sheet that the old PNG-only detector stored as a
            // single image; that path publishes didChange, which re-enters here
            // and lands on a real pack preview.
            _ = try? MiniSightAssetCatalog.snapshot()
            let image = (try? MiniSightAssetCatalog.preview(at: MiniSightPetFile.url, variant: MiniSightAssetCatalog.currentVariant)) ?? MiniSightDefaultAssets.previewImage()
            DispatchQueue.main.async { petImage = image }
        }
    }
}

// MARK: - Simple pickers

struct MiniSightTintPage: View {
    // [T-minisight-page-no-envobject] Read the shared store directly: the pages
    // are pushed from several hosts and an un-injected EnvironmentObject traps
    // at body evaluation (SIGTRAP in MiniSightPermissionsPage.body, 2026-11-06).
    @StateObject private var config = MiniSightConfigStore.shared
    var body: some View {
        List {
            ForEach(MiniSightPetPalette.allCases, id: \.self) { item in
                Button { config.tint = item.rawValue } label: {
                    HStack {
                        Circle().fill(item == .natural ? Color.secondary.opacity(0.25) : item.color)
                            .frame(width: 22, height: 22)
                        Text(item.title)
                        Spacer()
                        if config.tint == item.rawValue { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
            }
        }
        .navigationTitle("配色")
    }
}

struct MiniSightCostumePage: View {
    var body: some View { MiniSightDownloadPage() }
}

struct MiniSightActivityPage: View {
    // [T-minisight-page-no-envobject] Read the shared store directly: the pages
    // are pushed from several hosts and an un-injected EnvironmentObject traps
    // at body evaluation (SIGTRAP in MiniSightPermissionsPage.body, 2026-11-06).
    @StateObject private var config = MiniSightConfigStore.shared
    var body: some View {
        List {
            LabeledContent("活动间隔 \(Int(config.activityInterval)) 秒") {
                Slider(value: $config.activityInterval, in: 3...20, step: 1)
            }
            ForEach(MiniSightActivity.allCases, id: \.self) { item in
                Button { config.activity = item } label: {
                    HStack { Text(item.title); Spacer(); if config.activity == item { Image(systemName: "checkmark") } }
                }
            }
        }
        .navigationTitle("自主活动")
    }
}

struct MiniSightDownloadPage: View {
    @StateObject private var config = MiniSightConfigStore.shared
    @State private var link = ""
    @State private var kind = MiniSightAssetCatalog.ImportKind.auto
    @State private var items: [MiniSightAssetCatalog.Item] = []
    @State private var currentID: String?
    @State private var canRestore = false
    @State private var notice = ""
    @State private var failed = false
    @State private var importing = false
    @State private var showWebsiteZip = false
    @State private var showFiles = false
    @State private var drawPet = false
    @State private var sketch = Array(repeating: 0, count: 256)
    @State private var ink = 1
    @State private var showActionFolder = false
    @State private var showPhotos = false
    @State private var operation: MiniSightAssetOperation?
    @State private var downloader: MiniSightAssetDownload?
    @State private var thumbs: [String: UIImage] = [:]
    @State private var websiteOutfits: [String: [MSWebsiteModel.OutfitChoice]] = [:]

    var body: some View {
        List {
            Section {
                Button("使用随包原创基础角色") {
                    perform({ try MiniSightAssetCatalog.activateDefault() }, onSuccess: { config.costume = MiniSightDefaultAssets.title })
                }.disabled(importing)
                Text("不需下载或动作包。仅点此按钮才切换；当前角色和元数据会先保留到上一次素材，可恢复。").font(.caption).foregroundStyle(.secondary)
            } header: { Text("无需导入即可使用") }
            Section {
                Picker("素材格式", selection: $kind) {
                    ForEach(MiniSightAssetCatalog.ImportKind.allCases) { Text($0.title).tag($0) }
                }.disabled(importing)
                if kind.wardrobe {
                    Text("仅单张正面居中角色；按画面比例贴披肩和表情，不识别骨骼。生成新素材，原文件不变。")
                        .font(.caption)
                    Button("自画像素角色") { drawPet = true }.disabled(importing)
                }
                TextField("素材直链（网站 ZIP 须为 HTTPS）", text: $link)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button("从链接添加") { importLink() }.disabled(importing || link.isEmpty)
                Group { Button("从 HTTPS 直链添加网站 ZIP") { importLink(website: true) }.disabled(importing || link.isEmpty)
                Button("选择已下载的网站 ZIP") { showWebsiteZip = true }.disabled(importing) }
                Button("从相册添加") { showPhotos = true }.disabled(importing)
                Button("从文件添加图片 / GIF") { showFiles = true }.disabled(importing)
                Button("从文件夹添加动作包 / 网站模型") { showActionFolder = true }.disabled(importing)
                if importing {
                    HStack { ProgressView(); Button("取消") {
                        if let op = operation { notice = op.cancel() ? "正在取消…" : "已进入原子提交，完成后可删除；尚未切换当前宠物。" }
                    }.disabled(operation == nil) }
                }
                if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(failed ? Color.red : Color.secondary) }
            } header: { Text("添加素材") } footer: {
                Text("原静态图和已知 8×9 图集导入不变。单个 GIF 保留帧时长并明确映射为 idle；相册可能转换 GIF，保留动画请优先用文件。JSON 包请选择根目录含 actions.json 的文件夹，资源仅用相对路径，role 须显式填写且至少含 idle（可选 music），不会按文件名猜动作。所有资源先复制、校验再添加，不覆盖原素材；添加后点列表才切换。网站 ZIP 支持 PetDFY-assets 和兼容静态角色子集，不运行网页脚本。仅已校验大肥鱼版本生成部件动作；未知角色只保留静态部件，不套人形骨架。不支持动态表情、弹簧及网格变形。长按添加其他套装会生成独立条目，不自动切换。视频/WebM、任意图集自动拆分和远程 JSON 包均不支持。")
            }
            Section {
                TextField("素材目录地址（可选记录）", text: $config.downloadSource)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("留作参考；单张素材仍用上方链接/相册/文件添加。").font(.caption).foregroundStyle(.secondary)
            } header: { Text("素材来源") }
            Section {
                if items.isEmpty { Text("尚未添加素材").foregroundStyle(.secondary) }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
                    ForEach(items) { item in
                        Button { activate(item) } label: {
                            VStack(spacing: 4) {
                                ZStack(alignment: .topTrailing) {
                                    if let image = thumbs[item.id] {
                                        Image(uiImage: image).resizable().scaledToFit()
                                    } else {
                                        Color.secondary.opacity(0.10)
                                    }
                                    if item.id == currentID {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.white, Color.accentColor)
                                    }
                                }
                                .frame(height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
                                Text(item.title).font(.caption2).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(importing || item.metadata == nil)
                        .contextMenu {
                            if let outfits = websiteOutfits[item.id], outfits.count > 1 {
                                Menu("原模型衣服 · 添加后点选切换") {
                                    ForEach(outfits) { outfit in
                                        Button(outfit.title) { addOutfit(item, outfitID: outfit.id) }
                                            .disabled(importing)
                                    }
                                }
                            }
                            Button(role: .destructive) { remove(item) } label: { Label("删除", systemImage: "trash") }
                                .disabled(importing)
                        }
                    }
                }
                if canRestore { Button("恢复上一次素材") { restore() }.disabled(importing) }
            } header: { Text("我的宠物 · 点一只直接切换") }
        }
        .navigationTitle("添加素材")
        .onAppear { reload() }
        .onDisappear { _ = operation?.cancel() }
        .sheet(isPresented: $showWebsiteZip) {
            MiniSightFilePicker(contentTypes: [.zip], asCopy: false, onCancel: { showWebsiteZip = false }) { url in
                showWebsiteZip = false
                let op = begin()
                MiniSightAssetCatalog.io.async {
                    do {
                        try op.check()
                        complete(.success(try MSWebsiteModel.importZipFile(url, operation: op)))
                    } catch { complete(.failure(error)) }
                }
            }
        }
        .sheet(isPresented: $showFiles) {
            MiniSightFilePicker(onCancel: { showFiles = false }) { file in showFiles = false; importFile(file) }
        }
        .sheet(isPresented: $drawPet) {
            VStack {
                Text("自画角色 · 16×16").font(.headline)
                Text("将脸画在上半部中央，肩部画在中线下方。")
                Canvas { context, size in
                    let cell = size.width / 16
                    for (i, color) in sketch.enumerated() where color != 0 {
                        let rect = CGRect(x: CGFloat(i%16)*cell, y: CGFloat(i/16)*cell, width: cell, height: cell)
                        context.fill(Path(rect), with: .color(Color(uiColor: Self.inks[color])))
                    }
                }.frame(width: 256,height: 256).background(Color.secondary.opacity(0.12))
                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        let p = value.location
                        guard p.x >= 0, p.y >= 0, p.x < 256, p.y < 256 else { return }
                        sketch[Int(p.y/16)*16+Int(p.x/16)] = ink
                    })
                Picker("画笔", selection: $ink) {
                    Text("擦除").tag(0); Text("栗色").tag(1); Text("奶油").tag(2); Text("黑色").tag(3)
                }.pickerStyle(.segmented)
                Button("添加动作版") {
                    let cells = sketch, selected = kind, op = begin()
                    drawPet = false
                    MiniSightAssetCatalog.io.async {
                        do {
                            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = false
                            let png = UIGraphicsImageRenderer(size: CGSize(width: 16,height: 16),format: fmt).pngData { ctx in
                                for (i,k) in cells.enumerated() where k != 0 {
                                    Self.inks[k].setFill(); ctx.fill(CGRect(x: i%16,y: i/16,width: 1,height: 1))
                                }
                            }
                            complete(.success(try MiniSightAssetCatalog.importData(png, kind: selected, title: "自画角色", operation: op)))
                        } catch { complete(.failure(error)) }
                    }
                }.disabled(!sketch.contains(where: { $0 != 0 }))
                Button("返回") { drawPet = false }
            }.padding()
        }
        .sheet(isPresented: $showActionFolder) {
            MiniSightFilePicker(contentTypes: [.folder], asCopy: false, onCancel: { showActionFolder = false }) { root in
                showActionFolder = false
                let op = begin()
                MiniSightAssetCatalog.io.async {
                    do { complete(.success(try MiniSightAssetCatalog.importActionDirectory(root, title: root.lastPathComponent, operation: op))) }
                    catch { complete(.failure(error)) }
                }
            }
        }
        .sheet(isPresented: $showPhotos) {
            MiniSightAssetPhotoPicker { provider in
                showPhotos = false
                guard let provider else { return }
                let op = begin()
                let selectedKind = kind
                let type = provider.hasItemConformingToTypeIdentifier(UTType.gif.identifier) ? UTType.gif.identifier :
                    (provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier)
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                    guard let url else { complete(.failure(error ?? MiniSightAssetCatalog.Failure.unreadable)); return }
                    // Provider URLs expire at callback return: stage bytes here,
                    // on its background callback, not a later main-queue job.
                    do {
                        let staged = try MiniSightAssetCatalog.stage(file: url, operation: op)
                        process(staged, kind: selectedKind, operation: op)
                    } catch { complete(.failure(error)) }
                }
            }
        }
    }
    private static let inks: [UIColor] = [.clear, .brown, UIColor(red: 1, green: 0.88, blue: 0.69, alpha: 1), .black]
    private func begin() -> MiniSightAssetOperation {
        let op = MiniSightAssetOperation()
        operation = op; importing = true; failed = false; notice = "正在读取素材…"
        MSDiagEvent("assets", "request", "pending", ["source": "settings"])
        return op
    }
    private func importFile(_ url: URL) {
        let op = begin(), selectedKind = kind
        MiniSightAssetCatalog.io.async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let staged = try MiniSightAssetCatalog.stage(file: url, operation: op)
                process(staged, kind: selectedKind, operation: op)
            } catch { complete(.failure(error)) }
        }
    }
    private func importLink(website: Bool = false) {
        do {
            let url = try MiniSightAssetCatalog.inputURL(link)
            guard !website || url.scheme?.lowercased() == "https" else { throw MiniSightAssetCatalog.Failure.invalidURL }
            let op = begin(), selectedKind = kind
            let download = MiniSightAssetDownload(operation: op, website: website, progress: { count, expected in
                DispatchQueue.main.async { notice = expected > 0 ? "下载中 \(count * 100 / max(Int(expected), 1))%" : "下载中 \(count / 1024) KB" }
            }, completion: { result in
                MiniSightAssetCatalog.io.async {
                    do {
                        let data = try result.get()
                        let item = website ? try MSWebsiteModel.importZip(data, operation: op) : try MiniSightAssetCatalog.importData(data, kind: selectedKind, title: "链接素材", operation: op)
                        complete(.success(item))
                    } catch { complete(.failure(error)) }
                }
            })
            downloader = download; download.start(url)
        } catch { failed = true; notice = error.localizedDescription }
    }
    private func process(_ staged: URL, kind: MiniSightAssetCatalog.ImportKind, operation: MiniSightAssetOperation) {
        MiniSightAssetCatalog.io.async {
            do { complete(.success(try MiniSightAssetCatalog.importFile(staged, kind: kind, title: "本地素材", operation: operation))) }
            catch { complete(.failure(error)) }
        }
    }
    private func complete(_ result: Result<MiniSightAssetCatalog.Item, Error>) {
        DispatchQueue.main.async {
            importing = false; operation = nil; downloader = nil
            switch result {
            case .success: failed = false; notice = "已添加，点击列表中的素材切换。"; reload()
            case .failure(let error): failed = true; notice = error.localizedDescription
            }
            MSDiagEvent("assets", "finish", failed ? "failed" : "ok", ["source": "settings"])
        }
    }
    private func reload() {
        MiniSightAssetCatalog.io.async {
            do {
                let snapshot = try MiniSightAssetCatalog.snapshot()
                var images: [String: UIImage] = [:]
                var outfits: [String: [MSWebsiteModel.OutfitChoice]] = [:]
                for item in snapshot.items {
                    if let choices = try? MSWebsiteModel.outfits(in: item) { outfits[item.id] = choices }
                    if let image = try? MiniSightAssetCatalog.preview(at: MiniSightAssetCatalog.dir.appendingPathComponent(item.name), variant: item.variant) {
                        images[item.id] = image
                    }
                }
                DispatchQueue.main.async { items = snapshot.items; thumbs = images; websiteOutfits = outfits; currentID = snapshot.currentID; canRestore = snapshot.canRestore }
            } catch { DispatchQueue.main.async { failed = true; notice = error.localizedDescription } }
        }
    }
    private func addOutfit(_ item: MiniSightAssetCatalog.Item, outfitID: String) {
        guard !importing else { return }
        let op = begin()
        MSDiagEvent("assets", "start", "ok", ["source": "settings", "reason": "website_outfit"])
        MiniSightAssetCatalog.io.async {
            do { complete(.success(try MSWebsiteModel.importOutfit(item, outfitID: outfitID, operation: op))) }
            catch { complete(.failure(error)) }
        }
    }
    private func activate(_ item: MiniSightAssetCatalog.Item) {
        perform({ try MiniSightAssetCatalog.activate(item) }, onSuccess: { config.costume = item.title })
    }
    private func remove(_ item: MiniSightAssetCatalog.Item) {
        // Removing a catalog entry does not change the active appearance/name.
        perform({ try MiniSightAssetCatalog.delete(item) })
    }
    private func restore() {
        perform({ try MiniSightAssetCatalog.restorePrevious() }, onSuccess: { config.costume = "" })
    }
    private func perform(_ work: @escaping () throws -> Void, onSuccess: @escaping () -> Void = {}) {
        importing = true
        MiniSightAssetCatalog.io.async {
            do {
                try work()
                DispatchQueue.main.async {
                    onSuccess()
                    importing = false; failed = false; notice = "素材已更新。"
                    reload() // Catalog publishes only after successful commit.
                }
            } catch { DispatchQueue.main.async { importing = false; failed = true; notice = error.localizedDescription } }
        }
    }
}

struct MiniSightFilePicker: UIViewControllerRepresentable {
    var contentTypes: [UTType] = [.image]
    var asCopy = true
    var onCancel: () -> Void = {}
    let onPick: (URL) -> Void
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick, onCancel: onCancel) }
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void
        init(_ onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick; self.onCancel = onCancel
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) } else { onCancel() }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onCancel() }
    }
}
struct MiniSightAssetPhotoPicker: UIViewControllerRepresentable {
    let picked: (NSItemProvider?) -> Void
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared()); config.filter = .images; config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config); picker.delegate = context.coordinator; return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(picked) }
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let picked: (NSItemProvider?) -> Void
        init(_ picked: @escaping (NSItemProvider?) -> Void) { self.picked = picked }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) { picked(results.first?.itemProvider) }
    }
}
