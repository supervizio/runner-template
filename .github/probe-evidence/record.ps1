# record.sh's twin for Windows: what the agent's probe says, and what Windows
# itself says just before and just after. Same files, same section format; see
# CLAUDE.md beside this file.
#
# usage: pwsh -NoProfile -File record.ps1 -Bin <exe> -Out <directory> -Leg <leg>
#
# Nothing is installed. Exits 0 whatever happens to a command: recording is
# advisory. Never add a command that prints an environment.
param(
  [Parameter(Mandatory)][string]$Bin,
  [Parameter(Mandatory)][string]$Out,
  [Parameter(Mandatory)][string]$Leg
)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$InvariantCulture = [Globalization.CultureInfo]::InvariantCulture
[Threading.Thread]::CurrentThread.CurrentCulture = $InvariantCulture

$Bin = (Resolve-Path $Bin).Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$Out = (Resolve-Path $Out).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("probe-evidence-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

# Start-Process and & only run a program directly when its name says .exe.
if ([IO.Path]::GetExtension($Bin) -ne '.exe') {
  Copy-Item $Bin (Join-Path $tmp 'supervizio.exe')
  $Bin = Join-Path $tmp 'supervizio.exe'
}

# Every command has a limit, and the whole recording has one.
$cmdLimit = 15; $agentLimit = 30
$began = Get-Date
$deadline = $began.AddSeconds(120)

# --- Redaction: the same shapes as record.sh ---------------------------------
function Protect-Text([string]$Text) {
  $Text = $Text -creplace 'gh[a-z]_[A-Za-z0-9_.-]{16,}', '[redacted]'
  $Text = $Text -creplace 'github_pat_[A-Za-z0-9_]{16,}', '[redacted]'
  $Text = $Text -creplace 'eyJ[A-Za-z0-9_+/=.-]{16,}', '[redacted]'
  $Text = $Text -replace '(bearer) [A-Za-z0-9_+/=.-]{8,}', '$1 [redacted]'
  $Text -replace '(--?[a-z-]*(token|secret|password|jitconfig)[= ])[^ "\r\n]{8,}', '$1[redacted]'
}
function Publish-Text([string]$Name, [string]$Text) {
  [IO.File]::WriteAllText((Join-Path $Out $Name), ((Protect-Text $Text) -replace "`r`n", "`n"))
}
function Publish-File([string]$Name) {
  $p = Join-Path $tmp $Name
  if ((Test-Path $p) -and (Get-Item $p).Length -gt 0) { Publish-Text $Name ([IO.File]::ReadAllText($p)) }
}

$meta = [Text.StringBuilder]::new()
function Add-Note([string]$Key, $Value) {
  [void]$meta.Append("${Key}: $Value`n")
  Publish-Text 'meta.txt' $meta.ToString()
}
function Get-Epoch { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
function Get-Utc { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }

# --- Sections ----------------------------------------------------------------
# A command runs in one reused runspace, so that its modules load once; one that
# outlives its limit is abandoned with its runspace. Objects are printed as
# lists of every property; an error is printed and makes the exit code 1.
$runner = @'
param($command)
$ErrorActionPreference = 'Continue'; $ProgressPreference = 'SilentlyContinue'
$global:LASTEXITCODE = 0
$failed = 0
$text = & ([scriptblock]::Create($command)) 2>&1 | ForEach-Object {
  if ($_ -is [Management.Automation.ErrorRecord]) {
    if ($_.FullyQualifiedErrorId -notlike 'NativeCommandError*') { $failed = 1; "error: $_" } else { "$_" }
  } elseif ($_ -is [string] -or $_ -is [ValueType]) { "$_" }
  else { ($_ | Select-Object * -ExcludeProperty Cim*, PSComputerName | Format-List | Out-String -Width 8000).Trim(); '' }
} | Out-String -Width 8000
if (-not $failed) { $failed = $global:LASTEXITCODE }
[pscustomobject]@{ Text = $text; Code = $failed }
'@
$script:space = $null
function Open-Space {
  $script:space = [runspacefactory]::CreateRunspace([initialsessionstate]::CreateDefault2())
  $script:space.Open()
}
Open-Space

function Get-Section([string]$Name, [string]$Command, [int]$Limit = $cmdLimit) {
  $head = "### $Name | $Command`n"
  $left = [int]($deadline - (Get-Date)).TotalSeconds
  if ($left -lt $Limit) { $Limit = $left }
  if ($Limit -le 0) { return "$head(not run: the time allowed for the recording is spent)`n### exit 124`n" }
  $ps = [powershell]::Create()
  $ps.Runspace = $script:space
  [void]$ps.AddScript($runner).AddArgument($Command)
  $handle = $ps.BeginInvoke()
  if (-not $handle.AsyncWaitHandle.WaitOne($Limit * 1000)) {
    [void]$ps.BeginStop($null, $null)
    Open-Space
    return "$head(killed after $Limit s)`n### exit 137`n"
  }
  try { $r = $ps.EndInvoke($handle)[-1]; $text = "$($r.Text)".Trim(); $code = $r.Code }
  catch { $text = "error: $($_.Exception.Message)"; $code = 1 }
  $ps.Dispose()
  if (-not $text) { $text = '(no output)' }
  if ($text.Length -gt 400000) { $text = $text.Substring(0, 400000) + "`n(cut at 400000 bytes)" }
  "$head$text`n### exit $code`n"
}

# `=` marks what cannot change between two readings: truth.before.txt only.
$sections = [ordered]@{
  '=os.release'                = 'Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber, OSArchitecture, ProductType, InstallDate, Locale, CSName'
  '=cpu.info'                  = 'Get-CimInstance Win32_Processor'
  '=cpu.count'                 = '[Environment]::ProcessorCount; Get-CimInstance Win32_ComputerSystem | Select-Object NumberOfProcessors, NumberOfLogicalProcessors, SystemType'
  'cpu.times'                  = 'Get-CimInstance Win32_PerfRawData_PerfOS_Processor'
  'cpu.frequency'              = 'Get-CimInstance Win32_PerfRawData_Counters_ProcessorInformation | Select-Object Name, ProcessorFrequency, PercentofMaximumFrequency, PercentProcessorPerformance, PercentProcessorUtility, ParkingStatus, PerformanceLimitFlags, Timestamp_Sys100NS'
  'load'                       = 'Get-CimInstance Win32_PerfRawData_PerfOS_System'
  'uptime'                     = '[Environment]::TickCount64; Get-CimInstance Win32_OperatingSystem | Select-Object LastBootUpTime, LocalDateTime'
  'memory.system'              = 'Get-CimInstance Win32_OperatingSystem | Select-Object TotalVisibleMemorySize, FreePhysicalMemory, TotalVirtualMemorySize, FreeVirtualMemory, SizeStoredInPagingFiles, FreeSpaceInPagingFiles'
  'memory.counters'            = 'Get-CimInstance Win32_PerfRawData_PerfOS_Memory'
  '=memory.physical'           = 'Get-CimInstance Win32_ComputerSystem | Select-Object TotalPhysicalMemory; Get-CimInstance Win32_PhysicalMemory | Select-Object Capacity, Speed, DeviceLocator'
  'swap'                       = 'Get-CimInstance Win32_PageFileUsage; Get-CimInstance Win32_PerfRawData_PerfOS_PagingFile'
  'filesystems.volumes'        = 'Get-CimInstance Win32_Volume | Select-Object Name, DeviceID, DriveLetter, Label, FileSystem, DriveType, BlockSize, Capacity, FreeSpace'
  'filesystems.logical'        = 'Get-CimInstance Win32_LogicalDisk | Select-Object DeviceID, DriveType, FileSystem, Size, FreeSpace, VolumeName'
  'filesystems.ntfs'           = 'fsutil fsinfo ntfsinfo C:'
  'disk.io.physical'           = 'Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk'
  'disk.io.logical'            = 'Get-CimInstance Win32_PerfRawData_PerfDisk_LogicalDisk'
  '=disk.devices'              = 'Get-CimInstance Win32_DiskDrive | Select-Object DeviceID, Model, InterfaceType, MediaType, Size, BytesPerSector, Partitions, Status; Get-CimInstance Win32_DiskPartition | Select-Object Name, Type, Size, StartingOffset'
  'network.adapters'           = 'Get-NetAdapter -IncludeHidden | Select-Object Name, InterfaceDescription, ifIndex, Status, AdminStatus, MacAddress, MtuSize, TransmitLinkSpeed, ReceiveLinkSpeed, FullDuplex, Virtual, Hidden'
  'network.addresses'          = 'Get-NetIPAddress | Select-Object IPAddress, InterfaceIndex, InterfaceAlias, AddressFamily, PrefixLength, AddressState'
  'network.interfaces'         = 'Get-NetIPInterface | Select-Object InterfaceAlias, ifIndex, AddressFamily, NlMtu, ConnectionState, Forwarding, Dhcp, InterfaceMetric, CurrentHopLimit'
  'network.counters'           = 'Get-NetAdapterStatistics -IncludeHidden | Select-Object Name, ReceivedBytes, ReceivedUnicastPackets, ReceivedMulticastPackets, ReceivedBroadcastPackets, ReceivedDiscardedPackets, ReceivedPacketErrors, SentBytes, SentUnicastPackets, SentMulticastPackets, SentBroadcastPackets, OutboundDiscardedPackets, OutboundPacketErrors'
  'network.counters.raw'       = 'Get-CimInstance Win32_PerfRawData_Tcpip_NetworkInterface'
  'network.counters.ethernet'  = 'netstat -e'
  'network.protocols'          = 'netstat -s'
  'network.protocols.raw'      = 'Get-CimInstance Win32_PerfRawData_Tcpip_TCPv4; Get-CimInstance Win32_PerfRawData_Tcpip_TCPv6; Get-CimInstance Win32_PerfRawData_Tcpip_UDPv4; Get-CimInstance Win32_PerfRawData_Tcpip_UDPv6; Get-CimInstance Win32_PerfRawData_Tcpip_IPv4; Get-CimInstance Win32_PerfRawData_Tcpip_IPv6; Get-CimInstance Win32_PerfRawData_Tcpip_ICMP; Get-CimInstance Win32_PerfRawData_Tcpip_ICMPv6'
  'network.socket.owners'      = 'netstat -a -n -o'
  'network.routes'             = 'route print'
  'network.neighbours'         = 'arp -a; Get-NetNeighbor | ForEach-Object { "$($_.ifIndex) $($_.IPAddress) $($_.LinkLayerAddress) $($_.State)" }'
  'process.list'               = 'Get-CimInstance Win32_Process | ForEach-Object { "$($_.ProcessId) parent=$($_.ParentProcessId) session=$($_.SessionId) priority=$($_.Priority) threads=$($_.ThreadCount) handles=$($_.HandleCount) kernel100ns=$($_.KernelModeTime) user100ns=$($_.UserModeTime) ws=$($_.WorkingSetSize) private=$($_.PrivatePageCount) virtual=$($_.VirtualSize) faults=$($_.PageFaults) readbytes=$($_.ReadTransferCount) writebytes=$($_.WriteTransferCount) readops=$($_.ReadOperationCount) writeops=$($_.WriteOperationCount) started=$($_.CreationDate.ToUniversalTime().ToString(''o'')) name=$($_.Name) args=$($_.CommandLine)" }'
  'limits.objects'             = 'Get-CimInstance Win32_PerfRawData_PerfOS_Objects; Get-CimInstance Win32_OperatingSystem | Select-Object MaxNumberOfProcesses, MaxProcessMemorySize, NumberOfProcesses, NumberOfUsers'
  'limits.quota'               = 'fsutil quota query C:'
  'sensors'                    = 'Get-CimInstance -Namespace root/wmi MSAcpi_ThermalZoneTemperature; Get-CimInstance Win32_PerfRawData_Counters_ThermalZoneInformation'
  'sensors.fans'               = 'Get-CimInstance Win32_Fan'
  'power'                      = 'Get-CimInstance Win32_Battery; powercfg /getactivescheme'
  'users'                      = 'quser'
  'users.sessions'             = 'Get-CimInstance Win32_LogonSession | Select-Object LogonId, LogonType, StartTime, AuthenticationPackage'
  'clock.time'                 = '[DateTime]::UtcNow.ToString("o"); [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); Get-TimeZone | Select-Object Id, BaseUtcOffset, SupportsDaylightSavingTime'
  'clock.sync'                 = 'w32tm /query /status /verbose; w32tm /query /source'
  '=virtualisation'            = 'Get-CimInstance Win32_ComputerSystem | Select-Object Manufacturer, Model, HypervisorPresent, DomainRole; Get-CimInstance Win32_BIOS | Select-Object Manufacturer, SMBIOSBIOSVersion, Version'
  '=pci'                       = 'Get-CimInstance Win32_PnPEntity -Filter "PNPDeviceID LIKE ''PCI%''" | ForEach-Object { "$($_.PNPDeviceID) $($_.Name) $($_.Status)" }'
  '=gpu'                       = 'Get-CimInstance Win32_VideoController | Select-Object Name, AdapterRAM, DriverVersion, Status'
  'services'                   = 'Get-CimInstance Win32_Service | ForEach-Object { "$($_.Name) $($_.State) $($_.StartMode) pid=$($_.ProcessId)" }'
}
function Get-Detail([int]$Id) {
  Get-Section 'process.detail' "Get-CimInstance Win32_Process -Filter 'ProcessId=$Id' | Select-Object * -ExcludeProperty CommandLine"
  Get-Section 'process.detail.times' "Get-Process -Id $Id | Select-Object Id, ProcessName, TotalProcessorTime, UserProcessorTime, PrivilegedProcessorTime, WorkingSet64, PeakWorkingSet64, PrivateMemorySize64, VirtualMemorySize64, PagedMemorySize64, HandleCount, StartTime, PriorityClass, ProcessorAffinity"
  Get-Section 'process.detail.counters' "Get-CimInstance Win32_PerfRawData_PerfProc_Process -Filter 'IDProcess=$Id'"
  Get-Section 'process.detail.threads' "Get-CimInstance Win32_Thread -Filter `"ProcessHandle='$Id'`" | ForEach-Object { `"`$(`$_.Handle) state=`$(`$_.ThreadState) wait=`$(`$_.ThreadWaitReason) kernelms=`$(`$_.KernelModeTime) userms=`$(`$_.UserModeTime)`" }"
}

# The process recorded in detail on both sides: the one with the most CPU time
# so far, System and Idle aside.
$detailId = (Get-Process | Where-Object { $_.Id -gt 4 -and $_.CPU } | Sort-Object CPU -Descending | Select-Object -First 1).Id

function Save-Truth([string]$When) {
  $sb = [Text.StringBuilder]::new()
  [void]$sb.Append("# Windows, $When the probe, from $(Get-Utc); detailed process: $detailId`n")
  foreach ($key in $sections.Keys) {
    if ($key.StartsWith('=') -and $When -ne 'before') { continue }
    [void]$sb.Append((Get-Section $key.TrimStart('=') $sections[$key]))
  }
  [void]$sb.Append((Get-Detail $detailId) -join '')
  [void]$sb.Append("# done at $(Get-Utc)`n")
  Publish-Text "truth.$When.txt" $sb.ToString()
}

function Start-Agent([string]$Name, [string[]]$Arguments) {
  $p = Start-Process -FilePath $Bin -ArgumentList $Arguments -PassThru -NoNewWindow `
    -RedirectStandardOutput (Join-Path $tmp "$Name.stdout") -RedirectStandardError (Join-Path $tmp "$Name.stderr")
  # Without this the exit code is lost: the handle must be open before the exit.
  $null = $p.Handle
  $p
}
function Move-Output([string]$Name, [string]$Document, [string]$Errors) {
  Copy-Item (Join-Path $tmp "$Name.stdout") (Join-Path $tmp $Document) -ErrorAction SilentlyContinue
  Publish-File $Document
  $e = Join-Path $tmp "$Name.stderr"
  Publish-Text $Errors $(if (Test-Path $e) { [IO.File]::ReadAllText($e) } else { '' })
}

function Save-Probe([int]$N) {
  Add-Note "probe.$N.start" (Get-Epoch)
  $p = Start-Agent "probe$N" @('--probe')
  $samples = ''
  $watch = [Diagnostics.Stopwatch]::StartNew()
  for ($i = 0; -not $p.WaitForExit(700); $i++) {
    if ($watch.Elapsed.TotalSeconds -gt $agentLimit) {
      $p.Kill($true); [void]$p.WaitForExit(5000)
      Add-Note "probe.$N.killed" "after ${agentLimit}s"
      break
    }
    if ($i -lt 5) { $samples += Get-Section "probe.process.$([int]$watch.Elapsed.TotalMilliseconds)ms" "Get-CimInstance Win32_Process -Filter 'ProcessId=$($p.Id)' | Select-Object * -ExcludeProperty CommandLine" }
  }
  Add-Note "probe.$N.end" (Get-Epoch)
  Add-Note "probe.$N.pid" $p.Id
  Add-Note "probe.$N.exit" $p.ExitCode
  Move-Output "probe$N" "probe.$N.json" "probe.$N.err"
  Publish-Text "probe.$N.process.txt" $samples
}

# runas /trustlevel: the one base command that drops privileges without a
# password. The account stays the same, its token is a basic user's.
function Save-UserProbe {
  $json = Join-Path $tmp 'probe.user.json'; $err = Join-Path $tmp 'probe.user.err'; $done = Join-Path $tmp 'user.done'
  $batch = Join-Path $tmp 'user.cmd'
  Set-Content -Encoding ascii $batch "@`"$Bin`" --probe > `"$json`" 2> `"$err`"`r`n@whoami /groups | findstr /c:`"Mandatory Label`" > `"$done.tmp`"`r`n@move /y `"$done.tmp`" `"$done`" > nul"
  $said = (cmd /c "runas /trustlevel:0x20000 `"cmd /c $batch`" 2>&1" | Out-String).Trim()
  for ($i = 0; $i -lt $agentLimit -and -not (Test-Path $done); $i++) { Start-Sleep 1 }
  Add-Note 'probe.user.method' 'runas /trustlevel:0x20000 (same account, basic user token)'
  if (Test-Path $done) {
    Add-Note 'probe.user.token' ((Get-Content -Raw $done) -replace '\s+', ' ').Trim()
    Publish-File 'probe.user.json'; Publish-File 'probe.user.err'
  } else { Add-Note 'probe.user' "not run: runas said '$said'" }
}

function Save-Inventory {
  $p = Start-Agent 'inventory' @('--inventory', 'all')
  if (-not $p.WaitForExit($agentLimit * 1000)) { $p.Kill($true); [void]$p.WaitForExit(5000) }
  Add-Note 'inventory.exit' $p.ExitCode
  Move-Output 'inventory' 'inventory.json' 'inventory.err'
}

function Save-Daemon {
  # sleep(1) is not in Windows, and timeout.exe refuses a redirected stdin.
  $service = "$env:SystemRoot\System32\PING.EXE" -replace '\\', '/'
  $logs = (Join-Path $tmp 'logs') -replace '\\', '/'
  New-Item -ItemType Directory -Force -Path $logs | Out-Null
  $config = Join-Path $tmp 'daemon.yaml'
  @"
version: "1"
logging:
  base_dir: $logs
  defaults:
    timestamp_format: iso8601
    rotation:
      max_size: "10MB"
      max_files: 2
services:
  - name: app
    command: $service
    args:
      - "-n"
      - "600"
      - "127.0.0.1"
    restart:
      policy: always
      delay: 1s
      max_retries: 3
"@ | Set-Content -Encoding utf8NoBOM $config
  $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  $listener.Start(); $port = $listener.LocalEndpoint.Port; $listener.Stop()
  $pings = @(Get-Process PING -ErrorAction SilentlyContinue).Id
  $p = Start-Agent 'daemon' @('--config', "`"$config`"", '--http', "127.0.0.1:$port")
  $t = "# Windows, the agent as a daemon, one service ($service -n 600 127.0.0.1)`n"
  $t += "### daemon.start | $Bin --config daemon.yaml --http 127.0.0.1:$port`n"
  $gone = $p.WaitForExit(10000)
  $t += $(if ($gone) { "exited with $($p.ExitCode) within 10 s" } else { 'running after 10 s' }) + "`n### exit 0`n"
  foreach ($path in '/health', '/probe', '/metrics') {
    $t += Get-Section "http$path" "curl.exe -sS -i --max-time 15 http://127.0.0.1:$port$path" 20
  }
  $t += (Get-Detail $p.Id) -join ''
  $t += "### daemon.stop | taskkill /PID $($p.Id), then TerminateProcess`n"
  if ($p.HasExited) { $t += "already gone, exit $($p.ExitCode)`n" } else {
    # A console program has no window to close: Windows offers no equivalent of
    # SIGTERM from outside its console, so a refusal here is expected.
    $t += (cmd /c "taskkill /PID $($p.Id) 2>&1" | Out-String).Trim() + "`n"
    if ($p.WaitForExit(5000)) { $t += "stopped: yes, exit $($p.ExitCode)`n" }
    else { $p.Kill(); [void]$p.WaitForExit(5000); $t += "stopped: no, killed after 5 s`n" }
  }
  $left = @(Get-Process PING -ErrorAction SilentlyContinue | Where-Object { $_.Id -notin $pings })
  $t += "service processes left: $(if ($left) { $left.Id -join ' ' } else { 'none' })`n### exit 0`n"
  $left | Stop-Process -Force -ErrorAction SilentlyContinue
  foreach ($stream in 'stdout', 'stderr') {
    $f = Join-Path $tmp "daemon.$stream"
    $t += "### daemon.$stream | (what the daemon printed)`n$(if (Test-Path $f) { [IO.File]::ReadAllText($f) })`n### exit 0`n"
  }
  Publish-Text 'daemon.txt' $t
}

# --- The recording -----------------------------------------------------------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
Add-Note 'leg' $Leg
Add-Note 'system' 'Windows'
Add-Note 'uname' "$([Environment]::OSVersion.VersionString) $([Runtime.InteropServices.RuntimeInformation]::OSArchitecture)"
Add-Note 'date_utc' (Get-Utc)
Add-Note 'uid' $identity.User.Value
Add-Note 'user' "administrator=$([Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"
Add-Note 'version' (& $Bin --version 2>&1 | Select-Object -First 1)

# One step's failure must not cost the others.
foreach ($step in { Save-Truth before }, { Save-Probe 1 }, { Save-Truth after }, { Start-Sleep 5; Save-Probe 2 }, { Save-UserProbe }, { Save-Inventory }, { Save-Daemon }) {
  try { & $step } catch { Add-Note 'recorder.error' "$step : $($_.Exception.Message)" }
}
$seconds = [int]((Get-Date) - $began).TotalSeconds
Add-Note 'seconds' $seconds
Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Write-Host "probe evidence for $Leg, recorded in $seconds s:"
Get-ChildItem $Out | ForEach-Object { Write-Host ("{0,9} {1}" -f $_.Length, $_.Name) }
exit 0
