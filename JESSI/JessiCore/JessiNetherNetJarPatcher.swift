import Foundation
import ZIPFoundation

@objc(JessiNetherNetJarPatcher)
public final class JessiNetherNetJarPatcher: NSObject {
    /// Patch Jar-in-Jar dependencies before NeoForge starts scanning server and mod JARs.
    @objc(patchModsAtPath:)
    public static func patchMods(atPath serverRootPath: String) -> Bool {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: serverRootPath, isDirectory: true)
        let patchedJarURL = Bundle.main.bundleURL.appendingPathComponent("LibDataChannelJava-iOS.jar")

        guard let replacementData = try? Data(contentsOf: patchedJarURL),
              let patchedJar = Archive(url: patchedJarURL, accessMode: .read),
              patchedJar.first(where: { $0.path == "tel/schich/libdatachannel/Platform.class" }) != nil,
              patchedJar.first(where: { $0.path == "tel/schich/libdatachannel/LibDataChannel.class" }) != nil,
              patchedJar.first(where: { $0.path == "tel/schich/libdatachannel/LibDataChannelArchDetect.class" }) != nil else {
            NSLog("[JESSI NetherNet] ERROR: patched iOS Java binding is missing or incomplete at %@", patchedJarURL.path)
            return false
        }

        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let enumerator = fm.enumerator(at: rootURL,
                                             includingPropertiesForKeys: [.isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else {
            NSLog("[JESSI NetherNet] ERROR: cannot enumerate server directory %@", serverRootPath)
            return false
        }

        var scannedJars = 0
        var patchedCount = 0
        var failures = 0

        for case let archiveURL as URL in enumerator where archiveURL.pathExtension.lowercased() == "jar" {
            let values = try? archiveURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            scannedJars += 1

            let nestedPaths: [String] = {
                guard let archive = Archive(url: archiveURL, accessMode: .read) else { return [] }
                return archive.compactMap { entry in
                    let name = URL(fileURLWithPath: entry.path).lastPathComponent.lowercased()
                    return name.hasPrefix("libdatachannel-java-")
                        && !name.hasPrefix("libdatachannel-java-arch-detect-")
                        && name.hasSuffix(".jar") ? entry.path : nil
                }
            }()
            guard !nestedPaths.isEmpty else { continue }

            NSLog("[JESSI NetherNet] Found %d nested libdatachannel JAR(s) in %@",
                  nestedPaths.count, archiveURL.lastPathComponent)

            let tempURL = archiveURL.deletingLastPathComponent()
                .appendingPathComponent(".jessi-nethernet-\(UUID().uuidString).jar")
            do {
                try fm.copyItem(at: archiveURL, to: tempURL)
            } catch {
                NSLog("[JESSI NetherNet] ERROR creating safe patch copy for %@: %@",
                      archiveURL.lastPathComponent, error.localizedDescription)
                failures += nestedPaths.count
                continue
            }

            // Work on a copy so a failed ZIP update can never damage the user's original JAR.
            let updateSucceeded: Bool = {
                guard let archive = Archive(url: tempURL, accessMode: .update) else { return false }
                do {
                    for path in nestedPaths {
                        guard let oldEntry = archive.first(where: { $0.path == path }) else {
                            throw NSError(domain: "JessiNetherNetJarPatcher", code: 1,
                                          userInfo: [NSLocalizedDescriptionKey: "Nested entry disappeared"])
                        }
                        try archive.remove(oldEntry)
                        try archive.addEntry(with: path, fileURL: patchedJarURL, compressionMethod: .deflate)
                    }
                    return true
                } catch {
                    NSLog("[JESSI NetherNet] ERROR updating %@: %@",
                          archiveURL.lastPathComponent, error.localizedDescription)
                    return false
                }
            }()

            guard updateSucceeded else {
                try? fm.removeItem(at: tempURL)
                failures += nestedPaths.count
                continue
            }

            // Re-open the completed archive and compare every embedded JAR byte-for-byte.
            let verified: Bool = {
                guard let archive = Archive(url: tempURL, accessMode: .read) else { return false }
                for path in nestedPaths {
                    guard let entry = archive.first(where: { $0.path == path }) else { return false }
                    var extracted = Data()
                    do {
                        try archive.extract(entry) { chunk in extracted.append(chunk) }
                    } catch {
                        NSLog("[JESSI NetherNet] ERROR verifying %@ in %@: %@",
                              path, archiveURL.lastPathComponent, error.localizedDescription)
                        return false
                    }
                    if extracted != replacementData { return false }
                }
                return true
            }()

            guard verified else {
                NSLog("[JESSI NetherNet] ERROR: byte verification failed for %@; original left untouched",
                      archiveURL.lastPathComponent)
                try? fm.removeItem(at: tempURL)
                failures += nestedPaths.count
                continue
            }

            let backupURL = archiveURL.deletingLastPathComponent()
                .appendingPathComponent(".jessi-nethernet-backup-\(UUID().uuidString).jar")
            do {
                try fm.moveItem(at: archiveURL, to: backupURL)
                do {
                    try fm.moveItem(at: tempURL, to: archiveURL)
                    try? fm.removeItem(at: backupURL)
                    patchedCount += nestedPaths.count
                    NSLog("[JESSI NetherNet] Verified and installed %d replacement(s) in %@",
                          nestedPaths.count, archiveURL.lastPathComponent)
                } catch {
                    try? fm.moveItem(at: backupURL, to: archiveURL)
                    throw error
                }
            } catch {
                NSLog("[JESSI NetherNet] ERROR installing patched copy for %@: %@",
                      archiveURL.lastPathComponent, error.localizedDescription)
                try? fm.removeItem(at: tempURL)
                failures += nestedPaths.count
            }
        }

        NSLog("[JESSI NetherNet] Scan complete: %d JAR(s) scanned, %d verified replacement(s), %d failure(s)",
              scannedJars, patchedCount, failures)

        guard failures == 0, patchedCount > 0 else {
            NSLog("[JESSI NetherNet] ERROR: refusing server startup; no fully verified nested binding replacement was made")
            return false
        }
        return true
    }
}
