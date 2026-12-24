import Foundation
import SwiftUI
import Combine
import Darwin
import UIKit
import UniformTypeIdentifiers

struct SheetItem: Identifiable {
    let id = UUID()
    let input: String
}

@objc public class JessiSwiftUIEntry: NSObject {
    private static var didConfigureListAppearance = false

    private static func configureListAppearance() {
        guard !didConfigureListAppearance else { return }
        didConfigureListAppearance = true

        if #available(iOS 16.0, *) {
            let insets = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
            UITableView.appearance().separatorInset = insets
            UITableView.appearance().layoutMargins = insets
            UITableView.appearance().separatorInsetReference = .fromCellEdges
            UITableViewCell.appearance().separatorInset = insets
            UITableViewCell.appearance().layoutMargins = insets
        } else {
            let insets = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
            UITableView.appearance().separatorInset = insets
            UITableView.appearance().layoutMargins = insets
            UITableView.appearance().separatorInsetReference = .fromCellEdges
            UITableView.appearance().cellLayoutMarginsFollowReadableWidth = false

            UITableViewCell.appearance().separatorInset = insets
            UITableViewCell.appearance().layoutMargins = insets
            UITableViewCell.appearance().preservesSuperviewLayoutMargins = false
        }
    }

    @objc(runServerBackupAtPath:)
    public nonisolated static func runServerBackup(path: String) -> Int32 {
        let parent = getppid()
        let server = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let root = URL(fileURLWithPath: JessiPaths.serversRoot(), isDirectory: true).standardizedFileURL
        guard parent > 1, server.deletingLastPathComponent() == root,
              let data = try? FileHandle.standardInput.read(upToCount: 4097), data.count <= 4096,
              let request = try? JSONDecoder().decode(ServerBackupChildRequest.self, from: data),
              (1...9999).contains(request.retention), request.scope != nil || request.upload != nil,
              request.upload.map({ $0.account.id.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil }) ?? true else {
            FileHandle.standardError.write(Data("Invalid server backup request.".utf8))
            return 2
        }

        let progress = Progress()
        let queue = DispatchQueue.global(qos: .utility)
        signal(SIGTERM, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        let parentExit = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: queue)
        termination.setEventHandler { progress.cancel() }
        parentExit.setEventHandler { progress.cancel() }
        termination.activate()
        parentExit.activate()
        if getppid() != parent { progress.cancel() }

        do {
            if let scope = request.scope {
                try ServerBackupArchive.create(for: server, scope: scope, retention: request.retention,
                                               progress: progress, cloudAccount: request.upload?.account.id)
            }
        } catch {
            termination.cancel()
            parentExit.cancel()
            FileHandle.standardError.write(Data(error.localizedDescription.utf8))
            return 1
        }
        guard let upload = request.upload else {
            termination.cancel()
            parentExit.cancel()
            return 0
        }

        _ = fcntl(3, F_SETNOSIGPIPE, 1)
        var phase: UInt8 = 1
        _ = Darwin.write(3, &phase, 1)
        Task.detached(priority: .utility) {
            let code: Int32
            do {
                try await upload.run(for: server, progress: progress)
                code = 0
            } catch {
                FileHandle.standardError.write(Data(error.localizedDescription.utf8))
                code = ServerBackupChildRequest.uploadFailed
            }
            termination.cancel()
            parentExit.cancel()
            exit(code)
        }
        dispatchMain()
    }

    @objc public static func makeRootTabViewController() -> UIViewController {
        configureListAppearance()
        #if !targetEnvironment(macCatalyst)
        JITEnabler.installWorkerJITStarter()
        #endif
        let hosting = UIHostingController(rootView: RootTabView())
        return hosting
    }

    @objc public static func makeServerManagerViewController() -> UIViewController {
        configureListAppearance()
        let view = ServerManagerView().environmentObject(TourManager())
        let hosting = UIHostingController(rootView: view)
        hosting.title = "Server Manager"
        return hosting
    }

    @objc public static func makeLaunchViewController() -> UIViewController {
        configureListAppearance()
        let view = LaunchView().environmentObject(TourManager())
        let hosting = UIHostingController(rootView: view)
        hosting.title = "Launch"
        return hosting
    }

    @objc public static func makeSettingsViewController() -> UIViewController {
        configureListAppearance()
        let view = SettingsView().environmentObject(TourManager())
        let hosting = UIHostingController(rootView: view)
        hosting.title = "Settings"
        return hosting
    }

    @objc public static func makeCreateServerViewController() -> UIViewController {
        configureListAppearance()
        let view = CreateServerView()
        let hosting = UIHostingController(rootView: view)
        hosting.title = "Server Setup"
        return hosting
    }
}

func getServersRoot() -> String {
    let docs = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? ""
    return (docs as NSString).appendingPathComponent("servers")
}

struct ServerFolder: Identifiable, Hashable {
    var id: String { name }
    let name: String
}

final class ServerListModel: ObservableObject {
    @Published var folders: [ServerFolder] = []
    private var cancellables = Set<AnyCancellable>()

    init() {
        reload()
        NotificationCenter.default.publisher(for: Notification.Name("JessiServersChanged"))
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
    }

    func reload() {
        let root = getServersRoot()
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: root) else { self.folders = []; return }
        var names: [String] = []
        for name in items {
            let p = (root as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                names.append(name)
            }
        }
        names.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        self.folders = names.map { ServerFolder(name: $0) }
    }
}

struct ServerManagerView: View {
    @EnvironmentObject var tourManager: TourManager
    @StateObject private var model = ServerListModel()
    @State private var showingCreateServer: Bool = false

    @State private var renameTarget: String? = nil
    @State private var renameText: String = ""
    @State private var showingRenameSheet: Bool = false
    
    @State private var modsSheetItem: SheetItem? = nil

    private enum ManagerAlert: Identifiable {
        case confirmDelete(String)
        case error(String)

        var id: String {
            switch self {
            case .confirmDelete(let name): return "delete:\(name)"
            case .error(let msg): return "error:\(msg)"
            }
        }
    }

    @State private var alert: ManagerAlert? = nil

    private func serverIconPath(for serverName: String) -> String {
        return ((getServersRoot() as NSString).appendingPathComponent(serverName) as NSString)
            .appendingPathComponent("server-icon.png")
    }

    @ViewBuilder
    private func serverIconView(for serverName: String) -> some View {
        if let img = UIImage(contentsOfFile: serverIconPath(for: serverName)) {
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            Image(systemName: "server.rack")
                .resizable()
                .scaledToFit()
                .foregroundColor(.primary)
                .frame(width: 26, height: 26)
        }
    }

    private var createButtonBottomPadding: CGFloat {
        24
    }

    private func beginRename(_ name: String) {
        renameTarget = name
        renameText = name
        showingRenameSheet = true
    }

    private func beginDelete(_ name: String) {
        alert = .confirmDelete(name)
    }

    private func showError(_ message: String) {
        alert = .error(message)
    }

    private func renameServer(oldName: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed != oldName else { return }

        let root = getServersRoot()
        let fm = FileManager.default
        let oldPath = (root as NSString).appendingPathComponent(oldName)
        let newPath = (root as NSString).appendingPathComponent(trimmed)

        if fm.fileExists(atPath: newPath) {
            showError("A server named \"\(trimmed)\" already exists.")
            return
        }

        do {
            try fm.moveItem(atPath: oldPath, toPath: newPath)
            NotificationCenter.default.post(name: Notification.Name("JessiServersChanged"), object: nil)
            model.reload()
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func deleteServer(name: String) {
        let root = getServersRoot()
        let fm = FileManager.default
        let path = (root as NSString).appendingPathComponent(name)
        do {
            try fm.removeItem(atPath: path)
            NotificationCenter.default.post(name: Notification.Name("JessiServersChanged"), object: nil)
            model.reload()
        } catch {
            showError(error.localizedDescription)
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            List {
                Section {
                    ForEach(model.folders) { f in
                        NavigationLink(
                            destination: FileBrowserView(
                                directory: getServersRoot().appending("/").appending(f.name),
                                title: f.name
                            )
                        ) {
                            HStack(spacing: 12) {
                                serverIconView(for: f.name)
                                    .frame(width: 44, height: 44)
                                    .background(Color.clear)

                                Text(f.name)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.primary)

                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .contextMenu {
                            Button {
                                modsSheetItem = SheetItem(input: f.name)
                            } label: {
                                Label("Install Mods", systemImage: "wrench.and.screwdriver.fill")
                            }
                            Button(action: { beginRename(f.name) }) {
                                Label("Rename", systemImage: "pencil")
                            }
                            Button(action: { beginDelete(f.name) }) {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .normalizedSeparator()
                    }
                    .onDelete { indexSet in
                        guard let idx = indexSet.first, idx < model.folders.count else { return }
                        beginDelete(model.folders[idx].name)
                    }
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("Server Manager")
            .navigationBarTitleDisplayMode(.inline)

            Button(action: { showingCreateServer = true }) {
                Text("Create New Server")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
            .foregroundColor(.white)
            .background(Color.green)
            .cornerRadius(14)
            .shadow(color: Color.black.opacity(0.5), radius: 8, x: 0, y: 4)
            .padding(.horizontal, 16)
            .padding(.bottom, createButtonBottomPadding)
            Color.clear.frame(width: 0, height: 0)
                .sheet(item: $modsSheetItem) { item in
                    NavigationView {
                        ModsView(servername: item.input)
                    }
                }
            Color.clear.frame(width: 0, height: 0)
                .sheet(isPresented: $showingCreateServer) {
                    NavigationView {
                        CreateServerView()
                    }
                }
            Color.clear.frame(width: 0, height: 0)
                .sheet(isPresented: $showingRenameSheet) {
                    NavigationView {
                        Form {
                            Section(header: Text("Rename Server")) {
                                TextField("Server Name", text: $renameText)
                                    .autocapitalization(.words)
                            }
                        }
                        .navigationTitle("Rename")
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationBarItems(
                            leading: Button("Cancel") { showingRenameSheet = false },
                            trailing: Button("Save") {
                                if let old = renameTarget {
                                    renameServer(oldName: old, newName: renameText)
                                }
                                showingRenameSheet = false
                            }
                        )
                    }
                }
            Color.clear.frame(width: 0, height: 0)
                .alert(item: $alert) { a in
                    switch a {
                    case .confirmDelete(let name):
                        return Alert(
                            title: Text("Delete Server"),
                            message: Text("Delete \"\(name)\"? This cannot be undone."),
                            primaryButton: .destructive(Text("Delete")) {
                                deleteServer(name: name)
                            },
                            secondaryButton: .cancel()
                        )
                    case .error(let msg):
                        return Alert(
                            title: Text("Error"),
                            message: Text(msg),
                            dismissButton: .default(Text("OK"))
                        )
                    }
                }
        }
        .overlay(
            Group {
                if tourManager.tourState == 3 {
                    let hasServers = !model.folders.isEmpty
                    VStack {
                        VStack(spacing: 16) {
                            Text("Step 2: Create a Server")
                                .font(.headline)
                            Text("Tap the \"Create New Server\" button to create your first server! Note: if you use Forge or Neoforge as your server software, the app may crash after the server is created.")
                                .multilineTextAlignment(.center)
                                .font(.subheadline)
                            
                            if !hasServers {
                                Text("Create a server to continue.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }

                            Button(action: {
                                tourManager.nextStep()
                            }) {
                                Text("Next")
                                    .font(.system(size: 17, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 16)
                            }
                            .foregroundColor(.white)
                            .background(hasServers ? Color.green : Color.gray.opacity(0.35))
                            .cornerRadius(14)
                            .disabled(!hasServers)
                        }
                        .padding()
                        .background(Color(UIColor.secondarySystemBackground))
                        .cornerRadius(16)
                        .shadow(radius: 10)
                        .padding()
                        
                        Spacer()
                    }
                }
            }
        )
    }
}

extension View {
    func hostedSheet<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        ZStack {
            self
            Color.clear.frame(width: 0, height: 0).sheet(isPresented: isPresented, content: content)
        }
    }

    func hostedSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        ZStack {
            self
            Color.clear.frame(width: 0, height: 0).sheet(item: item, content: content)
        }
    }

    func hostedAlert(isPresented: Binding<Bool>, content: @escaping () -> Alert) -> some View {
        ZStack {
            self
            Color.clear.frame(width: 0, height: 0).alert(isPresented: isPresented, content: content)
        }
    }

    func hostedAlert<Item: Identifiable>(item: Binding<Item?>, content: @escaping (Item) -> Alert) -> some View {
        ZStack {
            self
            Color.clear.frame(width: 0, height: 0).alert(item: item, content: content)
        }
    }

    func hostedActionSheet(isPresented: Binding<Bool>, content: @escaping () -> ActionSheet) -> some View {
        ZStack {
            self
            Color.clear.frame(width: 0, height: 0).actionSheet(isPresented: isPresented, content: content)
        }
    }

    func hostedFileImporter(
        isPresented: Binding<Bool>,
        allowedContentTypes: [UTType],
        allowsMultipleSelection: Bool,
        onCompletion: @escaping (Result<[URL], Error>) -> Void
    ) -> some View {
        ZStack {
            self
            Color.clear.frame(width: 0, height: 0).fileImporter(
                isPresented: isPresented,
                allowedContentTypes: allowedContentTypes,
                allowsMultipleSelection: allowsMultipleSelection,
                onCompletion: onCompletion
            )
        }
    }
}
