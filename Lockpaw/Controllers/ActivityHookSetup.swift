import Foundation

/// Keeps the `lockpaw activity` hooks in step with "Sleep when agents finish". They run a
/// lockpaw process on every tool call, so they only exist while the switch is on: turning
/// it on adds them to the agents that already ping Lockpaw (`--if-connected`, so no config
/// is created for an agent the user doesn't have), turning it off removes them, and
/// connecting Claude Code or Gemini CLI while it is on adds theirs. The switch is disabled
/// while a run is in flight, so a quick double toggle can't leave the hooks out of step.
@MainActor
final class ActivityHookSetup: ObservableObject {
    static let shared = ActivityHookSetup()
    static let tools = ["claude", "gemini"]

    @Published private(set) var isRunning = false
    @Published private(set) var failure: String?

    private init() {}

    func apply(enabled: Bool) {
        guard !isRunning else { return }
        isRunning = true
        failure = nil
        Task {
            var failures: [String] = []
            for tool in Self.tools {
                if let message = await Self.run(tool, enabled: enabled) { failures.append(message) }
            }
            failure = failures.first
            isRunning = false
        }
    }

    func agentConnected(_ tool: String) {
        guard Self.tools.contains(tool), UserDefaults.standard.bool(forKey: AgentSleepPolicy.enabledKey) else { return }
        Task {
            if let message = await Self.run(tool, enabled: true) { failure = message }
        }
    }

    private static func run(_ tool: String, enabled: Bool) async -> String? {
        let arguments = enabled
            ? ["install-hook", tool, "--activity", "--if-connected"]
            : ["remove-hook", tool, "--activity"]
        guard case .failure(let message) = await BundledCLI.run(arguments) else { return nil }
        return message.isEmpty ? "Couldn't update the \(tool) activity hooks." : message
    }
}
