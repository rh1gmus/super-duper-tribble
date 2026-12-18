<#
.SYNOPSIS
    Export the effective (merged ActiveStore) Windows Firewall profiles and rules
    for the local machine to timestamped CSV files, including GPO-pushed rules.

.DESCRIPTION
    Reads Get-NetFirewallProfile and Get-NetFirewallRule from the ActiveStore
    policy store so rules delivered by Group Policy appear alongside local rules,
    and resolves each rule's real origin with -TrackPolicyStoreSource (the
    default PolicyStoreSourceType value for ActiveStore reads is misleading).

    For each rule the script joins the Port, Address, Application, Service and
    Interface filters so the CSV actually describes what the rule does. Filter
    lookups are batched once per filter type and grouped by InstanceID, which
    makes this safe to run on servers with thousands of rules.

    Read-only. Produces two CSVs per run, named:
        <hostname>-FWProfiles-<yyyyMMdd-HHmm>.csv
        <hostname>-FWRules-<yyyyMMdd-HHmm>.csv

.PARAMETER OutputPath
    Folder to write the CSV files to. Created if it does not exist.
    Default: C:\Temp.

.PARAMETER IncludeDisabledRules
    Also export rules whose Enabled property is False. Off by default, which
    matches the original snippet's behavior.

.PARAMETER IncludeRuleDescription
    Also include the rule Description column. Off by default to keep the CSV
    manageable; Windows ships a lot of rules with multi-line descriptions.

.EXAMPLE
    .\Export-EffectiveFirewallRules.ps1
    Exports enabled effective firewall profiles and rules to C:\Temp.

.EXAMPLE
    .\Export-EffectiveFirewallRules.ps1 -OutputPath D:\Audit -IncludeDisabledRules -Verbose
    Exports every rule (enabled and disabled) to D:\Audit with progress output.

.OUTPUTS
    [PSCustomObject] summary with the generated file paths and row counts.

.NOTES
    Version      : 1.0
    PS version   : 5.1+
    Idempotent   : Yes (read-only; timestamped filenames prevent clobber).
    Author       : <author>
    Date         : <date>
    Exit codes   : 0 on success, 1 on failure.
#>

#Requires -Version 5.1
#Requires -Modules NetSecurity

[CmdletBinding()]
param (
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath = 'C:\Temp',

    [Parameter()]
    [switch]$IncludeDisabledRules,

    [Parameter()]
    [switch]$IncludeRuleDescription
)

$ErrorActionPreference = 'Stop'

#region Setup

$hostName  = $env:COMPUTERNAME
$timestamp = Get-Date -Format 'yyyyMMdd-HHmm'

try {
    if (-not (Test-Path -LiteralPath $OutputPath)) {
        Write-Verbose "Creating output folder '$OutputPath'."
        New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
    }
}
catch {
    Write-Error "Could not create or access '$OutputPath': $($_.Exception.Message)"
    exit 1
}

$profilesCsv = Join-Path -Path $OutputPath -ChildPath ("{0}-FWProfiles-{1}.csv" -f $hostName, $timestamp)
$rulesCsv    = Join-Path -Path $OutputPath -ChildPath ("{0}-FWRules-{1}.csv"    -f $hostName, $timestamp)

#endregion Setup

#region Profiles

try {
    Write-Verbose 'Reading firewall profiles from ActiveStore.'
    Get-NetFirewallProfile -PolicyStore ActiveStore |
        Select-Object @{ Name = 'Host'; Expression = { $hostName } },
                      Name,
                      Enabled,
                      DefaultInboundAction,
                      DefaultOutboundAction,
                      AllowInboundRules,
                      AllowLocalFirewallRules,
                      AllowLocalIPsecRules,
                      NotifyOnListen,
                      LogAllowed,
                      LogBlocked,
                      LogFileName,
                      LogMaxSizeKilobytes |
        Export-Csv -Path $profilesCsv -NoTypeInformation -Encoding UTF8
}
catch {
    Write-Error "Failed exporting firewall profiles: $($_.Exception.Message)"
    exit 1
}

#endregion Profiles

#region Rules

try {
    Write-Verbose 'Reading firewall rules from ActiveStore (with policy store source tracking).'

    # -TrackPolicyStoreSource is what makes the Source column meaningful on
    # ActiveStore reads: without it every rule reports Local, which hides GPO rules.
    $ruleFilter = @{
        PolicyStore             = 'ActiveStore'
        TrackPolicyStoreSource  = $true
    }
    if (-not $IncludeDisabledRules) {
        $ruleFilter['Enabled'] = 'True'
    }

    $rules = Get-NetFirewallRule @ruleFilter

    Write-Verbose ("Retrieved {0} rule(s). Building filter lookup tables." -f $rules.Count)

    # Batch the filter cmdlets once and group them by InstanceID. Piping each
    # rule back through Get-NetFirewallPortFilter / AddressFilter is where the
    # original snippet falls over on large rule sets.
    $portMap        = Get-NetFirewallPortFilter        -PolicyStore ActiveStore -All |
                        Group-Object -AsHashTable -Property InstanceID
    $addressMap     = Get-NetFirewallAddressFilter     -PolicyStore ActiveStore -All |
                        Group-Object -AsHashTable -Property InstanceID
    $appMap         = Get-NetFirewallApplicationFilter -PolicyStore ActiveStore -All |
                        Group-Object -AsHashTable -Property InstanceID
    $serviceMap     = Get-NetFirewallServiceFilter     -PolicyStore ActiveStore -All |
                        Group-Object -AsHashTable -Property InstanceID
    $interfaceMap   = Get-NetFirewallInterfaceTypeFilter -PolicyStore ActiveStore -All |
                        Group-Object -AsHashTable -Property InstanceID

    function Get-FilterFor {
        param($Map, [string]$InstanceId)
        if ($Map -and $Map.ContainsKey($InstanceId)) {
            # Group-Object -AsHashTable returns either a single object or an array.
            $value = $Map[$InstanceId]
            if ($value -is [System.Array]) { return $value[0] }
            return $value
        }
        return $null
    }

    $ruleRows = foreach ($rule in $rules) {
        $id = $rule.InstanceID

        $port      = Get-FilterFor $portMap      $id
        $address   = Get-FilterFor $addressMap   $id
        $app       = Get-FilterFor $appMap       $id
        $service   = Get-FilterFor $serviceMap   $id
        $interface = Get-FilterFor $interfaceMap $id

        $row = [ordered]@{
            Host           = $hostName
            Name           = $rule.DisplayName
            RuleName       = $rule.Name
            Group          = $rule.DisplayGroup
            Enabled        = $rule.Enabled
            Direction      = $rule.Direction
            Action         = $rule.Action
            Profile        = $rule.Profile
            Protocol       = $port.Protocol
            LocalPort      = ($port.LocalPort      -join ',')
            RemotePort     = ($port.RemotePort     -join ',')
            LocalAddress   = ($address.LocalAddress  -join ',')
            RemoteAddress  = ($address.RemoteAddress -join ',')
            Program        = $app.Program
            Package        = $app.Package
            Service        = $service.Service
            InterfaceType  = $interface.InterfaceType
            EdgeTraversal  = $rule.EdgeTraversalPolicy
            Source         = $rule.PolicyStoreSourceType
            SourceStore    = $rule.PolicyStoreSource
            Owner          = $rule.Owner
        }
        if ($IncludeRuleDescription) {
            # Collapse any embedded newlines so the CSV stays one row per rule.
            $row['Description'] = ($rule.Description -replace '\s*[\r\n]+\s*', ' ')
        }

        [pscustomobject]$row
    }

    $ruleRows | Export-Csv -Path $rulesCsv -NoTypeInformation -Encoding UTF8
}
catch {
    Write-Error "Failed exporting firewall rules: $($_.Exception.Message)"
    exit 1
}

#endregion Rules

#region Summary

[pscustomobject]@{
    Host         = $hostName
    Timestamp    = $timestamp
    ProfilesFile = $profilesCsv
    RulesFile    = $rulesCsv
    RuleCount    = @($ruleRows).Count
    Status       = 'Changed'   # files were written this run
    Message      = "Exported {0} rule(s) to '{1}'." -f @($ruleRows).Count, $rulesCsv
}

exit 0

#endregion Summary
