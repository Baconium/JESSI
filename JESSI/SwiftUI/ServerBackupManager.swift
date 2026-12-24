import Combine
import Foundation

nonisolated struct ServerBackupSettings: Codable, Equatable {
    struct Interval: Codable, Equatable {
        var months = 0
        var weeks = 0
        var days = 0
        var hours = 1
        var minutes = 0

        var isValid: Bool {
            [months, weeks, days, hours, minutes].allSatisfy { (0...9999).contains($0) }
        }

        var isEmpty: Bool { max(months, weeks, days, hours, minutes) == 0 }

        func next(after date: Date) -> Date? {
            guard isValid, !isEmpty else { return nil }
            let components = DateComponents(month: months, day: weeks * 7 + days, hour: hours, minute: minutes)
            return Calendar.current.date(byAdding: components, to: date)
        }
    }

    var enabled = true
    var interval = Interval()
    var retention = 10
    var scope = ServerBackupScope.everything

    private var storedBackUpOnServerStop: Bool?

    var backUpOnServerStop: Bool {
        get { storedBackUpOnServerStop ?? true }
        set { storedBackUpOnServerStop = newValue ? nil : false }
    }
}

final class ServerBackupManager: ObservableObject {
    struct Operation {
        enum Kind {
            case scheduled, manual, serverStop, restore
        }

        let server: URL
        let kind: Kind
        var restoring: Bool { kind == .restore }
    }

    private struct StopBackup {
        let server: URL
        let completion: () -> Void
    }

    private struct GlobalConfiguration: Codable {
        var settings = ServerBackupSettings()
        var scheduleChangedAt = Date.distantPast
    }

    private struct ServerConfiguration: Codable {
        var usesGlobalSettings = true
        var customSettings: ServerBackupSettings?
        var scheduleChangedAt = Date.distantPast
        var lastCompleted: Date?
        var needsStopBackupAfterExit: Bool?
    }

    @Published private(set) var operation: Operation?
    @Published private(set) var revision = 0
    @Published private(set) var error: String?

    private let service: JessiServerService
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "com.baconmania.jessi.backups", qos: .utility)
    private let globalKey = "jessi.backups.global"
    private var global = GlobalConfiguration()
    private var configuration: ServerConfiguration?
    private var selectedServer: URL?
    private var retryAfter = Date.distantPast
    private var progress: Progress?
    private var pendingStopBackup: StopBackup?
    private var timer: AnyCancellable?
    var launchInProgress: (() -> Bool)?

    init(service: JessiServerService, defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        if let data = defaults.data(forKey: globalKey),
           let configuration = try? JSONDecoder().decode(GlobalConfiguration.self, from: data) {
            global = configuration
        }
        timer = Timer.publish(every: 10, on: .main, in: .common).autoconnect().sink { [weak self] date in
            self?.runDueBackup(at: date)
        }
    }

    func blocksServerStart(for server: URL?) -> Bool {
        if operation?.restoring == true { return true }
        guard let server else { return false }
        return pendingStopBackup?.server == server || (operation?.kind == .serverStop && operation?.server == server)
    }

    func select(_ server: URL?) {
        guard selectedServer != server else { return }
        progress?.cancel()
        let abandonedStopBackup = pendingStopBackup
        pendingStopBackup = nil
        abandonedStopBackup?.completion()
        selectedServer = server
        configuration = nil
        retryAfter = .distantPast
        error = nil
        guard let server else { return }
        do {
            configuration = try readConfiguration(for: server)
            if configuration?.needsStopBackupAfterExit == true {
                backUpAfterStop(for: server)
            }
            runDueBackup()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func settings(for server: URL) throws -> (settings: ServerBackupSettings, usesGlobal: Bool) {
        let configuration = try configuration(for: server)
        return (effectiveSettings(for: configuration), configuration.usesGlobalSettings)
    }

    func setUsesGlobal(_ usesGlobal: Bool, for server: URL) throws -> ServerBackupSettings {
        var configuration = try configuration(for: server)
        guard configuration.usesGlobalSettings != usesGlobal else { return effectiveSettings(for: configuration) }
        if !usesGlobal, configuration.customSettings == nil {
            configuration.customSettings = global.settings
        }
        configuration.usesGlobalSettings = usesGlobal
        configuration.scheduleChangedAt = Date()
        try writeConfiguration(configuration, for: server)
        self.configuration = configuration
        settingsChanged(for: server)
        return effectiveSettings(for: configuration)
    }

    func saveSettings(_ settings: ServerBackupSettings, for server: URL) throws {
        var configuration = try configuration(for: server)
        guard settings.interval.isValid, (1...9999).contains(settings.retention) else {
            throw ServerBackupArchive.failure("Enter valid backup interval/number of backups to keep.")
        }
        let previous = effectiveSettings(for: configuration)
        guard previous != settings else { return }
        let reschedule = previous.enabled != settings.enabled || previous.interval != settings.interval
        if configuration.usesGlobalSettings {
            var updated = global
            updated.settings = settings
            if reschedule { updated.scheduleChangedAt = Date() }
            defaults.set(try JSONEncoder().encode(updated), forKey: globalKey)
            global = updated
        } else {
            configuration.customSettings = settings
            if reschedule { configuration.scheduleChangedAt = Date() }
            try writeConfiguration(configuration, for: server)
            self.configuration = configuration
        }
        settingsChanged(for: server)
    }

    private func settingsChanged(for server: URL) {
        if operation?.kind == .scheduled, operation?.server == server { progress?.cancel() }
        retryAfter = .distantPast
        error = nil
    }

    private func effectiveSettings(for configuration: ServerConfiguration) -> ServerBackupSettings {
        if !configuration.usesGlobalSettings, let custom = configuration.customSettings { return custom }
        return global.settings
    }

    private func configuration(for server: URL) throws -> ServerConfiguration {
        guard selectedServer == server else { throw ServerBackupArchive.failure("This server is no longer selected.") }
        if let configuration { return configuration }
        return try readConfiguration(for: server)
    }

    private func readConfiguration(for server: URL) throws -> ServerConfiguration {
        let file = ServerBackupArchive.directory(for: server).appendingPathComponent(".settings.json")
        do {
            return try JSONDecoder().decode(ServerConfiguration.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return ServerConfiguration()
        }
    }

    private func writeConfiguration(_ configuration: ServerConfiguration, for server: URL) throws {
        let directory = try ServerBackupArchive.prepareDirectory(for: server)
        try JSONEncoder().encode(configuration).write(to: directory.appendingPathComponent(".settings.json"), options: .atomic)
    }

    func runDueBackup(at now: Date = Date()) {
        guard operation == nil, let server = selectedServer, let configuration, now >= retryAfter else { return }
        let settings = effectiveSettings(for: configuration)
        var start = max(configuration.lastCompleted ?? .distantPast, configuration.scheduleChangedAt)
        if configuration.usesGlobalSettings { start = max(start, global.scheduleChangedAt) }
        guard settings.enabled, let next = settings.interval.next(after: start), next <= now else { return }

        beginBackup(for: server, settings: settings, kind: .scheduled)
    }

    func backUpNow(for server: URL) throws {
        guard operation == nil else { throw ServerBackupArchive.failure("Wait for the current backup operation to finish.") }
        let settings = effectiveSettings(for: try configuration(for: server))
        beginBackup(for: server, settings: settings, kind: .manual)
    }

    func rememberStopBeforeAppExit(for server: URL) {
        guard server == selectedServer, var configuration, configuration.needsStopBackupAfterExit != true else { return }
        let settings = effectiveSettings(for: configuration)
        guard settings.enabled, settings.backUpOnServerStop else { return }

        configuration.needsStopBackupAfterExit = true
        do {
            try writeConfiguration(configuration, for: server)
            self.configuration = configuration
        } catch {
            self.error = error.localizedDescription
            NSLog("[JESSI] Could not save the pending stop backup: %@", error.localizedDescription)
        }
    }

    func backUpAfterStop(for server: URL, completion: @escaping () -> Void = {}) {
        guard server == selectedServer, !service.isRunning, configuration != nil else {
            completion()
            return
        }
        pendingStopBackup = StopBackup(server: server, completion: completion)
        runPendingStopBackup()
    }

    private func runPendingStopBackup() {
        guard operation == nil, let request = pendingStopBackup else { return }
        pendingStopBackup = nil
        guard request.server == selectedServer, !service.isRunning, var configuration else {
            request.completion()
            return
        }

        let settings = effectiveSettings(for: configuration)
        if settings.enabled, settings.backUpOnServerStop {
            beginBackup(for: request.server, settings: settings, kind: .serverStop, completion: request.completion)
        } else {
            if configuration.needsStopBackupAfterExit == true {
                configuration.needsStopBackupAfterExit = nil
                saveProgress(configuration, for: request.server)
            }
            request.completion()
        }
    }

    private func beginBackup(for server: URL, settings: ServerBackupSettings, kind: Operation.Kind,
                             completion: (() -> Void)? = nil) {
        let progress = Progress()
        self.progress = progress
        error = nil
        operation = Operation(server: server, kind: kind)
        queue.async { [weak self] in
            let result = Result {
                try ServerBackupArchive.create(for: server, scope: settings.scope, retention: settings.retention,
                                               progress: progress)
            }
            DispatchQueue.main.async {
                self?.finishBackup(for: server, kind: kind, result: result)
                completion?()
                self?.runPendingStopBackup()
            }
        }
    }

    private func finishBackup(for server: URL, kind: Operation.Kind, result: Result<Void, Error>) {
        defer {
            progress = nil
            operation = nil
            revision += 1
        }
        guard server == selectedServer, progress?.isCancelled != true else { return }
        switch result {
        case .success:
            retryAfter = .distantPast
            error = nil
            if var configuration {
                configuration.lastCompleted = Date()
                if kind == .serverStop { configuration.needsStopBackupAfterExit = nil }
                saveProgress(configuration, for: server)
            }
        case .failure(let error):
            retryAfter = Date().addingTimeInterval(60)
            self.error = error.localizedDescription
            NSLog("[JESSI] Backup of %@ failed: %@", server.lastPathComponent, error.localizedDescription)
        }
    }

    private func saveProgress(_ configuration: ServerConfiguration, for server: URL) {
        self.configuration = configuration
        do { try writeConfiguration(configuration, for: server) }
        catch { self.error = error.localizedDescription }
    }

    func restore(_ backup: ServerBackup, to server: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        guard selectedServer == server, operation == nil, !service.isRunning, launchInProgress?() != true else {
            completion(.failure(ServerBackupArchive.failure("Stop the server, then wait for the current backup to finish before restoring.")))
            return
        }
        operation = Operation(server: server, kind: .restore)
        queue.async { [weak self] in
            let result = Result { try ServerBackupArchive.restore(backup, to: server) }
            DispatchQueue.main.async {
                self?.operation = nil
                completion(result)
                self?.runPendingStopBackup()
            }
        }
    }
}
