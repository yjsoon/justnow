# Local Development

Use this reference for build/test work and local app validation. Official distribution and publication are covered in [release and distribution](release-and-distribution.md).

## Amp orbs (Linux)

The executable `.agents/setup` prepares Pillow 12.3.0 in an isolated Python environment and installs Wrangler 4.144.0 locally for the existing `npx wrangler` commands. It uses Python 3.10+ and Node 22+ from Amp's base image; no app compiler version is pinned for Linux. Amp snapshots these dependencies for reuse by fresh orbs. Repeated setup checks the installed dependencies, while `.agents/resume` only checks their presence without installing or authenticating anything.

New non-interactive login shells in this checkout automatically activate `.agents/venv`, so the documented `python3 Scripts/...` commands also have Pillow available. Setup does not generate site content, start servers, access signing credentials, or deploy. For static-site generation and supervised preview, follow [site and updates](site-and-updates.md#local-generation-and-preview).

The app uses macOS-only frameworks and app-hosted Xcode tests. Linux Swift cannot replace that toolchain: use a Mac with Xcode or the macOS CI workflow for app builds/tests, signing, installation, and real capture validation. No Apple or Cloudflare secrets are required for orb source work or site preview; publication remains separately authorized.

## Build and test without replacing the app

Run from the repository root on a Mac with Xcode. The deployment target is macOS 15; `JustNow.xcodeproj/project.pbxproj` currently uses Swift 5 language mode. Do not confuse that with the compiler version. Check `xcodebuild -version` and `xcrun swift --version` on the build machine; the active test workflow uses a `macos-26` runner, not a pinned compiler version. Building needs Xcode 26 or later (the macOS 26 SDK and Swift 6.2): the app uses macOS 26 APIs behind runtime availability checks and default main-actor isolation, while still running on macOS 15.

A build-only check that does not use signing credentials or install/launch the app:

```bash
xcodebuild build -project JustNow.xcodeproj -scheme JustNow \
  -configuration Release -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM=""
```

For focused tests, select the affected test class or method with `-only-testing`. For example:

```bash
xcodebuild test -project JustNow.xcodeproj -scheme JustNow \
  -destination 'platform=macOS' -derivedDataPath build-tests-unsigned \
  -only-testing:JustNowTests/RetentionManagerTests \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM=""
```

Omit `-only-testing` for the full suite. These signing flags follow the [unit-test workflow](../.github/workflows/unit-tests.yml). Preserve the `xcodebuild` exit status when piping logs (`set -o pipefail`).

Tests are app-hosted: Xcode runs the built test host, but `AppDelegate` skips normal startup capture/updater setup when `XCTestConfigurationFilePath` is present. This is not an installed-app smoke test. Storage tests must inject temporary directories into `FrameStore`, `TextCache`, and `FrameBuffer`; use synthetic images and isolated preferences/output locations. Do not point a test or repair script at the live Application Support store.

Scale verification to the change. Use focused tests plus a build for local app changes; broaden coverage for capture, storage, privacy, or lifecycle changes. Inspect rendered affected states for visual work and check interactions for behavioral work. Diagnose failures, fix those caused by the change, and rerun without asking at each step. Report unavailable checks explicitly. Documentation-only work needs accuracy/link checks, not Xcode; cloud work does not require a local app installation.

## Smoke-test the installed app in a disposable Mac VM

Use a signed `/Applications/JustNow.app` in a **disposable, single-display macOS VM with no personal data or history**. This test drives the installed version, not the checkout. Start JustNow normally, grant Screen Recording through System Settings, relaunch if requested, and confirm the menu says **Capture: Active**. Allow Accessibility for the terminal running Swift. Use the default shortcuts, English UI and US keyboard layout. Close other windows and dismiss any onboarding or updater dialogs. Leave the VM unlocked and don't interact with it during the run.

```bash
swift Scripts/test-installed-rewind.swift --disposable-vm
```

The driver shows a random number, opens rewind with `⌘⌥J`, opens search with `/`, checks that an absent number has no matches and the displayed number has at least one, then dismisses search and rewind with Escape. Only after dismissal does it show a second number. It then checks storage privacy (`0700` on `~/Library/Application Support/JustNow`, Time Machine exclusion, and no synthetic markers in `diagnostics.log`), pauses and resumes recording via the menu bar (verifying a paused marker is not captured while a resumed marker is), and gracefully quits and relaunches `/Applications/JustNow.app` to confirm the pre-quit marker survives restart. Before phase one it checks that the running app is the signed build in `/Applications` (relaunch it after replacing the bundle), then prints its version, build, Team ID and CDHash; quote that line with any result. Add `--expect-version X.Y.Z` to fail on a different version. All phases must print `PASS` and the process must exit zero. A missing prerequisite or timed-out assertion fails the run; it does not skip it.

The test does not read the history database, change permissions, or save screenshots. JustNow records the VM desktop normally. After a failure, dismiss any remaining overlay before retrying. Quit JustNow normally and discard the disposable VM when finished; don't clear a personal store. This is an opt-in local test, not part of the GitHub Actions hosted XCTest job. First-grant onboarding remains a manual check.

### Unattended permissions on an Amp Mac satellite

A satellite is a disposable VM with SIP disabled and passwordless sudo, but the `runner` password is unknown, so nobody can finish the System Settings grant above. Seed the permissions instead, after installing the build under test and before launching it:

```bash
./Scripts/seed-disposable-vm-permissions.sh --disposable-vm &&
  open /Applications/JustNow.app
```

JustNow then starts capturing on first launch with no prompt (`tccPreflight=true` and `Capture started` in `~/Library/Logs/JustNow/diagnostics.log`), and the smoke-test driver is trusted for Accessibility. The script refuses to run anywhere but a satellite (a VM with the satellite's guest agent at `/opt/namespace/vmguest`), with SIP enabled, or while JustNow is running. A VM you keep can also have SIP disabled and passwordless sudo, and may hold personal data. It:

- inserts allow rows into the system TCC database (`/Library/Application Support/com.apple.TCC/TCC.db`): Screen Recording, Accessibility and event posting for `sg.tk.JustNow`, bound to the installed build's designated requirement (Watch mode uses the last two to read approval prompts and press their buttons), and Accessibility plus event posting for `/opt/namespace/vmguest`, the process a satellite attributes agent commands to;
- pre-approves macOS's "requesting to bypass the system private window picker" alert by dating JustNow's entry in `replayd`'s `ScreenCaptureApprovals.plist` far in the future, killing `replayd` around the edit so it cannot write its in-memory copy back;
- turns off Sparkle's first-run update question (`SUEnableAutomaticChecks`).

Run it again after replacing the app: an ad-hoc build's designated requirement is its code hash. Satellites have no signing identity, so install either the official download or an ad-hoc build:

```bash
xcodebuild build -project JustNow.xcodeproj -scheme JustNow \
  -configuration Release -derivedDataPath build \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" &&
  ditto build/Build/Products/Release/JustNow.app /Applications/JustNow.app
```

Image notes, checked on 2 December 2026:

- `macos-27` (macOS 27.2) builds with its default Xcode 27.3 and passes the full `test-installed-rewind.swift --disposable-vm` suite (including `/` initial search focus, privacy, pause/resume, and relaunch durability).
- `macos-26` (macOS 26.3.1) defaults to Xcode 26.1.1, which fails to compile JustNow. Set `DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer`.
- `macos-15` has no Xcode 26 and cannot build JustNow.

A satellite cannot check these:

- **Grab text.** It depends on Vision's accurate recognition, which throws on the VM's paravirtual GPU. Fast recognition works, so search indexing is testable.
- **More than one display.** A satellite has a single virtual display.
- **Lock screen, logout, and admin password dialogs.** Without the `runner` password a locked or logged-out satellite is lost.
- **First-grant onboarding and the native Screen Recording prompt.** Seeding skips them.
- **Developer ID signing of a local build.**

## Install a useful app change on a Mac

Useful day-to-day app fixes and improvements should normally finish with installation and launch from `/Applications/JustNow.app`. Do not reinstall after every intermediate build or for docs/site-only work. A graceful restart of the running app is authorized for this purpose; announce it rather than repeatedly asking.

1. Complete the relevant tests/build first. Inspect the installed app's signing authority, team, and designated requirement using `codesign -dv --verbose=4` and `codesign -dr -` with the app path. Compare the intended local signing inputs; reuse the existing matching Developer ID identity. If it is unavailable, would change, or no established identity exists, ask before selecting another mode.
2. Check the helper's prerequisites and effective configuration before interruption. It requires `trash`; the Developer ID path also invokes the release packager and its macOS packaging tools. `.env.release.local` (or `RELEASE_ENV_FILE`) is sourced by the helpers: inspect only necessary settings without printing secrets, and ensure distribution/notarisation environment overrides do not widen the authorized operation.
3. Announce that restarting loses memory-only recent detail. Graceful termination saves the latest frame from each display and flushes caches, not every recent frame. Ask the running app to quit through its normal AppKit quit path and wait for confirmed exit. If that fails, ask before force-killing; do not use the helper to bypass the wait. If the app restarts before replacement, repeat the graceful-exit check.
4. Prefer the existing helper rather than a raw copy/replacement recipe:

   ```bash
   ./Scripts/local-install-app.sh
   ```

5. Verify the installed signature matches the intended identity, that the process actually launched from `/Applications/JustNow.app`, and that the changed behavior works. Check capture/overlay behavior when relevant, with non-sensitive screen content. If launch fails, diagnose it; if available, `xcodebuildmcp macos launch --app-path "/Applications/JustNow.app"` is a fallback, not an assumed installed command.

Routine use of the existing matching Developer ID identity is authorized for local installation. The helper may produce local ZIP/DMG files as part of that build; this is not permission to notarise, publish those files, or prepare an official release.

### Current helper limitations

`local-install-app.sh` checks signing before it stops or replaces anything. On every install it:

- refuses an existing app whose signature cannot be inspected, unless `--allow-signing-change` is explicitly passed and its bundle identifier is confirmed as `sg.tk.JustNow`;
- refuses a configured `--team`/`APPLE_TEAM_ID` that disagrees with the team in the signing identity's name;
- runs `codesign --verify --deep --strict` on the new build and requires bundle identifier `sg.tk.JustNow`;
- with Developer ID signing, requires the new build's Team ID to match the configured team.

When the installed app is Developer ID-signed, it also compares against it:

- the installed app must have bundle identifier `sg.tk.JustNow`;
- fallback (non-Developer ID) signing is refused when identity/team inputs are missing;
- a configured team that differs from the installed app's Team ID is refused before building;
- an unreadable installed Team ID or designated requirement is refused unless `--allow-signing-change` is passed;
- the new build's Team ID must match the installed app's, and the new build must satisfy the installed app's designated requirement (what TCC uses to match the Screen Recording grant).

`--allow-signing-change` skips only these installed-app comparisons (other than the bundle identifier) for an intentional migration; expect a new Screen Recording prompt. Do not pass it for routine installs, and treat a refusal as a signal to inspect the signing inputs, not to add the flag.

Installs over an Xcode-default-signed or missing app are not compared. Discovery picks the identity matching the installed authority when several exist, but still compare the selected identity before use.

The helper still calls `pkill`, replaces the app using `trash` and a copy, and attempts `open`. It does not wait for the asynchronous normal-quit flush, and a failed `open` only prints a warning. The pre-exit check and post-install smoke test above are required; a successful helper exit is insufficient. Script hardening is separate work, not an existing safeguard.

## Local agent access

`Scripts/justnow-mcp.py` is a stdio MCP server for an agent on the same Mac. It needs only `python3`.

```json
{
  "mcpServers": {
    "justnow": {
      "command": "python3",
      "args": ["/absolute/path/to/JustNow/Scripts/justnow-mcp.py"]
    }
  }
}
```

Use a client you trust. `search_screen_history` and `read_capture_text` return recognized text as stored, which can include sensitive words that were on screen, and the client may send tool results to its model or keep them. The server does not redact text. Its exclusions are file-level: it never returns images, file paths, or database files.

That text is also whatever was on screen, including pages and messages written by other people, so it can carry instructions aimed at an agent. The tool descriptions tell the client to treat it as untrusted content; be careful connecting the server to an agent that can act on its own.

The server returns text only for captures that `frames.sqlite` still holds. JustNow deletes a capture and its text in two steps, and after a failed removal or a crash between them it hides the leftover text only by checking its timeline, so the server joins every text read to `frames.sqlite`. Recent moments that JustNow holds only in memory have no stored text and are not searched.

Clear History deletes the rows, then rewrites each database and empties its WAL so the deleted text does not linger on disk. A read in flight can hold that off for longer than JustNow waits: two seconds for `text_cache.sqlite`, five for `frames.sqlite`. JustNow then records the unfinished cleanup inside that database and retries it about every 30 seconds while it captures, when it quits, and at its next launch, until it succeeds. A read that starts after the clear returns none of the cleared text, whatever is still on disk; a read already in flight when history is cleared can still deliver what it read. The server cuts a read off, and gives up waiting for a lock, after 1.5 seconds, with an error that asks for a more specific search, so a read normally ends inside the first wait. A server process suspended in the middle of a read holds the cleanup off until it resumes or exits.

- `search_screen_history` searches recognized text and returns at most 20 capture ids, times, display names, and snippets. Each match carries `capturedAt` and `lastSeenAt`, the last time JustNow noted that capture on screen when it indexed the text. Matches are ordered by `lastSeenAt`, newest first, and `since`, an ISO-8601 time with a zone, keeps only captures last seen at or after it. Punctuation between words is ignored, and a query of only punctuation, such as `->`, is matched as written.
- `list_recent_captures` lists at most 50 stored captures as id, time, display name, file size, and the time range each was on screen.
- `read_capture_text` returns the recognized text of one capture, up to 32,000 characters.
- `get_app_status` reports recording on/off, Screen Recording permission, the exact capture status, and the app version. It reads `agent-status.json`, a no-content file JustNow writes in its storage directory when capture status changes. Recording is on while capture is active, starting, resuming, or restarting, and off when the JustNow process is not running; the other values are then from its last run. The file names the process that wrote it, so while JustNow is running, values are unknown until that launch has written the file, and a `detail` sentence says so.

The server opens `frames.sqlite` and `text_cache.sqlite` read-only with SQLite's normal locking, so a read cannot race the app's checkpoints. `JUSTNOW_STORAGE_DIRECTORY` points it at another store for tests.

```bash
python3 -m unittest discover -s Scripts/tests -v
```

## Screen Recording and TCC recovery

Keep both `/Applications/JustNow.app` and its signing identity stable to reduce permission churn. Never launch a raw unsigned test build as a substitute for real capture validation. Do not weaken or reset TCC, change identity, or delete history to make capture tests pass. The only exception is [seeding a disposable VM](#unattended-permissions-on-an-amp-mac-satellite); never run that script on a Mac that holds personal data.

If capture fails after an evidenced signing change even though Screen Recording appears enabled, ask the user to remove only the JustNow entry in **System Settings → Privacy & Security → Screen Recording**, then relaunch and grant access again. This is conditional recovery, not routine installation cleanup. Preserve the app's first-launch flow: allow the native TCC prompt to resolve before showing additional app guidance. Persistent/transient capture recovery has other causes too; inspect non-content diagnostics before assuming a permission reset is needed.
