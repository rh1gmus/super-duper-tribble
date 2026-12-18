<#
.SYNOPSIS
    Consolidates all open File Explorer windows into a single window with each
    original folder as a tab.

.DESCRIPTION
    Enumerates open File Explorer windows via the Shell.Application COM object,
    captures each window's current folder path, closes the windows, then opens
    a single fresh Explorer window and recreates the remaining folders as tabs
    by sending Ctrl+T and typing the path into the address bar.

    Requires Windows 11 22H2 or later. File Explorer tabs do not exist on
    Windows 10 or Windows Server, and there is no public API to add a tab to
    an existing Explorer window, so this script relies on UI automation
    (SendKeys). Do not use the keyboard or mouse while it runs.

.PARAMETER DelayMs
    Milliseconds to wait between tab operations. Increase on slow machines if
    tabs come back empty or paths land in the wrong window. Default: 350.

.PARAMETER KeepSeparate
    Paths that should stay in their own window instead of being merged. Useful
    for a working folder you don't want pulled into the consolidated window.

.EXAMPLE
    .\Merge-ExplorerWindows.ps1 -WhatIf

    Shows which windows would be closed and which folders would be opened as
    tabs, without changing anything.

.EXAMPLE
    .\Merge-ExplorerWindows.ps1 -Verbose

    Merges every open Explorer window, with progress narration.

.EXAMPLE
    .\Merge-ExplorerWindows.ps1 -KeepSeparate 'C:\Work\CurrentProject'

    Merges every open Explorer window except the one showing CurrentProject.

.NOTES
    Version      : 1.0
    Requires     : PowerShell 5.1+, Windows 11 22H2+
    Idempotent   : No (one-shot UI consolidation; guarded against trivial runs)
    Author       : <Author>
    Date         : <Date>

.OUTPUTS
    [PSCustomObject] with Path, Action and Status per window/tab, plus a
    summary count by Status.
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param (
    [ValidateRange(100, 5000)]
    [int] $DelayMs = 350,

    [string[]] $KeepSeparate = @()
)

$ErrorActionPreference = 'Stop'

#region Helpers

function Get-ExplorerWindows {
    # Returns a list of [PSCustomObject] @{ Hwnd; Path; Window } for every
    # open File Explorer window. Internet Explorer / Edge COM windows are
    # filtered out by checking the FullName of the hosting process.
    $shell = New-Object -ComObject Shell.Application
    try {
        foreach ($w in $shell.Windows()) {
            # Skip browser windows that share the same COM interface
            $exeName = $null
            try { $exeName = [IO.Path]::GetFileName($w.FullName) } catch { continue }
            if ($exeName -notmatch '^(explorer\.exe)$') { continue }

            $path = $null
            try {
                # LocationURL is a file:/// URL for filesystem folders; empty
                # for shell-only locations like Recycle Bin or This PC.
                if ($w.LocationURL) {
                    $uri = [Uri]$w.LocationURL
                    if ($uri.IsFile) { $path = [Uri]::UnescapeDataString($uri.LocalPath) }
                }
            } catch { }

            [PSCustomObject]@{
                Hwnd   = [int]$w.HWND
                Path   = $path
                Window = $w
            }
        }
    } finally {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
}

function Wait-ForForegroundWindow {
    param ([int] $Hwnd, [int] $TimeoutMs = 3000)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        if ([Win32.Fg]::GetForegroundWindow() -eq [IntPtr]$Hwnd) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

#endregion

#region Main

# Win32 bits: SetForegroundWindow + GetForegroundWindow so we know the right
# Explorer window has focus before SendKeys fires.
if (-not ('Win32.Fg' -as [type])) {
    Add-Type -Namespace Win32 -Name Fg -MemberDefinition @'
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(System.IntPtr hWnd);
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern System.IntPtr GetForegroundWindow();
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);
'@
}

Add-Type -AssemblyName System.Windows.Forms

# Windows 11 22H2 is build 22621; tabs shipped in that update.
$build = [Environment]::OSVersion.Version.Build
if ($build -lt 22621) {
    Write-Warning "File Explorer tabs require Windows 11 22H2 (build 22621+). Current build: $build. Script will exit."
    return
}

$windows = @(Get-ExplorerWindows)
Write-Verbose "Found $($windows.Count) Explorer window(s)."

if ($windows.Count -lt 2) {
    Write-Verbose 'Nothing to merge (fewer than two Explorer windows open).'
    return
}

$results = [System.Collections.Generic.List[object]]::new()

# Partition: usable filesystem paths vs. shell-only / excluded
$normalize = { param($p) if ($p) { $p.TrimEnd('\').ToLowerInvariant() } }

$keepSet = @{}
foreach ($k in $KeepSeparate) { $keepSet[(& $normalize $k)] = $true }

$toMerge = @()
$seen    = @{}

foreach ($w in $windows) {
    if (-not $w.Path) {
        $results.Add([PSCustomObject]@{
            Path = '(shell-only location)'; Action = 'Merge'; Status = 'Skipped'
            Message = 'Window has no filesystem path (e.g. Recycle Bin, This PC).'
        })
        continue
    }
    $key = & $normalize $w.Path
    if ($keepSet.ContainsKey($key)) {
        $results.Add([PSCustomObject]@{
            Path = $w.Path; Action = 'Keep separate'; Status = 'Skipped'
            Message = 'Matches -KeepSeparate.'
        })
        continue
    }
    if ($seen.ContainsKey($key)) {
        # Duplicate path: close the extra window, don't make a duplicate tab.
        if ($PSCmdlet.ShouldProcess($w.Path, 'Close duplicate window')) {
            try { $w.Window.Quit() } catch { }
            $results.Add([PSCustomObject]@{
                Path = $w.Path; Action = 'Close duplicate'; Status = 'Changed'; Message = $null
            })
        } else {
            $results.Add([PSCustomObject]@{
                Path = $w.Path; Action = 'Close duplicate'; Status = 'NotApplied'; Message = '-WhatIf'
            })
        }
        continue
    }
    $seen[$key] = $true
    $toMerge   += $w
}

if ($toMerge.Count -lt 2) {
    Write-Verbose 'After filtering, fewer than two mergeable windows remain. Nothing to do.'
    foreach ($r in $results) { $r }
    return
}

$firstPath   = $toMerge[0].Path
$extraPaths  = $toMerge[1..($toMerge.Count - 1)] | ForEach-Object { $_.Path }

# Close every mergeable window before reopening as one. Doing this first
# avoids SendKeys landing in whichever window happened to grab focus.
foreach ($w in $toMerge) {
    if ($PSCmdlet.ShouldProcess($w.Path, 'Close Explorer window')) {
        try { $w.Window.Quit() } catch {
            $results.Add([PSCustomObject]@{
                Path = $w.Path; Action = 'Close'; Status = 'Failed'; Message = $_.Exception.Message
            })
        }
    } else {
        $results.Add([PSCustomObject]@{
            Path = $w.Path; Action = 'Close'; Status = 'NotApplied'; Message = '-WhatIf'
        })
    }
}

if (-not $PSCmdlet.ShouldProcess($firstPath, 'Open merged Explorer window')) {
    $results.Add([PSCustomObject]@{
        Path = $firstPath; Action = 'Open window'; Status = 'NotApplied'; Message = '-WhatIf'
    })
    foreach ($p in $extraPaths) {
        $results.Add([PSCustomObject]@{
            Path = $p; Action = 'Open as tab'; Status = 'NotApplied'; Message = '-WhatIf'
        })
    }
    $results | Group-Object Status | ForEach-Object { Write-Verbose "$($_.Name): $($_.Count)" }
    return $results
}

Start-Sleep -Milliseconds $DelayMs

# Launch the base window
Start-Process explorer.exe -ArgumentList "`"$firstPath`""
$results.Add([PSCustomObject]@{
    Path = $firstPath; Action = 'Open window'; Status = 'Changed'; Message = $null
})

# Wait for the new window to exist and grab its HWND
$baseHwnd = 0
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt 5000 -and $baseHwnd -eq 0) {
    Start-Sleep -Milliseconds 150
    $match = Get-ExplorerWindows | Where-Object {
        $_.Path -and ((& $normalize $_.Path) -eq (& $normalize $firstPath))
    } | Select-Object -First 1
    if ($match) { $baseHwnd = $match.Hwnd }
}

if ($baseHwnd -eq 0) {
    $results.Add([PSCustomObject]@{
        Path = $firstPath; Action = 'Locate base window'; Status = 'Failed'
        Message = 'Could not find the new Explorer window after launch.'
    })
    return $results
}

foreach ($path in $extraPaths) {
    try {
        [void][Win32.Fg]::ShowWindow([IntPtr]$baseHwnd, 9)   # SW_RESTORE
        [void][Win32.Fg]::SetForegroundWindow([IntPtr]$baseHwnd)
        if (-not (Wait-ForForegroundWindow -Hwnd $baseHwnd -TimeoutMs 2000)) {
            throw 'Base Explorer window did not take foreground.'
        }

        # Ctrl+T: new tab. Ctrl+L: focus the address bar. Then type the path.
        [System.Windows.Forms.SendKeys]::SendWait('^t')
        Start-Sleep -Milliseconds $DelayMs
        [System.Windows.Forms.SendKeys]::SendWait('^l')
        Start-Sleep -Milliseconds ([Math]::Max(100, [int]($DelayMs / 2)))

        # Escape SendKeys metacharacters in the path
        $escaped = $path -replace '([+^%~(){}\[\]])', '{$1}'
        [System.Windows.Forms.SendKeys]::SendWait("$escaped{ENTER}")

        Start-Sleep -Milliseconds $DelayMs
        $results.Add([PSCustomObject]@{
            Path = $path; Action = 'Open as tab'; Status = 'Changed'; Message = $null
        })
    } catch {
        $results.Add([PSCustomObject]@{
            Path = $path; Action = 'Open as tab'; Status = 'Failed'; Message = $_.Exception.Message
        })
    }
}

# Summary
$results | Group-Object Status | ForEach-Object {
    Write-Verbose ("{0}: {1}" -f $_.Name, $_.Count)
}

$results

#endregion
