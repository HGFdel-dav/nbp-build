import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ImportPreviewData: Identifiable {
    let id = UUID()
    let rows: [EnvVarImport.ParsedEntry]
    let existing: [String: String]
    let entryIDs: [String: [String]]
}

struct EnvVarExportSheet: View {
    let entries: [EnvVarEntry]
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = EnvVarStore.shared
    @State private var mode: EnvVarExport.ExportMode = .default
    @State private var pending: Destination?
    @State private var document: EnvVarExportDocument?
    @State private var showingSavePanel = false
    @State private var message: String?
    private enum Destination { case file, clipboard }

    private var keyed: [EnvVarEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.key).inserted }
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Picker(AppLocalized("Format"), selection: $mode) {
                        Text(AppLocalized("Template — no values")).tag(EnvVarExport.ExportMode.template)
                        Text(AppLocalized("Base64 (default)")).tag(EnvVarExport.ExportMode.base64)
                        Text(AppLocalized("Plain text")).tag(EnvVarExport.ExportMode.plain)
                    }.pickerStyle(.inline)
                } footer: {
                    Text(mode == .template ? AppLocalized("Only names and notes are exported; secret values stay on this device.") : AppLocalized("Values are exportable secrets. Base64 is encoding, not encryption; protect the exported file."))
                }
                Section {
                    Text(AppLocalizedFormat("%lld variables", keyed.count))
                    Button { request(.file) } label: { Label(AppLocalized("Save to File…"), systemImage: "doc") }
                    Button { request(.clipboard) } label: { Label(AppLocalized("Copy to Clipboard"), systemImage: "doc.on.doc") }
                } footer: {
                    Text(AppLocalized("Clipboard copy is local to this device and clears after 2 minutes."))
                }
            }
            .navigationTitle(AppLocalized("Export Variables"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppLocalized("Done")) { dismiss() } } }
            .alert(AppLocalized("Export Usable Secrets?"), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button(AppLocalized("Cancel"), role: .cancel) { pending = nil }
                Button(AppLocalized("Export")) { let dest = pending; pending = nil; if let dest { perform(dest) } }
            } message: {
                Text(AppLocalizedFormat("%lld usable values may be exported. Base64 is not encryption.", keyed.count))
            }
            .alert(AppLocalized("Export Variables"), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
            .fileExporter(isPresented: $showingSavePanel, document: document, contentType: .plainText,
                          defaultFilename: EnvVarExport.fileName(mode: mode)) { result in
                document = nil
                switch result {
                case .success: message = AppLocalized("Variables exported.")
                case .failure(let error): message = error.localizedDescription
                }
            }
        }
        .navigationViewStyle(.stack)
        .onChange(of: showingSavePanel) { presented in
            // iOS 14/15 fileExporter does not call completion on Cancel.
            // Drop our document reference on every presentation ending too.
            if !presented { document = nil }
        }
        .onChange(of: mode) { _ in
            if !showingSavePanel { document = nil }
        }
        .onDisappear {
            pending = nil
            document = nil
        }
    }

    private func request(_ destination: Destination) {
        document = nil
        if mode.carriesValues { pending = destination } else { perform(destination) }
    }

    private func perform(_ destination: Destination) {
        let snapshot: EnvVarStore.TransferSnapshot?
        do {
            if mode.carriesValues { snapshot = try store.transferSnapshot(keys: Set(keyed.map(\.key))) }
            else { snapshot = nil }
            if let snapshot {
                for entry in keyed {
                    guard snapshot.entryIDs[entry.key]?.contains(entry.id) == true,
                          snapshot.values[entry.key] != nil else { throw EnvVarStore.TransferError.stale }
                }
            }
        } catch {
            message = AppLocalized("Could not safely read the variables. Nothing was exported.")
            return
        }
        let values = keyed.map { entry in
            EnvVarExport.Entry(key: entry.key,
                value: snapshot?.values[entry.key] ?? "",
                note: entry.note)
        }
        let text = EnvVarExport.render(values, mode: mode)
        switch destination {
        case .file:
            document = EnvVarExportDocument(text: text)
            showingSavePanel = true
        case .clipboard:
            EnvVarExportClipboard.copy(text)
            message = AppLocalized("Copied. The local clipboard clears after 2 minutes.")
        }
    }
}

private struct EnvVarExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    static var writableContentTypes: [UTType] { [.plainText] }
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}

enum EnvVarExportClipboard {
    static let lifetime: TimeInterval = 120
    static func copy(_ text: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(lifetime)])
        let stamp = UIPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) {
            if UIPasteboard.general.changeCount == stamp { UIPasteboard.general.items = [] }
        }
    }
}
