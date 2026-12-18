<#
.SYNOPSIS
    Exports the local computer's configured SMB settings, shares and share-level ACLs.

.DESCRIPTION
    Run this script on each server. It is read-only: it does not connect to other
    computers and does not change any server configuration. Each run replaces the
    same files in a folder named for the local computer, so repeated runs do not
    accumulate exports (idempotent output).

    The export covers:
      * SMB server configuration (Get-SmbServerConfiguration)
      * SMB client configuration (Get-SmbClientConfiguration)
      * SMB server network interfaces (Get-SmbServerNetworkInterface)
      * Share definitions           (Get-SmbShare)
      * Share-level access entries  (Get-SmbShareAccess)

    NTFS ACLs and live SMB sessions are intentionally out of scope.

    Outputs are written as five CSVs plus one combined JSON inventory, with a
    stable schema suitable for diffing between runs or ingesting into a CMDB.

.PARAMETER OutputDirectory
    Directory that will receive the CSV and JSON outputs. Defaults to
    "<script folder>\smb-exports\<ComputerName>". The directory is created if it
    does not exist. Existing files in it are overwritten.

.EXAMPLE
    .\Get-SmbInventory.ps1

    Runs with defaults, writing exports under .\smb-exports\<ComputerName>\.

.EXAMPLE
    .\Get-SmbInventory.ps1 -OutputDirectory C:\Temp\SMB-Export -Verbose

    Writes exports to C:\Temp\SMB-Export with progress narration.

.EXAMPLE
    $result = .\Get-SmbInventory.ps1
    $result.CollectionStatus | Where-Object Status -eq 'Failed'

    Captures the result object for post-processing (e.g. RMM result checks).

.OUTPUTS
    [PSCustomObject] with properties:
      ComputerName, CollectedUtc, OutputDirectory, Files (hashtable of paths),
      ShareCount, ShareAccessCount, CollectionStatus (array of section results).

.NOTES
    Version       : 2.0
    Author        : <your name>
    Date          : 2026-12-17
    PowerShell    : 5.1+ (Windows PowerShell or PowerShell 7)
    Idempotent    : Yes (outputs overwrite in place; no server state changes)
    WhatIf/Confirm: Not applicable (read-only)
    Exit codes    : 0 = success (all sections OK)
                    1 = one or more sections failed; see collection-status CSV
                    2 = fatal error before export (e.g. unable to create output
                        directory or SmbShare module missing)
#>
#Requires -Version 5.1
#Requires -Modules SmbShare
#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputDirectory = (
        Join-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath 'smb-exports') `
            -ChildPath $env:COMPUTERNAME
    )
)

$ErrorActionPreference = 'Stop'

#region Setup
$computerName    = [Environment]::MachineName
# Sanitize for use in a file name; COMPUTERNAME is usually safe but defensive.
$filePrefix      = $computerName -replace '[^A-Za-z0-9._-]', '_'
$collectedUtc    = [DateTime]::UtcNow.ToString('o')
$collectionStatus = [System.Collections.Generic.List[object]]::new()
#endregion

#region Helpers
function Invoke-SmbCollection {
    <#
        Runs a scriptblock that returns an SMB cmdlet's results, records a
        section status row, and always returns an array (possibly empty) so
        callers can iterate without null-checking.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)][scriptblock]$Action
    )

    try {
        $items = @(& $Action)
        $collectionStatus.Add([pscustomobject]@{
            CollectedUtc = $collectedUtc
            ComputerName = $computerName
            Section      = $Section
            Status       = 'OK'
            RecordCount  = $items.Count
            Error        = ''
        })
        Write-Verbose "[$Section] collected $($items.Count) record(s)."
        return ,$items
    }
    catch {
        $collectionStatus.Add([pscustomobject]@{
            CollectedUtc = $collectedUtc
            ComputerName = $computerName
            Section      = $Section
            Status       = 'Failed'
            RecordCount  = 0
            Error        = $_.Exception.Message
        })
        Write-Warning "[$Section] failed: $($_.Exception.Message)"
        return ,@()
    }
}

function ConvertTo-PlainData {
    <#
        Recursively converts CIM/PS objects to primitives, dictionaries and
        arrays so ConvertTo-Json produces a stable, diff-friendly shape.
        CIM bookkeeping properties (CimClass, CimInstanceProperties, ...) are
        stripped by name.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value)                                { return $null }
    if ($Value -is [string] -or $Value -is [ValueType])  { return $Value }

    if ($Value -is [System.Collections.IDictionary]) {
        $map = [ordered]@{}
        foreach ($key in $Value.Keys) {
            $map[$key] = ConvertTo-PlainData -Value $Value[$key]
        }
        return $map
    }

    if ($Value -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) {
            $items.Add((ConvertTo-PlainData -Value $item))
        }
        return ,($items.ToArray())
    }

    $properties = [ordered]@{}
    foreach ($property in $Value.PSObject.Properties) {
        if ($property.IsGettable -and $property.Name -notmatch '^Cim') {
            $properties[$property.Name] = ConvertTo-PlainData -Value $property.Value
        }
    }
    if ($properties.Count -eq 0) { return [string]$Value }
    return $properties
}

function ConvertTo-ReadableValue {
    # Flatten a value for a single CSV cell: scalars stay as-is, complex
    # values collapse to compact JSON so the cell is still machine-readable.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value)                               { return '' }
    if ($Value -is [string] -or $Value -is [ValueType]) { return [string]$Value }
    return ConvertTo-Json -InputObject (ConvertTo-PlainData -Value $Value) -Depth 12 -Compress
}

function Get-PropertyJson {
    # Dump an object's public properties as compact JSON for the
    # AllPropertiesJson column (future-proofs the CSV against new fields).
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$InputObject)

    $properties = [ordered]@{}
    foreach ($property in $InputObject.PSObject.Properties) {
        if ($property.IsGettable -and $property.Name -notmatch '^Cim') {
            $properties[$property.Name] = $property.Value
        }
    }
    return ConvertTo-Json -InputObject (ConvertTo-PlainData -Value $properties) -Depth 12 -Compress
}

function Add-ConfigurationRows {
    # Fans one SMB*Configuration object out into (Category, Setting, Value)
    # rows, which diff far better than a single wide object.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter()][object[]]$Items
    )

    foreach ($item in $Items) {
        foreach ($property in $item.PSObject.Properties) {
            if ($property.IsGettable -and $property.Name -notmatch '^Cim') {
                $configurationRows.Add([pscustomobject]@{
                    CollectedUtc = $collectedUtc
                    ComputerName = $computerName
                    Category     = $Category
                    Setting      = $property.Name
                    Value        = ConvertTo-ReadableValue -Value $property.Value
                })
            }
        }
    }
}

function Export-CsvWithHeader {
    # Export-Csv with no rows emits an empty file; downstream tooling then
    # has no header to bind to. Write the header explicitly in that case.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LiteralPath,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory)][string[]]$Columns
    )

    if ($Rows.Count -gt 0) {
        $Rows | Export-Csv -LiteralPath $LiteralPath -NoTypeInformation -Encoding UTF8 -Force
    }
    else {
        $Columns -join ',' | Set-Content -LiteralPath $LiteralPath -Encoding UTF8
    }
}
#endregion

#region Collect
Write-Verbose "Collecting SMB inventory on $computerName at $collectedUtc"

$serverConfiguration = Invoke-SmbCollection -Section 'ServerConfiguration'      -Action { Get-SmbServerConfiguration     -ErrorAction Stop }
$clientConfiguration = Invoke-SmbCollection -Section 'ClientConfiguration'      -Action { Get-SmbClientConfiguration     -ErrorAction Stop }
$networkInterfaces   = Invoke-SmbCollection -Section 'ServerNetworkInterfaces'  -Action { Get-SmbServerNetworkInterface  -ErrorAction Stop }
$shares              = Invoke-SmbCollection -Section 'Shares'                   -Action { Get-SmbShare                   -ErrorAction Stop }

$shareAccess = [System.Collections.Generic.List[object]]::new()
$shareRows   = [System.Collections.Generic.List[object]]::new()

foreach ($share in $shares) {
    $accessStatus = 'OK'
    $accessError  = ''
    try {
        $entries = @(Get-SmbShareAccess -Name $share.Name -ErrorAction Stop)
        $collectionStatus.Add([pscustomobject]@{
            CollectedUtc = $collectedUtc
            ComputerName = $computerName
            Section      = "ShareAccess:$($share.Name)"
            Status       = 'OK'
            RecordCount  = $entries.Count
            Error        = ''
        })
        foreach ($entry in $entries) {
            $shareAccess.Add([pscustomobject]@{
                CollectedUtc      = $collectedUtc
                ComputerName      = $computerName
                ShareName         = $share.Name
                AccountName       = $entry.AccountName
                AccessControlType = $entry.AccessControlType
                AccessRight       = $entry.AccessRight
            })
        }
    }
    catch {
        $accessStatus = 'Failed'
        $accessError  = $_.Exception.Message
        $collectionStatus.Add([pscustomobject]@{
            CollectedUtc = $collectedUtc
            ComputerName = $computerName
            Section      = "ShareAccess:$($share.Name)"
            Status       = 'Failed'
            RecordCount  = 0
            Error        = $accessError
        })
        Write-Warning "ShareAccess for '$($share.Name)' failed: $accessError"
    }

    $shareRows.Add([pscustomobject]@{
        CollectedUtc          = $collectedUtc
        ComputerName          = $computerName
        ShareName             = $share.Name
        Path                  = $share.Path
        Description           = $share.Description
        ShareType             = $share.ShareType
        Special               = $share.Special
        ScopeName             = $share.ScopeName
        FolderEnumerationMode = $share.FolderEnumerationMode
        CachingMode           = $share.CachingMode
        EncryptData           = $share.EncryptData
        ContinuouslyAvailable = $share.ContinuouslyAvailable
        CATimeout             = $share.CATimeout
        ConcurrentUserLimit   = $share.ConcurrentUserLimit
        AccessQueryStatus     = $accessStatus
        AccessQueryError      = $accessError
        AllPropertiesJson     = Get-PropertyJson -InputObject $share
    })
}

$configurationRows = [System.Collections.Generic.List[object]]::new()
Add-ConfigurationRows -Category 'Server' -Items $serverConfiguration
Add-ConfigurationRows -Category 'Client' -Items $clientConfiguration

$networkRows = [System.Collections.Generic.List[object]]::new()
foreach ($interface in $networkInterfaces) {
    $networkRows.Add([pscustomobject]@{
        CollectedUtc      = $collectedUtc
        ComputerName      = $computerName
        InterfaceIndex    = $interface.InterfaceIndex
        InterfaceAlias    = $interface.InterfaceAlias
        IPAddress         = ConvertTo-ReadableValue -Value $interface.IPAddress
        RdmaCapable       = $interface.RdmaCapable
        LinkSpeed         = $interface.LinkSpeed
        AllPropertiesJson = Get-PropertyJson -InputObject $interface
    })
}
#endregion

#region Export
try {
    if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
        New-Item -Path $OutputDirectory -ItemType Directory -Force | Out-Null
        Write-Verbose "Created output directory: $OutputDirectory"
    }
}
catch {
    Write-Error "Failed to create output directory '$OutputDirectory': $($_.Exception.Message)"
    exit 2
}

$sharesPath        = Join-Path -Path $OutputDirectory -ChildPath "${filePrefix}-smb-shares.csv"
$accessPath        = Join-Path -Path $OutputDirectory -ChildPath "${filePrefix}-smb-share-access.csv"
$configurationPath = Join-Path -Path $OutputDirectory -ChildPath "${filePrefix}-smb-configuration.csv"
$networkPath       = Join-Path -Path $OutputDirectory -ChildPath "${filePrefix}-smb-network-interfaces.csv"
$statusPath        = Join-Path -Path $OutputDirectory -ChildPath "${filePrefix}-smb-collection-status.csv"
$jsonPath          = Join-Path -Path $OutputDirectory -ChildPath "${filePrefix}-smb-inventory.json"

Export-CsvWithHeader -LiteralPath $sharesPath -Rows @($shareRows.ToArray()) -Columns @(
    'CollectedUtc', 'ComputerName', 'ShareName', 'Path', 'Description', 'ShareType',
    'Special', 'ScopeName', 'FolderEnumerationMode', 'CachingMode', 'EncryptData',
    'ContinuouslyAvailable', 'CATimeout', 'ConcurrentUserLimit', 'AccessQueryStatus',
    'AccessQueryError', 'AllPropertiesJson'
)
Export-CsvWithHeader -LiteralPath $accessPath -Rows @($shareAccess.ToArray()) -Columns @(
    'CollectedUtc', 'ComputerName', 'ShareName', 'AccountName', 'AccessControlType', 'AccessRight'
)
Export-CsvWithHeader -LiteralPath $configurationPath -Rows @($configurationRows.ToArray()) -Columns @(
    'CollectedUtc', 'ComputerName', 'Category', 'Setting', 'Value'
)
Export-CsvWithHeader -LiteralPath $networkPath -Rows @($networkRows.ToArray()) -Columns @(
    'CollectedUtc', 'ComputerName', 'InterfaceIndex', 'InterfaceAlias', 'IPAddress',
    'RdmaCapable', 'LinkSpeed', 'AllPropertiesJson'
)
Export-CsvWithHeader -LiteralPath $statusPath -Rows @($collectionStatus.ToArray()) -Columns @(
    'CollectedUtc', 'ComputerName', 'Section', 'Status', 'RecordCount', 'Error'
)

$inventory = [ordered]@{
    SchemaVersion           = 1
    GeneratedUtc            = $collectedUtc
    ComputerName            = $computerName
    ServerConfiguration     = ConvertTo-PlainData -Value $serverConfiguration
    ClientConfiguration     = ConvertTo-PlainData -Value $clientConfiguration
    ServerNetworkInterfaces = ConvertTo-PlainData -Value $networkInterfaces
    Shares                  = ConvertTo-PlainData -Value $shares
    ShareAccess             = ConvertTo-PlainData -Value $shareAccess.ToArray()
    CollectionStatus        = ConvertTo-PlainData -Value $collectionStatus.ToArray()
}
$inventory | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
#endregion

#region Summary
$failedSections = @($collectionStatus | Where-Object { $_.Status -eq 'Failed' })

$result = [pscustomobject]@{
    ComputerName     = $computerName
    CollectedUtc     = $collectedUtc
    OutputDirectory  = $OutputDirectory
    ShareCount       = $shareRows.Count
    ShareAccessCount = $shareAccess.Count
    FailedSections   = $failedSections.Count
    Files            = [ordered]@{
        Shares            = $sharesPath
        ShareAccess       = $accessPath
        Configuration     = $configurationPath
        NetworkInterfaces = $networkPath
        CollectionStatus  = $statusPath
        Inventory         = $jsonPath
    }
    CollectionStatus = $collectionStatus.ToArray()
}

# Emit the object to the pipeline (for scripted callers) and a human
# summary via Write-Host (for interactive and RMM stdout capture).
$result

Write-Host ""
Write-Host "SMB inventory for $computerName"
Write-Host "  Shares               : $($shareRows.Count)"
Write-Host "  Share access entries : $($shareAccess.Count)"
Write-Host "  Failed sections      : $($failedSections.Count)"
Write-Host "  Output directory     : $OutputDirectory"
Write-Host "  Combined JSON        : $jsonPath"

if ($failedSections.Count -gt 0) { exit 1 } else { exit 0 }
#endregion

