# Status item help tag • 2026-12-17

Codex handoff for Claude, local change on top of `928fb7a` (0.2.29). No release, feed change or push. Include this change when next packaging from this working tree. An older build or an update from a branch without it can bring the symptom back.

## What changed and why

On macOS 27.2.1 the app's own native help tag survived far from its icon on two successive days. On Dec 17 its top edge followed the pointer by 19 pt. A targeted mouse move failed. Escape posted to this process dismissed its label without a restart. Another menu bar app had a separate stuck label. The exact initiating event remains unknown.

`Sources/UsageMeter/main.swift` previously assigned the same button tooltip on every snapshot, before the render guard, including the two-second activity tick. That could reposition a stranded help tag. Setting it just once would still permit a stuck native tag. The button now has an accessibility label and no hover tooltip. Configure stable properties once per button identity and invalidate the image signature if AppKit supplies a replacement button. The quota timers, rendering logic, visibility safeguard, updater and credentials are unchanged.

## Audit and rollback

- Inspect `git diff -- Sources/UsageMeter/main.swift`. The user-visible tradeoff is the loss of the ordinary status-button hover caption. Check VoiceOver or AXDescription and the popover when auditing. Avoid reintroducing a native tooltip in the refresh path.
- Tested the exact staged sources with `swift test -j 4` (45 passed) and `script/package_app.sh` (universal). The local install uses the existing LaunchAgent and ad-hoc signing. No hook or LaunchAgent configuration changes. Installed executable SHA-256 `6036eaab2b7a61d6efeff7c746c7a8a52eb32d3fb7129fe5388d30145791b93a`.
- Verified live AXHelp absent, AXDescription equal to the old caption, visible icon, continued renders and no help tag during a 4.5-second hover or on exit. Related investigation in sibling project 82, PLAN.md.
- Pre-change app archived locally at `dist/UsageMeter-before-help-20261217.zip`. For rollback, boot out the existing user LaunchAgent and wait for both service and process to exit before replacing the bundle in ~/Applications and bootstrapping its existing plist. See `script/install_app.sh` for the launchd race. Reverse only this change in source if reverting. Normal version metadata was retained.
