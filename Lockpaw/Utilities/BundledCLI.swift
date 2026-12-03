import Foundation

/// The `lockpaw` tool inside the app bundle, which Settings runs to write agent configs
/// (it keeps a backup of each). Runs off the main thread. A ⚠️ on stdout with exit 0 (a
/// Codex `notify` it can't safely edit) counts as a failure, so a button never claims a
/// write that didn't happen.
enum BundledCLI {
    enum Outcome: Equatable {
        case success
        case failure(String)
    }

    static func run(_ arguments: [String], treatWarningAsFailure: Bool = true) async -> Outcome {
        guard let cli = Bundle.main.sharedSupportURL?.appendingPathComponent("lockpaw"),
              FileManager.default.isExecutableFile(atPath: cli.path) else {
            return .failure("The bundled lockpaw tool is missing. Reinstall Lockpaw.")
        }
        return await Task.detached {
            let process = Process()
            process.executableURL = cli
            process.arguments = arguments
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                return .failure(error.localizedDescription)
            }
            let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if process.terminationStatus != 0 {
                return .failure(err.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if treatWarningAsFailure, out.contains("⚠️") {
                return .failure(out.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return .success
        }.value
    }
}
