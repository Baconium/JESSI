import SwiftUI
import Combine
import UIKit
import Darwin

enum LaunchAlert: Identifiable {
    case analyticsConsent
    case noServer
    case stopConfirm
    case jitNotEnabled
    case jitAutoEnableFailed(String)
    case serverJITFailed(String)
    case runtime(String)
    case mspj(String)
    case jvmInstallOffer(version: String)
    case jvmMismatch(selected: String, required: String)

    var id: String {
        switch self {
        case .analyticsConsent:
            return "analyticsConsent"
        case .noServer:
            return "noServer"
        case .stopConfirm:
            return "stopConfirm"
        case .jitNotEnabled:
            return "jitNotEnabled"
        case .jitAutoEnableFailed(let message):
            return "jitAutoEnableFailed:\(message)"
        case .serverJITFailed(let message):
            return "serverJITFailed:\(message)"
        case .runtime(let message):
            return "runtime:\(message)"
        case .mspj(let message):
            return "mspj:\(message)"
        case .jvmInstallOffer(let version):
            return "jvmInstallOffer:\(version)"
        case .jvmMismatch(let selected, let required):
            return "jvmMismatch:\(selected):\(required)"
        }
    }
}

private struct ImagePicker: UIViewControllerRepresentable {
    let onPick: (UIImage) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onPick: (UIImage) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
            if let image = info[.originalImage] as? UIImage {
                onPick(image)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}

final class LaunchModel: NSObject, ObservableObject {
    @Published var servers: [String] = []
    @Published var selectedServer: String = "" {
        didSet {
            if selectedServer != oldValue {
                updatePropertiesManager()
                backups.select(selectedServerDirectory)
            }
        }
    }
    @Published var isRunning: Bool = false
    @Published private(set) var isHostingEaglercraft = false
    @Published var isPreparingResourcePack: Bool = false
    @Published var isEnablingJIT: Bool = false
    private var jitPhaseObserver: AnyCancellable?
    @Published var consoleText: String = ""
    @Published private(set) var consoleReset = 0
    private let consoleQueue = DispatchQueue(label: "com.baconmania.jessi.console", qos: .utility)
    private let console = ServerConsole()
    @Published var commandText: String = ""
    @Published var activeAlert: LaunchAlert? = nil
    @Published var propertiesManager: ServerPropertiesManager?
    @Published var isInstallingJVM: Bool = false
    @Published var jvmInstallStatus: String = ""
    @Published var jvmInstallProgress: Double = 0
    @Published var isRestoringWebPage: Bool = false
    @Published var webPageStatus: String = ""
    @Published var webPageProgress: Double = 0

    private let service: JessiServerService
    private var cancellables = Set<AnyCancellable>()
    private var jvmInstaller: SettingsModel? = nil
    let backups: ServerBackupManager

    @Published private(set) var closingAfterStop = false

    var backupBlocksLaunch: Bool {
        backups.blocksServerStart(for: selectedServerDirectory)
    }

    var selectedServerDirectory: URL? {
        guard !selectedServer.isEmpty else { return nil }
        return URL(fileURLWithPath: service.serversRoot(), isDirectory: true)
            .appendingPathComponent(selectedServer, isDirectory: true).standardizedFileURL
    }

    var backupLaunchInProgress: Bool {
        isPreparingResourcePack || isEnablingJIT || isRestoringWebPage
    }

    override init() {
        let service = JessiServerService()
        self.service = service
        self.backups = ServerBackupManager(service: service)
        super.init()
        self.service.delegate = self
        backups.launchInProgress = { [weak self] in self?.backupLaunchInProgress == true }
        backups.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: Notification.Name("JessiServersChanged"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reloadServers()
            }
            .store(in: &cancellables)
        reloadServers()
        self.isRunning = service.isRunning
        updatePropertiesManager()
    }

    func reloadServers() {
        let folders = service.availableServerFolders()
        self.servers = folders
        if folders.isEmpty {
            selectedServer = ""
        } else if !folders.contains(selectedServer), let first = folders.first {
            selectedServer = first
        }
        updatePropertiesManager()
    }

    private func updateServerTunnels(_ running: Bool) {
        let path = (service.serversRoot() as NSString).appendingPathComponent(selectedServer)
        let eagler = running && Eaglercraft.isEaglercraftServer(at: path)
        isHostingEaglercraft = eagler
        let gamePort = eagler ? Eaglercraft.serverPort(at: path) : nil
        #if JESSI_TUNNEL
        let port = gamePort.map(String.init) ?? propertiesManager?.getProperty(key: "server-port") ?? ""
        var version = ""
        if running, let data = try? Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent("jessiserverconfig.json")),
           let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            version = config["minecraftVersion"] as? String ?? ""
        }
        ProTunnel.shared.serverChanged(running, port: port, eaglercraft: eagler, version: version)
        if ProTunnel.shared.handlesEaglercraft { return }
        #endif
        guard let gamePort = gamePort else { return EaglercraftTunnel.shared.stop() }
        EaglercraftTunnel.shared.start(gamePort: gamePort)
    }

    private func updatePropertiesManager() {
        if !selectedServer.isEmpty {
            let root = service.serversRoot()
            let path = (root as NSString).appendingPathComponent(selectedServer)
            self.propertiesManager = ServerPropertiesManager(serverPath: path)
        } else {
            self.propertiesManager = nil
        }
    }

    func startServer() {
        guard !selectedServer.isEmpty, !backupBlocksLaunch, !closingAfterStop else { return }
        launchAfterPreparingResourcePack { [weak self] in
            guard let self else { return }
            UIApplication.shared.isIdleTimerDisabled = true
            self.service.startServerNamed(self.selectedServer)
        }
    }

    func startServerWithJVM(_ version: String) {
        guard !selectedServer.isEmpty, !backupBlocksLaunch, !closingAfterStop else { return }
        launchAfterPreparingResourcePack { [weak self] in
            guard let self else { return }
            UIApplication.shared.isIdleTimerDisabled = true
            self.service.startServerNamed(self.selectedServer, withJavaVersion: version)
        }
    }

    private func launchAfterPreparingResourcePack(_ launch: @escaping () -> Void) {
        restoreEaglercraftWebPageIfNeeded { [weak self] in
            self?.launchAfterPreparingPack(launch)
        }
    }

    private func restoreEaglercraftWebPageIfNeeded(_ then: @escaping () -> Void) {
        let path = (service.serversRoot() as NSString).appendingPathComponent(selectedServer)
        guard let version = Eaglercraft.webVersion(forServerAt: path) else { return then() }
        try? Eaglercraft.raiseHTTPRateLimit(serverDir: URL(fileURLWithPath: path, isDirectory: true))
        let webDirectory = Eaglercraft.webDirectory(for: version)
        let hasIndex = FileManager.default.fileExists(atPath: webDirectory.appendingPathComponent("index.html").path)
        if hasIndex && Eaglercraft.missingClients(for: version).isEmpty { return then() }

        isRestoringWebPage = true
        webPageStatus = "Restoring the Eaglercraft web page..."
        webPageProgress = 0
        Eaglercraft.restoreWebFiles(for: version, status: { [weak self] text, progress in
            DispatchQueue.main.async {
                self?.webPageStatus = text
                self?.webPageProgress = progress
            }
        }, completion: { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRestoringWebPage = false
                self.webPageStatus = ""
                if let error {
                    self.activeAlert = .runtime("Couldn't restore the Eaglercraft web page, so the server will start without it: \(error.localizedDescription)")
                }
                then()
            }
        })
    }

    private func launchAfterPreparingPack(_ launch: @escaping () -> Void) {
        guard let properties = propertiesManager else {
            launch()
            return
        }

        let packs = ResourcePackManager.shared(for: properties)
        guard packs.hasPacks else {
            launch()
            return
        }

        isPreparingResourcePack = true
        Task { @MainActor in
            await packs.prepareForLaunch()
            self.isPreparingResourcePack = false
            launch()
        }
    }

    func switchJVMAndStart(_ version: String) {
        JessiSettings.shared().javaVersion = version
        JessiSettings.shared().save()
        startServer()
    }
    
    func isJITEnabledCheck() -> Bool {
        return JITEnabler.isJITUsable
    }

    func start() {
        guard !backupBlocksLaunch, !closingAfterStop else { return }

        if JessiAnalytics.shared.needsConsent {
            activeAlert = .analyticsConsent
            return
        }

        let heapMB = JessiSettings.shared().maxHeapMB
        if heapMB == 51925 {
            activeAlert = .mspj("oh fuck! please dont bypass MSPJ!!!")
        }

        guard !selectedServer.isEmpty else { return }

        if service.isPumpkinServerNamed(selectedServer) {
            startAfterJITCheck()
            return
        }

        let available = JessiSettings.availableJavaVersions()
        if available.isEmpty {
            activeAlert = .runtime(ProcessInfo.processInfo.isMacCatalystApp
                ? "No Java installation was found on this Mac. Install a JDK (for example Eclipse Temurin), then start the server again."
                : "You must install a JVM before attempting to start a server!")
            return
        }

        if let effectiveJava = effectiveJavaVersionForSelectedServer() {
            if !available.contains(effectiveJava) {
                activeAlert = .jvmInstallOffer(version: effectiveJava)
                return
            }
            let selectedJava = JessiSettings.shared().javaVersion
            if selectedJava < effectiveJava {
                activeAlert = .jvmMismatch(selected: selectedJava, required: effectiveJava)
                return
            }
        } else {
            let selectedJava = JessiSettings.shared().javaVersion
            if !available.contains(selectedJava) {
                activeAlert = .runtime("Your selected Java version (Java \(selectedJava)) is not installed.")
                return
            }
        }

        startAfterJITCheck()
    }

    func answerAnalyticsPrompt(_ enabled: Bool) {
        JessiAnalytics.shared.setEnabled(enabled)
        DispatchQueue.main.async { [weak self] in self?.start() }
    }

    private func startAfterJITCheck() {
        if JessiWorkerHost.shouldUseWorkers {
            startServer()
            return
        }
        if !isJITEnabledCheck() {
            JITEnabler.shared.checkCanAutoEnable { canAutoEnable in
                if canAutoEnable {
                    self.enableJITThenStart()
                } else {
                    self.activeAlert = .jitNotEnabled
                }
            }
            return
        }

        startServer()
    }

    private func enableJITThenStart() {
        guard !isEnablingJIT else { return }
        isEnablingJIT = true
        let enabler = JITEnabler.shared
        enabler.enableJIT()
        jitPhaseObserver = enabler.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self, self.isEnablingJIT else { return }
                switch phase {
                case .enabled, .attached:
                    self.finishAutoEnable()
                    self.startServer()
                case .failed(let message):
                    self.finishAutoEnable()
                    self.activeAlert = .jitAutoEnableFailed(message)
                case .idle:
                    self.finishAutoEnable()
                default:
                    break
                }
            }
    }

    private func finishAutoEnable() {
        isEnablingJIT = false
        jitPhaseObserver = nil
    }

    var stopWillCloseApp: Bool { service.stopWillCloseApp }

    func stop(closeAppAfterward: Bool = false) {
        closingAfterStop = closeAppAfterward
        rememberStopIfServerRunsInApp()
        updateServerTunnels(false)
        UIApplication.shared.isIdleTimerDisabled = false
        service.stopServer()
    }

    private func rememberStopIfServerRunsInApp() {
        guard service.stopWillCloseApp, let directory = service.activeServerDir else { return }
        let server = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        backups.rememberStopBeforeAppExit(for: server)
    }

    private func finishClosingAfterStop() {
        guard closingAfterStop else { return }
        UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            exit(0)
        }
    }

    func clearConsole() {
        service.clearConsole()
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
    }

    func copyConsole() {
        consoleQueue.async { [console] in
            let full = console.copyText()
            DispatchQueue.main.async { UIPasteboard.general.string = full }
        }
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
    }

    func sendCommand() {
        let cmd = commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        if ["stop", "/stop", "minecraft:stop", "/minecraft:stop"].contains(cmd.lowercased()) {
            rememberStopIfServerRunsInApp()
        }
        _ = service.sendRcon(cmd)
        commandText = ""
    }

    private func effectiveJavaVersionForSelectedServer() -> String? {
        guard !selectedServer.isEmpty else { return nil }
        let root = service.serversRoot()
        let configPath = (root as NSString).appendingPathComponent(selectedServer)
        let configFile = (configPath as NSString).appendingPathComponent("jessiserverconfig.json")

        guard FileManager.default.fileExists(atPath: configFile),
              let data = try? Data(contentsOf: URL(fileURLWithPath: configFile)),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let javaVersion = config["javaVersion"] as? String, !javaVersion.isEmpty {
            return javaVersion
        }
        guard let mcVersion = config["minecraftVersion"] as? String, !mcVersion.isEmpty else {
            return nil
        }
        return recommendedJavaVersion(forMCVersion: mcVersion)
    }

    private func recommendedJavaVersion(forMCVersion mc: String) -> String {
        func parts(_ v: String) -> [Int] {
            v.split(separator: ".").map { Int($0) ?? 0 }
        }
        func atLeast(_ version: String, _ threshold: String) -> Bool {
            let a = parts(version), b = parts(threshold)
            let n = max(a.count, b.count)
            for i in 0..<n {
                let va = i < a.count ? a[i] : 0
                let vb = i < b.count ? b[i] : 0
                if va != vb { return va >= vb }
            }
            return true
        }
        if atLeast(mc, "26.0") { return "25" }
        if atLeast(mc, "1.20.5") { return "21" }
        if atLeast(mc, "1.17") { return "17" }
        return "8"
    }

    func installMissingJVM(version: String) {
        isInstallingJVM = true
        jvmInstallStatus = "Installing Java \(version)..."
        jvmInstallProgress = 0

        let installer = SettingsModel()
        self.jvmInstaller = installer

        let progressTimer = DispatchSource.makeTimerSource(queue: .main)
        progressTimer.schedule(deadline: .now(), repeating: .milliseconds(200))
        progressTimer.setEventHandler { [weak installer] in
            guard let installer = installer else { return }
            self.jvmInstallProgress = installer.jvmDownloadProgress
            if installer.jvmDownloadProgress > 0 {
                self.jvmInstallStatus = "Installing Java \(version)... \(Int(installer.jvmDownloadProgress * 100))%"
            }
        }
        progressTimer.resume()

        installer.installOneRuntime(version: version) { result in
            progressTimer.cancel()
            DispatchQueue.main.async {
                self.jvmInstaller = nil
                self.isInstallingJVM = false
                self.jvmInstallStatus = ""
                self.jvmInstallProgress = 0
                switch result {
                case .success:
                    self.start()
                case .failure(let error):
                    self.activeAlert = .runtime("Failed to install Java \(version): \(error.localizedDescription)")
                }
            }
        }
    }
}

private final class ServerConsole {
    private var log: FileHandle?
    private var recent = Data()

    func append(_ text: String, reset: Bool, directory: String?) -> String {
        if reset {
            recent.removeAll()
            try? log?.close()
            log = nil
            if let directory {
                let url = URL(fileURLWithPath: directory).appendingPathComponent("console.log")
                do {
                    try Data().write(to: url, options: .atomic)
                    log = try FileHandle(forUpdating: url)
                } catch {
                    NSLog("[JESSI] Could not create console log: %@", error.localizedDescription)
                }
            }
        }
        let data = Data(text.utf8)
        do {
            try log?.write(contentsOf: data)
        } catch {
            log = nil
            NSLog("[JESSI] Could not append output: %@", error.localizedDescription)
        }
        recent.append(data)
        if recent.count > 64 * 1024 {
            let tail = recent.suffix(48 * 1024)
            if let newline = tail.prefix(16 * 1024).firstIndex(of: 10) {
                recent = Data(tail[(newline + 1)...])
            } else {
                recent = Data(tail.drop(while: { $0 & 0xc0 == 0x80 }))
            }
        }
        return Self.withoutJITLogs(String(decoding: recent, as: UTF8.self))
    }

    func copyText() -> String {
        if let log {
            defer { _ = try? log.seekToEnd() }
            if (try? log.seek(toOffset: 0)) != nil, let full = try? log.readToEnd() {
                return Self.withoutJITLogs(String(decoding: full, as: UTF8.self))
            }
        }
        return Self.withoutJITLogs(String(decoding: recent, as: UTF8.self))
    }

    static func withoutJITLogs(_ text: String) -> String {
        guard text.range(of: "[JIT", options: .literal) != nil else { return text }
        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !($0.hasPrefix("[JIT]") || $0.hasPrefix("[JIT26]")) }
            .joined(separator: "\n")
    }
}

extension LaunchModel: JessiServerServiceDelegate {
    func serverServiceDidAppendConsole(_ text: String, reset: Bool, directory: String?) {
        consoleQueue.async { [weak self] in
            guard let self else { return }
            let visible = self.console.append(text, reset: reset, directory: directory)
            DispatchQueue.main.async {
                if reset { self.consoleReset &+= 1 }
                if self.consoleText != visible { self.consoleText = visible }
                #if JESSI_TUNNEL
                ProTunnel.shared.readStartupVersion(from: visible)
                #endif
            }
        }
    }

    func serverServiceDidFail(toEnableJIT message: String) {
        DispatchQueue.main.async {
            self.activeAlert = .serverJITFailed(message)
        }
    }

    func serverServiceDidChangeRunning(_ isRunning: Bool, stoppedServerDirectory: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isRunning = isRunning
            RelaySession.shared.setServerRunning(isRunning, serverRoot: self.propertiesManager?.serverRoot)
            self.updateServerTunnels(isRunning)
            JessiAnalytics.shared.serverChanged(running: isRunning, eaglercraft: self.isHostingEaglercraft)
            if !isRunning {
                UIApplication.shared.isIdleTimerDisabled = false
                if let directory = stoppedServerDirectory {
                    let server = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
                    self.backups.backUpAfterStop(for: server) { [weak self] in self?.finishClosingAfterStop() }
                } else {
                    self.finishClosingAfterStop()
                }
            }
        }
    }
}


struct QuickSettingsView: View {
    @ObservedObject var manager: ServerPropertiesManager
    @StateObject private var packs: ResourcePackManager
    @State private var showingIconImporter = false

    init(manager: ServerPropertiesManager) {
        self.manager = manager
        _packs = StateObject(wrappedValue: ResourcePackManager.shared(for: manager))
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Quick Settings")
                .font(.headline)
            
            VStack(spacing: 0) {
                SettingRow(title: "Server Icon") {
                    Button(action: { showingIconImporter = true }) {
                        if let icon = manager.serverIcon {
                            Image(uiImage: icon)
                                .resizable()
                                .interpolation(.none)
                                .frame(width: 32, height: 32)
                                .cornerRadius(4)
                        } else {
                            Text("Select...")
                                .foregroundColor(.green)
                        }
                    }
                }
                
                Divider()

                SettingRow(title: "Gamemode") {
                     Menu {
                         Picker("Gamemode", selection: Binding(
                             get: {
                                 let val = manager.getProperty(key: "gamemode").lowercased()
                                 if val == "survival" || val == "0" { return 0 }
                                 if val == "creative" || val == "1" { return 1 }
                                 if val == "adventure" || val == "2" { return 2 }
                                 if val == "spectator" || val == "3" { return 3 }
                                 return 0
                             },
                             set: { (newValue: Int) in
                                 let current = manager.getProperty(key: "gamemode")
                                 let useNumbers = Int(current) != nil
                                 let newVal: String
                                 switch newValue {
                                 case 1: newVal = useNumbers ? "1" : "creative"
                                 case 2: newVal = useNumbers ? "2" : "adventure"
                                 case 3: newVal = useNumbers ? "3" : "spectator"
                                 default: newVal = useNumbers ? "0" : "survival"
                                 }
                                 manager.updateProperty(key: "gamemode", value: newVal)
                             }
                         )) {
                             Text("Survival").tag(0)
                             Text("Creative").tag(1)
                             Text("Adventure").tag(2)
                             Text("Spectator").tag(3)
                         }
                     } label: {
                         HStack {
                             let val = manager.getProperty(key: "gamemode").lowercased()
                             let text: String = {
                                 if val == "survival" || val == "0" { return "Survival" }
                                 if val == "creative" || val == "1" { return "Creative" }
                                 if val == "adventure" || val == "2" { return "Adventure" }
                                 if val == "spectator" || val == "3" { return "Spectator" }
                                 return "Survival"
                             }()
                             
                             Text(text)
                                .foregroundColor(.green)
                             Image(systemName: "chevron.up.chevron.down")
                                 .font(.caption)
                                 .foregroundColor(.green)
                         }
                     }
                }

                Divider()

                SettingRow(title: "Difficulty") {
                    Menu {
                        Picker("Difficulty", selection: Binding(
                            get: {
                                let hc = (manager.getProperty(key: "hardcore") as NSString).boolValue
                                if hc { return 4 }
                                
                                let val = manager.getProperty(key: "difficulty").lowercased()
                                if val == "peaceful" || val == "0" { return 0 }
                                if val == "easy" || val == "1" { return 1 }
                                if val == "normal" || val == "2" { return 2 }
                                if val == "hard" || val == "3" { return 3 }
                                return 2
                            },
                            set: { (newValue: Int) in
                                let currentDiff = manager.getProperty(key: "difficulty")
                                let useNumbers = Int(currentDiff) != nil
                                
                                if newValue == 4 {
                                    manager.updateProperty(key: "hardcore", value: "true")
                                    manager.updateProperty(key: "difficulty", value: useNumbers ? "3" : "hard")
                                } else {
                                    manager.updateProperty(key: "hardcore", value: "false")
                                    let newVal: String
                                    switch newValue {
                                    case 0: newVal = useNumbers ? "0" : "peaceful"
                                    case 1: newVal = useNumbers ? "1" : "easy"
                                    case 3: newVal = useNumbers ? "3" : "hard"
                                    default: newVal = useNumbers ? "2" : "normal"
                                    }
                                    manager.updateProperty(key: "difficulty", value: newVal)
                                }
                            }
                        )) {
                            Text("Peaceful").tag(0)
                            Text("Easy").tag(1)
                            Text("Normal").tag(2)
                            Text("Hard").tag(3)
                            Text("Hardcore").tag(4)
                        }
                    } label: {
                        HStack {
                            let text: String = {
                                let hc = (manager.getProperty(key: "hardcore") as NSString).boolValue
                                if hc { return "Hardcore" }
                                let val = manager.getProperty(key: "difficulty").lowercased()
                                if val == "peaceful" || val == "0" { return "Peaceful" }
                                if val == "easy" || val == "1" { return "Easy" }
                                if val == "normal" || val == "2" { return "Normal" }
                                if val == "hard" || val == "3" { return "Hard" }
                                return "Normal"
                            }()
                            
                            Text(text)
                               .foregroundColor(.green)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                    }
                }
                
                Divider()

                SettingRow(title: "Max Players") {
                    TextField("20", text: Binding(
                        get: { manager.getProperty(key: "max-players") },
                        set: { manager.updateProperty(key: "max-players", value: $0) }
                    ))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                }
                
                Divider()
                
                SettingRow(title: "View Distance") {
                    TextField("10", text: Binding(
                        get: { manager.getProperty(key: "view-distance") },
                        set: { manager.updateProperty(key: "view-distance", value: $0) }
                    ))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                }

                Divider()

                SettingRow(title: "Simulation Distance") {
                    TextField("10", text: Binding(
                        get: { manager.getProperty(key: "simulation-distance") },
                        set: { manager.updateProperty(key: "simulation-distance", value: $0) }
                    ))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                }

                Divider()

                SettingRow(title: "Whitelist") {
                    Toggle("", isOn: Binding(
                        get: { (manager.getProperty(key: "white-list") as NSString).boolValue },
                        set: { manager.updateProperty(key: "white-list", value: $0 ? "true" : "false") }
                    ))
                    .labelsHidden()
                }

                Divider()

                SettingRow(title: "MOTD") {
                    TextField("A Minecraft Server", text: Binding(
                        get: { manager.getProperty(key: "motd") },
                        set: { manager.updateProperty(key: "motd", value: $0) }
                    ))
                    .multilineTextAlignment(.trailing)
                }

                if packs.hasPacks {

                    if packs.needsHosting {
                        Divider()

                        SettingRow(title: "Serve Resource Packs From") {
                            Menu {
                                Picker("Serve Resource Packs From", selection: $packs.hosting) {
                                    ForEach(ResourcePackHosting.allCases) { option in
                                        Text(option.title).tag(option)
                                    }
                                }
                            } label: {
                                HStack {
                                    Text(packs.hosting.title)
                                        .foregroundColor(.green)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption)
                                        .foregroundColor(.green)
                                }
                            }
                        }
                    }

                    Divider()

                    SettingRow(title: "Require Resource Packs") {
                        Menu {
                            Picker("Require Resource Packs", selection: $packs.prompt) {
                                ForEach(ResourcePackPrompt.allCases) { option in
                                    Text(option.title).tag(option)
                                }
                            }
                        } label: {
                            HStack {
                                Text(packs.prompt.title)
                                    .foregroundColor(.green)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                        }
                    }

                    if let status = packs.status {
                        Divider()
                        Text(status)
                            .font(.footnote)
                            .foregroundColor(packs.statusIsError ? .red : .secondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }
            }
            .background(Color(UIColor.tertiarySystemBackground))
            .cornerRadius(12)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .onAppear { packs.reload() }
        .sheet(isPresented: $showingIconImporter) {
            ImagePicker(onPick: { image in
                manager.updateIcon(image)
                showingIconImporter = false
            }, onCancel: {
                showingIconImporter = false
            })
        }
    }
}

struct SettingRow<Content: View>: View {
    let title: String
    let content: Content
    
    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    
    var body: some View {
        HStack {
            Text(title)
                .foregroundColor(.primary)
            Spacer()
            content
                .frame(maxWidth: 150, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

struct AdvancedSettingsView: View {
    @ObservedObject var manager: ServerPropertiesManager
    @Environment(\.presentationMode) var presentationMode
    
    var body: some View {
        NavigationView {
            List {
                ForEach(manager.properties) { prop in
                    HStack {
                        Text(prop.key)
                        Spacer()
                        
                        let isBool = prop.value.lowercased() == "true" || prop.value.lowercased() == "false"
                        
                        if isBool {
                            Toggle("", isOn: Binding(
                                get: { prop.value.lowercased() == "true" },
                                set: { manager.updateProperty(key: prop.key, value: $0 ? "true" : "false") }
                            ))
                            .labelsHidden()
                            .toggleStyle(SwitchToggleStyle(tint: .green))
                        } else {
                            TextField("", text: Binding(
                                get: { prop.value },
                                set: { manager.updateProperty(key: prop.key, value: $0) }
                            ))
                            .multilineTextAlignment(.trailing)
                        }
                    }
                    .normalizedSeparator()
                }
            }
            .navigationTitle("Server Properties")
            .navigationBarItems(trailing: Button("Done") {
                presentationMode.wrappedValue.dismiss()
            })
        }
    }
}

struct TunnelLinks: View {
    let webURL: URL?
    let serverAddress: String
    @Environment(\.sizeCategory) private var sizeCategory

    private init(webURL: URL?, serverAddress: String) {
        self.webURL = webURL
        self.serverAddress = serverAddress
    }

    init(webURL: URL) {
        var parts = URLComponents(url: webURL, resolvingAgainstBaseURL: false)
        parts?.scheme = webURL.scheme == "https" ? "wss" : "ws"
        if parts?.path.isEmpty == true { parts?.path = "/" }
        self.init(webURL: webURL, serverAddress: parts?.string ?? webURL.absoluteString)
    }

    init(address playitAddress: String) {
        if let url = URL(string: playitAddress), url.host != nil,
           url.scheme == "https" || url.scheme == "http" {
            self.init(webURL: url)
        } else {
            self.init(webURL: nil, serverAddress: playitAddress)
        }
    }

    private func copyButton(_ title: LocalizedStringKey, value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.doc").accessibilityHidden(true)
                Text(title)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(BorderlessButtonStyle())
    }

    @ViewBuilder private var actions: some View {
        if let url = webURL {
            copyButton("Copy web URL", value: url.absoluteString)
            copyButton("Copy server URL", value: serverAddress)
        } else {
            copyButton("Copy server address", value: serverAddress)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Group {
                if let url = webURL {
                    Link(destination: url) {
                        let address = Text(verbatim: url.absoluteString).foregroundColor(.primary)
                        if #available(iOS 16, *) {
                            ViewThatFits(in: .horizontal) {
                                address.fixedSize()
                                address.font(.footnote).fixedSize()
                                address
                            }
                        } else {
                            address.font(.footnote)
                        }
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accentColor(.primary)
                } else {
                    Text(verbatim: serverAddress).foregroundColor(.primary)
                }
            }
            .multilineTextAlignment(.leading)
            .allowsTightening(true)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)

            if #available(iOS 16, *) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 18) { actions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 0) { actions }
                }
            } else if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 0) { actions }
            } else {
                HStack(spacing: 16) { actions }
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct EaglercraftTunnelCard: View {
    @ObservedObject private var cloudflare = EaglercraftTunnel.shared
    @AppStorage(TunnelingModel.selectedKey) private var service = "playit"
    @AppStorage("jessi.playit.lastaddress") private var playitAddress = ""
    @AppStorage("jessi.playit.status") private var playitStatus = ""
    #if JESSI_TUNNEL
    @ObservedObject private var pro = ProTunnel.shared
    #endif

    private var usingPro: Bool {
        #if JESSI_TUNNEL
        return pro.handlesEaglercraft
        #else
        return false
        #endif
    }

    private var hasPlayitAddress: Bool {
        service == "playit" && playitStatus == "Connected" && !playitAddress.isEmpty
    }

    private var bottomInset: CGFloat {
        #if JESSI_TUNNEL
        if usingPro && pro.allocationFailed { return 16 }
        if usingPro && pro.browserURL != nil { return 7 }
        #endif
        if case .online = cloudflare.state { return 7 }
        if cloudflare.state == .off && !usingPro && hasPlayitAddress { return 7 }
        return 16
    }

    var body: some View {
        if usingPro || cloudflare.state != .off || hasPlayitAddress {
            VStack(alignment: .leading, spacing: 8) {
                Text("Eaglercraft").font(.headline)
                switch cloudflare.state {
                case .downloading(let progress):
                    Text("Downloading Cloudflare...").foregroundColor(.secondary)
                    ProgressView(value: progress).progressViewStyle(LinearProgressViewStyle())
                case .starting:
                    HStack {
                        ProgressView()
                        Text("Connecting...").foregroundColor(.secondary)
                    }
                case .online(let address):
                    if let url = URL(string: address) {
                        TunnelLinks(webURL: url)
                    }
                case .failed(let message):
                    Text(message).foregroundColor(.orange)
                case .off:
                    #if JESSI_TUNNEL
                    if usingPro {
                        if let url = pro.browserURL {
                            TunnelLinks(webURL: url)
                        } else {
                            Text(pro.status).foregroundColor(.secondary)
                            if pro.allocationFailed && EaglercraftTunnel.isEnabled {
                                Button("Use Cloudflare for this session") { pro.useCloudflareOnce() }
                            }
                        }
                    }
                    #endif
                    if !usingPro && hasPlayitAddress {
                        TunnelLinks(address: playitAddress)
                    }
                }
                #if JESSI_TUNNEL
                if usingPro && pro.allocationFailed {
                    Button("Retry JESSI Pro") { pro.retryAllocation() }
                }
                #endif
            }
            .font(.subheadline)
            .padding([.horizontal, .top], 16)
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(UIColor.secondarySystemBackground))
            .cornerRadius(16)
            .padding(.horizontal, 16)
        }
    }
}

#if JESSI_TUNNEL
private struct JavaAddressCard: View {
    @ObservedObject private var tunnel = ProTunnel.shared

    var body: some View {
        if tunnel.selected && tunnel.running {
            VStack(alignment: .leading, spacing: 8) {
                Text("Minecraft Java").font(.headline)
                if tunnel.connected {
                    ProGameLinks()
                } else {
                    Text(tunnel.status).foregroundColor(.secondary)
                }
            }
            .padding([.horizontal, .top], 16)
            .padding(.bottom, tunnel.joinAddress == nil ? 16 : 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(UIColor.secondarySystemBackground))
            .cornerRadius(16)
            .padding(.horizontal, 16)
        }
    }
}
#endif

struct LaunchView: View {
    @EnvironmentObject var tourManager: TourManager
    @StateObject private var model: LaunchModel
    @State private var showAdvancedSettings = false
    @State private var backupSheet: ServerFolder?

    init(model: @autoclosure @escaping () -> LaunchModel = LaunchModel()) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 0) {
                    HStack {
                        Text("Server")
                            .font(.headline)
                            .foregroundColor(.primary)
                        Spacer()
                        
                        if model.servers.isEmpty {
                             Text("None").foregroundColor(.secondary)
                        } else {
                             if model.isRunning || model.closingAfterStop {
                                 Text(model.selectedServer)
                                     .foregroundColor(.green)
                             } else {
                                 Menu {
                                     Picker("Server", selection: $model.selectedServer) {
                                         ForEach(model.servers, id: \.self) { s in
                                             Text(s).tag(s)
                                         }
                                     }
                                 } label: {
                                     HStack {
                                         Text(model.selectedServer)
                                         Image(systemName: "chevron.up.chevron.down")
                                             .font(.caption)
                                     }
                                     .foregroundColor(.green)
                                 }
                             }
                        }
                    }
                    .padding(16)
                    
                    HStack(spacing: 12) {
                        Button(action: {
                            if model.selectedServer.isEmpty {
                                model.activeAlert = .noServer
                            } else {
                                model.start()
                            }
                        }) {
                            HStack(spacing: 8) {
                                if model.backupBlocksLaunch || model.isPreparingResourcePack || model.isEnablingJIT || model.isRestoringWebPage {
                                    ProgressView()
                                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                }
                                Text(model.backupBlocksLaunch ? "Restoring backup..." : model.isEnablingJIT ? "Enabling JIT..." : model.isRestoringWebPage ? "Preparing web page..." : model.isPreparingResourcePack ? "Preparing pack..." : "Start")
                                    .font(.system(size: 17, weight: .semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        .foregroundColor(.white)
                        .background(model.isRunning || model.backupBlocksLaunch || model.closingAfterStop
                                    || model.isPreparingResourcePack || model.isEnablingJIT || model.isRestoringWebPage
                                    ? Color.gray.opacity(0.4) : Color.green)
                        .cornerRadius(12)
                        .disabled(model.isRunning || model.backupBlocksLaunch || model.closingAfterStop
                                  || model.isInstallingJVM || model.isPreparingResourcePack
                                  || model.isEnablingJIT || model.isRestoringWebPage)

                        Button(action: {
                            if model.stopWillCloseApp {
                                model.activeAlert = .stopConfirm
                            } else {
                                model.stop()
                            }
                        }) {
                            Text("Stop")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .foregroundColor(.white)
                        .background(model.isRunning ? Color.red : Color.gray.opacity(0.35))
                        .cornerRadius(12)
                        .disabled(!model.isRunning || model.closingAfterStop)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)

                    if model.isInstallingJVM {
                        VStack(spacing: 8) {
                            Text(model.jvmInstallStatus)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            ProgressView(value: model.jvmInstallProgress)
                                .progressViewStyle(LinearProgressViewStyle())
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                    }

                    if model.isRestoringWebPage {
                        VStack(spacing: 8) {
                            Text(model.webPageStatus)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            ProgressView(value: model.webPageProgress)
                                .progressViewStyle(LinearProgressViewStyle())
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                    }
                }
                .background(Color(UIColor.secondarySystemBackground))
                .cornerRadius(16)
                .padding(.horizontal, 16)
                .padding(.top, 16)

                if model.isHostingEaglercraft {
                    EaglercraftTunnelCard()
                }
                #if JESSI_TUNNEL
                if !model.isHostingEaglercraft { JavaAddressCard() }
                #endif

                HStack {
                    Text("Console")
                        .font(.headline)
                    Spacer()
                    Button(action: { model.copyConsole() }) {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundColor(.primary)

                    Button(action: { model.clearConsole() }) {
                        Label("Clear", systemImage: "trash")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.red)
                    }
                }
                .padding(.horizontal, 16)

                ConsolePanel(text: $model.consoleText, reset: model.consoleReset)
                    .frame(height: 250)
                    .padding(.horizontal, 16)

                HStack(alignment: .bottom, spacing: 0) {
                    DoneToolbarTextField(
                        text: $model.commandText,
                        placeholder: "Enter command",
                        textAlignment: .left,
                        font: UIFont.systemFont(ofSize: 15),
                        onSubmit: {
                            if model.isRunning {
                                model.sendCommand()
                            }
                        },
                        returnKeyType: .send
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.leading, 12)
                    .padding(.vertical, 12)
                    
                    Button(action: { model.sendCommand() }) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .foregroundColor(model.commandText.isEmpty ? .secondary : .green)
                    }
                    .disabled(!model.isRunning || model.commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .background(Color(UIColor.secondarySystemBackground))
                .cornerRadius(12)
                .padding(.horizontal, 16)

                if model.servers.isEmpty {
                    Text("You haven't created any servers yet! Go create one in the Servers tab.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                if let manager = model.propertiesManager {
                    QuickSettingsView(manager: manager)
                        .id(manager.serverRoot.path)
                    
                    Button(action: { showAdvancedSettings = true }) {
                        Text("Advanced Settings")
                            .font(.headline)
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.green)
                            .cornerRadius(14)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, createButtonBottomPadding)
                }
            }
        }
        .navigationTitle("Launch")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    backupSheet = ServerFolder(name: model.selectedServer)
                } label: {
                    Image(systemName: "folder")
                        .foregroundColor(.green)
                }
                .accessibilityLabel("Backups")
                .disabled(model.selectedServer.isEmpty)
            }
        }
        .hostedAlert(item: $model.activeAlert) { alert in
            switch alert {
            case .analyticsConsent:
                return Alert(
                    title: Text("Do you wish to provide anonymous analytics data to the developers of JESSI?"),
                    message: Text(JessiAnalytics.disclosure),
                    primaryButton: .default(Text("Yes")) { model.answerAnalyticsPrompt(true) },
                    secondaryButton: .cancel(Text("No")) { model.answerAnalyticsPrompt(false) }
                )
            case .mspj(let message):
                return Alert(
                    title: Text("Homosexuality Detected"),
                    message: Text(message),
                    dismissButton: .default(Text("Bootloop Device"))
                )
            case .noServer:
                return Alert(
                    title: Text("No server selected"),
                    message: Text("Create a server in the Servers tab first."),
                    dismissButton: .default(Text("OK"))
                )
            case .stopConfirm:
                return Alert(
                    title: Text("Stop server?"),
                    message: Text("Are you sure you want to stop the server?"),
                    primaryButton: .destructive(Text("Stop")) {
                        model.stop(closeAppAfterward: true)
                    },
                    secondaryButton: .cancel(Text("Cancel"))
                )
            case .jitNotEnabled:
                if #available(iOS 17.4, *) {
                    return Alert(
                        title: Text("JIT Not Enabled"),
                        message: Text("JIT is not enabled. The app may crash if you start the server."),
                        primaryButton: .default(Text("Open Settings")) {
                            tourManager.selectedTab = 2
                        },
                        secondaryButton: .destructive(Text("Start Anyway")) {
                            model.startServer()
                        }
                    )
                }
                return Alert(
                    title: Text("JIT Not Enabled"),
                    message: Text("JIT is not enabled. The app may crash if you start the server."),
                    primaryButton: .cancel(Text("Cancel")),
                    secondaryButton: .destructive(Text("Start Anyway")) {
                        model.startServer()
                    }
                )
            case .jitAutoEnableFailed(let message):
                return Alert(
                    title: Text("AutoJIT failed"),
                    message: Text("\(message)\n\nThe app may crash if you start the server without JIT."),
                    primaryButton: .default(Text("OK")),
                    secondaryButton: .destructive(Text("Start Anyway")) {
                        model.startServer()
                    }
                )
            case .serverJITFailed(let message):
                return Alert(
                    title: Text("JIT Not Enabled"),
                    message: Text("\(message)\n\nMake sure your loopback VPN is connected, then start the server again."),
                    dismissButton: .default(Text("OK"))
                )
            case .runtime(let message):
                return Alert(
                    title: Text("No JVM Installed"),
                    message: Text(message),
                    dismissButton: .default(Text("OK"))
                )
            case .jvmInstallOffer(let version):
                if ProcessInfo.processInfo.isMacCatalystApp {
                    return Alert(
                        title: Text("Java \(version) Required"),
                        message: Text("This server needs Java \(version), which isn't installed on this Mac. Install a Java \(version) JDK (for example Eclipse Temurin), then start the server again."),
                        dismissButton: .default(Text("OK"))
                    )
                }
                return Alert(
                    title: Text("Java \(version) Required"),
                    message: Text("This server requires Java \(version), which is not currently installed."),
                    primaryButton: .default(Text("Install")) {
                        model.installMissingJVM(version: version)
                    },
                    secondaryButton: .cancel()
                )
            case .jvmMismatch(let selected, let required):
                return Alert(
                    title: Text("Wrong Java Version"),
                    message: Text("Your settings have Java \(selected) selected, but this server requires Java \(required). Launch anyway with Java \(selected), or switch to Java \(required)?"),
                    primaryButton: .default(Text("Use Java \(required)")) {
                        model.switchJVMAndStart(required)
                    },
                    secondaryButton: .destructive(Text("Launch Anyway")) {
                        model.startServerWithJVM(selected)
                    }
                )
            }
        }
        .hostedSheet(item: $backupSheet) { folder in
            if let server = model.selectedServerDirectory, server.lastPathComponent == folder.name {
                ServerBackupsView(manager: model.backups, server: server, launch: model)
            }
        }
        .hostedSheet(isPresented: $showAdvancedSettings) {
            if let manager = model.propertiesManager {
                AdvancedSettingsView(manager: manager)
            }
        }
        .onAppear {
            let appearance = UINavigationBarAppearance()
            appearance.configureWithDefaultBackground()
            UINavigationBar.appearance().standardAppearance = appearance
            if #available(iOS 15.0, *) {
                UINavigationBar.appearance().scrollEdgeAppearance = nil
            }
            if #available(iOS 15.0, *) {
                UINavigationBar.appearance().compactAppearance = appearance
            }

            model.reloadServers()
        }
        .overlay(
            Group {
                if tourManager.tourState == 4 {
                    VStack {
                        Spacer()
                        VStack(spacing: 16) {
                            Text("Step 3: Launch your Server")
                                .font(.headline)
                            
                            if JITEnabler.isJITUsable || JessiWorkerHost.shouldUseWorkers {
                                Text("Your server is ready to go! Make sure that the correct server is selected, then tap the Start button.")
                                    .multilineTextAlignment(.center)
                                    .font(.subheadline)
                            } else {
                                Text("Your server is ready to go! However, before you start your server, make sure that you have JIT enabled.")
                                    .multilineTextAlignment(.center)
                                    .font(.subheadline)
                            }
                            
                            Button(action: {
                                tourManager.nextStep()
                            }) {
                                Text("Finish Tour")
                                    .font(.system(size: 17, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 16)
                            }
                            .foregroundColor(.white)
                            .background(Color.green)
                            .cornerRadius(14)
                        }
                        .padding()
                        .background(Color(UIColor.secondarySystemBackground))
                        .cornerRadius(16)
                        .shadow(radius: 10)
                        .padding()
                    }
                }
            }
        )
    }

    private var createButtonBottomPadding: CGFloat {
        24
    }
}

private struct ConsolePanel: View {
    @Binding var text: String
    let reset: Int

    var body: some View {
        ZStack(alignment: .topLeading) {
            ConsoleTextView(text: $text, reset: reset)
            if text.isEmpty {
                Text("Console output will appear here.")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(16)
            }
        }
        .background(Color(UIColor.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color(UIColor.separator), lineWidth: 1)
        )
    }
}

private struct ConsoleTextView: UIViewRepresentable {
    @Binding var text: String
    let reset: Int

    func makeCoordinator() -> Coordinator { Coordinator(reset: reset) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView(frame: .zero)
        tv.delegate = context.coordinator
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .clear
        tv.textColor = UIColor.label
        tv.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        tv.textContainer.lineBreakMode = .byCharWrapping
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let didReset = context.coordinator.reset != reset
        if didReset {
            context.coordinator.reset = reset
            context.coordinator.following = true
            context.coordinator.userScrolling = false
        }
        guard uiView.text != text || didReset else { return }

        let oldOffset = uiView.contentOffset

        let previous = uiView.text as NSString
        let updated = text as NSString
        if previous.length > 0, updated.length >= previous.length,
           updated.compare(previous as String, options: .literal, range: NSRange(location: 0, length: previous.length)) == .orderedSame {
            let suffix = updated.substring(from: previous.length)
            uiView.textStorage.append(NSAttributedString(string: suffix, attributes: uiView.typingAttributes))
        } else {
            uiView.text = text
        }
        uiView.layoutManager.ensureLayout(for: uiView.textContainer)
        uiView.layoutIfNeeded()

        if context.coordinator.following && !context.coordinator.userScrolling {
            let bottom = max(-uiView.adjustedContentInset.top,
                             uiView.contentSize.height + uiView.adjustedContentInset.bottom - uiView.bounds.height)
            uiView.setContentOffset(CGPoint(x: oldOffset.x, y: bottom), animated: false)
        } else if !context.coordinator.userScrolling {
            let maxOffsetY = max(-uiView.adjustedContentInset.top,
                                 uiView.contentSize.height + uiView.adjustedContentInset.bottom - uiView.bounds.height)
            uiView.setContentOffset(CGPoint(x: oldOffset.x, y: min(oldOffset.y, maxOffsetY)), animated: false)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var reset: Int
        var following = true
        var userScrolling = false

        init(reset: Int) { self.reset = reset }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            userScrolling = true
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard userScrolling else { return }
            let bottom = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom
            following = scrollView.contentOffset.y + scrollView.bounds.height >= bottom - 24
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { userScrolling = false }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            userScrolling = false
        }
    }
}
