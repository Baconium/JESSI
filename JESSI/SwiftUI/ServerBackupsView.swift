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
    @State private var search = ""
    private static let pageSize = 20
    @State private var visibleCount = pageSize
    @State private var alert: BackupAlert?

    private enum BackupAlert: Identifiable {
        case restore(ServerBackup)
        case message(String, String)

        var id: String {
            switch self {
            case .restore(let backup): return backup.url.path
            case .message(let title, _): return title
            }
        }
    }

    private var filtered: [ServerBackup] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return backups }
        return backups.filter { $0.title.localizedCaseInsensitiveContains(query) }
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
                        numberField("Backups to Keep", value: \.retention, range: 1...9999)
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
                        ProgressView(restoring ? "Restoring backup..." : "Creating backup...")
                    }
                    if let error = manager.error {
                        Text(error).foregroundColor(.secondary)
                    }
                    TextField("Search backups", text: $search)
                        .accessibilityLabel("Search backups")
                        .onChange(of: search) { _ in visibleCount = Self.pageSize }

                    let matches = filtered
                    let visible = Array(matches.prefix(visibleCount))
                    if visible.isEmpty {
                        Text(backups.isEmpty ? "No backups yet." : "No matching backups.")
                            .foregroundColor(.secondary)
                    }
                    ForEach(visible) { backup in
                        Button(backup.title) { alert = .restore(backup) }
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
            .onAppear {
                do {
                    (settings, usesGlobal) = try manager.settings(for: server)
                    settingsLoaded = true
                } catch {
                    alert = .message("Failed to load backup settings", error.localizedDescription)
                }
                reloadBackups()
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
                        alert = .message("Invalid Number", "Enter a number from 1 to 9999")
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
        do { backups = try ServerBackupArchive.list(for: server) }
        catch { alert = .message("Failed to load backups", error.localizedDescription) }
    }

    private func makeAlert(_ alert: BackupAlert) -> Alert {
        switch alert {
        case .message(let title, let message):
            return Alert(title: Text(title), message: Text(message), dismissButton: .default(Text("OK")))
        case .restore(let backup):
            if launch.isRunning || launch.backupLaunchInProgress {
                return Alert(title: Text("Stop the Server to Restore"),
                             message: Text("Stop the server before restoring \(backup.title)."),
                             dismissButton: .default(Text("OK")))
            }
            return Alert(
                title: Text("Restore This Backup?"),
                message: Text("\(backup.title) will permanently replace the current server files. This cannot be undone."),
                primaryButton: .destructive(Text("Restore")) {
                    manager.restore(backup, to: server) { result in
                        switch result {
                        case .success:
                            launch.reloadServers()
                            self.alert = .message("Backup restored", backup.title)
                        case .failure(let error):
                            self.alert = .message("Failed to restore backup", error.localizedDescription)
                        }
                    }
                },
                secondaryButton: .cancel()
            )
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
