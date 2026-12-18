#Requires -Version 5.1
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; ModuleVersion = '2.0.0' }
#Requires -Modules Microsoft.Graph.Users, Microsoft.Graph.Groups, Microsoft.Graph.Identity.Governance

<#
.SYNOPSIS
    Exports every Entra ID user with their assigned directory roles to a CSV file.

.DESCRIPTION
    Queries Microsoft Graph for all users in the tenant and all Entra ID directory role
    assignments, then writes one row per user to CSV with:
    FirstName, LastName, UserName, Email, AssignedRoles.

    Role coverage:
      - Active role assignments (permanent and time-bound PIM active assignments).
      - Roles assigned to role-assignable groups, expanded to each member user and
        labelled "(via group: <GroupName>)".
      - Roles scoped to an administrative unit or object, labelled "[Scope: <id>]".
      - PIM eligible assignments, labelled "(Eligible)", when -IncludeEligible is used.

    Assignments to service principals are ignored; this is a user report.
    The script is read-only. Each run writes a fresh, timestamped CSV.

.PARAMETER OutputPath
    Full path of the CSV to write. Defaults to a timestamped file in the current directory.

.PARAMETER TenantId
    Tenant ID or primary domain to connect to. Optional for interactive sign-in;
    required for app-only (certificate) sign-in.

.PARAMETER ClientId
    Application (client) ID of an app registration, for unattended app-only sign-in.
    Use together with -CertificateThumbprint and -TenantId.

.PARAMETER CertificateThumbprint
    Thumbprint of a certificate in the current user or local machine store that is
    registered on the app given in -ClientId.

.PARAMETER IncludeEligible
    Also report PIM eligible role assignments. Requires Entra ID P2 / Governance
    licensing and the RoleEligibilitySchedule.Read.Directory permission.

.PARAMETER RoleHoldersOnly
    Write only users who hold at least one role.

.PARAMETER PassThru
    Also emit the result objects to the pipeline.

.EXAMPLE
    .\Export-EntraUserRoleReport.ps1

    Signs in interactively and writes EntraUserRoles_<timestamp>.csv to the current directory.

.EXAMPLE
    .\Export-EntraUserRoleReport.ps1 -TenantId '<TenantName>.onmicrosoft.com' -IncludeEligible -RoleHoldersOnly -OutputPath 'C:\Reports\Admins.csv'

    Signs in to a specific tenant and writes only role holders, including PIM eligible roles.

.EXAMPLE
    .\Export-EntraUserRoleReport.ps1 -TenantId '<TenantId>' -ClientId '<AppId>' -CertificateThumbprint '<Thumbprint>' -Verbose

    Unattended app-only run with progress output.

.OUTPUTS
    CSV file. With -PassThru, PSCustomObject per user:
    FirstName, LastName, UserName, Email, AssignedRoles.

.NOTES
    Version   : 1.0
    Requires  : Windows PowerShell 5.1 or PowerShell 7+; Microsoft.Graph SDK 2.x
    Idempotent: Yes (read-only; each run writes a new file)
    Author    : <Author>
    Date      : 2026-12-17
    Exit codes: 0 = success, 1 = failure
#>

[CmdletBinding(DefaultParameterSetName = 'Interactive')]
param (
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath = (Join-Path -Path (Get-Location).Path -ChildPath ("EntraUserRoles_{0}.csv" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))),

    [Parameter(ParameterSetName = 'Interactive')]
    [Parameter(ParameterSetName = 'AppOnly', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$TenantId,

    [Parameter(ParameterSetName = 'AppOnly', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ClientId,

    [Parameter(ParameterSetName = 'AppOnly', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$CertificateThumbprint,

    [switch]$IncludeEligible,

    [switch]$RoleHoldersOnly,

    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'

#region Functions

function Connect-GraphForReport {
    # Reuse an existing session when it already has the scopes we need; otherwise sign in.
    $requiredScopes = @('User.Read.All', 'RoleManagement.Read.Directory', 'GroupMember.Read.All')
    if ($IncludeEligible) { $requiredScopes += 'RoleEligibilitySchedule.Read.Directory' }

    if ($PSCmdlet.ParameterSetName -eq 'AppOnly') {
        Write-Verbose "Connecting app-only to tenant '$TenantId'."
        Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome
        return
    }

    $context = Get-MgContext
    if ($context -and $context.AuthType -eq 'Delegated') {
        $missing = @($requiredScopes | Where-Object { $context.Scopes -notcontains $_ })
        $tenantMatches = (-not $TenantId) -or ($context.TenantId -eq $TenantId)
        if ($missing.Count -eq 0 -and $tenantMatches) {
            Write-Verbose "Reusing existing Graph session for $($context.Account)."
            return
        }
    }

    $connectParams = @{ Scopes = $requiredScopes; NoWelcome = $true }
    if ($TenantId) { $connectParams['TenantId'] = $TenantId }
    Write-Verbose "Connecting interactively with scopes: $($requiredScopes -join ', ')"
    Connect-MgGraph @connectParams
}

function Add-RoleLabel {
    param ([string]$UserId, [string]$Label)
    if (-not $script:RoleMap.ContainsKey($UserId)) {
        $script:RoleMap[$UserId] = New-Object -TypeName 'System.Collections.Generic.List[string]'
    }
    # The same role can arrive through several paths; list each label once.
    if (-not $script:RoleMap[$UserId].Contains($Label)) {
        $script:RoleMap[$UserId].Add($Label)
    }
}

function Get-GroupInfo {
    # Returns @{ Name; MemberIds } for a group, or $null if the principal is not a group.
    param ([string]$PrincipalId)
    if ($script:GroupCache.ContainsKey($PrincipalId)) { return $script:GroupCache[$PrincipalId] }

    $info = $null
    try {
        $group = Get-MgGroup -GroupId $PrincipalId -Property 'Id', 'DisplayName'
        $memberIds = @(Get-MgGroupTransitiveMember -GroupId $PrincipalId -All -Property 'Id' | ForEach-Object { $_.Id })
        $info = @{ Name = $group.DisplayName; MemberIds = $memberIds }
    }
    catch {
        # Not found means the principal is a service principal or other non-group object.
        if ($_.Exception.Message -notmatch 'ResourceNotFound|NotFound|does not exist') {
            Write-Warning "Could not resolve role principal '$PrincipalId': $($_.Exception.Message)"
        }
    }
    $script:GroupCache[$PrincipalId] = $info
    return $info
}

function Register-Assignment {
    param ($Assignment, [string]$Tag)

    $roleName = $script:RoleDefs[$Assignment.RoleDefinitionId]
    if (-not $roleName) { $roleName = "Unknown role ($($Assignment.RoleDefinitionId))" }

    $label = $roleName
    if ($Assignment.DirectoryScopeId -and $Assignment.DirectoryScopeId -ne '/') {
        $label += " [Scope: $($Assignment.DirectoryScopeId)]"
    }
    if ($Tag) { $label += " ($Tag)" }

    if ($script:UserIds.Contains($Assignment.PrincipalId)) {
        Add-RoleLabel -UserId $Assignment.PrincipalId -Label $label
        return
    }

    $group = Get-GroupInfo -PrincipalId $Assignment.PrincipalId
    if ($group) {
        foreach ($memberId in $group.MemberIds) {
            if ($script:UserIds.Contains($memberId)) {
                Add-RoleLabel -UserId $memberId -Label "$label (via group: $($group.Name))"
            }
        }
    }
}

#endregion

#region Main

try {
    Connect-GraphForReport

    Write-Verbose 'Retrieving users.'
    $users = @(Get-MgUser -All -Property 'Id', 'GivenName', 'Surname', 'UserPrincipalName', 'Mail')
    Write-Verbose "Retrieved $($users.Count) users."

    $script:UserIds = New-Object -TypeName 'System.Collections.Generic.HashSet[string]'
    foreach ($user in $users) { [void]$script:UserIds.Add($user.Id) }

    # Role definitions once, so assignments resolve by ID without a call per assignment.
    Write-Verbose 'Retrieving role definitions.'
    $script:RoleDefs = @{}
    foreach ($def in Get-MgRoleManagementDirectoryRoleDefinition -All -Property 'Id', 'DisplayName') {
        $script:RoleDefs[$def.Id] = $def.DisplayName
    }

    $script:RoleMap = @{}
    $script:GroupCache = @{}

    Write-Verbose 'Retrieving active role assignments.'
    $active = @(Get-MgRoleManagementDirectoryRoleAssignment -All)
    Write-Verbose "Retrieved $($active.Count) active assignments."
    foreach ($assignment in $active) { Register-Assignment -Assignment $assignment -Tag $null }

    if ($IncludeEligible) {
        Write-Verbose 'Retrieving PIM eligible role assignments.'
        try {
            $eligible = @(Get-MgRoleManagementDirectoryRoleEligibilitySchedule -All)
            Write-Verbose "Retrieved $($eligible.Count) eligible assignments."
            foreach ($assignment in $eligible) { Register-Assignment -Assignment $assignment -Tag 'Eligible' }
        }
        catch {
            Write-Warning "Eligible assignments could not be read (PIM licensing or RoleEligibilitySchedule.Read.Directory missing?): $($_.Exception.Message)"
        }
    }

    $results = foreach ($user in $users) {
        $roles = $script:RoleMap[$user.Id]
        if ($RoleHoldersOnly -and -not $roles) { continue }

        $roleText = ''
        if ($roles) { $roleText = (@($roles) | Sort-Object) -join '; ' }

        [PSCustomObject]@{
            FirstName     = $user.GivenName
            LastName      = $user.Surname
            UserName      = $user.UserPrincipalName
            Email         = $user.Mail
            AssignedRoles = $roleText
        }
    }
    $results = @($results | Sort-Object -Property 'UserName')

    $outputDir = Split-Path -Path $OutputPath -Parent
    if ($outputDir -and -not (Test-Path -Path $outputDir)) {
        New-Item -Path $outputDir -ItemType Directory -Force | Out-Null
    }
    $results | Export-Csv -Path $OutputPath -NoTypeInformation -Encoding UTF8

    $roleHolderCount = @($results | Where-Object { $_.AssignedRoles }).Count
    Write-Verbose "Wrote $($results.Count) users ($roleHolderCount with roles) to '$OutputPath'."
    Write-Information -MessageData "Report written: $OutputPath ($($results.Count) users, $roleHolderCount role holders)" -InformationAction Continue

    if ($PassThru) { $results }
    exit 0
}
catch {
    Write-Error -Message "Entra user role report failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}

#endregion