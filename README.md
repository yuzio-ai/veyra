# Veyra

**English** · [简体中文](README.zh-CN.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/veyra-logo-preview-dark.png">
  <img src="assets/brand/veyra-logo-preview.png" alt="Veyra" width="360">
</picture>

Veyra is a native macOS menu bar app built with Swift 6 and SwiftUI. Check which Codex tasks are running on your Mac, what they’re doing, and how much quota remains without switching windows.

- **Task cards** group tasks by project. Parent tasks and subagents share a card, each with its own model, elapsed time for the current turn, and cumulative token count.
- **Usage details** show cached and uncached input, output including reasoning tokens, cache hit rate, and estimated API costs in USD.
- **Session statistics** show cumulative tool time, average time to first token, and the number of turns in the average.
- **Online quotas** show the remaining percentage and reset time for each window, plus available reset credits and expiration dates when reported.

## Install and launch

Veyra supports Apple Silicon and Intel Macs running macOS 14 or later. Task monitoring covers local Codex sessions only. It excludes tasks in the cloud or on other devices. Subscription quotas also require a local `codex` executable, a data directory, and a ChatGPT sign-in to Codex. API key sign-in does not provide subscription quotas.

Download the latest archive from [GitHub Releases](https://github.com/yuzio-ai/veyra/releases), unzip it, and move `Veyra.app` to the Applications folder. Launch Veyra from Applications; it appears only in the menu bar and does not add a Dock icon.

## Inspect tasks

Click the Veyra menu bar icon or press **⌃⌥V** to toggle the panel. Press Esc or click outside to close it. Click the gear in the top-right corner to open Settings.

### Projects and progress

Veyra uses project assignments recorded by Codex. When an assignment is missing, it tries to match the project’s primary directory or a Git worktree. Hover over a project heading to see its directory or a task title to see the full title and path when available.

A top-level task shows its recorded origin as Codex Desktop, Codex CLI, Codex IDE, ChatGPT Work, or T3 Code, falling back to Codex. If you continue a session in another client, the label may differ from the current client. Subagents appear indented with their nickname or a subagent label.

Each task previews up to two lines of the current turn’s latest progress or action. Hover over the preview to see the progress summary (up to 2,000 characters) or the action label.

### Context and cumulative usage

The latest recorded context usage and window size stay visible when details are collapsed. Hover over the cumulative token count for exact numbers. Click the row to expand usage details and session statistics independently for each task.

Time shared by overlapping tool calls counts only once. Average time to first token includes only successful turns with valid samples. Parent tasks and subagents have separate statistics. If session history can’t be read, the panel flags missing or incomplete statistics. Missing values stay unknown.

API cost estimates use identifiable models and token counts and may cover only part of a session. Click ⓘ for details. Estimates do not represent actual charges or subscription quota deductions.

### Running count

The menu bar counts only confirmed running tasks. If task data can’t be read, cached tasks move to **Unconfirmed status** and the panel warns that the count may be incomplete.

Unconfirmed tasks are hidden after 24 hours without recorded activity when a successful process check finds no matching Codex process. Tasks with matching processes remain visible regardless of age; failed process checks keep the existing uncertain status and warning. This display filter does not modify task history.

## Check quotas

The menu bar shows up to two rings from the same quota group next to the task count, with the shorter window on the left. Hover to see each period and remaining percentage. Rings turn red below 10% and orange from 10% to below 30%. An asterisk (`*`) in the tooltip marks cached values.

Veyra syncs at launch, then every minute while confirmed tasks are running or hourly when idle. Click the quota refresh button to sync manually. Once a quota request is sent, automatic and manual refreshes share a cooldown of at least 60 seconds. Failures can extend the wait. Local task refreshes continue independently. Veyra displays reset credits but never redeems them.

## Settings

- **Codex** — Veyra checks local tasks and online quotas independently. The data directory defaults to `CODEX_HOME` or, if unset, `~/.codex`. You can override the executable or data directory. Valid paths apply when you press Return, leave the field, or confirm a selection. Clear one field to restore detection for that path. **Restore automatic detection** clears both overrides.
- **Keyboard Shortcut** — Change, disable, or restore the default Control + Option + V shortcut. Include Control, Option, or Command, optionally with Shift. Recording pauses the current shortcut. Press Esc to cancel. Conflicts leave the previous shortcut in place. No Accessibility or Input Monitoring permission is required.

Veyra checks the public GitHub Releases feed on launch and when opening the menu, at most once every 24 hours. Turn off automatic checks or use **Check for Updates…** in Settings → **Software Update**. When a newer version is available, **Go to Download** opens that release in your browser. Download the app archive, quit Veyra, and replace it in Applications. Veyra does not download or install updates itself. Update checks use no GitHub token or Codex credentials.

Veyra supports English and Simplified Chinese and follows your macOS language preferences. To choose a language just for Veyra, add it under **System Settings → General → Language & Region → Applications**, then restart Veyra. English is used when none of your preferred languages is supported. Dates and times follow your regional settings. Task titles and original Codex progress text are shown as recorded.

## Data and privacy

Veyra reads local Codex records and checks process information to verify task status. It does not create, resume, or control tasks. It leaves Codex databases, session files, and configuration unchanged. It never copies sign-in credentials, accesses Keychain, or sends model inference requests. Quota sync uses the local `codex app-server` without reading model or provider configuration.

## Upgrading from older versions

Provider management and Veyra's credential helper have been removed. Before upgrading, reconfigure any Codex connection that invokes Veyra with `--provider-credential`. That command now fails without returning a key. Existing Codex configuration, Keychain items, and Veyra's old ModelProfiles data are left untouched. Do not delete model catalogs that your Codex configuration still references. See the [upgrade guidance](docs/user-guide.zh-CN.md#旧版服务商功能迁移).

DSH task monitoring has been retired. Existing DSH data is left untouched.

## Documentation

Detailed documentation is currently available in Chinese:

- [User guide](docs/user-guide.zh-CN.md)
- [Data, privacy, and compatibility](docs/data-and-privacy.zh-CN.md)
- [Development](docs/development.zh-CN.md)
- [Task usage statistics](docs/task-usage-statistics.zh-CN.md)
- [Verification](docs/validation.md)
- [Manual release runbook](docs/release.zh-CN.md)
