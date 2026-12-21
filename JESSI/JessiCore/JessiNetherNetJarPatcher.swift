import Foundation
import ZIPFoundation

@objc(JessiNetherNetJarPatcher)
public final class JessiNetherNetJarPatcher: NSObject {
    /// Replaces Geyser's nested desktop-only libdatachannel Java binding before
    /// NeoForge discovers FML plugin jars. This must happen before JVM startup.
    @objc(patchModsAtPath:)
    public static func patchMods(atPath modsPath: String) -> Bool {
        let fileManager = FileManager.default
        let modsURL = URL(fileURLWithPath: modsPath, isDirectory: true)
        let patchedJarURL = Bundle.main.bundleURL.appendingPathComponent("LibDataChannelJava-iOS.jar")

        guard fileManager.fileExists(atPath: patchedJarURL.path) else {
            NSLog("[JESSI NetherNet] Patched Java binding is missing: %@", patchedJarURL.path)
            return false
        }
        guard let enumerator = fileManager.enumerator(
            at: modsURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            NSLog("[JESSI NetherNet] Cannot enumerate mods directory: %@", modsPath)
            return false
        }

        var patchedCount = 0
        var failures = 0
        for case let archiveURL as URL in enumerator where archiveURL.pathExtension.lowercased() == "jar" {
            guard let readArchive = Archive(url: archiveURL, accessMode: .read) else { continue }
            let nestedEntries = readArchive.filter {
                let name = URL(fileURLWithPath: $0.path).lastPathComponent.lowercased()
                return name.hasPrefix("libdatachannel-java-") && name.hasSuffix(".jar")
            }
            guard !nestedEntries.isEmpty else { continue }

            guard let updateArchive = Archive(url: archiveURL, accessMode: .update) else {
                NSLog("[JESSI NetherNet] Cannot open mod archive for update: %@", archiveURL.lastPathComponent)
                failures += 1
                continue
            }

            for nestedEntry in nestedEntries {
                do {
                    guard let currentEntry = updateArchive.first(where: { $0.path == nestedEntry.path }) else {
                        throw NSError(domain: "JessiNetherNetJarPatcher", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "Nested libdatachannel entry disappeared"])
                    }
                    try updateArchive.remove(currentEntry)
                    try updateArchive.addEntry(
                        with: nestedEntry.path,
                        fileURL: patchedJarURL,
                        compressionMethod: .deflate
                    )
                    patchedCount += 1
                    NSLog("[JESSI NetherNet] Replaced nested %@ in %@",
                          nestedEntry.path, archiveURL.lastPathComponent)
                } catch {
                    NSLog("[JESSI NetherNet] Failed to replace %@ in %@: %@",
                          nestedEntry.path, archiveURL.lastPathComponent, error.localizedDescription)
                    failures += 1
                }
            }
        }

        if failures > 0 {
            NSLog("[JESSI NetherNet] Nested binding patch failed (%d failure(s), %d replacement(s))",
                  failures, patchedCount)
            return false
        }
        if patchedCount == 0 {
            NSLog("[JESSI NetherNet] No nested libdatachannel Java jar found in %@", modsPath)
        } else {
            NSLog("[JESSI NetherNet] Replaced %d nested libdatachannel Java jar(s)", patchedCount)
        }
        return true
    }
}
