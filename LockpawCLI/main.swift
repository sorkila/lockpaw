import Foundation

// The `lockpaw` command-line tool. Lets AI coding agents (Claude Code, Codex,
// Gemini CLI, Cursor, Copilot CLI, Aider, or anything scriptable) ping Lockpaw so
// the locked screen glows and a notification fires when they need you.
//
// Transport: a DistributedNotificationCenter message — NOT the lockpaw:// URL
// scheme — so a background ping never launches the app when it isn't running.

let pingNotificationName = "com.eriknielsen.lockpaw.ping"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("Error: " + message + "\n").utf8))
    exit(1)
}

/// Resolve the user's home via $HOME (the convention agent CLIs use to locate their
/// own config), falling back to the account home. NOT homeDirectoryForCurrentUser
/// alone — that ignores $HOME.
func homeDirectory() -> URL {
    if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
        return URL(fileURLWithPath: home, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
}

func printUsage() {
    print("""
    lockpaw: tap Lockpaw when your AI agent needs you

    USAGE:
      lockpaw ping                  Signal Lockpaw (locked screen glows + notification)
                                    --agent <name> says who is pinging; a hook payload
                                    on stdin adds the project and the reason.
                                    --done | --waiting | --error say what happened when
                                    the payload doesn't. --print shows what would be sent.
                                    -- <command> runs that command next, with the
                                    arguments the agent added (keeps another Codex notify).
      lockpaw activity              Report that an agent session is working or has ended,
                                    from a hook payload on stdin. Feeds "Sleep when agents
                                    finish"; never glows the screen. --print shows it.
      lockpaw install-cli           Symlink this tool into your PATH (~/.local/bin)
      lockpaw install-hook <tool>   Wire up an agent. <tool>: claude | codex | gemini |
                                    cursor | copilot | aider
                                    Add --print to show the snippet without writing it.
                                    claude --presence also sets CLAUDE_CLIENT_PRESENCE_FILE,
                                    so Claude's phone pushes only come while you're away.
                                    claude | gemini --activity adds only the hooks behind
                                    "Sleep when agents finish" (--if-connected: only if
                                    the agent already pings Lockpaw).
      lockpaw remove-hook <tool> --activity
                                    Take those activity hooks out again.
      lockpaw --help                Show this help

    EXAMPLES:
      lockpaw install-cli
      lockpaw install-hook claude
      lockpaw install-hook claude --presence
      lockpaw install-hook codex --print

    Lockpaw stays locked while you're away; ping just lets you know it's time to look.
    """)
}

// MARK: - ping

/// The JSON payload an agent's hook pipes in. Skipped on a terminal so a hand-typed
/// `lockpaw ping` never waits for input. The whole read shares one deadline, not just
/// the first byte: a hook runner that writes and then keeps the pipe open must not hang
/// the hook, and a closed or broken stdin (POLLNVAL / POLLERR) is simply no payload.
/// Stdin at /dev/null (Codex notify) reads EOF at once. A payload cut off by the
/// deadline or the size cap fails to parse and is sent as a bare ping.
func readHookPayload(deadline seconds: TimeInterval = 2, limit: Int = 4 << 20) -> [String: Any] {
    guard isatty(STDIN_FILENO) == 0 else { return [:] }
    let end = Date().addingTimeInterval(seconds)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    while data.count < limit {
        let remainingMs = Int32(end.timeIntervalSinceNow * 1_000)
        guard remainingMs > 0 else { break }
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, remainingMs) > 0,
              descriptor.revents & Int16(POLLNVAL | POLLERR) == 0 else { break }
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        guard count > 0 else { break }
        data.append(buffer, count: count)
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

func sendPing(arguments: [String], printOnly: Bool, readsStdin: Bool = true) {
    let info = AgentPing.userInfo(arguments: arguments, stdinPayload: readsStdin ? readHookPayload() : [:])

    if printOnly {
        for key in info.keys.sorted() { print("\(key): \(info[key] ?? "")") }
        return
    }
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(pingNotificationName),
        object: nil,
        userInfo: info.isEmpty ? nil : info,
        deliverImmediately: true
    )
}

/// Hands off to the user's own Codex notify command once the ping is sent. `exec` keeps
/// its stdin, stdout, environment and exit status, so it runs exactly as Codex would have
/// run it, payload included. The command is looked up on PATH, as Codex does.
func runChainedNotify(_ argv: [String], printOnly: Bool) {
    if printOnly {
        print("then runs: \(argv.joined(separator: " "))")
        return
    }
    var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
    execvp(argv[0], &cArgs)
    fail("Could not run the notify command after Lockpaw (\(argv[0])): \(String(cString: strerror(errno)))")
}

func sendActivity(arguments: [String], printOnly: Bool) {
    guard let info = AgentActivity.userInfo(arguments: arguments, stdinPayload: readHookPayload()) else {
        if printOnly { print("(not an activity event, or no session id: nothing sent)") }
        return
    }
    if printOnly {
        for key in info.keys.sorted() { print("\(key): \(info[key] ?? "")") }
        return
    }
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(AgentActivity.distributedName),
        object: nil,
        userInfo: info,
        deliverImmediately: true
    )
}

// MARK: - install-cli

/// The real on-disk path of this running binary (inside Lockpaw.app), resolving
/// through any symlink it was invoked via so the install target points at the app.
func currentBinaryURL() -> URL? {
    let arg0 = CommandLine.arguments[0]
    if arg0.hasPrefix("/") {
        return URL(fileURLWithPath: arg0).resolvingSymlinksInPath()
    }
    if let path = Bundle.main.executablePath, path.hasSuffix("lockpaw") {
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }
    return nil
}

/// Create or refresh `~/.local/bin/lockpaw` → this binary. Idempotent; re-running
/// picks up a moved app. Returns the symlink URL.
@discardableResult
func ensureCLISymlink() throws -> URL {
    let fm = FileManager.default
    guard let exec = currentBinaryURL() else {
        throw NSError(domain: "Lockpaw", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Could not determine the lockpaw binary path."
        ])
    }
    let binDir = homeDirectory().appendingPathComponent(".local/bin", isDirectory: true)
    let link = binDir.appendingPathComponent("lockpaw")
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    if (try? link.checkResourceIsReachable()) == true || fm.fileExists(atPath: link.path) {
        try? fm.removeItem(at: link)
    }
    try fm.createSymbolicLink(at: link, withDestinationURL: exec)
    return link
}

func installCLI() {
    let link: URL
    do {
        link = try ensureCLISymlink()
        print("✓ Linked lockpaw → \(link.path)")
    } catch {
        fail("Could not create symlink: \(error.localizedDescription)")
    }

    let binDir = link.deletingLastPathComponent()

    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let onPath = path.split(separator: ":").contains { $0 == binDir.path }
    if onPath {
        print("  You can now run `lockpaw ping` from anywhere.")
    } else {
        print("""

        ⚠️  \(binDir.path) is not on your PATH. Add this to your shell profile
            (~/.zshrc or ~/.bashrc), then restart your shell:
                export PATH="$HOME/.local/bin:$PATH"
        """)
    }
}

// MARK: - install-hook

/// Refresh `<file>.bak` with the current contents, if the file exists.
func backupFile(at url: URL) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else { return }
    let backup = url.appendingPathExtension("bak")
    try? fm.removeItem(at: backup)
    try? fm.copyItem(at: url, to: backup)
}

func writeJSON(_ object: [String: Any], to url: URL, label: String) {
    do {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        backupFile(at: url)
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: url)
        print("✓ Updated \(label) config at \(url.path)")
    } catch {
        fail("Could not write \(label) config: \(error.localizedDescription)")
    }
}

func readJSONObject(at url: URL) -> [String: Any] {
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return obj
}

/// Claude Code's config directory: $CLAUDE_CONFIG_DIR if set (users running multiple
/// profiles point it elsewhere), otherwise ~/.claude.
func claudeConfigDirectory() -> URL {
    if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
        return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
    }
    return homeDirectory().appendingPathComponent(".claude", isDirectory: true)
}

/// The hook command we write. `$HOME/.local/bin/lockpaw` rather than bare `lockpaw`
/// so the hook works even when `~/.local/bin` isn't on the agent's PATH; the shell
/// that runs hook commands expands `$HOME`. The symlink (not the app bundle path)
/// keeps the hook valid when the app moves or updates.
func shellPingCommand(agent: String, kind: AgentPing.KindFlag? = nil) -> String {
    "\"$HOME/.local/bin/lockpaw\" ping --agent \(agent)" + (kind.map { " \($0.flag)" } ?? "")
}

/// The command points at the ~/.local/bin symlink; bail out if it can't be created.
func requireCLISymlink() {
    do {
        try ensureCLISymlink()
    } catch {
        fail("Could not install the lockpaw command: \(error.localizedDescription)")
    }
}

func claudeStyleSnippet(
    path: String,
    events: [String],
    command: String,
    matchers: [String: String] = [:],
    hookFields: [String: Any] = [:]
) -> String {
    let escaped = command.replacingOccurrences(of: "\"", with: "\\\"")
    let width = events.map(\.count).max() ?? 0
    let fields = hookFields.keys.sorted().compactMap { key -> String? in
        guard let data = try? JSONSerialization.data(withJSONObject: hookFields[key] as Any, options: .fragmentsAllowed),
              let value = String(data: data, encoding: .utf8) else { return nil }
        return ", \"\(key)\": \(value)"
    }.joined()
    let lines = events.map { event in
        let padding = String(repeating: " ", count: width - event.count)
        let matcher = matchers[event].map { "\"matcher\": \"\($0)\", " } ?? ""
        return "    \"\(event)\": \(padding)[{ \(matcher)\"hooks\": [{ \"type\": \"command\", \"command\": \"\(escaped)\"\(fields) }] }]"
    }
    return """
    Add to \(path):

      "hooks": {
    \(lines.joined(separator: ",\n"))
      }
    """
}

/// `presence` also points Claude Code's `CLAUDE_CLIENT_PRESENCE_FILE` at the marker the app
/// keeps while you're at the Mac, so Remote Control pushes reach the phone only while
/// you're away. Opt-in: it changes when Claude Code pushes, so it takes an explicit flag
/// (or the Settings button). Someone else's value is never overwritten.
func installClaudeHook(printOnly: Bool, presence: Bool) {
    let url = claudeConfigDirectory().appendingPathComponent("settings.json")
    // StopFailure runs instead of Stop when a turn ends on an API error.
    let events = ["Notification", "Stop", "StopFailure"]
    let command = shellPingCommand(agent: "claude")
    let matchers = ["Notification": AgentHookConfig.claudeNotificationMatcher]
    let markerPath = ClaudePresence.markerURL.path
    if printOnly {
        print(claudeStyleSnippet(path: url.path, events: events, command: command, matchers: matchers))
        if presence { print("\n  \(ClaudePresence.settingsSnippet(path: markerPath))") }
        return
    }
    requireCLISymlink()
    var root = AgentHookConfig.mergingPingHook(
        into: readJSONObject(at: url), events: events, command: command, matchers: matchers
    )
    var envResult: ClaudePresence.EnvMerge?
    if presence {
        let merged = ClaudePresence.mergingEnv(into: root, path: markerPath)
        root = merged.root
        envResult = merged.result
    }
    writeJSON(root, to: url, label: "Claude Code")
    switch envResult {
    case nil:
        break
    case .added, .upgraded, .unchanged:
        print("✓ Claude's phone pushes now only come while you're away (\(ClaudePresence.environmentKey)).")
        print("  New Claude Code sessions pick it up. Lockpaw keeps the marker while you're at this Mac.")
    case .foreign:
        print("""
        ⚠️  \(url.path) already sets `\(ClaudePresence.environmentKey)` (or its `env` isn't an object),
        so it was left untouched. To use Lockpaw's marker, set it to:
            \(ClaudePresence.settingsSnippet(path: markerPath))
        """)
    }
}

/// Codex's config directory: $CODEX_HOME if set, otherwise ~/.codex.
func codexHomeDirectory() -> URL {
    CodexConfig.directory(environment: ProcessInfo.processInfo.environment, home: homeDirectory())
}

/// Codex gets two hooks, split by role. `notify` says a turn finished: stable, no trust
/// step, and still supported. `PermissionRequest` in hooks.json says it is blocked on you
/// — the amber signal notify can't give. Hooks stay skipped until the user trusts them in
/// Codex's `/hooks`, so a Codex that never trusts it still has the core signal; and
/// `Stop` is deliberately not hooked, since it would double-fire with notify.
func installCodexHook(printOnly: Bool) {
    installCodexNotify(printOnly: printOnly)
    installCodexPermissionHook(printOnly: printOnly)
}

func installCodexPermissionHook(printOnly: Bool) {
    let url = codexHomeDirectory().appendingPathComponent("hooks.json")
    // Literal path: Codex doesn't document a shell for hook commands. Empty stdout and
    // exit 0 is "no decision", so the normal approval prompt still appears.
    let linkPath = homeDirectory().appendingPathComponent(".local/bin/lockpaw").path
    let command = "\(linkPath) ping --agent codex"
    let events = ["PermissionRequest"]
    if printOnly {
        print(claudeStyleSnippet(path: url.path, events: events, command: command))
        print("Then run /hooks in Codex and trust the Lockpaw hook.")
        return
    }
    requireCLISymlink()
    writeJSON(
        AgentHookConfig.mergingPingHook(
            into: readJSONObject(at: url), events: events, command: command,
            hookFields: ["timeout": 5]
        ),
        to: url, label: "Codex hooks"
    )
    print("""
    → One more step: Codex skips new hooks until you trust them. Run /hooks in Codex
      and trust the Lockpaw PermissionRequest hook, so the screen turns amber when
      Codex is waiting for your approval.
    """)
}

func installCodexNotify(printOnly: Bool) {
    // Codex executes `notify` as an argv array (no shell), so the path must be
    // literal. The ~/.local/bin symlink keeps it stable across app moves and updates.
    let linkPath = homeDirectory().appendingPathComponent(".local/bin/lockpaw").path
    let command = [linkPath, "ping", "--agent", "codex"]
    let line = CodexConfig.notifyLine(command)
    let url = codexHomeDirectory().appendingPathComponent("config.toml")
    if printOnly {
        print("""
        Add to \(url.path), at the top level, before any [section]. Codex ignores `notify` in project configs.

          \(line)

        If notify is already set, put Lockpaw first and keep yours after a --:
          notify = ["\(linkPath)", "ping", "--agent", "codex", "--", <your command>]
        """)
        return
    }

    requireCLISymlink()

    let fm = FileManager.default
    let contents = (try? String(contentsOf: url, encoding: .utf8)) ?? ""

    let merged: String
    var chainedFrom: [String]?
    switch AgentHookConfig.mergingCodexNotify(into: contents, command: command) {
    case .unchanged:
        print("✓ Codex config already routes notify through Lockpaw.")
        return
    case .unreadable:
        print("""
        ⚠️  Lockpaw did not change \(url.path).
        Its notify setting, or the file around it, is in a form Lockpaw can't safely edit.
        Until notify runs Lockpaw, Codex won't tell Lockpaw when a turn finishes.

        Edit the file by hand. Put this line at the top level, before any [section]:

            \(line)

        Replace any notify line that's already there. Codex reads only one.
        To keep your own notify command too, add it after a --:

            notify = ["\(linkPath)", "ping", "--agent", "codex", "--", <your command>]

        Then restart Codex.
        """)
        return
    case .chained(let text, let original):
        merged = text
        chainedFrom = original
    case .added(let text), .upgraded(let text):
        merged = text
    }

    do {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        backupFile(at: url)
        try merged.write(to: url, atomically: true, encoding: .utf8)
        print("✓ Set notify in Codex config at \(url.path)")
        if let original = chainedFrom {
            print("""
            → notify already ran another command. It still runs, right after Lockpaw's ping.
              The previous file is at \(url.path).bak.
              If you remove Lockpaw, set notify back to:
                \(CodexConfig.notifyLine(original))
            """)
        }
    } catch {
        fail("Could not write Codex config: \(error.localizedDescription)")
    }
}

func installGeminiHook(printOnly: Bool) {
    // Gemini CLI adopted Claude Code's hook schema (stable since mid-2026), so the
    // same merge applies. AfterAgent fires once per turn after the final response;
    // Notification fires on system alerts like tool-permission prompts.
    let url = geminiSettingsURL()
    let events = ["Notification", "AfterAgent"]
    let command = shellPingCommand(agent: "gemini")
    if printOnly { print(claudeStyleSnippet(path: url.path, events: events, command: command)); return }
    requireCLISymlink()
    writeJSON(AgentHookConfig.mergingPingHook(into: readJSONObject(at: url), events: events, command: command),
              to: url, label: "Gemini CLI")
}

func geminiSettingsURL() -> URL {
    homeDirectory().appendingPathComponent(".gemini/settings.json")
}

// MARK: - activity hooks ("Sleep when agents finish")

func activityTarget(_ tool: String) -> (url: URL, label: String, hooks: AgentHookConfig.ActivityHooks)? {
    guard let hooks = AgentHookConfig.activityHooks(for: tool) else { return nil }
    switch tool {
    case "claude": return (claudeConfigDirectory().appendingPathComponent("settings.json"), "Claude Code", hooks)
    case "gemini": return (geminiSettingsURL(), "Gemini CLI", hooks)
    default: return nil
    }
}

/// Settings runs this when "Sleep when agents finish" is ticked, with --if-connected so an
/// agent that has no Lockpaw ping hook gets no config written, and `remove-hook --activity`
/// when it is cleared.
func installActivityHooks(tool: String, printOnly: Bool, ifConnected: Bool) {
    guard let target = activityTarget(tool) else {
        fail("--activity works with claude and gemini; other agents only say when they finish.")
    }
    if printOnly {
        print(claudeStyleSnippet(
            path: target.url.path, events: target.hooks.events,
            command: target.hooks.command, hookFields: target.hooks.hookFields
        ))
        return
    }
    let root = readJSONObject(at: target.url)
    if ifConnected, !AgentHookConfig.containsHook(in: root) {
        print("– \(target.label) isn't connected to Lockpaw, skipped.")
        return
    }
    requireCLISymlink()
    writeJSON(AgentHookConfig.mergingActivityHooks(into: root, target.hooks), to: target.url, label: target.label)
}

/// A missing or unreadable config holds nothing of Lockpaw's, so it is never written: a
/// write could replace a file that only failed to parse.
func removeActivityHooks(tool: String) {
    guard let target = activityTarget(tool) else {
        fail("--activity works with claude and gemini.")
    }
    let root = readJSONObject(at: target.url)
    guard AgentHookConfig.containsActivityHooks(in: root, target.hooks) else {
        print("✓ No Lockpaw activity hooks in \(target.label)'s config.")
        return
    }
    writeJSON(AgentHookConfig.removingActivityHooks(from: root, target.hooks), to: target.url, label: target.label)
}

func installCursorHook(printOnly: Bool) {
    // Cursor's hooks.json is flat — each event maps straight to [{command}]; `stop`
    // fires when the agent loop completes (in the IDE and the CLI). Cursor doesn't
    // document a shell guarantee for hook commands, so the command uses the literal
    // symlink path: no $HOME expansion needed, and macOS home paths have no spaces.
    let linkPath = homeDirectory().appendingPathComponent(".local/bin/lockpaw").path
    // Cursor's stop payload isn't Claude-shaped, so say what happened explicitly.
    let command = "\(linkPath) ping --agent cursor --done"
    let url = homeDirectory().appendingPathComponent(".cursor/hooks.json")
    let snippet = """
    Add to \(url.path):

      { "version": 1, "hooks": { "stop": [{ "command": "\(command)" }] } }
    """
    if printOnly { print(snippet); return }
    requireCLISymlink()

    var root = readJSONObject(at: url)
    if root["version"] == nil { root["version"] = 1 }
    var hooks = root["hooks"] as? [String: Any] ?? [:]
    var groups = hooks["stop"] as? [[String: Any]] ?? []
    var present = false
    for g in groups.indices {
        if let cmd = groups[g]["command"] as? String, AgentHookConfig.isLockpawPingCommand(cmd) {
            groups[g]["command"] = command
            present = true
        }
    }
    if !present { groups.append(["command": command]) }
    hooks["stop"] = groups
    root["hooks"] = hooks
    writeJSON(root, to: url, label: "Cursor")
}

/// Copilot CLI's hooks directory: $COPILOT_HOME/hooks if set, else ~/.copilot/hooks.
func copilotHooksDirectory() -> URL {
    if let dir = ProcessInfo.processInfo.environment["COPILOT_HOME"], !dir.isEmpty {
        return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
    }
    return homeDirectory().appendingPathComponent(".copilot/hooks", isDirectory: true)
}

func installCopilotHook(printOnly: Bool) {
    // Copilot CLI loads every *.json in its hooks directory, so Lockpaw owns a whole
    // file — nothing foreign to merge with or clobber, and rewriting it is idempotent.
    // agentStop = turn finished; notification = permission prompts and other alerts.
    // The `bash` key guarantees a shell on macOS, so the $HOME form works.
    let url = copilotHooksDirectory().appendingPathComponent("lockpaw.json")
    // Copilot's payload field names aren't documented to match Claude's, so each event
    // says what happened explicitly.
    let done = shellPingCommand(agent: "copilot", kind: .done)
    let waiting = shellPingCommand(agent: "copilot", kind: .waiting)
    let escape = { (command: String) in command.replacingOccurrences(of: "\"", with: "\\\"") }
    let snippet = """
    Write \(url.path):

      {
        "version": 1,
        "hooks": {
          "agentStop":    [{ "type": "command", "bash": "\(escape(done))" }],
          "notification": [{ "type": "command", "bash": "\(escape(waiting))" }]
        }
      }
    """
    if printOnly { print(snippet); return }
    requireCLISymlink()
    writeJSON(
        ["version": 1, "hooks": [
            "agentStop": [["type": "command", "bash": done]],
            "notification": [["type": "command", "bash": waiting]],
        ]],
        to: url, label: "Copilot CLI"
    )
}

func installAiderHook(printOnly: Bool) {
    // Aider has a single notification moment — the LLM finished and awaits input —
    // configured in ~/.aider.conf.yml. The docs don't promise notifications-command
    // implies notifications, so write both keys. Literal symlink path, same
    // reasoning as Cursor.
    let linkPath = homeDirectory().appendingPathComponent(".local/bin/lockpaw").path
    let enableLine = "notifications: true"
    let commandLine = "notifications-command: \"\(linkPath) ping --agent aider --done\""
    let url = homeDirectory().appendingPathComponent(".aider.conf.yml")
    if printOnly {
        print("Add to \(url.path):\n\n  \(enableLine)\n  \(commandLine)")
        return
    }
    requireCLISymlink()

    var contents = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    var changed = false

    if let existing = contents.range(of: #"(?m)^\s*notifications-command\s*:.*$"#, options: .regularExpression) {
        // Upgrade an older lockpaw command in place; never clobber someone else's.
        guard AgentHookConfig.isLockpawPingCommand(String(contents[existing])) else {
            print("""
            ⚠️  \(url.path) already defines `notifications-command`, so it was left untouched.
            To route Aider through Lockpaw, set it to:
                \(commandLine)
            """)
            return
        }
        if contents[existing] != Substring(commandLine) {
            contents.replaceSubrange(existing, with: commandLine)
            changed = true
        }
    } else {
        if !contents.isEmpty && !contents.hasSuffix("\n") { contents += "\n" }
        contents += commandLine + "\n"
        changed = true
    }

    if let enabled = contents.range(of: #"(?m)^\s*notifications\s*:.*$"#, options: .regularExpression) {
        if contents[enabled] != Substring(enableLine) {
            contents.replaceSubrange(enabled, with: enableLine)
            changed = true
        }
    } else {
        contents = contents.replacingOccurrences(of: commandLine, with: enableLine + "\n" + commandLine)
        changed = true
    }

    guard changed else {
        print("✓ Aider config already routes notifications through Lockpaw.")
        return
    }
    do {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        backupFile(at: url)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        print("✓ Updated Aider config at \(url.path)")
    } catch {
        fail("Could not write Aider config: \(error.localizedDescription)")
    }
}

// MARK: - dispatch

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "ping":
    // Unknown trailing args are ignored. Codex appends a JSON payload to the notify program.
    // Anything after `--` is the user's own Codex notify, run once the ping is sent (#45).
    let (own, chained) = CodexConfig.splitChain(args)
    sendPing(arguments: own, printOnly: own.contains("--print"), readsStdin: chained.isEmpty)
    if !chained.isEmpty { runChainedNotify(chained, printOnly: own.contains("--print")) }
case "activity":
    sendActivity(arguments: args, printOnly: args.contains("--print"))
case "install-cli":
    installCLI()
case "install-hook":
    guard args.count >= 2 else {
        fail("Usage: lockpaw install-hook <claude|codex|gemini|cursor|copilot|aider> [--print]")
    }
    let printOnly = args.contains("--print")
    if args.contains("--activity") {
        installActivityHooks(tool: args[1], printOnly: printOnly, ifConnected: args.contains("--if-connected"))
        break
    }
    switch args[1] {
    case "claude": installClaudeHook(printOnly: printOnly, presence: args.contains("--presence"))
    case "codex": installCodexHook(printOnly: printOnly)
    case "gemini": installGeminiHook(printOnly: printOnly)
    case "cursor": installCursorHook(printOnly: printOnly)
    case "copilot": installCopilotHook(printOnly: printOnly)
    case "aider": installAiderHook(printOnly: printOnly)
    default: fail("Unknown tool '\(args[1])'. Use claude, codex, gemini, cursor, copilot, or aider.")
    }
case "remove-hook":
    guard args.count >= 2, args.contains("--activity") else {
        fail("Usage: lockpaw remove-hook <claude|gemini> --activity")
    }
    removeActivityHooks(tool: args[1])
case "--help", "-h", "help", nil:
    printUsage()
case .some(let command):
    fail("Unknown command '\(command)'. Run `lockpaw --help`.")
}
