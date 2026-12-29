<#
    Measure-JobServer.ps1

    What the job server is doing while a load runs: its processor, memory, disk and network, sampled for a
    while, and the load's own PowerShell process. Use it to tell whether the download is held back by this
    server (processor near 100 %, little free memory, a full disk) or by Microsoft's service and the network.
    It only reads counters; it changes nothing and needs no rights to the database. Run it on the job server
    in PowerShell 7 or Windows PowerShell 5.1, as the administrator if the load's process is to be seen.

      .\Measure-JobServer.ps1                      12 samples, 5 seconds apart (a minute)
      .\Measure-JobServer.ps1 -Samples 60 -EverySeconds 10
      .\Measure-JobServer.ps1 | Export-Csv jobserver.csv -NoTypeInformation

    One row for each sample:
      CpuPercent         the whole server's processor use
      FreeMemoryGB       memory still free
      DiskQueue          requests waiting on the disks (steadily over 2 for each disk points to the disks)
      ReceivedMbps, SentMbps   network traffic, all adapters together, megabits a second
      LoadProcesses      PowerShell processes running the load's scripts
      LoadCpuPercent     their processor use, as a share of the whole server
      LoadMemoryGB       their memory
    Then one summary row (Sample = 'average'), and the free space of each fixed disk.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 10000)][int] $Samples = 12,
    [ValidateRange(1, 3600)][int] $EverySeconds = 5
)
$ErrorActionPreference = 'Stop'
$cores = [Environment]::ProcessorCount

function Get-LoadProcess {
    # The PowerShell processes whose command line names one of the load's scripts.
    try {
        @(Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe' OR Name = 'powershell.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -match 'Invoke-AuditSearch(Load|Pipeline)|Start-AuditSearch' -and $_.ProcessId -ne $PID })
    } catch { @() }
}
function Get-LoadCpuSecond {
    param($Processes)
    $sum = 0.0
    foreach ($p in $Processes) { $sum += ([double] $p.KernelModeTime + [double] $p.UserModeTime) / 1e7 }
    return $sum
}

$counters = '\Processor(_Total)\% Processor Time', '\Memory\Available MBytes', '\PhysicalDisk(_Total)\Current Disk Queue Length',
            '\Network Interface(*)\Bytes Received/sec', '\Network Interface(*)\Bytes Sent/sec'
$rows = New-Object System.Collections.Generic.List[object]
$before = Get-LoadProcess; $beforeCpu = Get-LoadCpuSecond $before; $beforeAt = Get-Date

for ($i = 1; $i -le $Samples; $i++) {
    # Get-Counter itself waits for the interval while it measures.
    $c = (Get-Counter -Counter $counters -SampleInterval $EverySeconds -MaxSamples 1 -ErrorAction SilentlyContinue).CounterSamples
    $now = Get-LoadProcess; $nowCpu = Get-LoadCpuSecond $now; $nowAt = Get-Date
    $seconds = [math]::Max(0.001, ($nowAt - $beforeAt).TotalSeconds)
    $loadCpu = if ($now.Count -gt 0 -and $nowCpu -ge $beforeCpu) { 100.0 * ($nowCpu - $beforeCpu) / $seconds / $cores } else { 0.0 }
    $row = [pscustomobject] @{
        Sample         = "$i"
        At             = $nowAt.ToString('HH:mm:ss')
        CpuPercent     = [math]::Round(($c | Where-Object Path -like '*% processor time' | Measure-Object CookedValue -Sum).Sum, 1)
        FreeMemoryGB   = [math]::Round(($c | Where-Object Path -like '*available mbytes' | Measure-Object CookedValue -Sum).Sum / 1024, 2)
        DiskQueue      = [math]::Round(($c | Where-Object Path -like '*current disk queue length' | Measure-Object CookedValue -Sum).Sum, 1)
        ReceivedMbps   = [math]::Round(($c | Where-Object Path -like '*bytes received/sec' | Measure-Object CookedValue -Sum).Sum * 8 / 1e6, 2)
        SentMbps       = [math]::Round(($c | Where-Object Path -like '*bytes sent/sec' | Measure-Object CookedValue -Sum).Sum * 8 / 1e6, 2)
        LoadProcesses  = $now.Count
        LoadCpuPercent = [math]::Round($loadCpu, 1)
        LoadMemoryGB   = [math]::Round((($now | Measure-Object WorkingSetSize -Sum).Sum) / 1GB, 2)
    }
    $rows.Add($row); $row
    $beforeCpu = $nowCpu; $beforeAt = $nowAt
}

[pscustomobject] @{
    Sample         = 'average'
    At             = ''
    CpuPercent     = [math]::Round(($rows | Measure-Object CpuPercent -Average).Average, 1)
    FreeMemoryGB   = [math]::Round(($rows | Measure-Object FreeMemoryGB -Average).Average, 2)
    DiskQueue      = [math]::Round(($rows | Measure-Object DiskQueue -Average).Average, 1)
    ReceivedMbps   = [math]::Round(($rows | Measure-Object ReceivedMbps -Average).Average, 2)
    SentMbps       = [math]::Round(($rows | Measure-Object SentMbps -Average).Average, 2)
    LoadProcesses  = ($rows | Measure-Object LoadProcesses -Maximum).Maximum
    LoadCpuPercent = [math]::Round(($rows | Measure-Object LoadCpuPercent -Average).Average, 1)
    LoadMemoryGB   = [math]::Round(($rows | Measure-Object LoadMemoryGB -Average).Average, 2)
}

Write-Host ''
Write-Host ("Server: {0} core(s), {1:N1} GB of memory." -f $cores, ((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB))
Get-CimInstance Win32_LogicalDisk -Filter 'DriveType = 3' | ForEach-Object {
    Write-Host ("Disk {0} {1:N1} GB free of {2:N1} GB." -f $_.DeviceID, ($_.FreeSpace / 1GB), ($_.Size / 1GB))
}
