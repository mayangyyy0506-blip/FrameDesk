#Requires -Version 5.1
<#
.SYNOPSIS
Read local Windows workstation capabilities and print one JSON document.
.DESCRIPTION
Run as a standard user. No remote sessions, files, uploads, screen capture,
network tests or configuration changes. Review the JSON before sharing it.
The display mode is a driver hint per GPU, not a list of connected monitors.
The connected adapters' link speeds (bits/s) are not a throughput test.
#>
[CmdletBinding()]
param()

if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
    throw 'Run in Windows PowerShell 5.1 or PowerShell on Windows with CimCmdlets.'
}

# Only request the scalar properties needed for planning. Do not serialize
# CIM objects directly, since providers may add identifiers or host metadata.
$sections = @(
    @{
        Key = 'Windows'
        Class = 'Win32_OperatingSystem'
        Fields = @('Caption', 'Version', 'BuildNumber', 'OSArchitecture')
    }
    @{
        Key = 'Processors'
        Class = 'Win32_Processor'
        Fields = @('Name', 'NumberOfCores', 'NumberOfLogicalProcessors')
    }
    @{
        Key = 'MemoryBytes'
        Class = 'Win32_ComputerSystem'
        Fields = @('TotalPhysicalMemory')
    }
    @{
        Key = 'VideoControllers'
        Class = 'Win32_VideoController'
        Fields = @('Name', 'DriverVersion', 'CurrentHorizontalResolution',
            'CurrentVerticalResolution', 'CurrentRefreshRate')
    }
    @{
        Key = 'ConnectedPhysicalLinks'
        Namespace = 'root\StandardCimv2'
        Class = 'MSFT_NetAdapter'
        Fields = @('NdisPhysicalMedium', 'TransmitLinkSpeed', 'ReceiveLinkSpeed')
        Filter = 'HardwareInterface = TRUE AND MediaConnectState = 1'
    }
)

$report = [ordered]@{ SchemaVersion = 1 }
$issues = @()
foreach ($section in $sections) {
    $namespace = 'root\cimv2'
    if ($section.ContainsKey('Namespace')) { $namespace = $section.Namespace }
    $query = 'SELECT ' + ($section.Fields -join ', ') + ' FROM ' + $section.Class
    if ($section.ContainsKey('Filter')) { $query += ' WHERE ' + $section.Filter }
    try {
        $items = Get-CimInstance -Namespace $namespace -Query $query -OperationTimeoutSec 10 -ErrorAction Stop
        $report[$section.Key] = @(
            foreach ($item in $items) {
                $record = [ordered]@{}
                foreach ($field in $section.Fields) {
                    $record[$field] = $item.$field
                }
                [pscustomobject]$record
            }
        )
        if ($report[$section.Key].Count -eq 0) {
            $issues += "$($section.Key): no matching records"
        }
    } catch {
        # System error text may contain local names or paths.
        $report[$section.Key] = @()
        $issues += "$($section.Key): query failed"
    }
}
$report['Notes'] = $issues
ConvertTo-Json -InputObject $report -Depth 5
