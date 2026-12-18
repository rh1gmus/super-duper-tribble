# Merge-ExplorerWindows.ps1

Consolidates every open File Explorer window into one window, with each original folder reopened as a tab. Use it after a long day of double-clicking yourself into a dozen Explorer windows.

## Requirements
- PowerShell: 5.1+
- OS: **Windows 11 22H2 (build 22621) or later.** File Explorer tabs don't exist on earlier versions; the script exits with a warning if it detects one.
- Modules: none.
- Permissions: standard user. Runs in the interactive desktop session (SendKeys requires a logon session with a visible desktop — not Session 0 / service context).
- Runs on: workstation only.

## Parameters
| Name | Type | Required | Default | Description |
|------|------|----------|---------|-------------|
| `DelayMs` | int (100–5000) | No | 350 | Milliseconds between tab operations. Raise on slower machines if tabs land empty or on the wrong folder. |
| `KeepSeparate` | string[] | No | (empty) | Folder paths to leave in their own window instead of merging. |
| `WhatIf` | switch | No | — | Lists what would close/open without doing anything. |
| `Confirm` | switch | No | — | Prompts before each close/open. |

## Usage
```powershell
# Dry run first — see what would happen.
.\Merge-ExplorerWindows.ps1 -WhatIf

# Merge everything that's open.
.\Merge-ExplorerWindows.ps1 -Verbose

# Merge everything except a working folder you want to keep on its own.
.\Merge-ExplorerWindows.ps1 -KeepSeparate 'C:\Work\CurrentProject'

# Slower machines or lots of windows — give SendKeys more breathing room.
.\Merge-ExplorerWindows.ps1 -DelayMs 700
```

**Don't touch the keyboard or mouse while it runs.** SendKeys drives the foreground window, so a stray click sends your paths somewhere else.

## What it changes
- Closes every open File Explorer window (except those matched by `-KeepSeparate` and those on shell-only locations such as Recycle Bin).
- Opens one new Explorer window on the first captured path, then adds a tab (`Ctrl+T`, address bar, Enter) for each additional unique path.
- `-WhatIf` lists each close and each tab that would be created without making any UI changes.

## Rerun behavior
Not idempotent — this is a one-shot UI consolidation. Guards:
- Exits quietly if fewer than two Explorer windows are open.
- Exits with a warning on Windows versions that don't support tabs.
- Duplicate paths across windows are deduplicated; only one tab per unique path is created.

## Output
`[PSCustomObject]` per window/tab with:
- `Path` — folder path (or `(shell-only location)` for windows without a filesystem path).
- `Action` — `Close`, `Close duplicate`, `Open window`, `Open as tab`, or `Keep separate`.
- `Status` — `Changed`, `AlreadyCompliant`, `Skipped`, `NotApplied` (from `-WhatIf`), or `Failed`.
- `Message` — error detail or reason for skipping.

Pipe to `Format-Table` or `Export-Csv` as needed. Verbose summary prints a count per `Status`.

No files written. No exit code is set beyond PowerShell's default.

## Troubleshooting
| Symptom | Likely cause / fix |
|---------|--------------------|
| Tabs come back empty or on the wrong folder | Focus was stolen mid-run. Rerun without using the PC during execution, and/or increase `-DelayMs`. |
| Script exits with "File Explorer tabs require Windows 11 22H2" | Target machine isn't on a supported build. There is no workaround — tabs don't exist there. |
| A window is reported as `Skipped` with "shell-only location" | Explorer was showing something that isn't a real folder (This PC, Recycle Bin, Control Panel). Navigate it to a real path first if you want it merged. |
| `Close duplicate` fires on something you wanted kept | Pass that path via `-KeepSeparate`. |
| Nothing happens, no error | Fewer than two Explorer windows were open, or all but one were filtered out. Run with `-Verbose`. |

## Change log
| Version | Date | Change |
|---------|------|--------|
| 1.0 | <Date> | Initial release. |
