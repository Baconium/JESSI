import Combine
import CryptoKit
import Foundation

final class JessiAnalytics: ObservableObject {
    struct Report: Encodable {
        let installation: String
        let osVersion: String
        let jessiVersion: String
        let device: String
        let tunnel: String
        let keepalive: String
    }

    static let disclosure = "JESSI sends your device model, OS and JESSI version, tunnel and keepalive methods, and a randomized ID that isn't linked to your identity to baconium.dev once a minute. These analytics are mostly just for fun, are anonymous, and can be disabled at any time in settings."

    private static let consentKey = "jessi.analytics.enabled"
    private static let idKey = "jessi.analytics.installation"
    private let defaults: UserDefaults
    private let session: URLSession
    private let makeReport: (String, Bool) -> Report
    private var timer: Timer?
    private var request: URLSessionDataTask?
    private var running = false
    private var eaglercraft = false

    @Published private(set) var enabled: Bool
    var needsConsent: Bool { defaults.object(forKey: Self.consentKey) == nil }

    init(defaults: UserDefaults = .standard, configuration: URLSessionConfiguration = .ephemeral,
         makeReport: @escaping (String, Bool) -> Report) {
        self.defaults = defaults
        self.enabled = defaults.bool(forKey: Self.consentKey)
        self.makeReport = makeReport
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        configuration.httpAdditionalHeaders = ["User-Agent": "JESSI-Analytics"]
        session = URLSession(configuration: configuration)
    }

    func setEnabled(_ value: Bool) {
        defaults.set(value, forKey: Self.consentKey)
        enabled = value
        if !value { defaults.removeObject(forKey: Self.idKey) }
        updateReporting()
    }

    func serverChanged(running: Bool, eaglercraft: Bool) {
        self.running = running
        self.eaglercraft = eaglercraft
        updateReporting()
    }

    private func updateReporting() {
        guard enabled && running else {
            timer?.invalidate()
            timer = nil
            request?.cancel()
            request = nil
            return
        }
        guard timer == nil else { return }
        send()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.send() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func send() {
        guard enabled && running else { return }
        // Scope the identifier to this installation and consent period.
        let identifier: String
        if let saved = defaults.string(forKey: Self.idKey) {
            identifier = saved
        } else {
            identifier = SHA256.hash(data: Data(UUID().uuidString.utf8))
                .map { String(format: "%02x", $0) }.joined()
            defaults.set(identifier, forKey: Self.idKey)
        }
        guard let body = try? JSONEncoder().encode(makeReport(identifier, eaglercraft)) else { return }
        var ping = URLRequest(url: URL(string: "https://baconium.dev/jessi/analytics/")!)
        ping.httpMethod = "POST"
        ping.setValue("application/json", forHTTPHeaderField: "Content-Type")
        ping.httpBody = body
        request = session.dataTask(with: ping)
        request?.resume()
    }
}

#if canImport(UIKit)
extension JessiAnalytics {
    static let shared = JessiAnalytics { identifier, eaglercraft in
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let manager = keepalivemgr.shared
        let keepalive: String
        if manager.method == .trollstore {
            keepalive = JessiSettings.shared().runInBackground ? "trollstore" : "none"
        } else if UserDefaults.standard.bool(forKey: keepalivemgr.enabledkey) {
            keepalive = manager.usesaudiofallback ? "audio" : manager.method.rawValue
        } else {
            keepalive = "none"
        }
        var tunnel = TunnelingModel.selectedService
        if eaglercraft {
            if EaglercraftTunnel.shared.state != .off {
                tunnel = "cloudflare"
            } else if tunnel != "pro" {
                tunnel = "none"
            }
        }
        return Report(installation: identifier,
                      osVersion: ProcessInfo.processInfo.isMacCatalystApp ? "macOS \(version)" : version,
                      jessiVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                      device: JessiDeviceMarketingNames.current,
                      tunnel: tunnel, keepalive: keepalive)
    }
}
#endif
