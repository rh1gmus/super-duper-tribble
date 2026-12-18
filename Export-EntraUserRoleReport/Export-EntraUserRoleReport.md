# Export-EntraUserRoleReport.ps1

Exports every user in an Entra ID tenant to CSV with first name, last name, user name (UPN), email address and the Entra ID directory roles assigned to them. It covers direct assignments, roles inherited through role-assignable groups, administrative-unit scoped roles and, optionally, PIM eligible roles. Use it for admin-access reviews, customer onboarding audits or a quick "who has Global Admin" check.

## Requirements
- PowerShell: 5.1+ (also runs on 7.x)
- Modules: Microsoft Graph PowerShell SDK 2.x
  ```powershell
  Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.Users, Microsoft.Graph.Groups, Microsoft.Graph.Identity.Governance -Scope CurrentUser
  ```
- Permissions (delegated or application):
  - `User.Read.All`
  - `RoleManagement.Read.Directory`
  - `GroupMember.Read.All` (to expand group-assigned roles)
  - `RoleEligibilitySchedule.Read.Directory` (only with `-IncludeEligible`; needs Entra ID P2 / ID Governance)
  - Delegated sign-in: the account needs at least Global Reader or Security Reader, and admin consent for the scopes above.
- Runs on: admin workstation, or unattended with an app registration and certificate.

## Parameters
| Name | Type | Required | Default | Description |
|------|------|----------|---------|-------------|
| OutputPath | string | No | `.\EntraUserRoles_<yyyyMMdd-HHmmss>.csv` | CSV file to write. Missing folders are created. |
| TenantId | string | App-only: Yes | (home tenant) | Tenant ID or domain to sign in to. |
| ClientId | string | App-only: Yes | — | App registration client ID for certificate sign-in. |
| CertificateThumbprint | string | App-only: Yes | — | Thumbprint of the certificate registered on the app. |
| IncludeEligible | switch | No | Off | Also report PIM eligible assignments, tagged `(Eligible)`. |
| RoleHoldersOnly | switch | No | Off | Only write users with at least one role. |
| PassThru | switch | No | Off | Also emit result objects to the pipeline. |

## Usage
```powershell
# All users, interactive sign-in
.\Export-EntraUserRoleReport.ps1

# Specific tenant, admins only, including PIM eligible roles
.\Export-EntraUserRoleReport.ps1 -TenantId '<TenantName>.onmicrosoft.com' -IncludeEligible -RoleHoldersOnly -OutputPath 'C:\Reports\Admins.csv'

# Unattended app-only run
.\Export-EntraUserRoleReport.ps1 -TenantId '<TenantId>' -ClientId '<AppId>' -CertificateThumbprint '<Thumbprint>' -Verbose

# Pipe results onward
.\Export-EntraUserRoleReport.ps1 -PassThru | Where-Object { $_.AssignedRoles -match 'Global Administrator' }
```

## What it changes
Read-only. Nothing in the tenant is modified, so `-WhatIf` doesn't apply. The only local change is the CSV file.

## Rerun behavior
Idempotent. Each run reads current state and writes a new timestamped CSV. If you pass a fixed `-OutputPath`, that file is overwritten.

## Output
CSV (UTF-8), one row per user, sorted by UserName:

| Column | Source |
|--------|--------|
| FirstName | `givenName` |
| LastName | `surname` |
| UserName | `userPrincipalName` |
| Email | `mail` (blank for users without a mailbox/mail attribute) |
| AssignedRoles | Semicolon-separated role list; blank if none |

Role label formats:
- `Global Administrator`: direct active assignment
- `User Administrator [Scope: /administrativeUnits/<id>]`: scoped assignment
- `Exchange Administrator (via group: <GroupName>)`: assigned through a role-assignable group
- `Security Administrator (Eligible)`: PIM eligible (with `-IncludeEligible`)

Exit codes: `0` success, `1` failure.

## Troubleshooting
- **Insufficient privileges / 403**: the signed-in account or app lacks a scope above, or admin consent wasn't granted. Run `Get-MgContext` to check scopes, then `Disconnect-MgGraph` and rerun.
- **Eligible roles warning**: the tenant has no P2/Governance licensing or `RoleEligibilitySchedule.Read.Directory` wasn't consented. The rest of the report still writes.
- **A user shows both `Role` and `Role (Eligible)`**: they're eligible and currently have it activated. Expected.
- **Email column blank**: the user has no `mail` attribute (unlicensed, no mailbox, or a cloud-only account without one).
- **Slow on large tenants**: users and assignments page automatically; group expansion runs once per role-assignable group and is cached.

## Change log
| Version | Date | Change |
|---------|------|--------|
| 1.0 | 2026-12-17 | Initial release |