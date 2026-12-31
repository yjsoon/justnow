# Changelog

All notable changes to JustNow will be documented in this file.

## [Unreleased]

### Added
- Add Watch, which alerts your phone when this Mac asks for approval. Choose Rewind, Watch or Both the first time JustNow opens, or under Mode in Settings > General. Watch on its own keeps no screen history, and the menu bar icon shows which of the two is running. Alerts go through a private ntfy topic that JustNow generates and shows in Settings > Watch. You can use your own ntfy server instead of ntfy.sh. If you already use JustNow, it keeps rewinding as before.
- Answer approval prompts from your phone. In Settings > Watch, turn on the kinds of prompt you want buttons for, such as privacy requests, and a tap on the alert presses that button on your Mac. It is off until you turn a kind on, JustNow never types a password, and each press is saved with a picture on your Mac. Answers travel through ntfy, or straight to your Mac over Tailscale if you choose the local endpoint. You can also turn off the picture in alerts.
- A local MCP server (`Scripts/justnow-mcp.py`) lets an agent on the same Mac search recent recognized screen text, list captures, read one capture's text, and check recording and Screen Recording permission. It does not return images or the history database.

### Fixed
- Finish removing cleared history from disk when another program was still reading it during Clear History. JustNow now remembers the unfinished clean-up and completes it while it runs, when it quits, or at its next launch.

## [1.5.12] - 2026-12-28

### Changed
- Lead the Screen Recording guide and alert with the + button. On macOS 27.3 a new install may not appear in the Screen & System Audio Recording list by itself, and dragging it in is unreliable, so the guide now says to click +, select JustNow and click Add, or just turn it on if it is already listed. The drag row is gone and the alert is shorter.
- Do less work with a long history. Stepping through rewind or search results now finds the selected moment directly instead of scanning the whole list, and saving a new moment adds it to the timeline in place instead of rebuilding it.
- Label the rewind search field and its time range for accessibility tools, and mark the active display as selected. The time range is now one named button instead of two unnamed controls.

### Fixed
- Never delete history when a saved time or the retention setting is invalid. JustNow now skips that clean-up pass instead of acting on bad dates.

## [1.5.11] - 2026-12-25

### Changed
- Start capturing sooner after launch with a long history. JustNow now checks only the start of each saved frame when it opens, and does its startup tidying once instead of several times, so with 10,000 saved frames it is ready about four times sooner.
- Use less processor time while capturing. JustNow compares screens without converting every pixel's colour first, and when the screen hasn't changed it reuses the previous image instead of saving a new copy.
- Find accented and non-Latin words much faster with a long history. With 100,000 saved frames, searches such as "café", Cyrillic or Chinese and Japanese text usually finish in under a second, and in under two seconds when most of the history is in that script, where they took 10 to 17 seconds. Results are the same as before.
- Show search results faster with a long history. Typing a word into search now takes about a tenth of the time it did, and a search for a whole word finishes in a few thousandths of a second even with 100,000 saved frames. Results are the same as before.
- Add a Faster search option under Storage in Settings > Capture. It shows results for the first one or two letters of a search several times sooner with a long history, and uses about a quarter more disk space for search data. It is off by default. Search keeps working while JustNow prepares it in the background, and turning it off frees the space.
- Scrub through rewind smoothly with large or high-resolution screens. On a 5K display, rewind no longer stalls for up to a tenth of a second at each step while it draws the next moment, and it uses less memory while you scrub.
- Shorten the wording in Settings, rewind and alerts. Settings keeps only the notes that matter, such as privacy and what you lose on quit, rewind's empty states drop their second line, and alerts say what they need in one or two sentences.

## [1.5.10] - 2026-12-03

### Fixed
- Stop drawing a blue focus box around the rewind timeline. It could appear when rewind opened or after clicking the timeline; the arrow keys and other shortcuts work as before.

## [1.5.9] - 2026-12-03

### Changed
- Update search results as you type instead of after a pause, so most searches show results in a few hundredths of a second. Searches with accented or non-Latin letters still wait for a pause in typing.
- Open rewind faster with a long history: JustNow no longer rereads every saved frame each time it opens.

## [1.5.8] - 2026-12-03

### Changed
- Ask macOS for Screen Recording permission the first time JustNow launches without it, so JustNow is already in the Screen & System Audio Recording list and you only turn it on. macOS 27.3 moves privacy settings towards choosing the requesting app from a list, which makes dragging an app in less dependable. Later launches without permission still show JustNow's own steps.
- Dock the Screen Recording guide beside System Settings instead of over the app list, so it no longer covers the + button. It now leads with turning JustNow on, and still offers JustNow to drag in.

### Removed
- Remove the Search Diagnostics statistics from Settings → Capture and the text-grab debug preview from Settings → Rewind. Both were developer aids; search and text grab work as before.
- Stop writing aggregate capture and storage measurements (frame counts, data sizes, queue lengths) to the diagnostics log.

### Fixed
- Launch on macOS 15 again. Since 1.5.0, JustNow quit at launch on macOS 15 because it required a screenshot API that only exists on macOS 26 and later.

## [1.5.7] - 2026-11-07

### Added
- Add a Privacy section to Settings → General with a link to the new privacy policy at justnow.tk.sg/privacy.
- Explain in Settings → General that macOS may show a privacy indicator while JustNow captures your screen, and that Pause Recording or quitting JustNow stops capture.

### Changed
- Replace the Screen Recording drag guide shown over System Settings with JustNow's own implementation. The previous guide was adapted from a project that declares no licence. It still offers JustNow to drag into the list, stays up while you grant access, hides while System Settings is in the background, and closes when you return to JustNow or click its × button.
- Stop monitoring global keyboard events. Adaptive capture now notices typing from the system idle time and returns to its normal cadence within about 5 seconds; mouse and scroll activity still wake it immediately.

### Fixed
- Make the Screen Recording permission alert dismissable with Not Now, name the current System Settings pane, and give numbered steps without developer-only wording. It no longer stacks a second copy when JustNow becomes active again.
- Offer Relaunch JustNow once you return from System Settings, in the Screen Recording alert and the menu bar menu. macOS applies a new grant only after JustNow relaunches, and the running app often cannot tell that you granted it. Reopening JustNow during setup shows that alert instead of opening JustNow's Settings window behind it. When JustNow does detect the new permission, Relaunch JustNow now reopens it for you instead of only quitting.
- Show the Screen Recording alert when JustNow relaunches without permission while it is waiting to retry capture, instead of staying on Recovering… and retrying every second.
- Stay paused when you pause JustNow while it is still starting, instead of starting recording or showing a permission alert anyway.
- Notarise and staple the app itself before packaging, so the ZIP, Sparkle updates, and copies installed from the DMG open without waiting on Gatekeeper's online check.
- Show Screen Recording Help… in the menu while capture is stuck recovering after permission is revoked mid-run.
- Wait to ask whether to check for updates automatically until recording works, recording can't start, you set Screen Recording setup aside, or you open Settings or Check for Updates, so the question no longer interrupts setup.
- Compact the history and search databases after Clear All History, so cleared text no longer stays behind in unused space inside JustNow's database files.
- Explain when JustNow is already running instead of showing a raw storage error, and quit the extra copy instead of hanging.
- Find normal-size on-screen text in search. Background indexing now reads each frame at its captured resolution instead of a downscaled copy that fast text recognition could not read. Frames already indexed keep their existing text.
- Correct the Show menu bar icon description in Settings, which described the opposite setting.

## [1.5.6] - 2026-10-11

### Fixed
- Hide the menu bar and Dock again while the rewind overlay is open, while keeping other apps and Force Quit reachable if the overlay stops responding.

## [1.5.5] - 2026-10-08

### Fixed
- Make Unicode substring searches case-insensitive and combine accented-word and CJK searches consistently.
- Preserve subtraction signs and paragraph breaks when copying recognised text, while still joining genuinely hyphenated word wraps.
- Honour an explicit resume request made while the rewind overlay is open, so recording resumes after the overlay closes.
- Suspend both global shortcuts while recording a new shortcut, including when shortcut preferences change during recording.
- Refresh capture when a display's physical identity or configuration changes, and close the capture session cleanly if its last display cannot restart.
- Save the latest frame from each display when a capture session ends, including pauses and display disconnections.
- Preserve stored history when the database is temporarily busy or uses a newer schema, instead of treating these conditions as corruption.
- Remove missing-image history from the timeline, search, and image cache even when its replacement cannot be saved.
- Clean up empty closed capture sessions while preserving open sessions and sessions with retained history.

## [1.5.4] - 2026-10-07

### Fixed
- Match search-highlight recognition to the search index so small text found by search can also be highlighted. Previously cached highlight layouts regenerate without removing indexed text or history.
- Hand keyboard focus to the timeline after scrubbing, clicking navigation arrows, or submitting a search. Arrow keys continue editing the query while the search field is focused.
- Keep the rewind overlay at normal window level so other applications and system dialogs remain reachable if the app stalls.

### Changed
- Use ⌘F to open or refocus search without clearing the query or selected result. The `/` shortcut also refocuses search when not editing text.
- Keep native Tab traversal while search is open, and show the monitor-switching Tab hint only when search is closed.

## [1.5.3] - 2026-10-07

### Fixed
- Improved search matching and result highlighting, including Unicode text and recovered history.
- Recover unavailable search indexes and show a retry action instead of treating a failed search as an empty result.
- Keep arrow and navigation keys in text fields from moving the rewind timeline while editing.
- Keep launch-at-login and software-update controls synchronized across Settings windows and external changes.
- Improved keyboard shortcut recording, modifier handling, and accessibility.

### Changed
- Reduced repeated timeline work while scrubbing through history.
- Search animations now respect macOS Reduce Motion.

### Internal
- Automated universal signed/notarised macOS builds, GitHub releases, website release notes, and signed Sparkle feeds on stable tag pushes.

## [1.3.1] - 2026-05-22

### Changed
- Refined Settings rows to better match native macOS layout, including keyboard shortcut alignment and screenshot save-location grouping.
- Simplified screenshot save-location settings so the active folder is shown once and related controls stay grouped together.

### Fixed
- Kept screenshot save-location fallback messaging accurate when JustNow falls back to the folder shown in Settings.
- Kept screenshot save failure logs private.

## [1.3.0] - 2026-05-02

### Added
- Save the current overlay screenshot to disk: use ⌘S, the new "Save Screenshot" item in the more-menu, or hold ⌘ while dragging a region.
- Choose a custom save location for overlay screenshots in Settings.
- Click the saved-file toast to reveal the screenshot in Finder; clicking dismisses the overlay.
- Plays a system shutter sound on successful screenshot save (CC0 fallback bundled).

### Changed
- Surfaced ⌘S in the overlay's instruction pill so the screenshot shortcut is discoverable.
- Rebuilt the overlay more-menu on AppKit so "Save Region…" shows a bare ⌘ aligned with the other shortcut hints in the right-hand column.
- "Save Screenshot" in the more-menu now uses the camera-viewfinder glyph to match the instruction-pill ⌘S hint.
- The ⌘-drag region-screenshot hint now appears only on the first two menu uses, then quietly drops to "Drag to capture."
- Region screenshots now crop pixel-exact instead of using the OCR padding; text-grab still uses padded crops.

### Fixed
- Surface a blocked capture status when capture-start bails silently.
- Retain the shutter sound across rapid plays so it never clips on the first save.
- Defer the save-quality info alert when reveal-in-Finder dismisses the overlay so it surfaces on a future save instead of being buried behind Finder.
- Removed an empty CFBundleDisplayName and stale INFOPLIST_KEY_* build settings.

### Internal
- Routed the capture pipeline through unified logging.

## [1.2.0] - 2026-04-24

### Added
- Added multi-display capture and rewind support, including monitor selection in the overlay.
- Added clearer Screen Recording permission guidance during first launch and recovery.

### Changed
- Polished overlay monitor selection copy, alignment, and selected-state highlight.

### Fixed
- Fixed stopped display capture recovery so capture can restart cleanly after display changes.
- Fixed target-display matching so missing displays fail explicitly instead of capturing a different monitor under stale identity.

## [1.1.0] - 2026-04-18

### Added
- Added a setting to hide the JustNow menu bar icon when you prefer to rely on the shortcut or relaunching from Finder/Spotlight.
- Added a compact rewind-overlay toggle so the menu bar icon can be restored even while it is hidden.

### Changed
- Reopening the app from Finder or Spotlight now opens Settings when the menu bar icon is hidden, making recovery explicit.
- Refined the rewind timeline footer layout so capture details and text-grab feedback sit more cleanly.

## [1.0.0] - 2026-04-16

### Changed
- Refined overlay backdrop and timeline chrome for a polished rewind experience.
- Fixed overlay backdrop sync so it tracks the presented frame correctly.
- Fixed OCR indexing queue policy to prevent duplicate work.
- Refreshed homepage copy and feature coverage.

### Internal
- Major architecture refactor: extracted discrete controllers for capture start, stop, policy, events, and hot keys; separated screen recording permission state, capture lifecycle state, and status item controller.
- Extracted OCR indexing worker, black frame detector, and OCR frame queue into standalone modules.
- Split overlay view model, timeline helpers, keyboard action resolver, and view components for clearer boundaries.
- Centralised app storage defaults and capture restart scheduling.
- Streamlined text cache statements.
- Stabilised test suite for capture and refactor coverage.

## [0.3.0] - 2026-04-08

### Added
- Added indexed full-history search in the rewind overlay so you can find retained screen text without scrubbing frame by frame.
- Added in-frame search match highlighting to make matched words easier to spot once a result is open.
- Added clickable overlay controls for close, previous/next frame, and search.
- Added a configurable pause/resume shortcut and improved pause state visibility in the menu bar.

### Changed
- Smoothed search and scrolling transitions in the rewind overlay.
- Refined the overlay chrome and keyboard hint layout so mouse controls and shortcut hints stay aligned.

## [0.2.0] - 2026-03-23

### Added
- Added drag-to-grab text in rewind so you can draw over part of a frame and copy OCR text straight to the clipboard.
- Added rewind settings for a copied-text confirmation sound and an optional text-grab debug preview.

### Changed
- Improved OCR quality for text grabs by using higher-quality recognition and cleaning up clipboard text before it is copied.
- Refined the text-grab selection overlay and moved OCR feedback into the rewind footer.
- Simplified adaptive power settings.

## [0.1.3] - 2026-03-12

### Added
- Added recent timeline window controls so the overlay can focus on a shorter slice of recent capture history.
- Added an in-app Screen Recording help entry in the menu bar for reopening the recovery guidance when permission setup needs manual attention.

### Changed
- Improved Screen Recording permission recovery for machines switching from older dev-signed builds to Developer ID or notarised builds.
- Refined the launch-time permission flow so JustNow avoids stacking its own guidance on top of the macOS Screen Recording prompt.
- Cleaned up the Settings window title and local worktree build handling.

## [0.1.2] - 2026-03-10

### Added
- Added Sparkle-based in-app update support, including a new Settings software update section and a menu bar `Check for Updates…` action.
- Added an in-repo `site/` directory for the public app page, release notes, and the Sparkle appcast.
- Added a GitHub Pages deployment workflow for publishing the static site without moving app binary builds back into GitHub Actions.
- Added `site/releases.json` and site-generation scripts so public release notes can be generated from structured release metadata.
- Added Cloudflare Pages configuration and setup notes for hosting the public site at `justnow.tk.sg`.

### Changed
- Updated the local release tooling to re-sign Sparkle helper binaries for distribution builds and regenerate the public appcast for stable GitHub releases.
- Updated the local release tooling to deploy the refreshed public site to Cloudflare Pages as part of stable release publishing.

## [0.1] - 2026-03-08

### Added
- Initial release of JustNow.
- Added custom app and menu bar icon assets for clearer recording state feedback.
- Added reproducible icon source files under `Assets/IconSources`.
- Improved status bar icon rendering to use dedicated idle and recording images.
- Updated the default keyboard shortcut to `⌘⌥J` for opening the overlay.
