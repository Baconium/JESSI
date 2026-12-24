import CommonCrypto
import CryptoKit
import Foundation

nonisolated enum ServerBackupCipher {
    private static let magic = Data("JBK1".utf8)
    private static let chunkSize = 1024 * 1024
    private static let headerSize = 44
    private static let overhead = 28

    struct DecryptionError: LocalizedError {
        var errorDescription: String? {
            "This backup may have been encrypted with an earlier JESSI Pro password."
        }
    }

    static func passwordKey(_ password: String, email: String) throws -> Data {
        let salt = Data(("JESSI Pro backups password v1:" + email.lowercased()).utf8)
        let password = Array(password.utf8)
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { output in
            salt.withUnsafeBytes { salt in
                password.withUnsafeBytes { password in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                          password.bindMemory(to: Int8.self).baseAddress, password.count,
                                          salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                                          output.bindMemory(to: UInt8.self).baseAddress, output.count)
                }
            }
        }
        guard status == kCCSuccess else { throw ServerBackupArchive.failure("Could not prepare the cloud backup key.") }
        return key
    }

    static func transfer(from source: URL, to destination: URL, passwordKey: Data, identity: String,
                         encrypting: Bool, progress: Progress) throws {
        let fm = FileManager.default
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let inputSize = try input.seekToEnd()
        try input.seek(toOffset: 0)

        let header: Data
        let size: UInt64
        if encrypting {
            size = inputSize
            let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            header = magic + salt + encoded(size)
        } else {
            header = try readExactly(input, count: headerSize)
            guard header.prefix(4) == magic else { throw invalidBackup() }
            size = header.suffix(8).reduce(0) { ($0 << 8) | UInt64($1) }
            let frames = size / UInt64(chunkSize) + (size % UInt64(chunkSize) == 0 ? 0 : 1)
            let overhead = UInt64(headerSize) + frames * UInt64(overhead)
            guard inputSize >= overhead, inputSize - overhead == size else { throw invalidBackup() }
        }
        guard size > 0, passwordKey.count == 32 else { throw invalidBackup() }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: passwordKey),
                                         salt: header[4..<36], info: Data(("JESSI backup v1:" + identity).utf8),
                                         outputByteCount: 32)

        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw ServerBackupArchive.failure("Could not write the cloud backup.")
        }
        var succeeded = false
        defer { if !succeeded { try? fm.removeItem(at: destination) } }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        if encrypting { try output.write(contentsOf: header) }
        var offset: UInt64 = 0
        while offset < size {
            if progress.isCancelled { throw CancellationError() }
            let count = Int(min(UInt64(chunkSize), size - offset))
            let aad = header + encoded(offset)
            if encrypting {
                let frame = try AES.GCM.seal(readExactly(input, count: count), using: key, authenticating: aad)
                guard let bytes = frame.combined else { throw invalidBackup() }
                try output.write(contentsOf: bytes)
            } else {
                let bytes = try readExactly(input, count: count + overhead)
                let frame = try AES.GCM.SealedBox(combined: bytes)
                let plaintext: Data
                do { plaintext = try AES.GCM.open(frame, using: key, authenticating: aad) }
                catch { throw DecryptionError() }
                try output.write(contentsOf: plaintext)
            }
            offset += UInt64(count)
        }
        try output.close()
        succeeded = true
    }

    private static func encoded(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func readExactly(_ handle: FileHandle, count: Int) throws -> Data {
        guard let data = try handle.read(upToCount: count), data.count == count else { throw invalidBackup() }
        return data
    }

    private static func invalidBackup() -> NSError {
        ServerBackupArchive.failure("The backup is invalid.")
    }
}

nonisolated struct ServerBackupUpload: Codable {
    let account: String
    let id: String
    var uploaded: Bool?
}

nonisolated struct ServerBackupCloudEntry: Codable, Hashable, Sendable {
    let device: String
    let server: String
    let id: String
    let name: String
    let timestamp: Int64

    var identity: String { "\(device)/\(server)/\(id)--\(name).enc" }
}

#if canImport(UIKit)
nonisolated final class ServerBackupCloud {
    struct Account: Codable, Equatable, Sendable {
        let session: ProSession
        let device: String
        let id: String

        func serverKey(_ url: URL) -> String {
            Data(url.lastPathComponent.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
    }

    private struct Listing: Decodable { let backups: [ServerBackupCloudEntry] }
    private struct Receipt: Decodable { let retained: Bool }
    private struct APIError: Decodable { let error: String }

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 30 * 60
        return URLSession(configuration: config, delegate: ProRedirectBlocker(), delegateQueue: nil)
    }()

    @MainActor static var signedIn: Bool { (try? ProKeychain.read()) != nil }

    @MainActor static func account() throws -> Account {
        guard let stored = try ProKeychain.read() else {
            throw ServerBackupArchive.failure("Sign in to JESSI Pro to use cloud backups.")
        }
        guard let email = stored.email, stored.backupKey?.count == 32 else {
            throw ServerBackupArchive.failure("Sign out and sign back in to set up your backup key.")
        }
        let device = try ProKeychain.deviceKey(for: stored.server)
        return Account(session: stored, device: digest("JESSI backup device:" + device),
                       id: digest(stored.server + "\n" + email))
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func list(_ account: Account, server: URL) async throws -> [ServerBackupCloudEntry] {
        let request = try request("backup-list", account: account)
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                continuation.resume(with: Result {
                    try Self.check(response, data: data, error: error)
                    return data ?? Data()
                })
            }.resume()
        }
        let serverKey = account.serverKey(server)
        return try JSONDecoder().decode(Listing.self, from: data).backups.filter {
            $0.device == account.device && $0.server == serverKey
        }
    }

    func upload(_ file: URL, entry: ServerBackupCloudEntry, keep: Int, account: Account,
                progress: Progress) async throws -> Bool {
        var request = try request("backup-upload", account: account, entry: entry, keep: keep)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let length = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        request.setValue(length.map(String.init), forHTTPHeaderField: "Content-Length")
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let task = session.uploadTask(with: request, fromFile: file) { data, response, error in
                continuation.resume(with: Result {
                    try Self.check(response, data: data, error: error)
                    return data ?? Data()
                })
            }
            Self.start(task, progress: progress)
        }
        return try JSONDecoder().decode(Receipt.self, from: data).retained
    }

    func download(_ entry: ServerBackupCloudEntry, to file: URL, account: Account,
                  progress: Progress) async throws {
        let request = try request("backup-download", account: account, entry: entry)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let task = session.downloadTask(with: request) { source, response, error in
                continuation.resume(with: Result {
                    try Self.check(response, data: nil, error: error)
                    guard let source else { throw ServerBackupArchive.failure("The cloud backup could not be downloaded.") }
                    try FileManager.default.moveItem(at: source, to: file)
                })
            }
            Self.start(task, progress: progress)
        }
    }

    private func request(_ path: String, account: Account, entry: ServerBackupCloudEntry? = nil,
                         keep: Int? = nil) throws -> URLRequest {
        guard let base = proBaseURL(account.session.server),
              var endpoint = URLComponents(url: base.appendingPathComponent("api").appendingPathComponent(path),
                                           resolvingAgainstBaseURL: false) else {
            throw ServerBackupArchive.failure("Invalid JESSI Pro server address.")
        }
        if let entry {
            endpoint.queryItems = [
                URLQueryItem(name: "device", value: entry.device), URLQueryItem(name: "server", value: entry.server),
                URLQueryItem(name: "id", value: entry.id), URLQueryItem(name: "name", value: entry.name)
            ]
            if let keep { endpoint.queryItems?.append(URLQueryItem(name: "keep", value: String(keep))) }
        }
        guard let url = endpoint.url else { throw ServerBackupArchive.failure("Invalid cloud backup address.") }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(account.session.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private nonisolated static func start(_ task: URLSessionTask, progress: Progress) {
        progress.cancellationHandler = { task.cancel() }
        if progress.isCancelled { task.cancel() }
        task.resume()
    }

    private nonisolated static func check(_ response: URLResponse?, data: Data?, error: Error?) throws {
        if let error { throw error }
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw ServerBackupArchive.failure("JESSI Pro returned an invalid response.")
        }
        guard status == 200 else {
            let message = data.flatMap { try? JSONDecoder().decode(APIError.self, from: $0).error }
            throw ServerBackupArchive.failure(message ?? "JESSI Pro backup request failed (HTTP \(status)).")
        }
    }
}

nonisolated struct ServerBackupUploadJob: Codable, Sendable {
    let account: ServerBackupCloud.Account
    let retention: Int
    let localRetention: Int

    func run(for server: URL, progress: Progress) async throws {
        guard let key = account.session.backupKey, key.count == 32,
              (1...9999).contains(retention), (0...9999).contains(localRetention) else {
            throw ServerBackupArchive.failure("Invalid cloud backup settings.")
        }
        let client = ServerBackupCloud()
        let pending = try ServerBackupArchive.pendingUploads(for: server)
        for (backup, record) in pending where record.account == account.id {
            if progress.isCancelled { throw CancellationError() }
            let entry = ServerBackupCloudEntry(device: account.device, server: account.serverKey(server),
                                               id: record.id, name: backup.title, timestamp: backup.timestamp)
            let encrypted = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: encrypted) }
            try ServerBackupCipher.transfer(from: backup.url, to: encrypted, passwordKey: key,
                                            identity: entry.identity, encrypting: true, progress: progress)
            let retained = try await client.upload(encrypted, entry: entry, keep: retention,
                                                   account: account, progress: progress)
            if progress.isCancelled { throw CancellationError() }
            try ServerBackupArchive.confirmUpload(of: backup, record: record)
            if retained { try ServerBackupArchive.prune(for: server, keeping: localRetention) }
        }
    }
}

nonisolated struct ServerBackupChildRequest: Codable {
    let scope: ServerBackupScope?
    let retention: Int
    let upload: ServerBackupUploadJob?

    static let uploadFailed: Int32 = 3
}
#endif
