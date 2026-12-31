import SwiftUI
import UIKit

struct EnvironmentVariablesView: View {
    @StateObject private var store = EnvVarStore.shared
    @StateObject private var privacy = EnvVarPrivacyStore.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @State private var searchText = ""
    @State private var showingAddSheet = false
    @State private var editingEntry: EnvVarEntry?
    @State private var revealedKeys: Set<String> = []
    @State private var copiedId: String?
    @State private var prefillKey = ""
    @State private var prefillValue = ""
    @State private var prefillNote = ""
    @State private var deepLinkValue: String?
    @State private var highlightEnabledFor: String?
    @State private var showingImportSource = false
    @State private var showingImportFile = false
    @State private var showingExport = false
    @State private var importPreview: ImportPreviewData?
    @State private var importMessage: String?

    private var filteredEntries: [EnvVarEntry] {
        if searchText.isEmpty {
            return store.entries
        }
        return store.entries.filter { $0.key.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            Section {
                Toggle("Privacy Mode", isOn: $privacy.enabled)
            } footer: {
                Text("When enabled, any environment variable value that appears in shell-execute output is replaced with a masked form (e.g. `sk-1********ajhks`) before reaching the model. Values shorter than 8 characters become all `*`. The user-visible output in chat is unchanged.")
                Text("Disable a variable to keep its value without injecting it into new shells on this device. Existing processes are unchanged. This does not disable credentials already saved in providers or MCP servers.")
            }

            if store.entries.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No Environment Variables")
                            .font(.headline)
                        Text("Add variables like API keys or tokens that will be available in the shell environment.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            } else {
                ForEach(filteredEntries) { entry in
                    envVarRow(entry)
                }
                .onDelete(perform: deleteEntries)
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "Filter by name")
        .navigationTitle("Environment Variables")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { importMessage = nil; showingImportSource = true } label: {
                        Label(AppLocalized("Import"), systemImage: "square.and.arrow.down")
                    }
                    Button { showingExport = true } label: {
                        Label(AppLocalized("Export"), systemImage: "square.and.arrow.up")
                    }.disabled(store.entries.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .confirmationDialog(AppLocalized("Import Environment Variables"), isPresented: $showingImportSource, titleVisibility: .visible) {
            Button(AppLocalized("Paste from Clipboard")) {
                startImport(text: UIPasteboard.general.string ?? "", fileName: nil)
            }
            Button(AppLocalized("Choose .env or JSON File…")) { showingImportFile = true }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        }
        .fileImporter(isPresented: $showingImportFile, allowedContentTypes: [.json, .plainText, .data]) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey])
                    if let size = values.fileSize, size > EnvVarImport.maxBytes {
                        importMessage = Self.importError(.tooLarge)
                    } else {
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        let data = try handle.read(upToCount: EnvVarImport.maxBytes + 1) ?? Data()
                        startImport(data: data, fileName: url.lastPathComponent)
                    }
                } catch { importMessage = AppLocalized("Could not read the selected file.") }
            case .failure(let error): importMessage = error.localizedDescription
            }
        }
        .sheet(item: $importPreview) { preview in
            EnvVarImportPreview(rows: preview.rows, existing: preview.existing, entryIDs: preview.entryIDs) { results in
                importMessage = Self.importSummary(results)
            }
        }
        .sheet(isPresented: $showingExport) { EnvVarExportSheet(entries: store.entries) }
        .alert(AppLocalized("Environment Variable Import"), isPresented: Binding(
            get: { importMessage != nil }, set: { if !$0 { importMessage = nil } }
        )) { Button("OK") { importMessage = nil } } message: { Text(importMessage ?? "") }
        .sheet(isPresented: $showingAddSheet) {
            EnvVarFormSheet(mode: .add, initialKey: prefillKey, initialValue: prefillValue, initialNote: prefillNote) { key, value, note, _ in
                store.add(key: key, value: value, note: note)
            }
            .onDisappear {
                prefillKey = ""
                prefillValue = ""
                prefillNote = ""
            }
        }
        .onAppear {
            if let pending = deepLink.pendingEnvVarCreate {
                let normalizedKey = pending.key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                deepLink.pendingEnvVarCreate = nil
                if let existing = store.entries.first(where: { $0.key == normalizedKey }) {
                    // Do not write into an existing variable from a shortcut
                    // deep link. Show its current value and activation switch;
                    // the user chooses whether to save and whether to enable it.
                    deepLinkValue = pending.value.isEmpty ? nil : pending.value
                    highlightEnabledFor = store.isEnabled(id: existing.id) ? nil : existing.id
                    editingEntry = existing
                } else {
                    prefillKey = pending.key
                    prefillValue = pending.value
                    prefillNote = pending.note
                    showingAddSheet = true
                }
            }
        }
        .sheet(item: $editingEntry) { entry in
            EnvVarFormSheet(
                mode: .edit,
                initialKey: entry.key,
                initialValue: deepLinkValue ?? store.value(forKey: entry.key) ?? "",
                initialNote: entry.note,
                initialEnabled: store.isEnabled(id: entry.id),
                highlightEnabled: highlightEnabledFor == entry.id,
                onSave: { key, value, note, enabled in
                    store.update(id: entry.id, key: key, value: value, note: note)
                    if let enabled { store.setEnabled(id: entry.id, enabled: enabled) }
                },
                onDelete: {
                    store.delete(id: entry.id)
                }
            )
            .onDisappear {
                deepLinkValue = nil
                highlightEnabledFor = nil
            }
        }
    }

    private func startImport(text: String, fileName: String?) {
        startImport(data: Data(text.utf8), fileName: fileName)
    }

    private func startImport(data: Data, fileName: String?) {
        guard !store.waitingForProtectedData else {
            importMessage = AppLocalized("Environment variables are not available until the device has been unlocked.")
            return
        }
        do {
            let firstPass = try EnvVarImport.parse(data, fileName: fileName)
            let keys = Set(firstPass.map(\.key))
            let snapshot = try store.transferSnapshot(keys: keys)
            var rows = try EnvVarImport.parse(data, fileName: fileName, existing: snapshot.values)
            // Keep 426's value policy: do not silently strip Unicode/control
            // characters or accept the official-only shortcut-key exception.
            for i in rows.indices where !rows[i].value.isEmpty {
                if rows[i].status == .new || rows[i].status == .conflict || rows[i].status == .identical {
                    if EnvVarStore.importStoredForm(rows[i].value) != rows[i].value { rows[i].status = .sanitized }
                }
            }
            guard !rows.isEmpty else {
                importMessage = AppLocalized("No variables found. Use one KEY=VALUE per line, or a JSON object.")
                return
            }
            importPreview = ImportPreviewData(rows: rows, existing: snapshot.values, entryIDs: snapshot.entryIDs)
        } catch let error as EnvVarImport.FileError {
            importMessage = Self.importError(error)
        } catch {
            importMessage = AppLocalized("Could not safely read the existing variables. Unlock the device and review the import again.")
        }
    }

    private static func importError(_ error: EnvVarImport.FileError) -> String {
        switch error {
        case .tooLarge: return AppLocalized("The file is larger than 1 MB.")
        case .tooManyEntries: return AppLocalized("The file has more than 500 variables.")
        case .notText: return AppLocalized("The file is not UTF-8 text.")
        case .invalidJSON: return AppLocalized("The JSON could not be read.")
        case .topLevelNotObject: return AppLocalized("The JSON must be an object of names and values.")
        }
    }

    private static func importSummary(_ results: [EnvVarStore.ImportResult]) -> String {
        let added = results.filter { $0.outcome == .added }.count
        let overwritten = results.filter { $0.outcome == .overwritten }.count
        let skipped = results.filter { $0.outcome == .skipped }.count
        let failed = results.compactMap { result -> String? in
            if case .failed(let reason) = result.outcome { return "\(result.key): \(reason)" }
            return nil
        }
        var message = AppLocalizedFormat("Added %lld, overwritten %lld, skipped %lld.", added, overwritten, skipped)
        if !failed.isEmpty { message += "\n" + failed.joined(separator: "\n") }
        return message
    }

    @ViewBuilder
    private func envVarRow(_ entry: EnvVarEntry) -> some View {
        let isRevealed = revealedKeys.contains(entry.id)
        let currentValue = store.value(forKey: entry.key) ?? ""

        VStack(alignment: .leading, spacing: 8) {
            envVarSummary(entry, isRevealed: isRevealed, currentValue: currentValue)
            Toggle("Enabled", isOn: Binding(
                get: { store.isEnabled(id: entry.id) },
                set: { store.setEnabled(id: entry.id, enabled: $0) }
            ))
            .accessibilityLabel(Text(entry.key + ": " + AppLocalized("Enabled")))
        }
    }

    @ViewBuilder
    private func envVarSummary(_ entry: EnvVarEntry, isRevealed: Bool, currentValue: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.key)
                    .font(.system(.body, design: .monospaced))
                Text(isRevealed ? currentValue : String(repeating: "\u{2022}", count: min(currentValue.count, 20)))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                if !entry.note.isEmpty {
                    Text(entry.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                Button {
                    if isRevealed {
                        revealedKeys.remove(entry.id)
                    } else {
                        revealedKeys.insert(entry.id)
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = "\(entry.key)=\(currentValue)"
                    withAnimation { copiedId = entry.id }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation { if copiedId == entry.id { copiedId = nil } }
                    }
                } label: {
                    Image(systemName: copiedId == entry.id ? "checkmark" : "doc.on.clipboard")
                        .font(.system(size: 13))
                        .foregroundStyle(copiedId == entry.id ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            editingEntry = entry
        }
    }

    private func deleteEntries(at offsets: IndexSet) {
        let entriesToDelete = offsets.map { filteredEntries[$0] }
        for entry in entriesToDelete {
            store.delete(id: entry.id)
        }
    }
}

// MARK: - Form Sheet

private struct EnvVarFormSheet: View {
    enum Mode { case add, edit }

    let mode: Mode
    var initialKey: String = ""
    var initialValue: String = ""
    var initialNote: String = ""
    /// nil for a new variable. Existing deep links expose the current state
    /// instead of silently enabling or overwriting the variable.
    var initialEnabled: Bool? = nil
    var highlightEnabled: Bool = false
    let onSave: (String, String, String, Bool?) -> Void
    var onDelete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var value = ""
    @State private var note = ""
    @State private var enabled = true
    @State private var showingDeleteConfirm = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case key, value, note }

    private var isValid: Bool {
        EnvVarStore.isValidKey(key)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("NAME", text: Binding(
                        get: { key },
                        set: { key = $0.uppercased() }
                    ))
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .key)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .value }
                } header: {
                    Text("Name")
                } footer: {
                    if !key.isEmpty && !isValid {
                        Text("Must start with a letter and contain only letters, digits, and underscores.")
                            .foregroundStyle(.red)
                    }
                }

                Section("Value") {
                    TextField("Value", text: $value)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .value)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .note }
                }

                Section("Note") {
                    ZStack(alignment: .topLeading) {
                        if note.isEmpty {
                            Text("Describe what this variable is for (optional)")
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $note)
                            .frame(minHeight: 80)
                            .focused($focusedField, equals: .note)
                    }
                }

                if mode == .edit, let initialEnabled {
                    Section {
                        Toggle(AppLocalized("Enabled"), isOn: $enabled)
                            .listRowBackground(highlightEnabled && !enabled ? Color.orange.opacity(0.18) : nil)
                    }
                }

                if mode == .edit, onDelete != nil {
                    Section {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Label {
                                Text("Delete Variable")
                            } icon: {
                                Image(systemName: "trash.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.white)
                                    .frame(width: 21, height: 21)
                                    .background(.red, in: Circle())
                            }
                        }
                    }
                }
            }
            .navigationTitle(mode == .add ? "Add Variable" : "Edit Variable")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .add ? "Add" : "Save") {
                        onSave(key, value, note.trimmingCharacters(in: .whitespacesAndNewlines), initialEnabled == nil ? nil : enabled)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        .alert(
            AppLocalized("Delete this variable?"),
            isPresented: $showingDeleteConfirm
        ) {
            Button(AppLocalized("Delete"), role: .destructive) {
                onDelete?()
                dismiss()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        }
        .onAppear {
            key = initialKey
            value = initialValue
            note = initialNote
            enabled = initialEnabled ?? true
        }
        // Use .task instead of onAppear+DispatchQueue: the wait is cancellable
        // (sheet dismissed mid-animation cancels cleanly) and we can resign any
        // existing first responder in the parent view tree first — otherwise
        // the chat input / iSH terminal can keep firstResponder and iOS
        // suppresses the sheet's keyboard intermittently.
        .task {
            // Resign any first responder owned by the presenting view tree so
            // UIKit doesn't hand the keyboard back to it when the sheet's
            // TextField asks for focus.
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil, from: nil, for: nil
            )
            // Wait for the sheet's present/detent animation to settle before
            // requesting focus. 0.45s covers both .medium and .large detents
            // on slower devices; if the sheet is dismissed sooner, .task is
            // cancelled and focus is never set.
            try? await Task.sleep(nanoseconds: 450_000_000)
            if mode == .add {
                focusedField = .key
            }
        }
    }
}
