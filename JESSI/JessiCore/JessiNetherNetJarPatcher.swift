import Foundation
import ZIPFoundation

@objc(JessiNetherNetJarPatcher)
public final class JessiNetherNetJarPatcher: NSObject {
    /// Replace the desktop-only binding inside mod JARs before NeoForge scans Jar-in-Jar dependencies.
    @objc(patchModsAtPath:)
    public static func patchMods(atPath modsPath: String) -> Bool {
        let fm = FileManager.default
        let modsURL = URL(fileURLWithPath: modsPath, isDirectory: true)
        let patchedJarURL = Bundle.main.bundleURL.appendingPathComponent("LibDataChannelJava-iOS.jar")

        guard fm.fileExists(atPath: patchedJarURL.path),
              let patchedJar = Archive(url: patchedJarURL, accessMode: .read),
              patchedJar.first(where: { $0.path == "tel/schich/libdatachannel/Platform.class" }) != nil,
              patchedJar.first(where: { $0.path == "tel/schich/libdatachannel/LibDataChannel.class" }) != nil else {
            NSLog("[JESSI NetherNet] ERROR: patched iOS Java binding is missing or incomplete at %@", patchedJarURL.path)
            return false
        }

        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: modsURL.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let enumerator = fm.enumerator(at: modsURL, includingPropertiesForKeys: [.isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else {
            NSLog("[JESSI NetherNet] ERROR: cannot enumerate mods directory %@", modsPath)
            return false
        }

        var scannedJars = 0
        var patchedCount = 0
        var failures = 0

        for case let archiveURL as URL in enumerator where archiveURL.pathExtension.lowercased() == "jar" {
            scannedJars += 1

            // Close the read archive before opening the same ZIP for update.
            let nestedPaths: [String] = {
                guard let archive = Archive(url: archiveURL, accessMode: .read) else { return [] }
                return archive.compactMap { entry in
                    let name = URL(fileURLWithPath: entry.path).lastPathComponent.lowercased()
                    return name.hasPrefix("libdatachannel-java-") && name.hasSuffix(".jar") ? entry.path : nil
                }
            }()

            guard !nestedPaths.isEmpty else { continue }
            NSLog("[JESSI NetherNet] Found %d nested libdatachannel JAR(s) in %@",
                  nestedPaths.count, archiveURL.lastPathComponent)

            guard let archive = Archive(url: archiveURL, accessMode: .update) else {
                NSLog("[JESSI NetherNet] ERROR: cannot open %@ for update", archiveURL.lastPathComponent)
                failures += nestedPaths.count
                continue
            }

            for path in nestedPaths {
                do {
                    guard let oldEntry = archive.first(where: { $0.path == path }) else {
                        throw NSError(domain: "JessiNetherNetJarPatcher", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "Nested entry disappeared before replacement"])
                    }
                    try archive.remove(oldEntry)
                    try archive.addEntry(with: path, fileURL: patchedJarURL, compressionMethod: .deflate)
                    patchedCount += 1
                    NSLog("[JESSI NetherNet] Replaced %@ in %@", path, archiveURL.lastPathComponent)
                } catch {
                    NSLog("[JESSI NetherNet] ERROR replacing %@ in %@: %@",
                          path, archiveURL.lastPathComponent, error.localizedDescription)
                    failures += 1
                }
            }
        }

        NSLog("[JESSI NetherNet] Scan complete: %d mod JAR(s), %d replacements, %d failures",
              scannedJars, patchedCount, failures)

        // Never allow startup to continue with the known-incompatible desktop binding.
        guard failures == 0, patchedCount > 0 else {
            NSLog("[JESSI NetherNet] ERROR: refusing server startup because no verified nested binding replacement was made")
            return false
        }
        return true
    }
}
