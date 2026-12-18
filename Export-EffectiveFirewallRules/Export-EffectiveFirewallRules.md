# Export-EffectiveFirewallRules.ps1

Exports the local machine's **effective** Windows Firewall configuration — the merged ActiveStore view, so Group Policy-pushed profiles and rules appear alongside locally-defined ones — to two timestamped CSVs: one for profiles and one for rules. Read-only. Designed to be run by hand, from a scheduled task, or fanned out from an RMM to a sample of servers and the results collected centrally.

## Requirements
- PowerShell: 5.1 or newer (also fine on PowerShell 7).
- Modules: `NetSecurity` (built in on Windows 8 / Server 2012 and later).
- Permissions: a standard user can read ActiveStore for most rules. Run elevated for a complete picture; a few GPO-store filters may return empty for non-admins.
- Runs on: Windows workstations and servers. RMM agent context (SYSTEM) works.

## Parameters

| Name                     | Type     | Required | Default    | Description |
|--------------------------|----------|----------|------------|-------------|
| `OutputPath`             | string   | No       | `C:\Temp`  | Folder to write the CSVs to. Created if it does not exist. |
| `IncludeDisabledRules`   | switch   | No       | off        | Also export rules where `Enabled = False`. |
| `IncludeRuleDescription` | switch   | No       | off        | Add a `Description` column; newlines are collapsed to keep one row per rule. |

## Usage

Dry run (there isn't one — this script changes nothing on the host):

```powershell
# Defaults: enabled rules only, C:\Temp
.\Export-EffectiveFirewallRules.ps1 -Verbose
```

```powershell
# Everything, written to an audit share mapped locally
.\Export-EffectiveFirewallRules.ps1 -OutputPath 'D:\Audit\Firewall' `
                                    -IncludeDisabledRules `
                                    -IncludeRuleDescription `
                                    -Verbose
```

```powershell
# From an RMM one-liner, capturing the summary object
$result = & '.\Export-EffectiveFirewallRules.ps1' -OutputPath 'C:\ProgramData\MSP\FW'
$result | Format-List
```

## What it changes

Nothing on the host. The script only reads the firewall configuration and writes two CSV files to `OutputPath`.

## Rerun behavior

Idempotent. The script makes no changes, and output filenames contain a `yyyyMMdd-HHmm` timestamp, so successive runs sit next to each other instead of overwriting. If you want to keep only the latest, prune `OutputPath` separately.

## Output

Two CSVs per run:

- `<hostname>-FWProfiles-<yyyyMMdd-HHmm>.csv` — one row per profile (Domain, Private, Public) with `Enabled`, default inbound/outbound actions, logging and local-rule merge settings.
- `<hostname>-FWRules-<yyyyMMdd-HHmm>.csv` — one row per rule with:

  | Column | Meaning |
  |--------|---------|
  | `Host`, `Name`, `RuleName`, `Group` | Hostname, display name, internal name, display group. |
  | `Enabled`, `Direction`, `Action`, `Profile` | Core rule state. |
  | `Protocol`, `LocalPort`, `RemotePort` | From the port filter. |
  | `LocalAddress`, `RemoteAddress` | From the address filter. |
  | `Program`, `Package` | Executable path and AppX package filter. |
  | `Service` | Service name the rule is scoped to, if any. |
  | `InterfaceType` | Wired / Wireless / RemoteAccess scoping. |
  | `EdgeTraversal` | Edge traversal policy. |
  | `Source` | `GroupPolicy`, `Local`, `Dynamic`, `Hardcoded`, etc. — resolved via `-TrackPolicyStoreSource`. |
  | `SourceStore` | The specific policy store the rule came from. |
  | `Owner` | SID of the owning principal where applicable. |
  | `Description` | Only when `-IncludeRuleDescription` is set. |

The script also emits a summary `[PSCustomObject]` to the pipeline (host, timestamp, both file paths, rule count, `Status`, `Message`) so it can be captured and logged.

Exit codes:

- `0` — export succeeded.
- `1` — a step failed (output path creation, profile export, or rule export). Error detail goes to the error stream.

## Troubleshooting

- **`Source` column shows `Local` for everything.** Only happens if `-TrackPolicyStoreSource` was removed from the rule query; put it back. On ActiveStore reads without that switch, Windows does not populate the real origin.
- **`Program`, `Service` or `Package` columns look empty for most rules.** That is correct: most rules don't set those filters. Rows that do should show them.
- **Script slow on a large server.** It batches filter lookups rather than per-rule pipelines, so on 5,000+ rules it should still finish in seconds. If it drags, check for third-party endpoint tools that intercept firewall queries.
- **`Access is denied` on some rules under a non-admin context.** Expected on policy-store filters. Run elevated when you need a complete export.
- **CSVs open in Excel with garbled characters.** Make sure Excel is using UTF-8 on import; the files are written as UTF-8 and some locales still default to Windows-1252 on double-click.

## Change log

| Version | Date | Change |
|---------|------|--------|
| 1.0     | <date> | Initial release. Refactor of a snippet; adds ActiveStore source tracking, Application/Service/Interface filters, batched filter lookups, parameterised output path, UTF-8 CSV output and a summary object. |
