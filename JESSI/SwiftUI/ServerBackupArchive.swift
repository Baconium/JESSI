import Compression
import CryptoKit
import Darwin
import Foundation
import ZIPFoundation

nonisolated enum ServerBackupScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case everything
    case configsAndData
    case data

    var id: Self { self }

    var title: String {
        switch self {
        case .everything: return "Everything"
        case .configsAndData: return "Configs + player/world data"
        case .data: return "Player/world data"
        }
    }
}

nonisolated struct ServerBackup: Identifiable, Sendable {
    let url: URL
    let timestamp: Int64

    var id: URL { url }
    var title: String { url.lastPathComponent }
}

nonisolated enum ServerBackupArchive {
    private struct Manifest: Codable {
        let version: Int
        let scope: ServerBackupScope
        let roots: [String]
        let entryCount: Int
    }

    private static let fm = FileManager.default
    private static let directoryName = "backups"
    private static let manifestName = "jessi-backup.json"
    private static let archiveDate = Date(timeIntervalSince1970: 946_728_000)
    private static let chunkSize = 256 * 1024
    private static let playerNames: Set<String> = [
        "players", "playerdata", "player_data", "stats", "advancements", "usercache.json"
    ]
    private static let configFiles: Set<String> = [
        "banned-ips.txt", "banned-players.txt", "ops.txt", "white-list.txt",
        "eula.txt", "server-icon.png", ".jessi_rcon_password", "jessi-launch-args.txt"
    ]
    private static let configDirectories: Set<String> = ["config", "configs", "defaultconfigs", "conf"]
    private static let configExtensions: Set<String> = [
        "properties", "yml", "yaml", "toml", "json", "json5", "conf", "cfg", "ini", "hocon", "xml"
    ]

    static func directory(for server: URL) -> URL {
        server.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func prepareDirectory(for server: URL) throws -> URL {
        guard try type(of: server) == .typeDirectory else { throw failure("The server folder is unavailable.") }
        let directory = directory(for: server)
        if try type(of: directory) == nil {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        guard try type(of: directory) == .typeDirectory else { throw failure("The backups path must be a folder.") }
        return directory
    }

    static func list(for server: URL) throws -> [ServerBackup] {
        let directory = directory(for: server)
        guard let kind = try type(of: directory) else { return [] }
        guard kind == .typeDirectory else { throw failure("The backups path must be a folder.") }
        return try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap { url in
            let parts = url.deletingPathExtension().lastPathComponent.components(separatedBy: " - ")
            guard url.pathExtension == "xz", parts.count == 2,
                  parts[0].range(of: #"^\d{2}-\d{2}-\d{4}$"#, options: .regularExpression) != nil,
                  parts[1].hasPrefix("["), parts[1].hasSuffix("]"),
                  let timestamp = Int64(parts[1].dropFirst().dropLast()),
                  try type(of: url) == .typeRegular else { return nil }
            return ServerBackup(url: url, timestamp: timestamp)
        }.sorted { $0.timestamp > $1.timestamp }
    }

    private static func uploadRecord(for backup: URL) -> URL {
        backup.deletingLastPathComponent().appendingPathComponent("." + backup.lastPathComponent + ".upload")
    }

    static func cloudRecord(for backup: ServerBackup) throws -> ServerBackupUpload? {
        let record = uploadRecord(for: backup.url)
        guard try type(of: record) == .typeRegular else { return nil }
        return try JSONDecoder().decode(ServerBackupUpload.self, from: Data(contentsOf: record))
    }

    static func pendingUploads(for server: URL) throws -> [(ServerBackup, ServerBackupUpload)] {
        try list(for: server).reversed().compactMap { backup in
            guard let upload = try cloudRecord(for: backup), upload.uploaded != true else { return nil }
            return (backup, upload)
        }
    }

    static func confirmUpload(of backup: ServerBackup, record: ServerBackupUpload) throws {
        var confirmed = record
        confirmed.uploaded = true
        try JSONEncoder().encode(confirmed).write(to: uploadRecord(for: backup.url), options: .atomic)
    }

    static func prune(for server: URL, keeping limit: Int) throws {
        let eligible = try list(for: server).filter { backup in
            guard let record = try cloudRecord(for: backup) else { return true }
            return record.uploaded == true
        }
        for backup in eligible.dropFirst(limit) {
            try fm.removeItem(at: backup.url)
            let record = uploadRecord(for: backup.url)
            if try type(of: record) != nil { try fm.removeItem(at: record) }
        }
    }

    private static func recordUpload(backup: URL, account: String) throws {
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        try JSONEncoder().encode(ServerBackupUpload(account: account, id: id))
            .write(to: uploadRecord(for: backup), options: .atomic)
    }

    static func create(for server: URL, scope: ServerBackupScope, retention: Int, progress: Progress,
                       cloudAccount: String? = nil) throws {
        try checkCancellation(progress)
        let original = try folderIdentity(server)
        let directory = try prepareDirectory(for: server)
        try withWorkspace(in: directory) { work in
            let staged = work.appendingPathComponent("snapshot", isDirectory: true)
            try fm.createDirectory(at: staged, withIntermediateDirectories: false)
            let roots = try includedPaths(in: server, scope: scope)
            var directoryPermissions: [String: UInt16] = [:]
            for path in roots {
                try prepareParent(of: path, in: staged)
                try stage(server.appendingPathComponent(path), to: staged.appendingPathComponent(path),
                          path: path, directoryPermissions: &directoryPermissions, progress: progress)
            }

            let payload = work.appendingPathComponent("snapshot.zip")
            try writeArchive(at: payload, from: staged, scope: scope, roots: roots,
                             directoryPermissions: directoryPermissions, progress: progress)
            let compressed = work.appendingPathComponent("snapshot.xz")
            try transferXZ(from: payload, to: compressed, operation: COMPRESSION_STREAM_ENCODE, progress: progress)

            let digest = Data(try hashFile(compressed, progress: progress))
            let fingerprint = directory.appendingPathComponent(".last-snapshot")
            let last = try list(for: server).first
            let previousDigest: Data?
            if let last { previousDigest = Data(try hashFile(last.url, progress: progress)) }
            else {
                let keyedDigest = cloudAccount.map { Data($0.utf8) + digest }
                previousDigest = keyedDigest.flatMap { saved in
                    saved == (try? Data(contentsOf: fingerprint)) ? digest : nil
                }
            }
            try checkCancellation(progress)
            guard try folderIdentity(server) == original else { throw failure("The server folder changed during backup.") }
            if digest != previousDigest {
                let destination = try availableBackupURL(in: directory)
                try checkCancellation(progress)
                let record = uploadRecord(for: destination)
                if let cloudAccount { try recordUpload(backup: destination, account: cloudAccount) }
                do { try fm.moveItem(at: compressed, to: destination) }
                catch {
                    if cloudAccount != nil { try? fm.removeItem(at: record) }
                    throw error
                }
            } else if let cloudAccount, let last, try cloudRecord(for: last) == nil {
                try recordUpload(backup: last.url, account: cloudAccount)
            }
            if let cloudAccount {
                try (Data(cloudAccount.utf8) + digest).write(to: fingerprint, options: .atomic)
            } else {
                try prune(for: server, keeping: retention)
            }
        }
    }

    private static func availableBackupURL(in directory: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "dd-MM-yyyy"
        var timestamp = Int64(Date().timeIntervalSince1970)
        while true {
            let date = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
            let url = directory.appendingPathComponent("\(date) - [\(timestamp)].xz")
            if try type(of: url) == nil, try type(of: uploadRecord(for: url)) == nil { return url }
            timestamp += 1
        }
    }

    private static func stage(_ source: URL, to destination: URL, path: String,
                              directoryPermissions: inout [String: UInt16], progress: Progress) throws {
        try checkCancellation(progress)
        if try type(of: source) == .typeDirectory {
            let attributes = try fm.attributesOfItem(atPath: source.path)
            directoryPermissions[path] = (attributes[.posixPermissions] as? NSNumber)?.uint16Value
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            for item in try children(of: source) {
                let name = item.lastPathComponent
                try stage(item, to: destination.appendingPathComponent(name), path: path + "/" + name,
                          directoryPermissions: &directoryPermissions, progress: progress)
            }
            return
        }

        for _ in 0..<5 {
            try checkCancellation(progress)
            do {
                switch try type(of: source) {
                case .typeRegular:
                    let before = try hashFile(source, progress: progress)
                    try clone(source, to: destination, recursive: false)
                    if try type(of: destination) == .typeRegular, before == (try hashFile(destination, progress: progress)) {
                        return
                    }
                case .typeSymbolicLink:
                    let target = try fm.destinationOfSymbolicLink(atPath: source.path)
                    let before = SHA256.hash(data: Data(target.utf8))
                    try clone(source, to: destination, recursive: false)
                    if try type(of: destination) == .typeSymbolicLink {
                        let copied = try fm.destinationOfSymbolicLink(atPath: destination.path)
                        if before == SHA256.hash(data: Data(copied.utf8)) { return }
                    }
                case .typeDirectory, nil:
                    break
                default:
                    throw failure("The server contains an unsupported file at \(path).")
                }
            } catch let error where isMissing(error) || (error as? POSIXError)?.code == .ELOOP {
            }
            if try type(of: destination) != nil { try fm.removeItem(at: destination) }
        }
        throw failure("Failed to verify \(path) after five attempts. Backup canceled.")
    }

    private static func hashFile(_ url: URL, progress: Progress) throws -> SHA256.Digest {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var hash = SHA256()
        while true {
            try checkCancellation(progress)
            guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else { return hash.finalize() }
            hash.update(data: chunk)
        }
    }

    private static func checkCancellation(_ progress: Progress?) throws {
        if progress?.isCancelled == true { throw CancellationError() }
    }

    static func restore(_ backup: ServerBackup, to server: URL) throws {
        guard try list(for: server).contains(where: { $0.id == backup.id }) else {
            throw failure("This backup is no longer available.")
        }
        try restore(archiveAt: backup.url, to: server)
    }

    static func restore(archiveAt source: URL, to server: URL) throws {
        let original = try folderIdentity(server)
        _ = try prepareDirectory(for: server)
        let documents = server.deletingLastPathComponent().deletingLastPathComponent()
        try withWorkspace(in: documents) { work in
            let payload = work.appendingPathComponent("restore.zip")
            try transferXZ(from: source, to: payload, operation: COMPRESSION_STREAM_DECODE)
            let extracted = work.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extracted, withIntermediateDirectories: false)
            let manifest = try extractArchive(at: payload, to: extracted)

            let replacement: URL
            if manifest.scope == .everything {
                replacement = extracted
                try clone(directory(for: server), to: directory(for: replacement))
            } else {
                replacement = work.appendingPathComponent("replacement", isDirectory: true)
                try clone(server, to: replacement)
                let current = try includedPaths(in: replacement, scope: manifest.scope)
                for path in current {
                    try fm.removeItem(at: replacement.appendingPathComponent(path))
                }
                for path in manifest.roots {
                    try prepareParent(of: path, in: replacement)
                    try fm.moveItem(at: extracted.appendingPathComponent(path), to: replacement.appendingPathComponent(path))
                }
            }
            let attributes = try fm.attributesOfItem(atPath: server.path)
            if let permissions = attributes[.posixPermissions] {
                try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: replacement.path)
            }
            guard try folderIdentity(server) == original else { throw failure("The server folder changed during restore.") }
            guard renamex_np(replacement.path, server.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func writeArchive(at url: URL, from staged: URL, scope: ServerBackupScope, roots: [String],
                                     directoryPermissions: [String: UInt16], progress: Progress) throws {
        let archive = try Archive(url: url, accessMode: .create)
        var entryCount = 0
        func write(_ directory: URL, prefix: String) throws {
            for item in try children(of: directory) {
                try checkCancellation(progress)
                let path = prefix + item.lastPathComponent
                let entryPath = "server/" + path
                let attributes = try fm.attributesOfItem(atPath: item.path)
                switch attributes[.type] as? FileAttributeType {
                case .typeSymbolicLink:
                    let destination = Data(try fm.destinationOfSymbolicLink(atPath: item.path).utf8)
                    try archive.addEntry(with: entryPath, type: .symlink, uncompressedSize: Int64(destination.count),
                                         modificationDate: archiveDate) { _, _ in destination }
                case .typeRegular:
                    guard let size = attributes[.size] as? NSNumber else {
                        throw failure("Failed to read the size of \(path).")
                    }
                    let input = try FileHandle(forReadingFrom: item)
                    defer { try? input.close() }
                    try archive.addEntry(with: entryPath, type: .file, uncompressedSize: size.int64Value,
                                         modificationDate: archiveDate,
                                         permissions: (attributes[.posixPermissions] as? NSNumber)?.uint16Value) { _, count in
                        try checkCancellation(progress)
                        let data = try input.read(upToCount: count) ?? Data()
                        guard data.count == count else { throw failure("The staged file changed at \(path).") }
                        return data
                    }
                case .typeDirectory:
                    try archive.addEntry(with: entryPath + "/", type: .directory, uncompressedSize: Int64(0),
                                         modificationDate: archiveDate, permissions: directoryPermissions[path]) { _, _ in Data() }
                    try write(item, prefix: path + "/")
                default:
                    throw failure("The server contains an unsupported file at \(path).")
                }
                entryCount += 1
            }
        }
        try write(staged, prefix: "")
        let manifest = Manifest(version: 1, scope: scope, roots: roots, entryCount: entryCount)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(manifest)
        try archive.addEntry(with: manifestName, type: .file, uncompressedSize: Int64(data.count),
                             modificationDate: archiveDate) { position, size in
            data.subdata(in: Int(position)..<(Int(position) + size))
        }
    }

    private static func extractArchive(at url: URL, to extracted: URL) throws -> Manifest {
        let archive = try Archive(url: url, accessMode: .read)
        guard let metadata = archive[manifestName], metadata.type == .file, metadata.uncompressedSize <= 8 * 1024 * 1024 else {
            throw failure("This file is missing JESSI backup metadata.")
        }
        var data = Data()
        let manifestCRC = try archive.extract(metadata) { data.append($0) }
        guard manifestCRC == metadata.checksum else { throw failure("The backup metadata is damaged.") }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        let roots = Set(manifest.roots)
        guard manifest.version == 1, roots.count == manifest.roots.count,
              roots.allSatisfy({ isServerPath($0) && !parents(of: $0).contains(where: roots.contains) }),
              manifest.scope != .everything || roots.allSatisfy({ !$0.contains("/") }) else {
            throw failure("The backup contains invalid restore paths.")
        }

        var seen = Set<String>()
        var directories: [(URL, [FileAttributeKey: Any])] = []
        for entry in archive where entry.path != manifestName {
            guard entry.path.hasPrefix("server/") else { throw failure("The backup contains an unexpected file.") }
            var path = String(entry.path.dropFirst("server/".count))
            if entry.type == .directory, path.hasSuffix("/") { path.removeLast() }
            let ancestors = parents(of: path)
            guard isServerPath(path),
                  roots.contains(path) || ancestors.contains(where: roots.contains)
                    || (entry.type == .directory && roots.contains(where: { $0.hasPrefix(path + "/") })),
                  seen.insert(path).inserted else {
                throw failure("The backup contains invalid or duplicate files.")
            }
            try prepareParent(of: path, in: extracted)
            let destination = extracted.appendingPathComponent(path)
            guard try type(of: destination) == nil else { throw failure("The backup contains conflicting file names.") }
            let crc: CRC32
            if entry.type == .directory {
                crc = try archive.extract(entry) { _ in }
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
                directories.append((destination, entry.fileAttributes))
            } else {
                crc = try archive.extract(entry, to: destination, allowUncontainedSymlinks: true)
            }
            guard crc == entry.checksum else { throw failure("The backup is damaged at \(path).") }
        }
        guard seen.count == manifest.entryCount, roots.isSubset(of: seen) else {
            throw failure("The backup is incomplete.")
        }
        for (url, attributes) in directories.reversed() {
            try fm.setAttributes(attributes, ofItemAtPath: url.path)
        }
        return manifest
    }

    private static func includedPaths(in server: URL, scope: ServerBackupScope) throws -> [String] {
        let items = try children(of: server).filter { $0.lastPathComponent.lowercased() != directoryName }
        if scope == .everything { return items.map(\.lastPathComponent) }

        let worlds = try worldPaths(in: server)
        var paths: [String] = []
        for item in items {
            let path = item.lastPathComponent
            let name = path.lowercased()
            if playerNames.contains(name) || worlds.contains(path) {
                paths.append(path)
            } else if scope == .configsAndData {
                if configDirectories.contains(name) || configExtensions.contains(item.pathExtension.lowercased())
                    || configFiles.contains(name) {
                    paths.append(path)
                } else if name == "plugins", try type(of: item) == .typeDirectory {
                    paths += try pluginConfigs(in: item, prefix: path)
                }
            }
        }
        let allPaths = Set(paths).union(worlds)
        return allPaths.filter { !parents(of: $0).contains(where: allPaths.contains) }.sorted()
    }

    private static func worldPaths(in server: URL) throws -> Set<String> {
        var paths = Set<String>()
        var candidates: Set<String> = ["world", "worlds"]
        for (file, key) in [("server.properties", "level-name"), ("pumpkin.toml", "default_level_name")] {
            let url = server.appendingPathComponent(file)
            guard try type(of: url) == .typeRegular, let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in content.split(whereSeparator: \.isNewline) {
                let pair = line.split(separator: "=", maxSplits: 1)
                guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == key else { continue }
                let name = pair[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if isServerPath(name) { candidates.insert(name) }
                break
            }
        }
        for candidate in candidates {
            for suffix in ["", "_nether", "_the_end"] {
                let path = candidate + suffix
                let ancestors = parents(of: path)
                guard try ancestors.allSatisfy({ try type(of: server.appendingPathComponent($0)) == .typeDirectory }) else { continue }
                if try type(of: server.appendingPathComponent(path)) == .typeDirectory { paths.insert(path) }
            }
        }
        for item in try children(of: server) where item.lastPathComponent.lowercased() != directoryName {
            if try type(of: item) == .typeDirectory,
               try type(of: item.appendingPathComponent("level.dat")) == .typeRegular {
                paths.insert(item.lastPathComponent)
            }
        }
        return paths
    }

    private static func pluginConfigs(in directory: URL, prefix: String) throws -> [String] {
        var paths: [String] = []
        for item in try children(of: directory) {
            let path = prefix + "/" + item.lastPathComponent
            if try type(of: item) == .typeDirectory {
                paths += try pluginConfigs(in: item, prefix: path)
            } else if configExtensions.contains(item.pathExtension.lowercased()) {
                paths.append(path)
            }
        }
        return paths
    }

    private static func prepareParent(of path: String, in root: URL) throws {
        for parent in parents(of: path).reversed() {
            let url = root.appendingPathComponent(parent, isDirectory: true)
            if try type(of: url) == nil {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
            }
            guard try type(of: url) == .typeDirectory else {
                throw failure("The backup path conflicts with \(parent).")
            }
        }
    }

    private static func parents(of path: String) -> [String] {
        var components = path.split(separator: "/")
        var result: [String] = []
        while components.count > 1 {
            components.removeLast()
            result.append(components.joined(separator: "/"))
        }
        return result
    }

    private static func isServerPath(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return components.first?.lowercased() != directoryName
            && components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") && !$0.contains("\\") }
    }

    private static func children(of directory: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func type(of url: URL) throws -> FileAttributeType? {
        do { return try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error where isMissing(error) { return nil }
    }

    private static func isMissing(_ error: Error) -> Bool {
        let cocoa = error as? CocoaError
        let posix = error as? POSIXError
        return cocoa?.code == .fileReadNoSuchFile || cocoa?.code == .fileNoSuchFile || posix?.code == .ENOENT
    }

    private static func folderIdentity(_ url: URL) throws -> NSNumber {
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let id = attributes[.systemFileNumber] as? NSNumber else { throw failure("The server folder is unavailable.") }
        return id
    }

    private static func clone(_ source: URL, to destination: URL, recursive: Bool = true) throws {
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW)
        if recursive { flags |= copyfile_flags_t(COPYFILE_RECURSIVE) }
        guard copyfile(source.path, destination.path, nil, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func withWorkspace<T>(in directory: URL, _ work: (URL) throws -> T) throws -> T {
        let workspace = directory.appendingPathComponent(".jessi-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: workspace) }
        return try work(workspace)
    }

    private static func transferXZ(from source: URL, to destination: URL, operation: compression_stream_operation,
                                   progress: Progress? = nil) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard fm.createFile(atPath: destination.path, contents: nil) else { throw failure("Failed to create the archive file.") }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        let size = chunkSize
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        var stream = compression_stream(dst_ptr: buffer, dst_size: 0, src_ptr: UnsafePointer(buffer), src_size: 0, state: nil)
        guard compression_stream_init(&stream, operation, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw failure("Failed to initialize XZ compression.")
        }
        defer { compression_stream_destroy(&stream) }
        while true {
            try checkCancellation(progress)
            let chunk = try input.read(upToCount: size) ?? Data()
            let done = try chunk.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                stream.src_ptr = source.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(buffer)
                stream.src_size = source.count
                let flags = chunk.isEmpty ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                repeat {
                    stream.dst_ptr = buffer
                    stream.dst_size = size
                    try checkCancellation(progress)
                    let remaining = stream.src_size
                    let status = compression_stream_process(&stream, flags)
                    let written = size - stream.dst_size
                    if written > 0 { try output.write(contentsOf: Data(bytes: buffer, count: written)) }
                    if status == COMPRESSION_STATUS_END {
                        guard stream.src_size == 0 else { throw failure("The XZ archive has unexpected trailing data.") }
                        return true
                    }
                    guard status == COMPRESSION_STATUS_OK, written > 0 || stream.src_size < remaining else {
                        throw failure("The XZ archive failed to processed.")
                    }
                } while stream.src_size > 0 || chunk.isEmpty
                return false
            }
            if done {
                guard try input.read(upToCount: 1)?.isEmpty != false else {
                    throw failure("The XZ archive has unexpected trailing data.")
                }
                break
            }
        }
        try output.synchronize()
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "JessiServerBackup", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
