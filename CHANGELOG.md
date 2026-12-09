# Changelog

## [Unreleased]

## [1.8.1] - 2026-12-09

### Fixed

- The shortcut works while another app has Secure Input on. Terminal with Secure Keyboard Entry turned on, or any password field in front, turns it on, and macOS then hides every keystroke from the way Lockpaw listened for the shortcut. So ⌘⇧L did nothing, with no message, until you left that app. Lockpaw now also registers the shortcut with macOS directly, and that still works under Secure Input. One press still locks or unlocks once.
- Lid-closed mode no longer says "Couldn't reach the helper" after an update. The helper restarts to pick up its new version and used to quit before its answer reached Lockpaw. Sleep was never affected.

## [1.8.0] - 2026-12-09

### Added

- **Sleep when agents finish** (Settings → General → While locked, off by default). While locked, a few minutes (5, 15 or 30) after every Claude Code and Gemini CLI session has finished its turn, Lockpaw puts the Mac to sleep, lifting lid-closed mode first. A session that is running a command (a build, a test run, a subagent) or waiting for your approval keeps the Mac awake, for hours if need be, so the amber glow is never put to sleep. The Mac stays locked, and after a wake it sleeps on its own schedule again until an agent starts working. Moving the mouse or typing at the lock screen restarts the wait. Lockpaw only waits for agents that say when a turn *starts*: Codex, Cursor, Copilot and Aider only report when they finish, and background shells and agents that carry on after a turn ends aren't seen either. A lock with nothing Lockpaw can track never sleeps. Turning it on adds `lockpaw activity` hooks to the Claude Code and Gemini CLI configs that already ping Lockpaw (`UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `SessionEnd`; Gemini's `BeforeAgent`, `BeforeTool`, `AfterTool`, `SessionEnd`), and turning it off removes them, since they run on every tool call. They never hold up the agent (Claude Code runs them in the background, Gemini CLI gives up on one after 3 seconds), send only the agent, the event and the session id, and never glow the screen. Only Lockpaw's own hook command is ever changed or removed. From a terminal: `lockpaw install-hook claude --activity` / `lockpaw remove-hook claude --activity`.

### Changed

- With automatic installs on, a downloaded update now installs and reopens Lockpaw at a quiet moment: after 10 minutes with nobody at the keyboard, or just after your Mac wakes or unlocks. It used to wait until you quit Lockpaw, which could take days, and Lockpaw checked for nothing newer meanwhile. It never happens while your screen is covered or while Settings or another Lockpaw window is open.
- If you use Lockpaw only to cover your screen, with no agents connected, the supporter card can now find you too: after 20 locks and two weeks. It's the same card, shown once ever, and it doesn't mention agents you don't have. Nothing in Lockpaw is gated, and that doesn't change.

### Fixed

- Settings on macOS 26: the top of each pane is no longer hidden under a blurred band below the toolbar. The first rows of General, Lock Screen, Agents and About show in full.

## [1.7.3] - 2026-11-10

### Added

- Settings → About has two switches for updates: check automatically, and install automatically. Turning checks off also turns automatic installs off, so nothing installs unless you ask. Every update is still signed and notarized, as before.

## [1.7.2] - 2026-11-07

### Added

- Claude's phone pushes only while you're away. Lockpaw keeps an empty marker file while your Mac is unlocked and in use. It removes it when you lock, when macOS locks or sleeps, and when Lockpaw quits. Point Claude Code's `CLAUDE_CLIENT_PRESENCE_FILE` at it and Remote Control stops pushing to your phone while you're at the Mac. Set it up in Settings → Agents, or run `lockpaw install-hook claude --presence`. A value you set yourself is never overwritten.

### Fixed

- Codex alerts work when your Codex config already has a `notify` command (#45). Lockpaw used to leave it alone, so Codex never told Lockpaw a turn had finished. Now `lockpaw install-hook codex` runs Lockpaw first and your command right after, with the same details from Codex. A backup of the old config is kept. If the setting is in a form Lockpaw can't safely edit, it changes nothing and prints the exact line to add.
- Settings > Agents no longer shows Codex as connected when its `notify` belongs to another tool, or sits under a `[section]` where Codex never reads it. It says "Codex: notify is used by another tool" until you click Codex.
- Touch ID could stop listening after a click on the lock screen. The click brought Lockpaw to the front, the sensor went quiet without telling Lockpaw, and only the password or the shortcut got you back in. Lockpaw now notices and re-arms Touch ID within a few seconds.

## [1.7.1] - 2026-10-26

### Changed

- The supporter card comes a little sooner: after a week of use and five unlocks after an agent ping, instead of two weeks and ten. Still once ever, still only when your agents have all finished, still gone with one click. Nothing in Lockpaw is gated, and that doesn't change.
- The card suggests $9, or $19 if Lockpaw saves your afternoons. Pay what you want still works.

<!--
Supporter line for the release notes (GitHub Release body and the appcast HTML), last line, once per release:

GitHub Release (markdown):
Lockpaw stays free. If it saves your afternoons, [chip in $9 or $19](https://getlockpaw.com/support/?from=release) or [sponsor on GitHub](https://github.com/sponsors/sorkila).

Appcast (after the </ul> in build/appcast/Lockpaw.html):
<p>Lockpaw stays free. If it saves your afternoons, <a href="https://getlockpaw.com/support/?from=update">chip in $9 or $19</a>.</p>
-->

## [1.7.0] - 2026-10-21

### Changed

- Lockpaw asks for support once, in a small card under the menu bar, after it has kept watch for a while and only when your agents have all finished. It thanks you, says what support pays for, and goes away for good with one click. After that, at most once a year, a line in the menu bar as before. Never on the lock screen, and supporters never see it.
- A new supporter licence now gets a proper welcome: the four supporter mascots introduce themselves.
- **Settings, redone.** Four tabs grouped by what you're doing (General, Lock Screen, Agents, About) instead of six, in the native macOS style with Lockpaw's teal. The window is smaller and steady between tabs, and long tabs scroll instead of running off the bottom. Lock Screen has a live preview that follows your choices. Agents shows which of your agents are already connected. Fewer words everywhere.
- The Appearance setting (System, Light, Dark) is gone; Lockpaw follows your Mac.
- Supporter mascots only appear in the mascot picker for supporters, instead of as a dimmed row.
- Buy Me a Coffee is gone. The supporter licence (pay what you want) and GitHub Sponsors remain, and sponsors can ask for a free licence.

### Fixed

- On macOS 26, opening Settings from `lockpaw://settings`, by opening Lockpaw from Applications while the menu bar icon is hidden, or from inside the app did nothing. Only the menu bar item worked.
- Touch ID problems now leave a readable trail in the system log, so a sensor that stops responding can be explained.
- Opening Settings no longer saves the default relay server to the keychain, and relay settings are only written when they change.
- The shortcut recorder in Settings could keep listening after the window closed, including on the lock screen, where a capital letter typed into the password field could become the new shortcut. It now stops when Settings closes, only ever listens while unlocked, and needs Command, Option or Control.

## [1.6.4] - 2026-10-20

### Fixed

- Touch ID could stop listening partway through a lock when another app came to the front behind the cover (an agent opening a browser, an updater, a background helper). The sensor went quiet without telling Lockpaw, so a touch locked macOS instead of unlocking. Lockpaw now notices and re-arms Touch ID within a second.

## [1.6.3] - 2026-10-20

### Fixed

- Touch ID stopped unlocking a lock that had been up long enough for the display to sleep and macOS to lock, leaving only the password. The macOS lock screen was mistaken for a reason to switch Touch ID off for the rest of the lock. It now stays on, and it comes back after every wake and macOS unlock.

## [1.6.2] - 2026-10-20

### Added

- The lock screen says **who is waiting**. Under the timer, one quiet line per session: a dot for its state, the agent, and how long it has waited (*Claude Code 2m*, *Codex 12m*). Kept until you unlock; a repeat ping from the same session updates its line instead of adding one, and every ping is listed even when two agents finish in the same second. Contributed in #25 by @BkOff-fr.
- The glow says **how urgent**: amber while any agent is blocked on you or stopped on an error, teal when they're all done. A later "done" never repaints a waiting glow teal, and the colour now fades instead of snapping. Errors get a red dot on their line rather than a red screen.
- **Show project names on the lock screen** (Settings → Agents, off by default). Anyone walking past can read a lock screen, so its lines leave the project out unless you turn this on. Notifications always name it.
- **Desktop wallpaper behind the lock screen** (Settings → Lock Screen, off by default), Aerials included. Each display shows its own wallpaper for the Space it's on. Screens showing the same Aerial share one video player, and **Aerials move** picks when it plays: Always, Plugged in (the default; it holds still on battery and in Low Power Mode) or Never. Under Reduce Motion, and whenever it's paused, the Aerial holds its current frame. A dim keeps the lock screen's text and the ping glow readable over bright wallpapers. Asked for in #20 and contributed in #21 by @zazdrew.

### Changed

- The password field is a pill like the macOS login field: what you type starts at the left, so the cursor no longer blinks through the placeholder. **Use Password** is the same size, so opening the field moves nothing.

### Fixed

- The hotkey could stop working after the Mac slept, after a macOS unlock, or after switching users, until Lockpaw was relaunched. The hotkey is now rebuilt after each of those (#29).
- Holding the lock hotkey could leave the keyboard blocked with no lock screen showing, until the hotkey was pressed again. Contributed by @mostafa20021212 (#34).

## [1.6.1] - 2026-10-15

### Security

- **The unlock dialog let the keyboard through to the apps behind the lock screen** ([GHSA-3p84-637v-ppf5](https://github.com/sorkila/lockpaw/security/advisories/GHSA-3p84-637v-ppf5)). While the Touch ID / password dialog was open, the cover was lowered and keystrokes reached macOS, so anyone at a locked Mac could Cmd+Tab to another app, force-quit Lockpaw, or switch Spaces without authenticating. Every version up to 1.6.0 is affected; please update. The password fallback is now a field on the lock screen itself: the cover stays up, and while you type, app switching, Force Quit and Command shortcuts are blocked. Touch ID works as before. Reported and fixed by @beggan78.

### Changed

- The fallback unlock is **Use Password**, a field on the lock screen, instead of the system dialog. Esc closes it, and it closes itself after 30 seconds without typing. Unlocking with an Apple Watch is no longer offered, since only the system dialog could do it; Touch ID, your password and the hotkey still unlock.
- Settings → About links GitHub Sponsors instead of Buy Me a Coffee.

### Fixed

- "Red panda" no longer truncates in the supporter mascot picker.

## [1.6.0] - 2026-10-07

### Added

- **Stay awake with the lid closed** (Settings → Lock Screen, off by default). While locked, close the lid and your agents keep running, no external display needed. macOS offers no way to do that short of `pmset disablesleep`, which needs root, so this installs one small helper that you allow once in System Settings → Login Items. It does exactly one thing, turning sleep off and on, and it only accepts Lockpaw. Sleep comes back when you unlock, when the Mac runs hot, at 20% battery, a minute after Lockpaw goes away (crash, force quit), and at every boot. Opening the lid onto the same display puts the cover straight back with no desktop flash. See SECURITY.md for exactly what the helper can do.
- **Unlock with your Mac** (Settings → Lock Screen, off by default). If macOS locks its own session while Lockpaw is up, which closing the lid usually does, unlocking your Mac unlocks Lockpaw too. Off: Lockpaw stays locked and one more Touch ID press opens it.
- Agent alerts say **who and why**. `lockpaw ping` reads the hook's JSON payload and forwards only the event, the notification or error type, the session id, and the *name* of the project folder (never its path); `--agent <name>` names the agent. The notification reads *Claude Code needs permission in my-app.* instead of *Your agent needs you.* Agents whose payload doesn't say what happened get `--done` / `--waiting` / `--error` from their installer. Add `--print` to see what a ping would send. Re-run `lockpaw install-hook <tool>` to upgrade an existing hook. A bare `lockpaw ping` behaves as before. Contributed in #24 by @BkOff-fr.
- **Codex says when it's waiting for you.** `install-hook codex` keeps `notify` for "finished" and adds a `PermissionRequest` hook in `~/.codex/hooks.json` for "needs your approval". Codex skips new hooks until you trust them, so run `/hooks` in Codex once and trust Lockpaw's. Codex pings now carry the project and session too: its payload arrives as an argument, not on stdin, and was being dropped. Honors `$CODEX_HOME`.
- **Send pings to your phone** (Settings → Agents, off by default): ntfy, Pushover, or any webhook such as Home Assistant. Only while locked, at most one ping per session every 30 seconds unless what happened changes. It sends the agent and what happened, plus the project name only if you tick the box. Never a path, session id or transcript. Topics, tokens and URLs are kept in the Keychain, and choosing ntfy generates an unguessable topic for you.
- **Shortcuts, Spotlight and Siri**: *Lock Screen* and *Is Lockpaw Locked?* There is no unlock action, on purpose: Siri works while the screen is covered.
- **Supporter licence**, pay what you want. Everything in Lockpaw is free and stays free. Supporters get a few thank-yous: four extra mascots, seasonal skins for the Dog and Cat, and no once-a-year line in the menu asking you to consider it. The key is checked once with Polar when you enter it, then works offline. Contributors get one on the house.
- **Glow strength** (Settings → Agents): Subtle, Normal or Bright. Normal, the new default, holds a clearly brighter resting glow after a ping, because the old one (now Subtle) couldn't be seen from across a room. Asked for in #19 by @sidpangtey.
- Settings has an **Agents** tab: connecting agents, the ping sound and test, and where pings go now live together instead of inside General.

### Fixed

- **Swiping between Spaces revealed what was behind the cover.** A three-finger swipe slid another Space in uncovered, and holding the swipe kept it on screen. Trackpad gestures, including the Dock's own control stream, are now swallowed while locked, and still while the password dialog has the keyboard. Contributed in #26 by @Benjaber-98. Refs #18.
- The Touch ID prompt no longer flashes through the cover as it fades in: the sensor is armed once the cover is opaque. Contributed in #28 by @Benjaber-98.
- Mirror mode: clicking *Authenticate* on a secondary display opens the dialog on that display, not off-screen on the primary. Contributed in #27 by @Benjaber-98.
- `lockpaw://lock`, `lockpaw://unlock` and `lockpaw://unlock-password` did nothing until the menu bar menu had been opened once, and never with the menu bar icon hidden.
- A hook runner that writes to `lockpaw ping` and then keeps the pipe open can no longer hang the hook. The whole read now has a two-second limit.

### Changed

- `lockpaw install-hook claude` matches the `Notification` hook to the types that need you: permission prompts, MCP dialogs, background agents waiting or done, a usage-limit wait that didn't resume, and `idle_prompt` (a turn that ended just before you locked). Before, every notification glowed, including `auth_success`. It also hooks `StopFailure`, so a turn that ends on an API error pings instead of ending silently. Contributed in #23 by @BkOff-fr.
- The only network calls are still the signed update check, plus things you switch on yourself: the phone relay, and entering a supporter licence.

## [1.5.0] - 2026-09-15

### Added

- Lock screen: **Mascot → Custom**. Pick any PNG, JPEG or HEIC and it takes the dog's place — on the lock screen, in the Settings preview and in onboarding. The image is copied into Lockpaw's Application Support folder, so the original can move or go, and it is scaled down to 1024px on install so a full-size photo never sits decoded in memory for the hours the screen stays up. Opaque images get a soft feathered edge so a photo melts into the pool of light rather than sitting on top of the ping glow; transparent backgrounds look best. Nothing animates: an animated GIF shows its first frame. Dog stays the default. Contributed in #17 by @berk-karaal. Relates to #9.

## [1.4.1] - 2026-09-09

### Fixed

- Unlocking with Touch ID could leave the lock screen up. The mascot played its success animation and then nothing happened, and the hotkey was the only way out. The once-a-second re-arm check tore down the in-flight evaluation before deciding it should not run, and that teardown invalidated the unlock that had just been granted — so roughly two unlocks in five stalled. The check now decides first and only tears down if it is actually going to re-arm, and a finger the sensor has matched commits the unlock outright.
- Touch ID unlocks are immediate. The lock screen used to hold for 400ms so the mascot could play its success beat before dismissing, which is right after a dialog and wrong after a finger press. The animation now plays over the dismiss instead of before it.

## [1.4.0] - 2026-09-09

### Added

- Touch ID is armed while locked, so **the first finger press unlocks** — no click first, the way the system lock screen behaves. The prompt it opens sits behind the cover and is never seen; the screen stays locked and input stays blocked until the sensor matches. A rejected finger costs you nothing: a palm or a bag strap on the sensor reads the same as a wrong finger, so it never spends the three attempts that guard the password fallback (Touch ID enforces its own lockout in hardware). Contributed in #16 by @Uzer447. Closes #12.

### Fixed

- The hotkey no longer types its own key into whatever you were using. The global hotkey ran on a listen-only event tap, which can observe a keystroke but cannot swallow it, so locking from a terminal with Cmd+Shift+L also left an `L` at the prompt. The matched keypress is now consumed; every other key passes through untouched.

### Changed

- While the sensor is armed the mouse pointer stays visible on the lock screen. macOS hands the biometric prompt the app's activation for as long as it's armed, and the only pointer-hiding call that works needs the app to be active — measured on macOS 26, arming alone redraws the pointer within half a second, and taking activation back conceals it for about one second before the system reclaims it. Fighting for it would flicker the pointer and steal focus every few seconds, so it stays visible. Nothing changes when the sensor isn't armed.

## [1.3.2] - 2026-09-08

### Fixed

- Multi-display: clicks on a secondary screen no longer reach the app underneath the cover. Ambient overlays were built to ignore mouse events, which makes a window transparent to the pointer — the screen looked covered, and keyboard input was blocked, but anything beneath it was still clickable while locked. Every overlay now swallows clicks, and only the primary takes focus. Relates to #10.

## [1.3.1] - 2026-09-06

### Added

- Lock screen: **Mascot → None**. The lock screen can be just your message and the timer, for shared offices and rooms full of curious colleagues. (#8, #9)
- Settings → General: **Show menu bar icon**. Turn it off to run Lockpaw invisibly; the hotkey, the `lockpaw` command and `lockpaw://settings` keep working, and opening Lockpaw from Applications brings the icon and Settings back. (#14)

### Fixed

- Lockpaw now refuses to quit while the screen is guarded. Cmd+Q could reach the app while the Touch ID / password sheet was up (secure input hides keystrokes from the input tap), which quit Lockpaw and dropped the guard. Unlock first, then quit. Reported in #10.

## [1.3.0] - 2026-08-24

### Added

- Lock screen: **Fade to black** (Settings → Lock Screen, off by default) — after 1, 5, or 10 minutes of inactivity the lock screen fades to pure black to protect OLED displays. Agent pings breathe the teal glow for a few seconds, and any key or mouse movement brings the lock screen back (it returns to black after the same configured delay). The display never actually sleeps, so agents, automation, and the unlock hotkey keep working. Thanks to Scott Woolsey Biggart (@swbiggart) for the contribution (#15, closes #13).

## [1.2.0] - 2026-08-17

### Added

- Agent alerts now cover six agents. One-command (and one-click in Settings) hook setup for **Cursor** (`stop` hook in `~/.cursor/hooks.json`), **GitHub Copilot CLI** (`agentStop` + `notification` hooks in `~/.copilot/hooks/lockpaw.json`, honors `$COPILOT_HOME`), and **Aider** (`notifications-command` in `~/.aider.conf.yml`) — alongside the existing Claude Code and Codex support.
- `lockpaw install-hook gemini` now writes the hook for you. Gemini CLI's hook system has stabilized (`Notification` + `AfterAgent` in `~/.gemini/settings.json`), so the copy-a-snippet step is gone from both the CLI and Settings.

### Fixed

- Config backups (`.bak`) are now refreshed on every write — previously a stale earlier backup could survive a later Codex config rewrite.

## [1.1.1] - 2026-06-10

### Added

- Settings: one-click agent setup — connect Claude Code or Codex with a single button, with a proper loading state and inline error messages (Gemini still copies a snippet). The CLI installs automatically when you connect an agent.
- Lock screen: after the agent-ping glow finishes its breaths, a quiet "Your agent needs you" hint (with a faint resting glow) stays on screen until you unlock.

### Changed

- The agent-ping glow is now two slow breaths in saturated brand green, instead of one quick pale flash.
- The mouse pointer hides while the screen is locked — it reappears when you move the mouse and slips away again after a few seconds of stillness.
- The fallback Touch ID / password button is always visible on the lock screen (the "Tap for help" disclosure is gone).
- Lock-screen typography consolidated to the four roles of the design system (body / label / caption / mono).
- Removed the redundant "Lockpaw Settings" heading inside the Settings window.

### Fixed

- Agent notifications are cleared from Notification Center when you unlock — no stale "Your agent needs you" banners.
- `lockpaw install-hook` is now self-contained: it installs the `~/.local/bin/lockpaw` symlink itself and writes hooks that reference it by path, so agent pings no longer fail silently when `install-cli` was skipped or `~/.local/bin` isn't on PATH. Re-running upgrades older hook entries in place.
- `lockpaw install-hook claude` honors `$CLAUDE_CONFIG_DIR`, so multi-profile Claude Code setups get the hook in the right `settings.json`.

## [1.1.0] - 2026-06-09

### Added

- **Agent alerts** — the locked screen glows (and, optionally, a sound plays) when an AI coding agent needs you. Works with Claude Code, Codex, Gemini, or any CLI agent.
- A bundled `lockpaw` command-line tool (`ping`, `install-cli`, `install-hook`) so agents can signal Lockpaw.
- Settings: a "Play a sound on agent ping" toggle (off by default for shared spaces), a test-ping button, and one-click copy of the CLI command and per-agent hook snippets.
- Onboarding: a breathing mascot welcome and a step previewing agent alerts.

### Changed

- Unified motion across the app and website (shared easing curves), a smoother lock-screen mascot entrance, and cross-fading Settings sections.
- Restyled onboarding buttons and Settings segmented controls for one coherent look.

### Fixed

- Fixed the lock-screen mascot drifting upward every 12 seconds (the breathing animation no longer resets at its loop boundary).
- Agent notification banners now appear even when Lockpaw is the frontmost app.

## [1.0.9] - 2026-05-25

### Added

- Added a cat mascot option for the lock screen takeover.

### Changed

- Refined Settings with a cleaner macOS-native layout, consistent controls, improved light/dark appearance, and clearer release/update metadata.

## [1.0.8] - 2026-05-19

### Added

- Added a setting to require Touch ID or password when unlocking from the hotkey.
- Added a Buy Me a Coffee button in Settings.

### Fixed

- Fixed display sleep, screensaver, and macOS lock activating behind Lockpaw while the screen is covered.

## [1.0.4] - 2026-03-30

### Fixed

- Fixed "Check for Updates" button not responding. Sparkle's standard update dialogs don't surface in menu bar (LSUIElement) apps. Replaced with inline feedback: spinner while checking, green checkmark for up-to-date, version badge for available updates, and error display.
- Deferred Sparkle updater startup to `applicationDidFinishLaunching` to prevent silent initialization failures.

## [1.0.3] - 2026-03-30

### Fixed

- Fixed lock screen disappearing when connecting an external monitor during an active lock session. The screen change handler was calling `window.close()` on overlay windows that could still be mid-animation, causing a crash (`EXC_BAD_ACCESS` in `_NSWindowTransformAnimation dealloc`). Replaced with safe `orderOut` + `contentView = nil` cleanup.
- Fixed fake debounce in screen change handler. macOS fires multiple `didChangeScreenParametersNotification` events when a display connects — the old delay-based approach queued redundant handlers that could race. Now uses a proper cancellable debounce so only the last event in a burst triggers window recreation.

## [1.0.2] - 2025-05-25

- Initial public release with CI, DMG pipeline, Sparkle auto-updates, and Homebrew cask.
