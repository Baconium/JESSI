import SwiftUI
import Combine
import Security

nonisolated func proBaseURL(_ value: String) -> URL? {
    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.contains("\\"), !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
          var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
          let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
          parts.query == nil, parts.fragment == nil,
          parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let path = parts.percentEncodedPath
    let segments = path.split(separator: "/", omittingEmptySubsequences: false)
    guard path.isEmpty || path.hasPrefix("/"),
          segments.dropFirst().enumerated().allSatisfy({ index, segment in
              (segment.isEmpty && index == segments.count - 2) ||
              (!segment.isEmpty && segment != "." && segment != ".." && segment.unicodeScalars.allSatisfy { allowed.contains($0) })
          }) else { return nil }
    parts.scheme = "https"
    parts.host = host.lowercased()
    if parts.port == 443 { parts.port = nil }
    parts.percentEncodedPath = path.hasSuffix("/") ? String(path.dropLast()) : path
    return parts.url
}

nonisolated struct ProSession: Codable, Equatable, Sendable {
    let server: String
    let token: String
    var email: String?
    var backupKey: Data?
}

enum ProKeychain {
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.jessi.pro.session",
        kSecAttrAccount as String: "session"
    ]

    static func read() throws -> ProSession? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw storageError(status) }
        return try JSONDecoder().decode(ProSession.self, from: data)
    }

    static func save(_ session: ProSession) throws {
        let data = try JSONEncoder().encode(session)
        let attributes: [String: Any] = [kSecValueData as String: data,
                                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw storageError(status) }
    }

    static func deviceKey(for base: String) throws -> String {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.jessi.pro.names",
            kSecAttrAccount as String: base,
            kSecAttrSynchronizable as String: false
        ]
        var lookup = item
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return data.map { String(format: "%02x", $0) }.joined()
        }
        guard status == errSecItemNotFound else { throw storageError(status) }
        var bytes = [UInt8](repeating: 0, count: 32)
        let random = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard random == errSecSuccess else { throw storageError(random) }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = Data(bytes)
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw storageError(added) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw storageError(status) }
    }

    private static func storageError(_ status: OSStatus) -> NSError {
        NSError(domain: "JESSIProKeychain", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Secure storage is unavailable (\(status)). Please try again."])
    }
}

nonisolated final class ProRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct ProAccount: Decodable {
    var server_name: String? = nil
    var game_domain: String? = nil
    var browser_domain: String? = nil
    let email: String
    let device_limit: Int
}
private struct ProLogin: Decodable {
    let token: String
    let email: String
    let device_limit: Int
}
private struct ProServerError: Decodable { let error: String }
private struct ProSuccess: Decodable { let ok: Bool }

private final class ProSettingsModel: ObservableObject {
    @Published var server = UserDefaults.standard.string(forKey: "jessi.pro.server") ?? "https://baconium.dev/jessi/pro"
    @Published var email = ""
    @Published var password = ""
    @Published var account: ProAccount?
    @Published var requestedName = ""
    @Published private(set) var savingName = false
    @Published var nameError: String?
    @Published var signedIn = false
    @Published var busy = false
    @Published var message: String?
    @Published var successMessage: String?
    @Published var storageUnavailable = false
    private var stored: ProSession?
    private let redirectBlocker = ProRedirectBlocker()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: redirectBlocker, delegateQueue: nil)
    }()

    init() {
        do {
            stored = try ProKeychain.read()
            if let stored = stored {
                server = stored.server
                signedIn = true
            }
        } catch {
            storageUnavailable = true
            message = "if you're seeing this, something went severly wrong lmao (go enable sep or some shit)"
        }
    }

    func saveServer() {
        guard !signedIn, !busy, !storageUnavailable, let url = proBaseURL(server) else { return }
        server = url.absoluteString
        UserDefaults.standard.set(url.absoluteString, forKey: "jessi.pro.server")
    }

    fileprivate func request(base: String, path: String, token: String?, body: Data? = nil,
                         completion: @escaping (Result<Data, Error>) -> Void) {
        guard let url = proBaseURL(base) else {
            message = "enter valid url"
            return
        }
        var request = URLRequest(url: url.appendingPathComponent("api").appendingPathComponent(path))
        request.httpMethod = path == "me" ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if ["me", "tunnel", "name"].contains(path) {
            do { request.setValue(try ProKeychain.deviceKey(for: base), forHTTPHeaderField: "X-JESSI-Device") }
            catch { completion(.failure(error)); return }
        }
        if let body = body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        busy = true
        message = nil
        successMessage = nil
        session.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async {
                self.busy = false
                if let error = error {
                    completion(.failure(error))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    completion(.failure(self.error("Invalid server response.")))
                    return
                }
                if (200...299).contains(http.statusCode) {
                    completion(.success(data ?? Data()))
                } else {
                    if http.statusCode == 401, let token = token, self.stored?.token == token, self.stored?.server == base {
                        do {
                            try ProKeychain.delete()
                            #if JESSI_TUNNEL
                            ProTunnel.shared.signedOut()
                            #endif
                            self.stored = nil
                            self.signedIn = false
                            self.account = nil
                        } catch {
                            completion(.failure(error))
                            return
                        }
                    }
                    if path == "tunnel", http.statusCode == 404 {
                        completion(.failure(self.error("The Pro server at \(base) has no /api/tunnel route (404). Check the Pro URL or update the backend.")))
                        return
                    }
                    let detail = data.flatMap { try? JSONDecoder().decode(ProServerError.self, from: $0).error }
                    let fallback = (300...399).contains(http.statusCode) ? "Redirects are not allowed." : "Server returned HTTP \(http.statusCode)."
                    completion(.failure(self.error(detail ?? fallback)))
                }
            }
        }.resume()
    }

    private func error(_ message: String) -> NSError {
        NSError(domain: "JESSIPro", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func login() {
        guard !busy, !storageUnavailable, stored == nil else { return }
        guard let url = proBaseURL(server) else {
            message = "enter valid url"
            return
        }
        guard !email.isEmpty, !password.isEmpty else { message = "Enter your email and password."; return }
        let submittedPassword = password
        let body = try? JSONSerialization.data(withJSONObject: ["email": email, "password": submittedPassword])
        password = ""
        guard let body = body else { message = "Unable to prepare sign-in."; return }
        let base = url.absoluteString
        server = base
        request(base: base, path: "login", token: nil, body: body) { result in
            do {
                let login = try JSONDecoder().decode(ProLogin.self, from: result.get())
                guard !login.token.isEmpty else { throw self.error("The server returned an empty token.") }
                let key = try? ServerBackupCipher.passwordKey(submittedPassword, email: login.email)
                let saved = ProSession(server: base, token: login.token, email: login.email, backupKey: key)
                do {
                    try ProKeychain.save(saved)
                } catch {
                    self.request(base: base, path: "logout", token: login.token) { result in
                        switch result {
                        case .success:
                            self.message = "secure session state was unable to be saved, please sign in again"
                        case .failure:
                            self.message = "secure session state was unable to be saved or revoked, contact BaconMania (or whoever happens to be hosting your JESSI Pro instance)"
                        }
                    }
                    return
                }
                self.stored = saved
                self.signedIn = true
                #if JESSI_TUNNEL
                ProTunnel.shared.signedIn()
                #endif
                self.account = ProAccount(email: login.email, device_limit: login.device_limit)
                UserDefaults.standard.set(saved.server, forKey: "jessi.pro.server")
                self.refresh()
            } catch { self.message = error.localizedDescription }
        }
    }

    func refresh() {
        guard !busy, let stored = stored else { return }
        request(base: stored.server, path: "me", token: stored.token) { result in
            do {
                let account = try JSONDecoder().decode(ProAccount.self, from: result.get())
                self.account = account
                self.requestedName = account.server_name ?? ""
                self.nameError = nil
            }
            catch { self.message = error.localizedDescription }
        }
    }

    var normalizedName: String {
        requestedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func finishNameEdit() {
        guard !busy, !savingName, let stored, let account, account.game_domain != nil else { return }
        let previous = account.server_name ?? ""
        let name = normalizedName
        guard !name.isEmpty, name != previous else {
            requestedName = previous
            return
        }
        guard let body = try? JSONEncoder().encode(["name": name]) else { return }
        nameError = nil
        savingName = true
        request(base: stored.server, path: "name", token: stored.token, body: body) { result in
            defer { self.savingName = false }
            do {
                let updated = try JSONDecoder().decode(ProAccount.self, from: result.get())
                guard updated.server_name == name else {
                    throw self.error("The server did not confirm the name change.")
                }
                self.account = updated
                self.requestedName = name
                #if JESSI_TUNNEL
                ProTunnel.shared.updateName(updated)
                #endif
            } catch {
                self.requestedName = previous
                if self.signedIn {
                    self.nameError = error.localizedDescription
                } else {
                    self.message = error.localizedDescription
                }
            }
        }
    }

    func logoutAllWithPassword() {
        guard !busy, !storageUnavailable, stored == nil, !signedIn else { return }
        message = nil
        successMessage = nil
        guard let url = proBaseURL(server) else {
            password = ""
            message = "enter valid url"
            return
        }
        guard !email.isEmpty, !password.isEmpty else {
            password = ""
            message = "Enter your email and password."
            return
        }
        let body = try? JSONSerialization.data(withJSONObject: ["email": email, "password": password])
        password = ""
        guard let body = body else { message = "Unable to prepare sign-out."; return }
        let base = url.absoluteString
        server = base
        request(base: base, path: "logout-all-with-password", token: nil, body: body) { result in
            do {
                let response = try JSONDecoder().decode(ProSuccess.self, from: result.get())
                guard response.ok else { throw self.error("The server did not confirm sign-out.") }
                self.successMessage = "All devices signed out. You can now sign in."
            } catch { self.message = error.localizedDescription }
        }
    }

    func logout(all: Bool) {
        guard !busy, let stored = stored else { return }
        request(base: stored.server, path: all ? "logout-all" : "logout", token: stored.token) { result in
            do {
                _ = try result.get()
                try ProKeychain.delete()
                #if JESSI_TUNNEL
                ProTunnel.shared.signedOut()
                #endif
                self.stored = nil
                self.signedIn = false
                self.account = nil
                self.email = ""
            } catch { self.message = error.localizedDescription }
        }
    }
}

struct ProSettingsView: View {
    @Environment(\.presentationMode) private var presentationMode
    @StateObject private var model = ProSettingsModel()
    @State private var confirmAll = false
    @State private var closeAfterSave = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("JESSI Pro URL"), footer: Text("unless you're self-hosting JESSI Pro, leave this alone")) {
                    TextField("https://baconium.dev/jessi/pro", text: $model.server, onEditingChanged: { editing in
                        if !editing { model.saveServer() }
                    })
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .disabled(model.signedIn || model.busy || model.storageUnavailable)
                }
                if model.signedIn {
                    #if JESSI_TUNNEL
                    if let account = model.account, let domain = account.game_domain {
                        DeviceNameSection(model: model, account: account, domain: domain)
                    }
                    Section(header: Text("Connection")) {
                        ProRoutingChoice()
                    }
                    ProTunnelControls()
                    #endif
                    Section(header: Text("Account")) {
                        if let account = model.account {
                            Text(account.email)
                        }
                        Button("Refresh account") { model.refresh() }.disabled(model.busy)
                        Button("Sign out") { model.logout(all: false) }.disabled(model.busy)
                        Button("Sign out all devices") { confirmAll = true }.foregroundColor(.red).disabled(model.busy)
                    }
                } else if !model.storageUnavailable {
                    Section(header: Text("Authentication")) {
                        TextField("Email", text: $model.email)
                            .keyboardType(.emailAddress)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .textContentType(.username)
                        SecureField("Password", text: $model.password).textContentType(.password)
                        Button("Sign in") { model.login() }.disabled(model.busy)
                        Button("Sign out all devices") { confirmAll = true }
                            .foregroundColor(.red)
                            .disabled(model.busy)
                    }
                    .disabled(model.busy)
                }
                if model.busy && !model.savingName { ProgressView() }
                if let message = model.message { Text(message).foregroundColor(.red) }
                if let message = model.successMessage { Text(message).foregroundColor(.green) }
            }
            .navigationBarTitle("JESSI Pro", displayMode: .inline)
            .navigationBarItems(trailing: Button("Done") {
                model.finishNameEdit()
                if model.savingName {
                    closeAfterSave = true
                } else {
                    presentationMode.wrappedValue.dismiss()
                }
            })
            .onChange(of: model.savingName) { saving in
                guard !saving, closeAfterSave else { return }
                closeAfterSave = false
                if model.nameError == nil && model.signedIn {
                    presentationMode.wrappedValue.dismiss()
                }
            }
            .onAppear { model.refresh() }
            .onDisappear {
                model.finishNameEdit()
                model.password = ""
                model.saveServer()
            }
            .alert(isPresented: $confirmAll) {
                Alert(title: Text("Sign out all devices?"), message: Text("This will log out all devices on your account"), primaryButton: .destructive(Text("Sign out all")) {
                    if model.signedIn { model.logout(all: true) }
                    else { model.logoutAllWithPassword() }
                }, secondaryButton: .cancel { if !model.signedIn { model.password = "" } })
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

#if JESSI_TUNNEL
private struct DeviceNameSection: View {
    @ObservedObject private var tunnel = ProTunnel.shared
    @ObservedObject var model: ProSettingsModel
    let account: ProAccount
    let domain: String

    var body: some View {
        Section(header: Text("Server name")) {
            HStack {
                TextField("Server name", text: $model.requestedName, onEditingChanged: { editing in
                    if editing { model.nameError = nil }
                    else { model.finishNameEdit() }
                }, onCommit: { model.finishNameEdit() })
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(.asciiCapable)
                .disabled(model.busy || model.savingName)
                if model.savingName {
                    ProgressView()
                } else if model.normalizedName == account.server_name {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                }
            }
            if let error = model.nameError {
                Text(error).font(.subheadline).foregroundColor(.red)
            }
            if !model.normalizedName.isEmpty {
                let host = model.normalizedName + "." + domain
                Text(verbatim: tunnel.address(for: host) ?? host).font(.subheadline)
                if let browser = account.browser_domain {
                    Text(verbatim: "https://" + model.normalizedName + "." + browser + "/").font(.subheadline)
                }
            }
        }
    }
}

private struct TunnelPort: Codable {
    var local = ""
    var kind = "tcp"
}

private let startupBanner = try? NSRegularExpression(
    pattern: #"(?im)^(?:[0-9: .-]+)?(?:\[[^\]\r\n]+\]:?\h*){0,2}Starting minecraft server version\h+([^\r\n]+)\r?\n"#
)

private func minecraftStartupVersion(_ console: String) -> String? {
    let text = console as NSString
    let range = NSRange(location: 0, length: min(text.length, 65536))
    guard let match = startupBanner?.firstMatch(in: console, range: range) else { return nil }
    return text.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
}

func gameAddress(host: String, port: Int, version: String, portless: Bool, managedSRV: Bool) -> String {
    let explicit = "\(host):\(port)"
    guard portless else { return explicit }
    let id = version.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if id.range(of: #"^(?:[ab]\d|alpha|beta|c0\.|inf-|rd-)"#, options: .regularExpression) != nil {
        return explicit
    }
    let parts = id.split(separator: ".")
    if parts.count >= 2, parts[0] == "1", let minor = Int(parts[1].prefix(while: { $0.isNumber })) {
        if minor < 3 { return explicit }
        if minor < 6 && !managedSRV { return explicit }
    }
    return host
}

final class ProTunnel: ObservableObject {
    static let shared = ProTunnel()
    private struct Allocation: Decodable {
        let host, address, ticket: String
        let base: Int
        let eagler_host: String?
        let browser_address: String?
        let portless: Bool?
    }
    @Published fileprivate var extras = (0..<5).map { _ in TunnelPort() }
    @Published private(set) var selected = TunnelingModel.selectedService == "pro"
    @Published private(set) var status = "Stopped"
    fileprivate struct ForwardedPort: Identifiable {
        let id: Int
        let local: String
        let kind: String
    }

    @Published fileprivate private(set) var forwarded: [ForwardedPort] = []
    @Published fileprivate private(set) var publicHost = ""
    @Published private(set) var connected = false
    private var pageURL: URL?
    private var primaryPort: Int?
    private var portless = false
    @Published private var serverVersion = ""
    @Published fileprivate var relayHost = ""
    @Published private var routeState: Int32 = 0
    @Published private(set) var alwaysRelay = UserDefaults.standard.object(forKey: "pro.alwaysRelay") as? Bool ?? true

    func setAlwaysRelay(_ enabled: Bool) {
        guard enabled != alwaysRelay else { return }
        defaults.set(enabled, forKey: "pro.alwaysRelay")
        alwaysRelay = enabled
        if selected && running { reconnect() }
    }

    var joinAddress: String? { address(for: publicHost) }

    fileprivate func address(for host: String) -> String? {
        guard connected, let port = primaryPort else { return nil }
        return gameAddress(host: host, port: port, version: serverVersion,
                           portless: portless, managedSRV: relayHost == "relay.mc.jessipro.men")
    }

    fileprivate func updateName(_ account: ProAccount) {
        guard let name = account.server_name, let domain = account.game_domain,
              primaryPort != nil else { return }
        if (!alwaysRelay || relayHost == "relay.mc.jessipro.men") && publicHost != name + "." + domain {
            reconnect()
            return
        }
        publicHost = name + "." + domain
        if pageURL != nil, let web = account.browser_domain {
            pageURL = URL(string: "https://\(name).\(web)/")
            if browserURL != nil { browserURL = pageURL }
        }
    }

    @Published private(set) var running = false
    @Published private(set) var eaglercraft = false
    @Published private(set) var browserURL: URL?
    @Published private(set) var allocationFailed = false
    private var pageProbe: URLSessionDataTask?
    private let probeSession = URLSession(configuration: .ephemeral, delegate: ProRedirectBlocker(), delegateQueue: nil)
    private var serverPort = ""
    private var generation = UUID()
    private var timer: Timer?
    private let relay = ProRelay()
    private var disconnectedSince: Date?
    private var retry: DispatchWorkItem?
    private var retryDelay: TimeInterval = 2
    private let defaults = UserDefaults.standard

    private init() {
        if let data = defaults.data(forKey: "pro.tunnel.ports"),
           let saved = try? JSONDecoder().decode([TunnelPort].self, from: data), saved.count == 5 {
            extras = saved
        }
    }

    private var useBackgroundRelay: Bool {
        guard JessiChildProcess.isSupported, keepalivemgr.shared.method == .trollstore else { return false }
        let settings = JessiSettings.shared()
        return settings.runInBackground && !settings.disableSeparateJVMProcessOnTrollStore
    }

    func keepAliveChanged() {
        guard selected, running, timer != nil, relay.usesChild != useBackgroundRelay else { return }
        reconnect()
    }

    func signedOut() {
        stop()
        if selected { status = "Please sign in to JESSI Pro." }
    }

    func signedIn() {
        guard selected else { return }
        if running { apply() } else { status = "Waiting for Minecraft..." }
    }

    var handlesEaglercraft: Bool { selected && running && eaglercraft }

    func readStartupVersion(from console: String) {
        guard running, serverVersion.isEmpty, let version = minecraftStartupVersion(console) else { return }
        serverVersion = version
    }

    func serverChanged(_ active: Bool, port: String, eaglercraft: Bool, version: String) {
        serverVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        self.eaglercraft = active && eaglercraft
        running = active
        serverPort = port.isEmpty ? "25565" : port
        if active && selected { apply() } else { stop() }
    }

    func selectionChanged() {
        let usePro = TunnelingModel.selectedService == "pro"
        guard selected != usePro else { return }
        selected = usePro
        if selected {
            if running { apply() } else { status = "Waiting for Minecraft..." }
        } else {
            stop()
            if running && eaglercraft, let port = UInt16(serverPort), port > 0 {
                EaglercraftTunnel.shared.start(gamePort: Int(port))
            }
        }
    }

    func retryAllocation() {
        guard handlesEaglercraft, allocationFailed else { return }
        apply()
    }

    func useCloudflareOnce() {
        guard handlesEaglercraft, allocationFailed, EaglercraftTunnel.isEnabled,
              let port = UInt16(serverPort), port > 0 else { return }
        EaglercraftTunnel.shared.start(gamePort: Int(port))
    }

    private func stop() {
        allocationFailed = false
        generation = UUID()
        retry?.cancel()
        retry = nil
        disconnectedSince = nil
        timer?.invalidate()
        timer = nil
        pageProbe?.cancel()
        pageProbe = nil
        browserURL = nil
        relay.stop()
        forwarded = []
        publicHost = ""
        relayHost = ""
        routeState = 0
        connected = false
        primaryPort = nil
        pageURL = nil
        status = "Stopped"
    }

    private func checkPage(generation current: UUID) {
        guard browserURL == nil, pageProbe == nil,
              let local = URL(string: "http://127.0.0.1:\(serverPort)/") else { return }
        if status != "Waiting for Eaglerweb..." { status = "Waiting for Eaglerweb..." }
        var request = URLRequest(url: local, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.httpShouldHandleCookies = false
        pageProbe = probeSession.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self, self.generation == current else { return }
                self.pageProbe = nil
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let data = data, !data.isEmpty, self.relay.status > 0 else { return }
                self.browserURL = self.pageURL
                self.status = "Connected"
            }
        }
        pageProbe?.resume()
    }

    private func scheduleReconnect() {
        stop()
        guard selected, running else { return }
        let current = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == current, self.selected, self.running else { return }
            self.reconnect()
        }
        retry = work
        status = "Reconnecting to JESSI Pro…"
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: work)
        retryDelay = min(60, retryDelay * 2)
    }

    private func reconnect() {
        guard let data = defaults.data(forKey: "pro.tunnel.ports"),
              let saved = try? JSONDecoder().decode([TunnelPort].self, from: data),
              saved.count == 5 else { return }
        connect(saved)
    }

    fileprivate func apply() {
        retryDelay = 2
        connect(extras)
    }

    private func connect(_ mappings: [TunnelPort]) {
        stop()
        guard selected else { return }
        if eaglercraft { EaglercraftTunnel.shared.stop() }
        var ports = [[String: Any]]()
        let rows = [TunnelPort(local: running ? serverPort : "25565")] + mappings
        for (slot, row) in rows.enumerated() where !row.local.isEmpty {
            guard let local = UInt16(row.local), local > 0 else {
                status = "Ports must be in range of 1-65535."
                return
            }
            ports.append(["slot": slot, "local": Int(local), "kind": row.kind])
        }
        defaults.set(try? JSONEncoder().encode(mappings), forKey: "pro.tunnel.ports")
        guard running else { status = "Waiting for Minecraft..."; return }
        guard let login = try? ProKeychain.read() else { status = "Please sign in to JESSI Pro."; return }
        status = "Requesting ports..."
        let current = generation
        let api = ProSettingsModel()
        api.request(base: login.server, path: "tunnel", token: login.token) { result in
            guard current == self.generation else { return }
            do {
                let info = try JSONDecoder().decode(Allocation.self, from: result.get())
                var config: [String: Any] = ["host": info.host, "ticket": info.ticket, "base": info.base, "ports": ports,
                                             "address": info.address, "direct": !self.alwaysRelay]
                var webURL: URL?
                if self.eaglercraft, let origin = info.eagler_host, let host = info.browser_address ?? info.eagler_host,
                   host.range(of: #"^[a-z0-9-]+(\.[a-z0-9-]+)+$"#, options: .regularExpression) != nil,
                   let url = URL(string: "https://\(host)/"), url.host == host {
                    config["eaglerHost"] = origin
                    webURL = url
                }
                let json = try JSONSerialization.data(withJSONObject: config)
                try self.relay.start(json, inChild: self.useBackgroundRelay)
                self.disconnectedSince = Date()
                self.relayHost = info.host
                self.publicHost = info.address
                self.forwarded = rows.enumerated().compactMap { slot, row in
                    guard slot > 0, !row.local.isEmpty else { return nil }
                    return ForwardedPort(id: info.base + slot, local: row.local, kind: row.kind)
                }
                self.status = "Connecting..."
                self.pageURL = webURL
                self.primaryPort = info.base
                self.portless = info.portless == true
                self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                    DispatchQueue.main.async {
                        guard current == self.generation else { return }
                        let state = self.relay.status
                        if self.routeState != state { self.routeState = state }
                        if self.connected != (state > 0) { self.connected = state > 0 }
                        if state > 0 {
                            self.disconnectedSince = nil
                            self.retryDelay = 2
                        } else {
                            self.browserURL = nil
                            if self.disconnectedSince == nil { self.disconnectedSince = Date() }
                            if state == 0, let since = self.disconnectedSince,
                               Date().timeIntervalSince(since) >= 120 {
                                self.scheduleReconnect()
                                return
                            }
                        }
                        switch state {
                        case 1, 2, 3:
                            if self.pageURL != nil {
                                self.checkPage(generation: current)
                            } else {
                                let message = self.eaglercraft ? "Webhosting is unavailable on this JESSI Pro instance, but the servers online" : "Connected"
                                if self.status != message { self.status = message }
                            }
                        case 0: self.status = "Connecting..."
                        case -2: self.status = "Port registration failed! Retrying..."
                        default:
                            self.scheduleReconnect()
                        }
                    }
                }
            } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code) {
                self.scheduleReconnect()
            } catch {
                self.status = error.localizedDescription
                self.allocationFailed = true
            }
        }
    }
}

struct ProRoutingChoice: View {
    @ObservedObject private var tunnel = ProTunnel.shared
    @State private var confirming = false

    var body: some View {
        Toggle(isOn: Binding(get: { tunnel.alwaysRelay }, set: { enabled in
            if enabled { tunnel.setAlwaysRelay(true) } else { confirming = true }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Always use relay")
            }
        }
    }
}

struct ProGameLinks: View {
    @ObservedObject private var tunnel = ProTunnel.shared
    var body: some View {
        if let address = tunnel.joinAddress {
            TunnelLinks(address: address)
        }
    }
}

private struct ProTunnelControls: View {
    @ObservedObject private var tunnel = ProTunnel.shared
    var body: some View {
        Section(header: Text("Public IPv4 tunnel")) {
            if tunnel.selected {
                ForEach(0..<5, id: \.self) { index in
                    HStack {
                        TextField("Local port \(index + 1)", text: $tunnel.extras[index].local)
                            .keyboardType(.numberPad)
                        Picker("Protocol", selection: $tunnel.extras[index].kind) {
                            Text("TCP").tag("tcp")
                            Text("UDP").tag("udp")
                            Text("Both").tag("both")
                        }.pickerStyle(SegmentedPickerStyle())
                    }
                }
                Button("Apply port mappings") { tunnel.apply() }
                Text(tunnel.status)
                if let url = tunnel.browserURL {
                    TunnelLinks(webURL: url)
                }
                ProGameLinks()
                ForEach(tunnel.forwarded) { port in
                    let endpoint = "\(tunnel.relayHost):\(port.id)"
                    Button {
                        UIPasteboard.general.string = endpoint
                    } label: {
                        Label("\(endpoint) → \(port.local) (\(port.kind.uppercased()))", systemImage: "doc.on.doc")
                    }
                }
            } else {
                Text("Select JESSI Pro under Settings to use this tunnel!")
                    .foregroundColor(.secondary)
            }
        }
    }
}
#endif
