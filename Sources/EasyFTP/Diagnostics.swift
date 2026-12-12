import AppKit
import EasyFTPCore
import Foundation

/// Builds the diagnostic bundle the person can share: redacted logs plus versions and settings.
/// User names, hosts and paths become tokens unless the person ticks "include"; secrets are
/// never in the logs to begin with.
enum Diagnostics {
    static func systemSummary() -> String {
        let p = ProcessInfo.processInfo
        var lines = [
            "CloudScale Easy FTP \(Updater.currentVersion) (\(Updater.currentBuild))",
            "macOS \(p.operatingSystemVersionString), \(machine())",
            "libssh2 \(SSHLibrary.version)",
            "libcurl: \(CurlLibrary.version)",
            "TLS: \(CurlLibrary.tlsBackend)",
            "Protocols compiled in: SFTP, SCP (libssh2); \(CurlLibrary.protocols.filter { $0.hasPrefix("ftp") }.joined(separator: ", ")) (libcurl)",
            "Uptime: \(Int(p.systemUptime / 3600))h, memory \(p.physicalMemory / 1_073_741_824) GB",
        ]
        let d = UserDefaults.standard
        let keys = [Pref.perHost, Pref.globalLimit, Pref.defaultConflict, Pref.temporaryUploadNames, Pref.verifyChecksums, Pref.appearance, Pref.density, Pref.autoUpdate, Pref.logLevel]
        lines.append("Settings: " + keys.map { "\($0)=\(d.object(forKey: $0).map { "\($0)" } ?? "-")" }.joined(separator: " "))
        lines.append("Profiles: \(ProfileStore().all.count), trusted host keys: \(TrustStore.shared.all.count)")
        return lines.joined(separator: "\n")
    }

    static func machine() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    /// The export as text (also what the Log window copies).
    static func render(_ entries: [LogEntry], includeSensitive: Bool) -> String {
        let r = Redactor(includeSensitive: includeSensitive)
        // First pass registers every sensitive value, so free text mentioning one is scrubbed too.
        for e in entries { for (k, v) in e.fields { if case .sensitive(let s) = v { _ = r.token(s, kind: k) } } }
        return entries.map { $0.exportLine(redactor: r) }.joined(separator: "\n")
    }

    /// Builds the zip off the main thread (reading and redacting a big log takes a while).
    @MainActor
    static func exportBundle(includeSensitive: Bool) async throws -> URL {
        let summary = systemSummary()
        return try await Task.detached(priority: .userInitiated) {
            try writeBundle(includeSensitive: includeSensitive, summary: summary)
        }.value
    }

    /// Writes a zip to ~/Downloads and returns it.
    nonisolated static func writeBundle(includeSensitive: Bool, summary: String) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("EasyFTP-Diagnostics-\(stamp)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        Log.shared.flush()
        let entries = Log.shared.readAll()
        let header = """
        CloudScale Easy FTP diagnostic report
        Created: \(Date())
        Redaction: \(includeSensitive ? "OFF — host names, user names and paths are included" : "ON — host names, user names and paths are replaced by tokens like <host#a1b2c3>")
        Passwords, passphrases and sign-in prompts are never logged.

        \(summary)

        ---- log (\(entries.count) entries, oldest first) ----

        """
        try (header + render(entries, includeSensitive: includeSensitive)).write(to: work.appendingPathComponent("easyftp-log.txt"), atomically: true, encoding: .utf8)
        let jobs = (try? Data(contentsOf: AppPaths.queue)).map { _ in "queue.json present" } ?? "no saved queue"
        try "\(summary)\n\(jobs)\n".write(to: work.appendingPathComponent("system.txt"), atomically: true, encoding: .utf8)
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let zip = downloads.appendingPathComponent("EasyFTP-Diagnostics-\(stamp).zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", work.path, zip.path]
        try p.run()
        p.waitUntilExit()
        try? FileManager.default.removeItem(at: work)
        guard p.terminationStatus == 0 else { throw FTPError.local("Could not create the diagnostics zip.") }
        Log.shared.info("diagnostics", "Exported diagnostics", ["redacted": .plain(String(!includeSensitive))])
        return zip
    }

    /// Opens the share sheet for the bundle anchored to a view, or reveals it in Finder.
    @MainActor
    static func share(includeSensitive: Bool, from view: NSView?) {
        Task { @MainActor in
            do {
                let zip = try await exportBundle(includeSensitive: includeSensitive)
                if let view, view.window != nil {
                    let picker = NSSharingServicePicker(items: [zip])
                    picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([zip])
                }
            } catch {
                let a = NSAlert(error: error)
                a.runModal()
            }
        }
    }

    @MainActor
    static func emailSupport(includeSensitive: Bool) {
        Task { @MainActor in
            do {
                let zip = try await exportBundle(includeSensitive: includeSensitive)
                if let svc = NSSharingService(named: .composeEmail) {
                    svc.subject = "Easy FTP \(Updater.currentVersion) diagnostics"
                    svc.perform(withItems: ["Describe what happened:\n\n", zip])
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([zip])
                }
            } catch { NSAlert(error: error).runModal() }
        }
    }
}

/// Uncaught exceptions and fatal signals are written to the log before the app dies, and a
/// marker file tells the next launch that the previous one did not quit cleanly.
enum CrashReporter {
    static func install() {
        NSSetUncaughtExceptionHandler { e in
            Log.shared.emergency("Uncaught exception \(e.name.rawValue): \(e.reason ?? "") \(e.callStackSymbols.prefix(25).joined(separator: " | "))")
        }
        for sig in [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP] {
            signal(sig) { s in
                Log.shared.emergency("Fatal signal \(s). \(Thread.callStackSymbols.prefix(25).joined(separator: " | "))")
                signal(s, SIG_DFL)
                raise(s)
            }
        }
        // Writing to a socket the server closed must be an error, not a process kill.
        signal(SIGPIPE, SIG_IGN)
    }

    /// True if the previous run ended without a clean quit. Marks this run as started.
    static func previousRunCrashed() -> Bool {
        let marker = AppPaths.crashMarker
        let crashed = FileManager.default.fileExists(atPath: marker.path)
        FileManager.default.createFile(atPath: marker.path, contents: Data("\(ProcessInfo.processInfo.processIdentifier)".utf8))
        return crashed
    }

    static func cleanExit() {
        try? FileManager.default.removeItem(at: AppPaths.crashMarker)
    }
}
