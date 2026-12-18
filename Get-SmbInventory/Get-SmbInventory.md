# Get-SmbInventory.ps1

Read-only collector that exports the local server's SMB configuration, share definitions, share-level ACLs and SMB network interfaces to a stable set of CSV files plus one combined JSON inventory. Designed to be dropped onto any Windows server (file server, DC, app server) and run by hand or by an RMM on a schedule. Each run overwrites the previous export in a per-computer folder, so results are safe to diff over time.

## Requirements

- **PowerShell:** 5.1+ (Windows PowerShell or PowerShell 7). No 7-only features are used.
- **Modules:** `SmbShare` (shipped with Windows Server and Windows 10/11).
- **Permissions:** Local Administrator. `Get-SmbServerConfiguration`, `Get-SmbShare` and `Get-SmbShareAccess` require admin context. The `#Requires -RunAsAdministrator` directive enforces this; the script refuses to start without it.
- **Runs on:** Any Windows host with the SMB server role or SMB client enabled: file servers, DCs, app servers, RMM-managed endpoints. Harmless on workstations (most sections will still return data).

## Parameters

| Name | Type | Required | Default | Description |
|------|------|----------|---------|-------------|
| `OutputDirectory` | `string` | No | `<script folder>\smb-exports\<ComputerName>` | Directory to receive the CSV and JSON outputs. Created if missing. Existing files inside it with the same names are overwritten. |

## Usage

Dry run / interactive:

```powershell
# Run with defaults (writes under .\smb-exports\<ComputerName>\)
.\Get-SmbInventory.ps1 -Verbose
```

Custom output location:

```powershell
.\Get-SmbInventory.ps1 -OutputDirectory C:\Temp\SMB-Export -Verbose
```

Capture the result object (useful under an RMM or a parent orchestrator script):

```powershell
$result = .\Get-SmbInventory.ps1
$result.Files.Inventory
$result.CollectionStatus | Where-Object Status -eq 'Failed'
```

Collect across many servers:

```powershell
Invoke-Command -ComputerName (Get-Content .\servers.txt) `
               -FilePath .\Get-SmbInventory.ps1 `
               -ArgumentList 'C:\SMB-Export'
```

## What it changes

Nothing on the server. The script is strictly read-only — it only calls `Get-*` cmdlets. Its only side effects are writing the six output files below. Because there is no state change, `-WhatIf` / `-Confirm` do not apply and are intentionally not implemented.

## Rerun behavior

Idempotent. Each run overwrites the six output files in `OutputDirectory` under the same, deterministic file names. Nothing is appended, no duplicate rows are produced, and the file layout matches the previous run exactly, which makes before/after diffs trivial.

## Output

Written to `OutputDirectory` (prefixed with `<ComputerName>-`):

| File | Contents |
|------|----------|
| `<host>-smb-shares.csv` | One row per share with key properties plus `AllPropertiesJson` for the full object. |
| `<host>-smb-share-access.csv` | One row per share-level ACE (`AccountName`, `AccessControlType`, `AccessRight`). |
| `<host>-smb-configuration.csv` | Long-format `(Category, Setting, Value)` rows for `Get-SmbServerConfiguration` and `Get-SmbClientConfiguration`. |
| `<host>-smb-network-interfaces.csv` | SMB server network interfaces, including RDMA capability and link speed. |
| `<host>-smb-collection-status.csv` | One row per collection section (`OK` / `Failed`) with record count and any error message. |
| `<host>-smb-inventory.json` | Combined JSON of all of the above (`SchemaVersion = 1`). |

Pipeline output: a single `[PSCustomObject]` with:

```
ComputerName, CollectedUtc, OutputDirectory,
ShareCount, ShareAccessCount, FailedSections,
Files = { Shares, ShareAccess, Configuration, NetworkInterfaces, CollectionStatus, Inventory },
CollectionStatus = @( ... per-section status rows ... )
```

Note on `Status` values: because this is a collector rather than a state-change script, the collection-status rows use `OK` / `Failed` rather than the `Changed` / `AlreadyCompliant` / `Skipped` / `NotApplied` / `Failed` set used by state-changing scripts.

**Exit codes** (useful for RMM pass/fail detection):

| Code | Meaning |
|------|---------|
| `0` | All sections collected successfully. |
| `1` | One or more sections failed; see `*-smb-collection-status.csv`. |
| `2` | Fatal error before any export (e.g. unable to create the output directory). |

## Troubleshooting

- **`The term 'Get-SmbServerConfiguration' is not recognized`** — the `SmbShare` module is missing or disabled. On Server Core/Nano images this is usually installed; on hardened workstations it may have been removed. Install or enable the `SmbShare` module.
- **`Access is denied` on `Get-SmbShareAccess`** — not running elevated. The `#Requires -RunAsAdministrator` directive should prevent this, but it can still occur when the module reaches a share with an unusual ACL. The share's row will be written with `AccessQueryStatus = Failed` and an error in `AccessQueryError`; the rest of the run continues.
- **Empty CSVs with only a header** — expected when a section genuinely has no items (e.g. no shares on a non-file server). The header line keeps downstream importers from choking on empty files.
- **CSV cell contains JSON** — the `AllPropertiesJson` and `Value` columns deliberately serialize complex types as compact JSON so the CSV stays flat while losing no detail.

## Change log

| Version | Date | Change |
|---------|------|--------|
| 2.0 | 2026-12-17 | Added `#Requires -Version 5.1`, `#Requires -Modules SmbShare`, `#Requires -RunAsAdministrator`. Fleshed out comment-based help (full `.PARAMETER`, `.OUTPUTS`, `.NOTES`, third `.EXAMPLE`). Renamed to approved-verb file name `Get-SmbInventory.ps1`. Added `Write-Verbose`/`Write-Warning` progress narration, pipeline-returned result object, documented exit codes (0/1/2), and `#region` sections. No change to the output file schema or on-disk behavior. |
| 1.0 | — | Initial version (`get-current-smb-details.ps1`). |

