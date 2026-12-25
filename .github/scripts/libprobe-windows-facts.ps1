<#
What Windows itself says of this machine, as one JSON file: memory, processors,
disks, volumes, network interfaces, processes and services.

  powershell -NoProfile -ExecutionPolicy Bypass -File libprobe-windows-facts.ps1 -Out <file>

For Windows PowerShell 5.1, which every Windows has. It changes nothing. Run it once
before and once after a program that reads the same figures: what moves must lie
between the two. A question that Windows does not answer is an entry of `not_asked`
and a line NOT ASKED, never a silent gap; the exit code is then 3, and the rest is there.

Sizes are in bytes, times in units of 100 ns, as Windows counts them. The file has the
addresses of the interfaces, to be compared; nothing here prints one.
#>
param([Parameter(Mandatory = $true)][string]$Out)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$invariant = [Globalization.CultureInfo]::InvariantCulture
[Threading.Thread]::CurrentThread.CurrentCulture = $invariant
# A relative path is relative to where PowerShell was started, not to .NET's directory.
$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)

$facts = [ordered]@{ facts = 'windows'; version = 1 }
$not_asked = New-Object System.Collections.ArrayList

function Get-Unix([datetime]$When) {
    [math]::Round(($When.ToUniversalTime() - [datetime]'1970-01-01').TotalSeconds, 3)
}
# One section. What it throws is kept: the sections after it are asked all the same.
# A list is built again by @( ), or a list of one would be written without its brackets.
function Add-Section([string]$Name, [scriptblock]$Ask, [switch]$List) {
    try { if ($List) { $facts[$Name] = @(& $Ask) } else { $facts[$Name] = & $Ask } }
    catch {
        $why = "$($_.Exception.Message)".Split("`n")[0].Trim()
        $facts[$Name] = $null
        [void]$not_asked.Add([ordered]@{ what = $Name; why = $why })
        "NOT ASKED: ${Name}: $why"
    }
}

$facts['began_at'] = Get-Unix (Get-Date)

Add-Section 'system' {
    $os = Get-CimInstance Win32_OperatingSystem
    [ordered]@{
        version        = $os.Version
        boot_time_unix = Get-Unix $os.LastBootUpTime
        process_count  = [int64]$os.NumberOfProcesses
    }
}

Add-Section 'memory' {
    $os = Get-CimInstance Win32_OperatingSystem
    $perf = Get-CimInstance Win32_PerfRawData_PerfOS_Memory
    $files = @(Get-CimInstance Win32_PageFileUsage)
    [ordered]@{
        total_bytes        = [int64]$os.TotalVisibleMemorySize * 1024
        available_bytes    = [int64]$perf.AvailableBytes
        committed_bytes    = [int64]$perf.CommittedBytes
        commit_limit_bytes = [int64]$perf.CommitLimit
        page_files         = @($files | ForEach-Object {
                [ordered]@{
                    name        = $_.Name
                    total_bytes = [int64]$_.AllocatedBaseSize * 1MB
                    used_bytes  = [int64]$_.CurrentUsage * 1MB
                }
            })
    }
}

Add-Section 'processors' {
    $sockets = @(Get-CimInstance Win32_Processor)
    [ordered]@{
        name     = "$($sockets[0].Name)".Trim()
        packages = $sockets.Count
        cores    = [int64]($sockets | Measure-Object NumberOfCores -Sum).Sum
        logical  = [int64]($sockets | Measure-Object NumberOfLogicalProcessors -Sum).Sum
        # The privileged time holds the interrupt and the DPC time.
        times    = @(Get-CimInstance Win32_PerfRawData_PerfOS_Processor | Where-Object Name -ne '_Total' | ForEach-Object {
                [ordered]@{
                    cpu        = [int64]$_.Name
                    user       = [int64]$_.PercentUserTime
                    privileged = [int64]$_.PercentPrivilegedTime
                    interrupt  = [int64]$_.PercentInterruptTime
                    dpc        = [int64]$_.PercentDPCTime
                    idle       = [int64]$_.PercentIdleTime
                }
            })
    }
}

Add-Section 'disks' -List {
    # Get-Counter, because WMI cuts these byte counts to 32 bits on some machines.
    $io = @{}
    $paths = 'Disk Read Bytes/sec', 'Disk Write Bytes/sec', 'Disk Reads/sec', 'Disk Writes/sec' | ForEach-Object { "\PhysicalDisk(*)\$_" }
    foreach ($sample in (Get-Counter -Counter $paths).CounterSamples) {
        # An instance is "0 c: d:", the number of the disk and its letters.
        $number = "$($sample.InstanceName)".Split(' ')[0]
        if ($number -match '^\d+$') { $io["$number " + "$($sample.Path)".Split('\')[-1].ToLower()] = [int64]$sample.RawValue }
    }
    Get-CimInstance Win32_DiskDrive | Sort-Object Index | ForEach-Object {
        [ordered]@{
            number               = [int64]$_.Index
            # Whole cylinders: up to one below the size of the disk.
            size_bytes           = [int64]$_.Size
            cylinder_bytes       = [int64]$_.TracksPerCylinder * $_.SectorsPerTrack * $_.BytesPerSector
            bytes_per_sector     = [int64]$_.BytesPerSector
            read_bytes           = $io["$($_.Index) disk read bytes/sec"]
            write_bytes          = $io["$($_.Index) disk write bytes/sec"]
            reads                = $io["$($_.Index) disk reads/sec"]
            writes               = $io["$($_.Index) disk writes/sec"]
        }
    }
}

Add-Section 'volumes' -List {
    Get-CimInstance Win32_Volume -Filter 'DriveType=3' | Where-Object { $_.Capacity } | ForEach-Object {
        [ordered]@{
            name        = $_.Name
            has_letter  = [bool]$_.DriveLetter
            file_system = $_.FileSystem
            size_bytes  = [int64]$_.Capacity
            free_bytes  = [int64]$_.FreeSpace
        }
    }
}

Add-Section 'interfaces' -List {
    $counts = @{}
    foreach ($row in @(Get-NetAdapterStatistics -IncludeHidden -ErrorAction SilentlyContinue)) { $counts[$row.Name] = $row }
    $addresses = @(Get-NetIPAddress)
    Get-NetAdapter -IncludeHidden | ForEach-Object {
        $name = $_.Name
        $index = $_.ifIndex
        $row = $counts[$name]
        [ordered]@{
            name           = $name
            status         = "$($_.Status)"
            hidden         = [bool]$_.Hidden
            mtu            = [int64]$_.MtuSize
            speed_bps      = if ($null -eq $_.TransmitLinkSpeed) { $null } else { [uint64]$_.TransmitLinkSpeed }
            mac_address    = "$($_.MacAddress)"
            # Without the scope: it repeats the interface.
            ipv4_addresses = @($addresses | Where-Object { $_.InterfaceIndex -eq $index -and "$($_.AddressFamily)" -eq 'IPv4' } | ForEach-Object { $_.IPAddress })
            ipv6_addresses = @($addresses | Where-Object { $_.InterfaceIndex -eq $index -and "$($_.AddressFamily)" -eq 'IPv6' } | ForEach-Object { "$($_.IPAddress)".Split('%')[0] })
            received_bytes = if ($row) { [uint64]$row.ReceivedBytes } else { $null }
            sent_bytes     = if ($row) { [uint64]$row.SentBytes } else { $null }
        }
    }
}

Add-Section 'processes' -List {
    Get-CimInstance Win32_Process | ForEach-Object {
        [ordered]@{
            pid               = [int64]$_.ProcessId
            parent            = [int64]$_.ParentProcessId
            name              = $_.Name
            started_unix      = if ($_.CreationDate) { Get-Unix $_.CreationDate } else { $null }
            threads           = [int64]$_.ThreadCount
            handles           = [int64]$_.HandleCount
            working_set_bytes = [int64]$_.WorkingSetSize
            private_bytes     = [int64]$_.PrivatePageCount
            user              = [int64]$_.UserModeTime
            kernel            = [int64]$_.KernelModeTime
        }
    }
}

Add-Section 'services' -List {
    Get-CimInstance Win32_Service | ForEach-Object {
        [ordered]@{ name = $_.Name; state = $_.State; start_mode = $_.StartMode; pid = [int64]$_.ProcessId }
    }
}

$facts['ended_at'] = Get-Unix (Get-Date)
$facts['not_asked'] = @($not_asked.ToArray())
# Without a byte order mark, which a JSON reader may refuse.
[IO.File]::WriteAllText($Out, (ConvertTo-Json -InputObject $facts -Depth 6 -Compress), (New-Object Text.UTF8Encoding $false))
if ($not_asked.Count) { exit 3 }
exit 0
