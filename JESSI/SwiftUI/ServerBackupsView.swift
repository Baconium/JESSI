import SwiftUI

struct ServerBackupsView: View {
    @ObservedObject var manager: ServerBackupManager
    let server: URL
    @ObservedObject var launch: LaunchModel

    @Environment(\.presentationMode) private var presentationMode
    @State private var settings = ServerBackupSettings()
    @State private var usesGlobal = true
    @State private var settingsLoaded = false
    @State private var numericDrafts: [String: String] = [:]
    @State private var backups: [ServerBackup] = []
    @State private var uploadedIDs: [String: String] = [:]
    @State private var search = ""
    private static let pageSize = 20
    @State private var visibleCount = pageSize
    @State private var alert: BackupAlert?
    @State private var passwordBackup: BackupRow?
    @State private var previousPassword = ""

    private struct BackupRow: Identifiable {
        var local: ServerBackup?
        var cloud: ServerBackupCloudEntry?
        var id: String { local?.url.absoluteString ?? cloud?.identity ?? "" }
        var title: String { local?.title ?? cloud?.name ?? "" }
        var timestamp: Int64 { local?.timestamp ?? cloud?.timestamp ?? 0 }
    }

    private enum BackupAlert: Identifiable {
        case restore(BackupRow)
        case decrypt(BackupRow, String)
        case message(String, String)

        var id: String {
            switch self {
            case .restore(let backup): return backup.id
            case .decrypt(let backup, _): return "decrypt:" + backup.id
            case .message(let title, _): return title
            }
        }
    }

    private var filtered: [BackupRow] {
        var rows = Dictionary(uniqueKeysWithValues: backups.map { ($0.title, BackupRow(local: $0)) })
        var remote: [BackupRow] = []
        for entry in manager.cloudEntries {
            if uploadedIDs[entry.name] == entry.id, rows[entry.name] != nil {
                rows[entry.name]?.cloud = entry
            } else {
                remote.append(BackupRow(cloud: entry))
            }
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (Array(rows.values) + remote).filter {
            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
        }.sorted { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }
    }

    private var restoring: Bool { manager.operation?.restoring == true }

    var body: some View {
        NavigationView {
            List {
                Group {
                    Section(header: Text("Backup Settings")) {
                        Toggle("Automatic Backups", isOn: setting(\.enabled))
                        Toggle("Use Global Settings", isOn: Binding(get: { usesGlobal }, set: setUsesGlobal))
                        Toggle("Back Up on Server Stop", isOn: setting(\.backUpOnServerStop))
                        numberField(manager.isCloudEnabled(settings) ? "Cloud Backups to Keep" : "Backups to Keep",
                                    value: \.retention, range: 1...9999)
                        HStack {
                            Text("Back Up")
                                .layoutPriority(1)
                            Spacer(minLength: 12)
                            Menu {
                                Picker("Back Up", selection: setting(\.scope)) {
                                    ForEach(ServerBackupScope.allCases) { scope in
                                        Text(scope.title).tag(scope)
                                    }
                                }
                            } label: {
                                HStack {
                                    Text(settings.scope.title)
                                        .multilineTextAlignment(.trailing)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption)
                                }
                                .foregroundColor(.green)
                            }
                            .accessibilityLabel("Back Up")
                            .accessibilityValue(settings.scope.title)
                        }
                        Toggle("Save Backups to JESSI Pro", isOn: Binding(
                            get: { manager.isCloudEnabled(settings) },
                            set: { value in
                                do { settings = try manager.setCloudEnabled(value, for: server) }
                                catch { alert = .message("Cloud backup settings", error.localizedDescription) }
                            }
                        ))
                        .disabled(!manager.isSignedInToPro)
                        if manager.isCloudEnabled(settings) {
                            numberField("Backups to Keep on Device", value: \.localRetention, range: 0...9999)
                        }
                        Button("Back Up Now") {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            do { try manager.backUpNow(for: server) }
                            catch { alert = .message("Failed to start backup", error.localizedDescription) }
                        }
                        .disabled(manager.operation != nil)
                    }

                    Section(header: Text("Back Up Interval")) {
                        numberField("Months", value: \.interval.months, range: 0...9999)
                        numberField("Weeks", value: \.interval.weeks, range: 0...9999)
                        numberField("Days", value: \.interval.days, range: 0...9999)
                        numberField("Hours", value: \.interval.hours, range: 0...9999)
                        numberField("Minutes", value: \.interval.minutes, range: 0...9999)
                    }

                }
                .disabled(!settingsLoaded || restoring)

                Section(header: Text("Saved Backups")) {
                    if manager.operation?.server == server {
                        HStack {
                            Text(restoring ? "Restoring backup..." : manager.uploadingToCloud
                                 ? "Uploading to JESSI Pro..." : "Creating backup...")
                            Spacer()
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle())
                                .accessibilityHidden(true)
                        }
                        .foregroundColor(.secondary)
                    }
                    if let error = manager.error {
                        Text(error).foregroundColor(.secondary)
                    }
                    if let error = manager.cloudError, manager.isCloudEnabled(settings) || !manager.cloudEntries.isEmpty {
                        Text(error).foregroundColor(.secondary)
                    }
                    TextField("Search backups", text: $search)
                        .accessibilityLabel("Search backups")
                        .onChange(of: search) { _ in visibleCount = Self.pageSize }

                    let matches = filtered
                    let visible = Array(matches.prefix(visibleCount))
                    if visible.isEmpty {
                        Text(backups.isEmpty && manager.cloudEntries.isEmpty ? "No backups yet." : "No matching backups.")
                            .foregroundColor(.secondary)
                    }
                    ForEach(visible) { backup in
                        Button {
                            alert = .restore(backup)
                        } label: {
                            HStack {
                                Text(backup.title)
                                Spacer()
                                if backup.cloud != nil {
                                    Image(systemName: backup.local == nil ? "icloud.fill" : "icloud")
                                        .accessibilityLabel(backup.local == nil ? "Cloud only" : "On device and in the cloud")
                                }
                            }
                        }
                            .disabled(restoring)
                            .onAppear {
                                if backup.id == visible.last?.id, visibleCount == visible.count,
                                   visibleCount < matches.count {
                                    visibleCount += Self.pageSize
                                }
                            }
                    }
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("Backups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        presentationMode.wrappedValue.dismiss()
                    }
                    .disabled(restoring)
                }
            }
            .alert(item: $alert, content: makeAlert)
            .sheet(item: $passwordBackup) { backup in
                NavigationView {
                    Form {
                        SecureField("Previous JESSI Pro Password", text: $previousPassword)
                            .textContentType(.password)
                    }
                    .navigationTitle("Decrypt Backup")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { passwordBackup = nil; previousPassword = "" }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Restore") {
                                let password = previousPassword
                                passwordBackup = nil
                                previousPassword = ""
                                restore(backup, previousPassword: password)
                            }
                            .disabled(previousPassword.isEmpty)
                        }
                    }
                }
                .navigationViewStyle(StackNavigationViewStyle())
            }
            .onAppear {
                do {
                    (settings, usesGlobal) = try manager.settings(for: server)
                    settingsLoaded = true
                } catch {
                    alert = .message("Failed to load backup settings", error.localizedDescription)
                }
                reloadBackups()
                manager.refreshCloud(for: server)
            }
            .onChange(of: manager.revision) { _ in reloadBackups() }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .accentColor(.green)
        .preventBackupRestoreDismissal(restoring)
    }

    private func setting<Value>(_ keyPath: WritableKeyPath<ServerBackupSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { value in
                var updated = settings
                updated[keyPath: keyPath] = value
                do {
                    try manager.saveSettings(updated, for: server)
                    settings = updated
                } catch {
                    alert = .message("Failed to save backup settings", error.localizedDescription)
                }
            }
        )
    }

    private func setUsesGlobal(_ value: Bool) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        do {
            settings = try manager.setUsesGlobal(value, for: server)
            usesGlobal = value
            numericDrafts.removeAll()
        } catch {
            alert = .message("Failed to save backup settings", error.localizedDescription)
        }
    }

    private func numberField(_ title: String, value keyPath: WritableKeyPath<ServerBackupSettings, Int>,
                             range: ClosedRange<Int>) -> some View {
        let value = setting(keyPath)
        return HStack {
            Text(title)
            Spacer()
            DoneToolbarTextField(
                text: Binding(
                    get: { numericDrafts[title] ?? String(value.wrappedValue) },
                    set: { numericDrafts[title] = String($0.filter { $0.isASCII && $0.isNumber }.prefix(4)) }
                ),
                keyboardType: .numberPad,
                onEndEditing: {
                    guard let draft = numericDrafts.removeValue(forKey: title) else { return }
                    let proposed = Int(draft) ?? (range.lowerBound == 0 ? 0 : value.wrappedValue)
                    guard range.contains(proposed) else {
                        alert = .message("Invalid Number", "Enter a number from \(range.lowerBound) to \(range.upperBound).")
                        return
                    }
                    if proposed != value.wrappedValue { value.wrappedValue = proposed }
                }
            )
            .frame(width: 88, height: 28)
            .accessibilityLabel(title)
        }
    }

    private func reloadBackups() {
        do {
            backups = try ServerBackupArchive.list(for: server)
            uploadedIDs = Dictionary(uniqueKeysWithValues: backups.compactMap { backup in
                guard let record = try? ServerBackupArchive.cloudRecord(for: backup) else { return nil }
                return (backup.title, record.id)
            })
        } catch { alert = .message("Failed to load backups", error.localizedDescription) }
    }

    private func makeAlert(_ alert: BackupAlert) -> Alert {
        switch alert {
        case .message(let title, let message):
            return Alert(title: Text(title), message: Text(message), dismissButton: .default(Text("OK")))
        case .decrypt(let backup, let message):
            return Alert(title: Text("Couldn’t decrypt backup"), message: Text(message),
                         primaryButton: .default(Text("Use Previous Password")) {
                             passwordBackup = backup
                         }, secondaryButton: .cancel())
        case .restore(let backup):
            if launch.isRunning || launch.backupLaunchInProgress {
                return Alert(title: Text("Stop the Server to Restore"),
                             message: Text("Stop the server before restoring \(backup.title)."),
                             dismissButton: .default(Text("OK")))
            }
            return Alert(
                title: Text("Restore This Backup?"),
                message: Text("\(backup.title) will permanently replace the current server files. This cannot be undone."),
                primaryButton: .destructive(Text("Restore")) { restore(backup) },
                secondaryButton: .cancel()
            )
        }
    }

    private func restore(_ backup: BackupRow, previousPassword: String? = nil) {
        let complete: (Result<Void, Error>) -> Void = { result in
            switch result {
            case .success:
                launch.reloadServers()
                alert = .message("Backup restored", backup.title)
            case .failure(let error as ServerBackupCipher.DecryptionError):
                alert = .decrypt(backup, error.localizedDescription)
            case .failure(let error):
                alert = .message("Failed to restore backup", error.localizedDescription)
            }
        }
        if let local = backup.local {
            manager.restore(local, to: server, completion: complete)
        } else if let entry = backup.cloud {
            manager.restoreCloud(entry, to: server, previousPassword: previousPassword, completion: complete)
        }
    }
}

private extension View {
    @ViewBuilder func preventBackupRestoreDismissal(_ restoring: Bool) -> some View {
        if #available(iOS 15, *) {
            interactiveDismissDisabled(restoring)
        } else {
            self
        }
    }
}
