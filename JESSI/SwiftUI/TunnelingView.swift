import SwiftUI
import Combine
import Security
import Darwin
import Network

final class TunnelingModel: ObservableObject {
    struct ServiceInfo: Identifiable {
        let id: String
        let name: String
        let fileName: String?
        let downloadURLs: [URL]?
    }

    static let services: [ServiceInfo] = {
        var choices = [
            ServiceInfo(
                id: "playit",
                name: "Playit",
                fileName: "libplayit_agent.dylib",
                // if baconium dot dev doesnt have the shit for whatever reason, download the shit from github instead (israeli signature missing version)
                downloadURLs: [
                    URL(string: "https://baconium.dev/jessi/playit/libplayit_agent.dylib"),
                    URL(string: "https://github.com/rooootdev/playit-ios/releases/download/latest/libplayit_agent.dylib")
                ].compactMap { $0 }
            ),
            ServiceInfo(
                id: "upnp",
                name: "UPnP",
                fileName: nil,
                downloadURLs: nil
            ),
            ServiceInfo(
                id: "none",
                name: "None",
                fileName: nil,
                downloadURLs: nil
            )
        ]
        #if JESSI_TUNNEL
        choices.insert(ServiceInfo(id: "pro", name: "JESSI Pro", fileName: nil, downloadURLs: nil), at: 1)
        #endif
        return choices
    }()

    var allServices: [ServiceInfo] { Self.services }

    @Published var availableserviceids: [String] = []
    @Published var selectedserviceid: String = ""
    @Published var installedserviceids: Set<String> = []

    @Published var installerrormsg: String? = nil
    @Published var showinstallerror: Bool = false

    static let selectedKey = "jessi.tunnel.service"

    static var selectedService: String {
        let saved = UserDefaults.standard.string(forKey: selectedKey)
        return services.first(where: { $0.id == saved })?.id ?? "playit"
    }

    init() {
        selectedserviceid = Self.selectedService

        refreshinstalledservices()
        refreshavailableservices()
    }

    func applyandsaveselectedservice(_ id: String) {
        selectedserviceid = id
        UserDefaults.standard.set(id, forKey: Self.selectedKey)
        #if JESSI_TUNNEL
        ProTunnel.shared.selectionChanged()
        #endif
    }

    func displayname(for id: String) -> String {
        allServices.first(where: { $0.id == id })?.name ?? id
    }

    private func info(for id: String) -> ServiceInfo? {
        allServices.first(where: { $0.id == id })
    }

    private var servicesDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tunneling", isDirectory: true)
    }

    private func serviceFileURL(for id: String) -> URL? {
        guard let info = info(for: id), let fileName = info.fileName else { return nil }
        return servicesDir
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    private func serviceDir(for id: String) -> URL {
        servicesDir.appendingPathComponent(id, isDirectory: true)
    }

    func refreshinstalledservices() {
        let installed = allServices.compactMap { info -> String? in
            if info.fileName == nil { return info.id }
            guard let fileURL = serviceFileURL(for: info.id) else { return nil }
            return FileManager.default.fileExists(atPath: fileURL.path) ? info.id : nil
        }
        installedserviceids = Set(installed)
    }

    func refreshavailableservices() {
        availableserviceids = allServices.map { $0.id }

        if !availableserviceids.contains(selectedserviceid), let first = availableserviceids.first {
            applyandsaveselectedservice(first)
        }
    }

    func deleteInstalledService(_ id: String) {
        guard installedserviceids.contains(id) else { return }
        try? FileManager.default.removeItem(at: serviceDir(for: id))
        refreshinstalledservices()
        refreshavailableservices()
    }

    private func installoneservice(id: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let info = info(for: id), let downloadURLs = info.downloadURLs, !downloadURLs.isEmpty, let fileName = info.fileName else {
            completion(.failure(NSError(domain: "JESSI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown service: \(id)"])))
            return
        }

        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("jessi-tunneling-install", isDirectory: true)
        let workDir = tmpRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let downloadPath = workDir.appendingPathComponent(fileName)

        var lastError: Error?

        func finalizeInstalledFile() throws {
            guard Self.machoHasCodeSignature(atPath: downloadPath.path) else {
                throw NSError(domain: "JESSI", code: 3, userInfo: [NSLocalizedDescriptionKey: "Downloaded \(fileName) has no code signature, so it would not be loadable. It needs to be ad-hoc signed."])
            }

            let finalDir = self.serviceDir(for: id)
            let staging = self.servicesDir.appendingPathComponent("\(id).staging-\(UUID().uuidString)", isDirectory: true)
            if fm.fileExists(atPath: staging.path) { try? fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)

            let stagedFile = staging.appendingPathComponent(fileName, isDirectory: false)
            if fm.fileExists(atPath: stagedFile.path) { try? fm.removeItem(at: stagedFile) }
            try fm.moveItem(at: downloadPath, to: stagedFile)

            if fm.fileExists(atPath: finalDir.path) {
                let backup = self.servicesDir.appendingPathComponent("\(id).backup-\(UUID().uuidString)", isDirectory: true)
                try? fm.removeItem(at: backup)
                try fm.moveItem(at: finalDir, to: backup)
                try? fm.removeItem(at: backup)
            }

            try fm.moveItem(at: staging, to: finalDir)
        }

        func attemptDownload(at index: Int) {
            guard index < downloadURLs.count else {
                try? fm.removeItem(at: workDir)
                completion(.failure(lastError ?? NSError(domain: "JESSI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Download failed"])))
                return
            }

            let url = downloadURLs[index]
            let task = URLSession.shared.downloadTask(with: url) { tempURL, _, error in
                if let error {
                    lastError = error
                    attemptDownload(at: index + 1)
                    return
                }
                guard let tempURL else {
                    lastError = NSError(domain: "JESSI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Download failed"])
                    attemptDownload(at: index + 1)
                    return
                }

                do {
                    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: downloadPath.path) { try? fm.removeItem(at: downloadPath) }
                    try fm.moveItem(at: tempURL, to: downloadPath)

                    try finalizeInstalledFile()
                    try? fm.removeItem(at: workDir)
                    completion(.success(()))
                } catch {
                    lastError = error
                    attemptDownload(at: index + 1)
                }
            }
            task.resume()
        }
        attemptDownload(at: 0)
    }

    static func machoHasCodeSignature(atPath path: String) -> Bool {

        let mhMagic64: UInt32 = 0xFEEDFACF
        let lcCodeSignature: UInt32 = 0x1D

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else {
            return false
        }
        guard data.count >= 32 else { return false }

        func u32(_ off: Int) -> UInt32? {
            guard off >= 0, off + 4 <= data.count else { return nil }
            return data.withUnsafeBytes { raw -> UInt32 in
                let p = raw.baseAddress!.advanced(by: off).assumingMemoryBound(to: UInt32.self)
                return UInt32(littleEndian: p.pointee)
            }
        }

        guard u32(0) == mhMagic64 else { return false }
        guard let ncmds = u32(16) else { return false }

        var off = 32
        for _ in 0..<Int(ncmds) {
            guard let cmd = u32(off), let cmdsize = u32(off + 4) else { break }
            let cs = Int(cmdsize)
            if cs < 8 || off + cs > data.count { break }
            if cmd == lcCodeSignature {
                return true
            }
            off += cs
        }
        return false
    }

    func installservices(
        services: [String],
        updateInProgress: @escaping (Bool) -> Void,
        updateQueueCSV: @escaping (String) -> Void,
        clearSelection: @escaping () -> Void,
        showErrors: Bool = true,
        completion: ((Bool) -> Void)? = nil
    ) {
        let validIds = Set(allServices.map { $0.id })
        let queue = services.filter(validIds.contains).filter { info(for: $0)?.downloadURLs?.isEmpty == false }

        func fail(_ message: String) {
            if showErrors {
                DispatchQueue.main.async {
                    self.installerrormsg = message
                    self.showinstallerror = true
                }
            }
            updateQueueCSV("")
            updateInProgress(false)
            clearSelection()
            completion?(false)
        }

        guard !queue.isEmpty else {
            fail("Nothing to install.")
            return
        }

        var remaining = queue
        func next() {
            guard !remaining.isEmpty else {
                DispatchQueue.main.async {
                    self.refreshinstalledservices()
                    self.refreshavailableservices()
                }
                updateQueueCSV("")
                updateInProgress(false)
                clearSelection()
                completion?(true)
                return
            }

            let current = remaining.removeFirst()
            updateQueueCSV(([current] + remaining).joined(separator: ","))

            self.installoneservice(id: current) { result in
                switch result {
                case .success:
                    DispatchQueue.main.async {
                        self.refreshinstalledservices()
                        self.refreshavailableservices()
                    }
                    next()
                case .failure(let error):
                    fail(error.localizedDescription)
                }
            }
        }

        updateInProgress(true)
        updateQueueCSV(queue.joined(separator: ","))
        next()
    }

    private static var autoinstallattempted = false

    static func autoinstallplayitondemand() {
        let defaults = UserDefaults.standard
        guard selectedService == "playit" else { return }
        let autoKey = "jessi.tunnel.autoInstall.started"
        guard !defaults.bool(forKey: autoKey) else { return }
        guard !autoinstallattempted else { return }
        autoinstallattempted = true

        let model = TunnelingModel()
        model.refreshinstalledservices()
        if model.installedserviceids.contains("playit") {
            defaults.set(true, forKey: autoKey)
            return
        }

        model.installservices(
            services: ["playit"],
            updateInProgress: { defaults.set($0, forKey: "jessi.tunnel.install.inProgress") },
            updateQueueCSV: { defaults.set($0, forKey: "jessi.tunnel.install.queue") },
            clearSelection: { defaults.set("", forKey: "jessi.tunnel.install.selection") },
            showErrors: false,
            completion: { success in
                guard success else { return }
                defaults.set(true, forKey: autoKey)
            }
        )
    }
}

final class PlayitModel: ObservableObject {
    @Published var islibrarypresent: Bool = false
    @Published var status: String = "Disconnected"
    @Published var lastaddr: String? = nil
    @Published var lasterr: String? = nil
    @Published var linked: Bool = false
    @Published var claimurl: String = ""
    @Published var claiming: Bool = false
    @Published var claimstatus: String = ""
    @Published var isstarting: Bool = false
    @Published var isstopping: Bool = false
    @Published var showinvalidkeyalert: Bool = false

    private let claimurlkey = "jessi.playit.claimurl"
    private let secretkeykey = "jessi.playit.secretkey"
    private let lastaddrkey = "jessi.playit.lastaddress"
    private let statuskey = "jessi.playit.status"
    private let lasterrkey = "jessi.playit.lasterror"
    private let apibase = "https://api.playit.gg"

    private var claimtask: Task<Void, Never>? = nil
    private var libhandle: UnsafeMutableRawPointer? = nil
    private var statustimer: Timer? = nil
    private var laststatuscode: PlayitStatusCode? = nil
    private var connectingsince: Date? = nil
    private var didwarnconnecting: Bool = false
    private static var agentworker: JessiWorker? = nil
    private static var agentstatus: (code: Int32, address: String?, error: String?)? = nil
    private static weak var activemodel: PlayitModel?
    private var worker: JessiWorker? { Self.agentworker }
    private var usesworker: Bool { worker != nil || JessiWorkerHost.shouldUseWorkers }
    private static var agentprocess: JessiChildProcess? = nil
    private static var processlogoffset: UInt64 = 0
    private var process: JessiChildProcess? { Self.agentprocess }
    private var usesprocess: Bool { process != nil || (!usesworker && JessiChildProcess.isSupported) }

    private var defaults: UserDefaults { .standard }

    var libraryPath: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Tunneling", isDirectory: true)
            .appendingPathComponent("playit", isDirectory: true)
            .appendingPathComponent("libplayit_agent.dylib", isDirectory: false)
            .path
    }

    private static var agentdirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tunneling/playit", isDirectory: true)
    }
    private static var agentstatusURL: URL { agentdirectory.appendingPathComponent("agent-status.json", isDirectory: false) }
    private static var agentlogURL: URL { agentdirectory.appendingPathComponent("agent.log", isDirectory: false) }

    private func openlibrary() -> UnsafeMutableRawPointer? {
        if JITEnabler.isJITUsable {
            return jessi_dlopen_with_dyld_bypass(libraryPath, RTLD_NOW)
        }
        guard jessi_has_trollstore_privileges() || jessi_is_running_on_macos() else { return nil }
        return dlopen(libraryPath, RTLD_NOW)
    }

    private func lastloaderror() -> String {
        guard let err = dlerror() else { return "JIT is not enabled" }
        return String(cString: err)
    }

    @discardableResult
    func verifylibraryreachable(setErrorOnFailure: Bool = true) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false

        guard fm.fileExists(atPath: libraryPath, isDirectory: &isDir), !isDir.boolValue else {
            islibrarypresent = false
            if setErrorOnFailure {
                seterror("Playit library missing: libplayit_agent.dylib")
            }
            return false
        }

        guard fm.isReadableFile(atPath: libraryPath) else {
            islibrarypresent = false
            if setErrorOnFailure {
                seterror("Playit library is not readable")
            }
            return false
        }

        if libhandle == nil && !usesworker && !usesprocess {
            guard let handle = openlibrary() else {
                islibrarypresent = false
                if setErrorOnFailure {
                    let err = lastloaderror()
                    let hint = JITEnabler.isJITUsable ? "" : "\n\nEnable JIT in Settings first; the library is ad-hoc signed and can only be loaded with JIT enabled."
                    seterror("Playit library not reachable: \(err)\(hint)")
                }
                return false
            }
            libhandle = handle
        }

        islibrarypresent = true
        return true
    }

    func refresh() {
        islibrarypresent = FileManager.default.fileExists(atPath: libraryPath)

        claimurl = defaults.string(forKey: claimurlkey) ?? ""
        linked = (defaults.string(forKey: secretkeykey) ?? "").isEmpty == false
        status = defaults.string(forKey: statuskey) ?? "Disconnected"
        lastaddr = defaults.string(forKey: lastaddrkey)
        lasterr = defaults.string(forKey: lasterrkey)

        if claimurl.isEmpty && linked {
            claimurl = "https://playit.gg"
        }

        Self.activemodel = self
        if worker != nil || process != nil {
            startstatuspolling()
        }

        if libhandle == nil && worker == nil && process == nil && !isstarting {
            setstatus("Disconnected")
            setlastaddr(nil)
        }
    }

    func resetlink() {
        defaults.removeObject(forKey: secretkeykey)
        defaults.removeObject(forKey: statuskey)
        defaults.removeObject(forKey: lastaddrkey)
        defaults.removeObject(forKey: lasterrkey)
        linked = false
        setstatus("Disconnected")
        setlastaddr(nil)
        seterror(nil)
    }

    func clearcache() {
        resetlink()
        
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let configDir = home + "/.config/playit"
        try? fm.removeItem(atPath: configDir)
        
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let playitAppSupport = appSupport.appendingPathComponent("playit")
        try? fm.removeItem(at: playitAppSupport)
        
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let playitDocuments = documents.appendingPathComponent("playit")
        try? fm.removeItem(at: playitDocuments)
    }

    func startstatuspolling() {
        if statustimer != nil { return }
        statustimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshfromlibrary()
        }
    }

    func stopstatuspolling() {
        statustimer?.invalidate()
        statustimer = nil
    }

    func startifpossible() {
        guard TunnelingModel.selectedService == "playit" else { return }
        if isstarting || isstopping { return }
        if worker != nil || process != nil {
            startstatuspolling()
            return
        }
        guard verifylibraryreachable() else { return }
        guard let secret = defaults.string(forKey: secretkeykey), !secret.isEmpty else {
            seterror("Playit not linked")
            return
        }

        isstarting = true
        seterror(nil)

        if usesworker {
            startworker(secretkey: secret)
            return
        }

        if usesprocess {
            startprocess(secretkey: secret)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let error = self.startlibrary(secretkey: secret)
            DispatchQueue.main.async {
                self.isstarting = false
                if let error {
                    self.seterror(error)
                } else {
                    self.startstatuspolling()
                    self.refreshfromlibrary()
                }
            }
        }
    }

    func stopifpossible() {
        if isstarting || isstopping { return }
        if let worker {
            isstopping = true
            seterror(nil)
            worker.send(["cmd": "stop"])
            return
        }
        if let process {
            isstopping = true
            seterror(nil)
            process.terminate()
            return
        }
        guard let handle = libhandle else {
            setstatus("Stopped")
            setlastaddr(nil)
            seterror(nil)
            laststatuscode = .stopped
            return
        }

        guard let playitstop = loadsymbol(handle, name: "playit_stop", type: PlayitStopFn.self) else {
            seterror("Failed to load Playit stop symbol")
            return
        }

        isstopping = true
        seterror(nil)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let stopResult = playitstop()

            DispatchQueue.main.async {
                self.isstopping = false
                if stopResult != 0 {
                    self.seterror("Playit stop failed (\(stopResult))")
                    return
                }

                self.laststatuscode = .stopped
                self.setstatus("Stopped")
                self.setlastaddr(nil)
                self.seterror(nil)
                self.refreshfromlibrary()
            }
        }
    }

    private func startworker(secretkey: String) {
        Self.agentstatus = nil
        Self.activemodel = self
        let job: [String: Any] = ["type": "playit", "library": libraryPath, "secret": secretkey]
        tunnelinglogger.log("Playit: starting agent in its own process")
        Self.agentworker = JessiWorkerHost.launchJob(job, needsJIT: true, onLog: { line in
            tunnelinglogger.log("Playit: \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
        }, onEvent: { event in
            PlayitModel.handleworkerevent(event)
        }, onExit: { code, problem in
            PlayitModel.agentworker = nil
            PlayitModel.agentstatus = nil
            tunnelinglogger.log("Playit: agent process exited (\(code))")
            guard let self = PlayitModel.activemodel else { return }
            self.isstarting = false
            self.isstopping = false
            self.stopstatuspolling()
            self.laststatuscode = .stopped
            self.setstatus("Stopped")
            self.setlastaddr(nil)
            if let problem {
                self.seterror(problem)
            }
        })
    }

    private func startprocess(secretkey: String) {
        Self.activemodel = self
        Self.processlogoffset = 0
        try? FileManager.default.removeItem(at: Self.agentstatusURL)
        tunnelinglogger.log("Playit: starting agent in its own process")
        do {
            Self.agentprocess = try JessiChildProcess.spawn(["--playit", libraryPath, Self.agentstatusURL.path], logURL: Self.agentlogURL, input: Data(secretkey.utf8)) { code in
                let lastline = PlayitModel.agentprocess?.lastLogLine().map { PlayitModel.parseprocesslogline($0).text }
                PlayitModel.forwardprocesslog()
                PlayitModel.agentprocess = nil
                tunnelinglogger.log("Playit: agent process exited (\(code))")
                guard let self = PlayitModel.activemodel else { return }
                let stopping = self.isstopping
                self.isstarting = false
                self.isstopping = false
                self.stopstatuspolling()
                self.laststatuscode = .stopped
                self.setstatus("Stopped")
                self.setlastaddr(nil)
                if code != 0 {
                    self.seterror(stopping ? "Playit stop failed (\(code))" : (lastline ?? "Playit stopped unexpectedly (\(code))"))
                }
            }
            startstatuspolling()
        } catch {
            isstarting = false
            seterror("Couldn't start Playit: \(error.localizedDescription)")
        }
    }

    private static func parseprocesslogline(_ line: String) -> (level: Int32, text: String) {
        guard let tab = line.firstIndex(of: "\t"), let level = Int32(line[..<tab]) else { return (1, line) }
        return (level, String(line[line.index(after: tab)...]))
    }

    private static func forwardprocesslog() {
        guard let handle = try? FileHandle(forReadingFrom: agentlogURL) else { return }
        defer { try? handle.close() }
        if handle.seekToEndOfFile() < processlogoffset { processlogoffset = 0 }
        handle.seek(toFileOffset: processlogoffset)
        let data = handle.readDataToEndOfFile()
        guard let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return }
        processlogoffset += UInt64(end - data.startIndex + 1)
        let text = String(decoding: data[data.startIndex...end], as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            let parsed = parseprocesslogline(String(line))
            logplayitline(level: parsed.level, text: parsed.text)
        }
    }

    private static func handleworkerevent(_ event: [AnyHashable: Any]) {
        let model = activemodel
        switch event["event"] as? String {
        case "playit-log":
            let level = (event["level"] as? NSNumber)?.int32Value ?? 1
            logplayitline(level: level, text: event["message"] as? String ?? "")
        case "playit-started":
            model?.isstarting = false
            model?.startstatuspolling()
        case "playit-status":
            let code = (event["code"] as? NSNumber)?.int32Value ?? 0
            agentstatus = (code, event["address"] as? String, event["error"] as? String)
            model?.refreshfromlibrary()
        case "playit-stopped":
            let result = (event["result"] as? NSNumber)?.int32Value ?? 0
            if result != 0 { model?.seterror("Playit stop failed (\(result))") }
        case "error":
            model?.isstarting = false
            model?.seterror(event["message"] as? String ?? "Playit failed to start")
        default:
            break
        }
    }

    private func startlibrary(secretkey: String) -> String? {
        if libhandle == nil {
            libhandle = openlibrary()
        }
        guard let handle = libhandle else {
            return "Failed to load Playit library: \(lastloaderror())"
        }

        guard let playitinit = loadsymbol(handle, name: "playit_init", type: PlayitInitFn.self),
              let playitstart = loadsymbol(handle, name: "playit_start", type: PlayitStartFn.self),
              let playitsetlog = loadsymbol(handle, name: "playit_set_log_callback", type: PlayitSetLogCallbackFn.self)
        else {
            return "Failed to load Playit symbols"
        }

        playitsetlog(jessi_playit_log_callback, nil)

        let config: [String: Any] = [
            "secret_key": secretkey
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: config, options: []),
              let jsonStr = String(data: jsonData, encoding: .utf8)
        else {
            return "Failed to build Playit config"
        }

        let initResult = jsonStr.withCString { cStr in
            playitinit(cStr)
        }
        if initResult != 0 {
            return "Playit init failed (\(initResult))"
        }

        let startResult = playitstart()
        if startResult != 0 {
            return "Playit start failed (\(startResult))"
        }

        return nil
    }

    private func refreshfromlibrary() {
        if process != nil {
            Self.forwardprocesslog()
            guard let data = try? Data(contentsOf: Self.agentstatusURL),
                  let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            isstarting = false
            applystatus(code: (status["code"] as? NSNumber)?.int32Value ?? 0,
                        address: status["address"] as? String,
                        error: status["error"] as? String)
            return
        }
        if worker != nil {
            if let status = Self.agentstatus {
                applystatus(code: status.code, address: status.address, error: status.error)
            }
            return
        }
        guard let handle = libhandle else { return }
        guard let playitstatus = loadsymbol(handle, name: "playit_get_status_out", type: PlayitGetStatusFn.self) else {
            return
        }

        var s = PlayitStatusC(code: 0, last_address: nil, last_error: nil)
        withUnsafeMutablePointer(to: &s) { ptr in
            playitstatus(UnsafeMutableRawPointer(ptr))
        }
        applystatus(code: s.code,
                    address: s.last_address.map { String(cString: $0) },
                    error: s.last_error.map { String(cString: $0) })
    }

    private func applystatus(code rawcode: Int32, address: String?, error: String?) {
        let code = PlayitStatusCode(rawValue: rawcode) ?? .disconnected
        if laststatuscode != code {
            laststatuscode = code
            if code == .connecting {
                connectingsince = Date()
                didwarnconnecting = false
            } else {
                connectingsince = nil
                didwarnconnecting = false
            }
        }

        let addressValue: String? = {
            guard let address, !address.isEmpty else { return nil }
            return address
        }()
        setlastaddr(addressValue)

        if code == .disconnected, addressValue == nil, error == nil, libhandle != nil || worker != nil || process != nil {
            setstatus("Online (No Active Tunnels)")
        } else {
            setstatus(code.displayname)
        }

        if let value = error {
            let lower = value.lowercased()
            if lower.contains("over port limit") {
                setstatus("Account Over Port Limit")
            }
            seterror(value)
            if value.contains("InvalidAgentKey") {
                resetlink()
                seterror("Playit link expired or invalid. Please re-link.")
                showinvalidkeyalert = true
            }
        } else {
            seterror(nil)
        }
    }

    private func loadsymbol<T>(_ handle: UnsafeMutableRawPointer, name: String, type: T.Type) -> T? {
        guard let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: type)
    }

    func beginclaimflow() {
        if claiming { return }
        guard verifylibraryreachable() else { return }

        let code = generateclaimcode()
        let url = "https://playit.gg/claim/\(code)"
        storeclaimurl(url)

        claimstatus = "Waiting for approval... \n"
        claiming = true
        tunnelinglogger.log("welcome to:");
        tunnelinglogger.log("ROOOOTS AMAZING PLAYIT INTEGRATION");
        tunnelinglogger.divider();
        tunnelinglogger.log("Playit: claim started (\(code))")

        claimtask?.cancel()
        claimtask = Task { [weak self] in
            await self?.runclaimflow(code: code)
        }
    }

    func cancelclaimflow() {
        claimtask?.cancel()
        claimtask = nil
        claiming = false
        claimstatus = ""
    }

    @MainActor
    private func updateclaimstatus(_ text: String) {
        claimstatus.append(text + "\n")
    }

    @MainActor
    private func finishclaimwitherror(_ message: String) {
        claiming = false
        seterror(message)
    }

    @MainActor
    private func finishclaimsuccess(secretKey: String) {
        claiming = false
        storesecretkey(secretKey)
        linked = true
        seterror(nil)
        tunnelinglogger.log("Playit: claim success")
        bringagentonlineafterclaim()
    }

    @MainActor
    private func bringagentonlineafterclaim() {
        refresh()

        guard islibrarypresent else {
            seterror("Playit linked, but the Playit library is missing.")
            return
        }

        startifpossible()

        Task { @MainActor in
            for attempt in 0..<8 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.refreshfromlibrary()

                if self.laststatuscode == .connected {
                    return
                }

                if !self.isstarting && (self.laststatuscode == .stopped || self.laststatuscode == .error || self.laststatuscode == nil) {
                    tunnelinglogger.log("Playit: retrying agent start after claim (attempt \(attempt + 2))")
                    self.startifpossible()
                }
            }
        }
    }

    private func storeclaimurl(_ url: String) {
        claimurl = url
        defaults.set(url, forKey: claimurlkey)
    }

    private func storesecretkey(_ key: String) {
        defaults.set(key, forKey: secretkeykey)
    }

    private func setstatus(_ value: String) {
        status = value
        defaults.set(value, forKey: statuskey)
    }

    private func setlastaddr(_ value: String?) {
        lastaddr = value
        if let value {
            defaults.set(value, forKey: lastaddrkey)
        } else {
            defaults.removeObject(forKey: lastaddrkey)
        }
    }

    private func seterror(_ value: String?) {
        lasterr = value
        if let value {
            defaults.set(value, forKey: lasterrkey)
        } else {
            defaults.removeObject(forKey: lasterrkey)
        }
    }

    private func generateclaimcode() -> String {
        var bytes = [UInt8](repeating: 0, count: 5)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if result != errSecSuccess {
            bytes = (0..<5).map { _ in UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func runclaimflow(code: String) async {
        let version = appversionstring()
        let setupReq = ClaimSetupRequest(code: code, agent_type: "self-managed", version: version)

        while !Task.isCancelled {
            do {
                let result: ApiResult<String, String> = try await post(path: "/claim/setup", body: setupReq)
                switch result {
                case .success(let status):
                    let state = parseclaimsetupstatus(status)
                    switch state {
                    case .waitingForUserVisit:
                        await updateclaimstatus("Open the link to continue")
                    case .waitingForUser:
                        await updateclaimstatus("Approve the request in your browser")
                    case .userAccepted:
                        await updateclaimstatus("Approved. Finalizing...")
                        tunnelinglogger.log("Playit: claim approved")
                        await exchangeclaim(code: code)
                        return
                    case .userRejected:
                        await finishclaimwitherror("Claim rejected")
                        tunnelinglogger.log("Playit: claim rejected")
                        return
                    case .unknown(let value):
                        await updateclaimstatus("Waiting... (\(value))")
                    }
                case .fail(let error):
                    await finishclaimwitherror("Claim error: \(error)")
                    return
                case .error(let error):
                    await finishclaimwitherror("Claim error: \(error.display)")
                    return
                }
            } catch {
                await finishclaimwitherror("Claim error: \(error.localizedDescription)")
                return
            }

            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    private func exchangeclaim(code: String) async {
        let exchangeReq = ClaimExchangeRequest(code: code)
        let endAt = Date().addingTimeInterval(300)

        while !Task.isCancelled {
            do {
                let result: ApiResult<AgentSecretKey, String> = try await post(path: "/claim/exchange", body: exchangeReq)
                switch result {
                case .success(let key):
                    await finishclaimsuccess(secretKey: key.secret_key)
                    return
                case .fail(let error):
                    if Date() > endAt {
                        await finishclaimwitherror("Claim timed out (\(error))")
                        return
                    }
                case .error(let error):
                    await finishclaimwitherror("Claim error: \(error.display)")
                    return
                }
            } catch {
                await finishclaimwitherror("Claim error: \(error.localizedDescription)")
                return
            }

            if Date() > endAt {
                await finishclaimwitherror("Claim timed out")
                return
            }

            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func appversionstring() -> String {
        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "JESSI (iOS) \(version) (\(build))"
    }

    private func parseclaimsetupstatus(_ raw: String) -> ClaimSetupState {
        let normalized = raw.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
        switch normalized {
        case "waitingforuservisit":
            return .waitingForUserVisit
        case "waitingforuser":
            return .waitingForUser
        case "useraccepted":
            return .userAccepted
        case "userrejected":
            return .userRejected
        default:
            return .unknown(raw)
        }
    }

    private func post<B: Encodable, S: Decodable, F: Decodable>(path: String, body: B) async throws -> ApiResult<S, F> {
        guard let url = URL(string: apibase + path) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(ApiResult<S, F>.self, from: data)
    }

    struct ClaimSetupRequest: Encodable {
        let code: String
        let agent_type: String
        let version: String
    }

    struct ClaimExchangeRequest: Encodable {
        let code: String
    }

    struct AgentSecretKey: Decodable {
        let secret_key: String
    }

    enum ClaimSetupState {
        case waitingForUserVisit
        case waitingForUser
        case userAccepted
        case userRejected
        case unknown(String)
    }

    struct ApiResponseError: Decodable {
        let type: String
        let message: String?

        var display: String {
            if let message, !message.isEmpty {
                return "\(type): \(message)"
            }
            return type
        }
    }

    enum ApiResult<S: Decodable, F: Decodable>: Decodable {
        case success(S)
        case fail(F)
        case error(ApiResponseError)

        private enum CodingKeys: String, CodingKey {
            case status
            case data
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let status = try container.decode(String.self, forKey: .status)
            switch status {
            case "success":
                let value = try container.decode(S.self, forKey: .data)
                self = .success(value)
            case "fail":
                let value = try container.decode(F.self, forKey: .data)
                self = .fail(value)
            case "error":
                let value = try container.decode(ApiResponseError.self, forKey: .data)
                self = .error(value)
            default:
                let value = try container.decode(ApiResponseError.self, forKey: .data)
                self = .error(value)
            }
        }
    }
}

final class UpnpModel: ObservableObject {
    @Published var isTesting: Bool = false
    @Published var testResult: String? = nil
    @Published var testSuccess: Bool? = nil
    @Published var isApplying: Bool = false
    @Published var statusMessage: String? = nil
    @Published var statusSuccess: Bool? = nil

    private var activeConnection: NWConnection? = nil
    private var lastApplyTask: Task<Void, Never>? = nil

    func test() {
        if isTesting { return }
        isTesting = true
        testResult = nil
        testSuccess = nil

        let queue = DispatchQueue(label: "jessi.upnp.test")
        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = true

        let connection = NWConnection(host: "239.255.255.250", port: 1900, using: parameters)
        activeConnection = connection

        let request = """
        M-SEARCH * HTTP/1.1\r\nHOST:239.255.255.250:1900\r\nMAN:\"ssdp:discover\"\r\nMX:1\r\nST:urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n
        """

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let data = request.data(using: .utf8) ?? Data()
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        self.finish(success: false, message: "UPnP test failed: \(error.localizedDescription)")
                        connection.cancel()
                        return
                    }

                    connection.receiveMessage { data, _, _, error in
                        if let error {
                            self.finish(success: false, message: "UPnP test failed: \(error.localizedDescription)")
                            connection.cancel()
                            return
                        }

                        if let data, let reply = String(data: data, encoding: .utf8),
                           self.parseLocation(from: reply) != nil {
                            self.finish(success: true, message: "Gateway detected. Internet access has not been verified.")
                        } else {
                            self.finish(success: false, message: "No valid gateway response")
                        }
                        connection.cancel()
                    }
                })
            case .failed(let error):
                self.finish(success: false, message: "UPnP test failed: \(error.localizedDescription)")
                connection.cancel()
            default:
                break
            }
        }

        connection.start(queue: queue)

        queue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.isTesting else { return }
            self.finish(success: false, message: "No UPnP gateway response")
            connection.cancel()
        }
    }

    private func finish(success: Bool, message: String) {
        DispatchQueue.main.async {
            self.isTesting = false
            self.testSuccess = success
            self.testResult = message
            self.activeConnection = nil
        }
    }

    func enablePorts(_ ports: [Int]) {
        applyPorts(ports, action: .add)
    }

    func clearPorts(_ ports: [Int]) {
        applyPorts(ports, action: .delete)
    }

    private enum MappingAction {
        case add
        case delete

        var verb: String { self == .add ? "AddPortMapping" : "DeletePortMapping" }
    }

    private func applyPorts(_ ports: [Int], action: MappingAction) {
        guard !isApplying else { return }
        let uniquePorts = Array(Set(ports)).sorted()
        guard !uniquePorts.isEmpty else {
            updateStatus(success: false, message: "No valid ports provided")
            return
        }

        isApplying = true
        statusMessage = nil
        statusSuccess = nil

        lastApplyTask?.cancel()
        lastApplyTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.performMapping(action: action, ports: uniquePorts)
            DispatchQueue.main.async {
                self.isApplying = false
                self.statusSuccess = result.success
                self.statusMessage = result.message
            }
        }
    }

    private func updateStatus(success: Bool, message: String) {
        DispatchQueue.main.async {
            self.statusSuccess = success
            self.statusMessage = message
        }
    }

    private struct GatewayInfo {
        let controlURL: URL
        let serviceType: String
    }

    private struct MappingResult {
        let success: Bool
        let message: String
    }

    private func performMapping(action: MappingAction, ports: [Int]) async -> MappingResult {
        guard let gateway = await discoverGateway() else {
            return MappingResult(success: false, message: "UPnP gateway not found")
        }

        guard let localIP = localIPv4Address() else {
            return MappingResult(success: false, message: "Unable to determine local IP")
        }

        for port in ports {
            let protocols = ["TCP", "UDP"]
            for proto in protocols {
                let success = await sendPortMapping(
                    action: action,
                    gateway: gateway,
                    externalPort: port,
                    internalPort: port,
                    protocolType: proto,
                    internalClient: localIP
                )
                if !success {
                    return MappingResult(success: false, message: "UPnP \(action == .add ? "enable" : "clear") failed for port \(port)")
                }
            }
        }

        let verb = action == .add ? "Enabled" : "Cleared"
        return MappingResult(success: true, message: "\(verb) UPnP for ports \(ports.map(String.init).joined(separator: ", "))")
    }

    private func discoverGateway() async -> GatewayInfo? {
        guard let response = await sendMSearch() else { return nil }
        guard let locationURL = parseLocation(from: response) else { return nil }

        guard let xmlData = try? await URLSession.shared.data(from: locationURL).0,
              let xml = String(data: xmlData, encoding: .utf8) else {
            return nil
        }

        if let control = findControlURL(in: xml, serviceType: "urn:schemas-upnp-org:service:WANIPConnection:1", baseURL: locationURL) {
            return GatewayInfo(controlURL: control, serviceType: "urn:schemas-upnp-org:service:WANIPConnection:1")
        }

        if let control = findControlURL(in: xml, serviceType: "urn:schemas-upnp-org:service:WANPPPConnection:1", baseURL: locationURL) {
            return GatewayInfo(controlURL: control, serviceType: "urn:schemas-upnp-org:service:WANPPPConnection:1")
        }

        return nil
    }

    private func sendMSearch() async -> String? {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "jessi.upnp.search")
            var didResume = false
            func resumeOnce(_ value: String?) {
                if didResume { return }
                didResume = true
                continuation.resume(returning: value)
            }
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            let connection = NWConnection(host: "239.255.255.250", port: 1900, using: parameters)

            let request = """
            M-SEARCH * HTTP/1.1\r\nHOST:239.255.255.250:1900\r\nMAN:\"ssdp:discover\"\r\nMX:1\r\nST:urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n
            """

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let data = request.data(using: .utf8) ?? Data()
                    connection.send(content: data, completion: .contentProcessed { error in
                        if error != nil {
                            resumeOnce(nil)
                            connection.cancel()
                            return
                        }

                        connection.receiveMessage { data, _, _, _ in
                            if let data, let text = String(data: data, encoding: .utf8) {
                                resumeOnce(text)
                            } else {
                                resumeOnce(nil)
                            }
                            connection.cancel()
                        }
                    })
                case .failed:
                    resumeOnce(nil)
                    connection.cancel()
                default:
                    break
                }
            }

            connection.start(queue: queue)

            queue.asyncAfter(deadline: .now() + 2.5) {
                resumeOnce(nil)
                connection.cancel()
            }
        }
    }

    private func parseLocation(from response: String) -> URL? {
        let lines = response.split(whereSeparator: \.isNewline)
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            if parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "location" {
                let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                return URL(string: value)
            }
        }
        return nil
    }

    private func findControlURL(in xml: String, serviceType: String, baseURL: URL) -> URL? {
        guard let serviceRange = xml.range(of: "<serviceType>\(serviceType)</serviceType>") else {
            return nil
        }

        let tail = xml[serviceRange.lowerBound...]
        guard let serviceEnd = tail.range(of: "</service>") else { return nil }
        let serviceBlock = tail[..<serviceEnd.upperBound]

        guard let controlStart = serviceBlock.range(of: "<controlURL>")?.upperBound,
              let controlEnd = serviceBlock.range(of: "</controlURL>")?.lowerBound else {
            return nil
        }

        let controlText = String(serviceBlock[controlStart..<controlEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: controlText) {
            if url.scheme != nil { return url }
            return URL(string: controlText, relativeTo: baseURL)?.absoluteURL
        }
        return nil
    }

    private func sendPortMapping(
        action: MappingAction,
        gateway: GatewayInfo,
        externalPort: Int,
        internalPort: Int,
        protocolType: String,
        internalClient: String
    ) async -> Bool {
        let soapBody: String
        if action == .add {
            soapBody = """
            <?xml version=\"1.0\"?>
            <s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">
              <s:Body>
                <u:AddPortMapping xmlns:u=\"\(gateway.serviceType)\">
                  <NewRemoteHost></NewRemoteHost>
                  <NewExternalPort>\(externalPort)</NewExternalPort>
                  <NewProtocol>\(protocolType)</NewProtocol>
                  <NewInternalPort>\(internalPort)</NewInternalPort>
                  <NewInternalClient>\(internalClient)</NewInternalClient>
                  <NewEnabled>1</NewEnabled>
                  <NewPortMappingDescription>JESSI</NewPortMappingDescription>
                  <NewLeaseDuration>0</NewLeaseDuration>
                </u:AddPortMapping>
              </s:Body>
            </s:Envelope>
            """
        } else {
            soapBody = """
            <?xml version=\"1.0\"?>
            <s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">
              <s:Body>
                <u:DeletePortMapping xmlns:u=\"\(gateway.serviceType)\">
                  <NewRemoteHost></NewRemoteHost>
                  <NewExternalPort>\(externalPort)</NewExternalPort>
                  <NewProtocol>\(protocolType)</NewProtocol>
                </u:DeletePortMapping>
              </s:Body>
            </s:Envelope>
            """
        }

        var request = URLRequest(url: gateway.controlURL)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(gateway.serviceType)#\(action.verb)\"", forHTTPHeaderField: "SOAPAction")
        request.httpBody = soapBody.data(using: .utf8)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(status) {
                return true
            }

            if status == 500, let body = String(data: data, encoding: .utf8) {
                if action == .delete, body.contains("<errorCode>714</errorCode>") {
                    return true
                }
            }
            return false
        } catch {
            return false
        }
    }

    private func localIPv4Address() -> String? {
        var address: String? = nil
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr = first
        while true {
            let iface = ptr.pointee
            let family = iface.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET) {
                let name = String(cString: iface.ifa_name)
                if name == "en0" || name == "pdp_ip0" {
                    var addr = iface.ifa_addr.pointee
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(&addr, socklen_t(addr.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        address = String(cString: hostname)
                        break
                    }
                }
            }
            if let next = ptr.pointee.ifa_next {
                ptr = next
            } else {
                break
            }
        }

        return address
    }
}

private enum PlayitStatusCode: Int32 {
    case stopped = 0
    case connecting = 1
    case connected = 2
    case disconnected = 3
    case error = 4

    var displayname: String {
        switch self {
        case .stopped: return "Stopped"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .disconnected: return "Disconnected"
        case .error: return "Error"
        }
    }
}

private struct PlayitStatusC {
    let code: Int32
    let last_address: UnsafePointer<CChar>?
    let last_error: UnsafePointer<CChar>?
}

private typealias PlayitInitFn = @convention(c) (UnsafePointer<CChar>?) -> Int32
private typealias PlayitStartFn = @convention(c) () -> Int32
private typealias PlayitStopFn = @convention(c) () -> Int32
private typealias PlayitGetStatusFn = @convention(c) (UnsafeMutableRawPointer) -> Void
private typealias PlayitSetLogCallbackFn = @convention(c) (@convention(c) (Int32, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void, UnsafeMutableRawPointer?) -> Void

@_cdecl("jessi_playit_log_callback")
private func jessi_playit_log_callback(level: Int32, message: UnsafePointer<CChar>?, userData: UnsafeMutableRawPointer?) {
    logplayitline(level: level, text: message.flatMap { String(validatingUTF8: $0) } ?? "")
}

private func logplayitline(level: Int32, text: String) {
    let prefix: String
    switch level {
    case 3: prefix = "[ERROR]"
    case 2: prefix = "[WARN]"
    case 1: prefix = "[INFO]"
    case 0: prefix = "[DEBUG]"
    default: prefix = "[TRACE]"
    }
    tunnelinglogger.log("[playit-ios] \(prefix) \(text)")
}
