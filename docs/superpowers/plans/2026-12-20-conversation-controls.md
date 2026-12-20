# Conversation Controls Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give one conversation typed and spoken input, device routing, configurable shortcuts and persistent sidebars.

**Architecture:** Extend the existing voice channel and session task, keeping playback acknowledgments for voice only. Browser-only settings stay local. Keep both modes usable without a new page.

**Tech Stack:** Phoenix LiveView, Elixir, browser MediaDevices, Web Audio and existing JS bundles.

**Spec:** docs/superpowers/specs/2026-12-20-conversation-controls-design.md

## Global Constraints

No provider changes or new dependencies. Use Ego Lite only for browser checks. Leave changes uncommitted.

## Review Focus

- Empty messages never create turns.
- Idle text does not require audio access.
- Missing devices do not leave stale capture.
- Pane choices survive a reload.
- Releasing a hotkey during startup must not open the mic later.

---

### Task 1: Typed conversation

**Files:** `lib/iexcat_web/channels/voice_channel.ex`, `lib/iexcat/voice/session_server.ex`, `lib/iexcat_web/live/app_live.ex`, `lib/iexcat_web/live/app_live.html.heex`, `assets/js/voice_hook.js`, `assets/css/app.css`, `test/iexcat_web/channels/voice_channel_test.exs`, `test/iexcat_web/live/app_live_test.exs`.

**Interfaces:** `text` channel event with `text` payload; return `:ok` on acceptance or an error without clearing the draft. Existing voice states plus `:chatting` for text-only responses.

- [x] Assert empty and unconfigured sends are rejected and an idle turn reaches the Brain without a Mouth.
- [x] Run `mix test` and confirm the missing event and composer fail.
- [x] Add the textarea, route the text through session context and persist the response without waiting for playback in idle mode.
- [x] Run `mix test` and confirm the cases pass.

### Task 2: Audio and layout

**Files:** `assets/js/voice_hook.js`, `assets/js/audio_devices.js`, `assets/js/app.js`, `assets/css/app.css`, `lib/iexcat_web/live/app_live.{ex,html.heex}`, `test/iexcat_web/live/app_live_test.exs`.

**Interfaces:** `#pause` reflects the session state, `#audio-devices` owns its selectors, `#rail-toggle` and `#pane-toggle` persist independently.

- [x] Assert idle and active actions differ and both selectors and panel toggles exist. Run `mix test` for red.
- [x] Implement local controls, switch mic and playback destinations, and restore per-browser choices.
- [x] Run `mix test` and check device removal and reload behavior.

### Task 3: Keyboard controls

**Files:** `lib/iexcat_web/live/settings_component.ex`, `assets/js/voice_hook.js`, `assets/js/shortcuts.js`, `assets/js/app.js`, `assets/css/app.css`, `test/iexcat_web/live/settings_test.exs`.

**Interfaces:** record, clear and restore two bindings in Settings; call the same start/pause path and send a manual single turn on hold.

- [x] Assert both shortcut controls exist and test editable focus, repeats and early release. Check failure before wiring.
- [x] Implement capture, conflict handling, local persistence, hold/release and toggle.
- [x] Run `mix precommit`, exercise interactions in Ego Lite and verify the dev server on port 4000.
