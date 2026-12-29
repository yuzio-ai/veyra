# Veyra

**English** · [简体中文](README.zh-CN.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/veyra-logo-preview-dark.png">
  <img src="assets/brand/veyra-logo-preview.png" alt="Veyra" width="360">
</picture>

Veyra is a native macOS menu bar app built with Swift 6 and SwiftUI. Check running Codex tasks on your Mac, follow subagent progress, and see how much quota remains without switching windows.

- **Task cards** are grouped by project. Parent tasks and subagents share a card. Each running task shows its model, elapsed time for the current turn, and cumulative token count.
- **Usage details** show cached and uncached input, output including reasoning tokens, cache hit rate, and estimated API costs in USD.
- **Session statistics** show cumulative tool time, average time to first token, and the number of turns in the average.
- **Online quotas** show the remaining percentage and reset time for each window, plus available reset credits and expiration dates when reported.

## Install and launch

Veyra supports Apple Silicon and Intel Macs running macOS 14 or later. Task monitoring covers local Codex sessions only. It excludes tasks in the cloud or on other devices. Subscription quotas also require a local `codex` executable, a data directory, and a ChatGPT sign-in to Codex. API key sign-in does not provide subscription quotas.

Download `Veyra.zip` from [GitHub Releases](https://github.com/yuzio-ai/veyra/releases), unzip it, and move `Veyra.app` to Applications. Launch Veyra from Applications. It appears in the menu bar without a Dock icon.

## Inspect tasks

Click the Veyra menu bar icon or press **⌃⌥V** to toggle the panel. Press Esc or click outside to close it. If an ⓘ popover is open, press Esc once to close the popover and again to close the panel. Click the gear in the top-right corner to open Settings.

### Projects and progress

Veyra groups each task tree by the local project Codex Desktop explicitly assigns to its root chat. Trees without a valid assignment appear under **Unassigned project**. Hover over a project heading to see its folders or a task title to see the full title and path when available.

A top-level task shows its recorded origin as Codex Desktop, Codex CLI, Codex IDE, or ChatGPT Work. Unrecognized origins appear as Codex. If you continue a session in another client, the label may differ from the current client. Subagents appear indented with their nickname or a subagent label.

Only subagents show previews. Veyra shows up to two lines of the current turn’s latest public progress message. If there’s no message, it shows the latest tool action when available. Hover over the preview to read the message (up to 2,000 characters) or the action label.

### Context and cumulative usage

The latest recorded context usage and window size stay visible when details are collapsed. Hover over the cumulative token count for exact numbers. Click the row to expand usage details and session statistics independently for each task.

Tool time includes completed calls with recorded start and end times. Overlapping intervals count only once. Average time to first token includes only successful turns with valid samples. Parent tasks and subagents have separate statistics. If session history can’t be read, the panel flags missing or incomplete statistics. Missing values stay unknown.

API cost estimates use identifiable models and token counts and may cover only part of a session. Click ⓘ for details. Estimates do not represent actual charges or subscription quota deductions.

### Running count

Veyra counts a task as running only when it can confirm both an unfinished turn and a matching Codex process. Parent tasks and subagents count separately. If the task list can’t be read, cached tasks move to **Unconfirmed status**. If process verification fails, the panel warns that the count may be incomplete.

When a successful process check finds no match, Veyra hides unconfirmed tasks after 24 hours without recorded activity. This filter leaves task history unchanged.

## Check quotas

The menu bar shows up to two rings from the same quota group next to the task count, with the shorter window on the left. Hover to see each period and remaining percentage. With the panel closed, rings turn red below 10% and orange from 10% to below 30%. An asterisk (`*`) in the tooltip marks cached values.

Veyra syncs at launch, then every minute while confirmed tasks are running or hourly when idle. Click the quota refresh button to sync manually. Once a quota request is sent, automatic and manual refreshes share a cooldown of at least 60 seconds. Failures can extend the wait. Local task refreshes continue independently. Veyra displays reset credits but never redeems them.

## Settings

- **Codex** — Veyra checks local tasks and online quotas independently. The data directory defaults to `CODEX_HOME` or, if unset or blank, `~/.codex`. You can override the executable or data directory. Valid paths apply when you press Return, leave the field, or confirm a selection. Clear one field to restore detection for that path. **Restore automatic detection** clears both overrides.
- **Keyboard Shortcut** — Change, disable, or restore the default Control + Option + V shortcut. Include Control, Option, or Command, optionally with Shift. Recording pauses the current shortcut. Press Esc to cancel. If the shortcut is enabled, a conflict keeps the previous setting. If disabled, Veyra saves the new combination and checks for conflicts when you enable it. No Accessibility or Input Monitoring permission is required.

Under Settings → **Software Update**, you can turn off automatic checks or click **Check for Updates…**. Veyra checks GitHub Releases automatically at launch, when you open the panel, or when you enable automatic checks, provided at least 24 hours have passed since the last check. Manual checks are available 60 seconds after the last check unless GitHub requires a longer wait. Update checks use no GitHub token or Codex credentials.

When a newer version is available, **Go to Download** opens the release page in your browser. Download and unzip `Veyra.zip`, quit Veyra, replace the app in Applications, and relaunch it. Veyra does not download or install updates itself.

Veyra supports English and Simplified Chinese and follows your macOS language preferences. To choose a language just for Veyra, add it under **System Settings → General → Language & Region → Applications**, then restart Veyra. English is used when none of your preferred languages is supported. Dates and times follow your regional settings. Veyra does not translate task titles or subagent progress messages.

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
