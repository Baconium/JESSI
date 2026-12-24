import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#endif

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
    var cloudAccount: String?
    private var storedLocalRetention: Int?

    var localRetention: Int {
        get { storedLocalRetention ?? min(3, retention) }
        set { storedLocalRetention = newValue }
    }

    private var storedBackUpOnServerStop: Bool?

    var backUpOnServerStop: Bool {
        get { storedBackUpOnServerStop ?? true }
        set { storedBackUpOnServerStop = newValue ? nil : false }
    }
}

final class ServerBackupManager: ObservableObject {
    struct Operation {
        enum Kind {
            case scheduled, manual, serverStop, upload, restore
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
    #if canImport(UIKit)
    @Published private(set) var cloudEntries: [ServerBackupCloudEntry] = []
    @Published private(set) var cloudError: String?
    @Published private(set) var uploadingToCloud = false
    private let cloud = ServerBackupCloud()
    private var cloudRetryAfter = Date.distantPast
    private var cloudRefresh: Task<Void, Never>?
    private var listedCloudAccount: String?
    private var activationObserver: AnyCancellable?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTimeExpired = false
    private var child: JessiChildProcess?
    #endif
    var launchInProgress: (() -> Bool)?

    init(service: JessiServerService, defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        if let data = defaults.data(forKey: globalKey),
           let configuration = try? JSONDecoder().decode(GlobalConfiguration.self, from: data) {
            global = configuration
        }
        timer = Timer.publish(every: 10, on: .main, in: .common).autoconnect().sink { [weak self] date in
            self?.tick(at: date)
        }
        #if canImport(UIKit)
        activationObserver = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.tick() }
        #endif
    }

    func blocksServerStart(for server: URL?) -> Bool {
        if operation?.restoring == true { return true }
        guard let server else { return false }
        return pendingStopBackup?.server == server || (operation?.kind == .serverStop && operation?.server == server)
    }

    func select(_ server: URL?) {
        guard selectedServer != server else { return }
        cancelBackup()
        let abandonedStopBackup = pendingStopBackup
        pendingStopBackup = nil
        abandonedStopBackup?.completion()
        selectedServer = server
        configuration = nil
        #if canImport(UIKit)
        cloudRefresh?.cancel()
        cloudEntries = []
        cloudError = nil
        cloudRetryAfter = .distantPast
        #endif
        retryAfter = .distantPast
        error = nil
        guard let server else { return }
        do {
            configuration = try readConfiguration(for: server)
            if configuration?.needsStopBackupAfterExit == true {
                backUpAfterStop(for: server)
            }
            tick()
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
        let previous = effectiveSettings(for: configuration)
        if !usesGlobal, configuration.customSettings == nil {
            configuration.customSettings = global.settings
        }
        configuration.usesGlobalSettings = usesGlobal
        configuration.scheduleChangedAt = Date()
        try writeConfiguration(configuration, for: server)
        self.configuration = configuration
        let current = effectiveSettings(for: configuration)
        settingsChanged(for: server, cloudAccountChanged: previous.cloudAccount != current.cloudAccount)
        return current
    }

    func saveSettings(_ settings: ServerBackupSettings, for server: URL) throws {
        var configuration = try configuration(for: server)
        guard settings.interval.isValid, (1...9999).contains(settings.retention),
              (0...9999).contains(settings.localRetention) else {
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
        settingsChanged(for: server, cloudAccountChanged: previous.cloudAccount != settings.cloudAccount)
    }

    private func settingsChanged(for server: URL, cloudAccountChanged: Bool) {
        if operation?.server == server, cloudAccountChanged || operation?.kind == .scheduled || operation?.kind == .upload {
            cancelBackup()
        }
        #if canImport(UIKit)
        cloudRetryAfter = .distantPast
        #endif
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

    private func tick(at date: Date = Date()) {
        runDueBackup(at: date)
        #if canImport(UIKit)
        _ = beginCloudUpload()
        #endif
    }

    func runDueBackup(at now: Date = Date()) {
        guard operation == nil, let server = selectedServer, let configuration, now >= retryAfter,
              service.isRunning, let directory = service.activeServerDir,
              URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.path == server.path else { return }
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
        #if canImport(UIKit)
        if operation?.kind == .upload || uploadingToCloud { cancelBackup() }
        #endif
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
        #if canImport(UIKit)
        backgroundTimeExpired = false
        let upload = uploadJob(for: settings)
        cloudError = nil
        let cloudAccount = upload?.account.id
        #else
        let cloudAccount: String? = nil
        #endif

        let finished: (Result<Void, Error>, Bool) -> Void = { [weak self] result, delegatedUpload in
            self?.finishBackup(for: server, kind: kind, result: result)
            #if canImport(UIKit)
            if delegatedUpload, self?.selectedServer == server { self?.refreshCloud(for: server) }
            #endif
            self?.runPendingStopBackup()
            #if canImport(UIKit)
            if !delegatedUpload, case .success = result, cloudAccount != nil, self?.selectedServer == server,
               self?.beginCloudUpload(completion: completion) == true { return }
            #endif
            completion?()
        }
        #if canImport(UIKit)
        if keepalivemgr.shared.usesChildForBackups {
            let request = ServerBackupChildRequest(scope: settings.scope, retention: settings.retention, upload: upload)
            do {
                child = try startChild(for: server, request: request, progress: progress) { [weak self] code, error in
                    if code == ServerBackupChildRequest.uploadFailed {
                        self?.recordCloudFailure(error, for: server, progress: progress)
                        finished(.success(()), true)
                    } else if let error {
                        finished(.failure(error), upload != nil)
                    } else {
                        finished(.success(()), upload != nil)
                    }
                }
                return
            } catch {
                NSLog("[JESSI] Could not start backup child: %@", error.localizedDescription)
            }
        }
        beginBackgroundTask(for: progress)
        #endif
        queue.async {
            let result = Result {
                try ServerBackupArchive.create(for: server, scope: settings.scope, retention: settings.retention,
                                               progress: progress, cloudAccount: cloudAccount)
            }
            DispatchQueue.main.async { finished(result, false) }
        }
    }

    private func cancelBackup() {
        progress?.cancel()
        #if canImport(UIKit)
        child?.terminate()
        #endif
    }

    #if canImport(UIKit)
    private func beginBackgroundTask(for progress: Progress) {
        keepalivemgr.shared.prepareForBackupWork()
        backgroundTimeExpired = false
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Server backup") { [weak self] in
            guard let self, self.progress === progress else { return }
            if !keepalivemgr.shared.keepsAppRunningInBackground {
                self.backgroundTimeExpired = !progress.isCancelled
                progress.cancel()
            }
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func startChild(for server: URL, request: ServerBackupChildRequest, progress: Progress,
                            completion: @escaping (Int32, Error?) -> Void) throws -> JessiChildProcess {
        let input = try JSONEncoder().encode(request)
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("jessi-backup-\(UUID().uuidString).log")
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        defer { try? pipe.fileHandleForWriting.close() }
        reader.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            guard data.contains(1) else { return }
            DispatchQueue.main.async {
                guard let self, self.progress === progress, self.child != nil else { return }
                self.uploadingToCloud = true
            }
        }
        do {
            return try JessiChildProcess.spawn(["--server-backup", server.path], logURL: log, input: input,
                                              statusPipe: pipe) { code in
                reader.readabilityHandler = nil
                let message = (try? String(contentsOf: log, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                try? FileManager.default.removeItem(at: log)
                if code == 0 {
                    completion(code, nil)
                } else {
                    let detail = message.flatMap { $0.isEmpty ? nil : $0 } ?? "Backup process exited with code \(code)."
                    completion(code, ServerBackupArchive.failure(detail))
                }
            }
        } catch {
            reader.readabilityHandler = nil
            try? FileManager.default.removeItem(at: log)
            throw error
        }
    }

    var isSignedInToPro: Bool { ServerBackupCloud.signedIn }

    func isCloudEnabled(_ settings: ServerBackupSettings) -> Bool {
        guard let id = settings.cloudAccount else { return false }
        return (try? ServerBackupCloud.account().id) == id
    }

    func setCloudEnabled(_ value: Bool, for server: URL) throws -> ServerBackupSettings {
        var settings = try settings(for: server).settings
        settings.cloudAccount = value ? try ServerBackupCloud.account().id : nil
        try saveSettings(settings, for: server)
        return settings
    }

    func refreshCloud(for server: URL) {
        cloudRefresh?.cancel()
        guard server == selectedServer, let account = try? ServerBackupCloud.account() else {
            cloudEntries = []
            listedCloudAccount = nil
            return
        }
        if listedCloudAccount != account.id {
            cloudEntries = []
            cloudError = nil
            listedCloudAccount = account.id
        }
        cloudRefresh = Task { [weak self] in
            guard let self else { return }
            do {
                let entries = try await cloud.list(account, server: server)
                guard !Task.isCancelled, selectedServer == server, (try? ServerBackupCloud.account()) == account else { return }
                cloudEntries = entries
            } catch {
                guard !Task.isCancelled, selectedServer == server, (try? ServerBackupCloud.account()) == account else { return }
                cloudError = error.localizedDescription
            }
        }
    }

    private func uploadJob(for settings: ServerBackupSettings) -> ServerBackupUploadJob? {
        guard let id = settings.cloudAccount, let account = try? ServerBackupCloud.account(), id == account.id else {
            return nil
        }
        return ServerBackupUploadJob(account: account, retention: settings.retention, localRetention: settings.localRetention)
    }

    private func beginCloudUpload(completion: (() -> Void)? = nil) -> Bool {
        guard operation == nil, let server = selectedServer, let configuration, Date() >= cloudRetryAfter,
              let job = uploadJob(for: effectiveSettings(for: configuration)) else { return false }
        do {
            guard try ServerBackupArchive.pendingUploads(for: server).contains(where: { $0.1.account == job.account.id }) else {
                return false
            }
        } catch {
            cloudError = error.localizedDescription
            cloudRetryAfter = Date().addingTimeInterval(60)
            return false
        }

        let progress = Progress()
        self.progress = progress
        operation = Operation(server: server, kind: .upload)
        uploadingToCloud = true
        backgroundTimeExpired = false
        cloudError = nil
        let finished: (Error?) -> Void = { [weak self] error in
            guard let self else { completion?(); return }
            recordCloudFailure(error, for: server, progress: progress)
            endBackgroundTask()
            child = nil
            self.progress = nil
            uploadingToCloud = false
            operation = nil
            revision += 1
            if selectedServer == server { refreshCloud(for: server) }
            completion?()
            runPendingStopBackup()
        }
        if keepalivemgr.shared.usesChildForBackups {
            let request = ServerBackupChildRequest(scope: nil, retention: job.retention, upload: job)
            do {
                child = try startChild(for: server, request: request, progress: progress) { _, error in finished(error) }
                return true
            } catch {
                NSLog("[JESSI] Could not start backup upload child: %@", error.localizedDescription)
            }
        }
        beginBackgroundTask(for: progress)
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    try await job.run(for: server, progress: progress)
                }.value
                finished(nil)
            } catch {
                finished(error)
            }
        }
        return true
    }

    private func recordCloudFailure(_ error: Error?, for server: URL, progress: Progress) {
        guard let error, selectedServer == server, !progress.isCancelled || backgroundTimeExpired else { return }
        cloudError = "Cloud upload pending. " + error.localizedDescription
        cloudRetryAfter = Date().addingTimeInterval(60)
    }

    func restoreCloud(_ entry: ServerBackupCloudEntry, to server: URL, previousPassword: String? = nil,
                      completion: @escaping (Result<Void, Error>) -> Void) {
        guard canRestore(to: server) else {
            completion(.failure(restoreUnavailable()))
            return
        }
        let account: ServerBackupCloud.Account
        do { account = try ServerBackupCloud.account() }
        catch { completion(.failure(error)); return }
        guard let key = account.session.backupKey else {
            completion(.failure(ServerBackupArchive.failure("Sign back in to unlock cloud backups.")))
            return
        }

        let progress = Progress()
        self.progress = progress
        operation = Operation(server: server, kind: .restore)
        beginBackgroundTask(for: progress)
        Task {
            let temp = FileManager.default.temporaryDirectory
            let encrypted = temp.appendingPathComponent(UUID().uuidString)
            let unpacked = temp.appendingPathComponent(UUID().uuidString)
            defer {
                try? FileManager.default.removeItem(at: encrypted)
                try? FileManager.default.removeItem(at: unpacked)
                endBackgroundTask()
                self.progress = nil
                operation = nil
                runPendingStopBackup()
            }
            let result: Result<Void, Error>
            do {
                try await cloud.download(entry, to: encrypted, account: account, progress: progress)
                try await fileWork {
                    let passwordKey: Data
                    if let previousPassword, let email = account.session.email {
                        passwordKey = try ServerBackupCipher.passwordKey(previousPassword, email: email)
                    } else {
                        passwordKey = key
                    }
                    try ServerBackupCipher.transfer(from: encrypted, to: unpacked, passwordKey: passwordKey,
                                                    identity: entry.identity, encrypting: false, progress: progress)
                }
                guard !progress.isCancelled, selectedServer == server, (try? ServerBackupCloud.account()) == account else {
                    throw CancellationError()
                }
                try await fileWork { try ServerBackupArchive.restore(archiveAt: unpacked, to: server) }
                result = .success(())
            } catch { result = .failure(error) }
            completion(result)
        }
    }

    private func fileWork(_ work: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }
    #endif

    private func finishBackup(for server: URL, kind: Operation.Kind, result: Result<Void, Error>) {
        defer {
            #if canImport(UIKit)
            endBackgroundTask()
            child = nil
            uploadingToCloud = false
            #endif
            progress = nil
            operation = nil
            revision += 1
        }
        guard server == selectedServer else { return }
        if progress?.isCancelled == true {
            #if canImport(UIKit)
            if backgroundTimeExpired { error = "The backup was interrupted when iOS suspended JESSI." }
            #endif
            return
        }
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

    private func canRestore(to server: URL) -> Bool {
        selectedServer == server && operation == nil && !service.isRunning && launchInProgress?() != true
    }

    private func restoreUnavailable() -> NSError {
        ServerBackupArchive.failure("Stop the server, then wait for the current backup to finish before restoring.")
    }

    func restore(_ backup: ServerBackup, to server: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        guard canRestore(to: server) else {
            completion(.failure(restoreUnavailable()))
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
