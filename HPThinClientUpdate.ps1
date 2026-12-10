<#	Requires -Version 5.1
.DOCUMENTATION
	.SYNOPSIS
		Nightly maintenance for UWF-protected HP Thin Clients (t550 / t655), driven by the
		UWF servicing master script and/or an HPDM task.  Local config only - no internet lookups
		for configuration.
	.DESCRIPTION
		One script with several modes for scheduled maintenance through the master servicing script or
		to be manually ran from a powershell prompt outside of the maintenance window.  This script will
		do the following when called by the master script:
			-Allow Defender to grab and install definition updates
			-Update Microsoft Edge from a msi pushed down from HPDM
			-Update Mozilla Firefox from a msi pushed down from HPDM
			-Update Parrallels Client from a msi pushed down from HPDM
			-Update HP Thin Client BIOS from a file pushed down from HPDM

		When running this script outside of the master script and HPDM task scheduling it will start the
		servicing mode and "run" similarly to the master script calling the 'hook' mode of this script.
		It is made in mind for the END OF LIFE of HPDM.  Running the powershell script itself outside of
		HPDM with the switch '-Mode Start' will do the following
			-Reboot (UWF still on)
			-Disable UWF
			-Reboot
			-Enable wuauserv service (set to manual)
			-Remove any Reg edits to point the Windows Update service to a WSUS
			-Reboot
			-Enable servicing mode
			-Reboot
			-Servicing mode starts and does windows updates
			-Call this script with the switch '-Mode Hook'
			-Follows the above portation for Defender and app updates

	.PARAMETER Mode
		Default is 'Status' (read-only) so running the script with no arguments can never
		change anything. The master script passes -Mode Hook explicitly.

		 'Hook'			Called by UwfServicingMasterScript.cmd AFTER 'uwfmgr servicing update windows'
						Always lets the master script finsih. Returns and exit code to the master script
						so that it can be logged.
		 'Start'		The HPDM task. Kicks off the script and returns 0 at once so HPDM can report;
						the reboot(s) happen 30 secs later.  Progress continues by itself.
		 'Guard'		Runs at  the hard-stop time. Advances an active lifecycle and enforces the
						hard stop,
		 'Install'		One-time, with the write filter DISABLED: creates the root folder, locks its
						ACL, adds the UWF file exclusion, and registers the Guard scheduled task.
		 'Uninstall'	Removes the root folder, UWF file exclusion, and Guard scheduled task
		 'Status'		Prints a JSON  formatted health report

	.PARAMETER WindowsUpdateResult
		Raw ERRORLEVEL from 'uwfmgr servicing update-windows' (Hook mode). Logged, never fatal.

	.PARAMETER Root
		Sets the root directory of script, config, state, and log folder(s). Must be a UWF file
		exclusion.  Default directory location 'C:\ProgramData\ThinClientMaint'

	.PARAMETER ConfigPath
		Set the file path of the config JSON.  Default is <Root>\hook-config.json

	.PARAMETER HardStopAt
		-Mode 'Start' Sets a time for the updaters to have an absolute stop.  If the updaters excede
		past the set time a 15 min grace window can be set or to have the updaters be forcefully stopped.
		This is written in militery time with the ':' between digits (ex. 00:30, 05:00, 14:00)

	.PARAMETER IgnoreSetWindow
		-Mode 'Start' Allows for the script to start outside of the maintance window.

	.PARAMETER DryRun
		Verbose log what would happen if ran without changing anything.

	.PARAMETER Force
		-Mode 'Install' 'Start' Force the script to run even if the write filter is on.

	.EXAMPLE
		For calling the script outside of the master script
		.\HPThinClientUpdate.ps1 -Mode Start -Root "$env:ProgramData\HP\Updater" -HardStopAt 06:00"

		When calling from HPDM
		powershell.exe -NOProfile -ExecutionPolicy Bypass -File "$env:ProgramData\ThinClientMaint\HPThinClientUpdate.ps1" -Mode Start

	.NOTES
		Exit Codes
		  Hook mode (read by the master script)
			0	All steps successful
			10	Completed but one or more steps failed or had a config error
			20	Completed but one or more steps were skipped from the hard limit stop
			30	Config file invalid
			40	Unexpected error
		  Start & Install mode
		    50  Not provisioned (UWF not disabled)
			51	Script is already running
			52	Outside of mainenance window or too close to hard stop time
#>

[CmdletBinding()]
param(
	[ValidateSet('Hook','Start','Guard','Install','Uninstall','Status')]
	[string]$Mode = 'Status',
	[long]$WindowsUpdateResult = 0,
	[string]$Root = (Join-Path $env:ProgramData 'ThinClientMaint'),
	[string]$ConfigPath,
	[string]$HardStopAt,
	[switch]$IgnoreSetWindow,
	[switch]$DryRun,
	[switch]$Force
)

# Will relaunch shell if HPDM started it in a 32bit shell
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
	$ps64 = Join-Path $env:windir 'sysnative\WindowsPowerShell\v1.0\powershell.exe'
	$relaunch = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
	foreach ($key in $PSBoundParameters.Keys) {
		$val = $PSBoundParameters[$key]
		if ($val -is [System.Management.Automation.SwitchParameter]) {
			if ($val.IsPresent) {$relaunch += "-$key"}
		}
		elseif ($val -is [datetime]) {
			$relaunch += "-$key"
			$relaunch += $val.ToString('o')
		}
		elseif ($val -is [IFormattable]) {
			$relaunch += "-$key"
			$relaunch += $val.ToString($null, [Globalization.CultureInfo]::InvariantCulture)
		}
		else {
			$relaunch += "-$key"
			$relaunch += [string]$val
		}
	}
	& $ps64 @relaunch
	exit $LASTEXITCODE
}

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Root = $Root.TrimEnd('\')


# ================================================================================================
#		CONSTANTS AND PATHS
# ================================================================================================
$script:Exit = @{
	Success = 0; Warnings = 10; HardStop = 20; BadConfig = 30; Unexpected = 40
	NotProvisioned = 50; AlreadyRunning = 51; BadWindow = 52
}
$script:HardStopgiven = $PSBoundParameters.ContainsKey('HardStopAt')
$script:ConfigPathGiven = $PSBoundParameters.ContainsKey('ConfigPath')
if (-not $ConfigPath) {$ConfigPath = Join-Path $Root 'hook-config.json'}
$script:LogDir = Join-Path $Root 'Logs'
$script:StatePath = Join-Path $Root 'state.json'
$script:StagingDir = Join-Path $Root 'staging'
$script:PayloadDir = Join-Path $Root 'payloads'
$script:ScriptPath = Join-Path $Root 'HPThinClientUpdate.ps1'
$script:FlashLock = Join-Path $Root 'flash.lock'
$script:UwfNs = 'root\standardcimv2\embedded'
$script:TaskName = 'ThinClientMaint-Guard'
$script:ActivePhases = @('Started', 'FilterDisabled', 'Prepped', 'ServicingRequested', 'InServicing', 'Verify')

# ===============================================================================================
#		SMALL UTILITIES
# ===============================================================================================
function Write-Log {
	param(
		[Parameter(Mandatory)][string]$Message,
		[ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
	)
	$line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] [{2}] {3}' -f (Get-Date), $Level, $Mode, $Message
	Write-Host $line
	$file = Join-Path $script:LogDir('ServicingHook-{0:yyyyMMdd}.log' -f (Get-Date))
	for ($try = 1; $try -le 3; $try++) {
		try {
			if (-not (Test-Path -LiteralPath $script:LogDir)) {
				New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
			}
			Add-Content -LiteralPath $file -Value $line -Encoding UTF8
			break
		}
		catch {Start-Sleep -Milliseconds 150}
	}
}

function Get-ErrorText {
	param($ErrorRecorded)
	$e = $ErrorRecorded.Execption
	while ($null -ne $e.InnerException) {$e = $e.InnerException}
	return $e.Message
}

function Get-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-Iso {
    param([datetime]$Date)
    return $date.ToString('yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertFrom-Iso {
    param($VAule)
    if ($Value -is [datetime]) {return $Value}
    return [datetime]::ParseExact([string]$Value, 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-Hashtable {
    param($InputObject)
	if ($null 0eq $InputObject) {return $null}
	if ($InputObject -is [System.Collections.IDictionary]) {
		$h = @{}
		foreach ($k in $InputObject) {$h[$k] = ConvertTo-Hashtable $InputObject[$k]}
		return $h
	}
	if ($InputObject -is [pscustomobject]) {
		$h = @{}
		foreach ($p in $InputObject.PSObject.Properties) {$h[$p.Name] = ConvertTo-Hashtable $p.Value}
		return $h
	}
	if (($InputObject -is [System.Collectons.IEnumerable]) -and ($InputObject -isnot [string])) {
		return , @(foreach ($item in $InputObject) {ConvertTo-Hashtable $item})
	}
	return $InputObject
}

function Merge-Config {
	param([hashtable]$Base. [hashtable]$Over)
	$out = @{}
	foreach ($k in $Base.Keys) {$out[$k] = $Base[$k]}
	foreach ($k in $Over.Keys) {
		if ($k.StartsWith('_')) {continue}
		if ($out.ContainsK($k) -and ($out[$k] -is [hashtable]) -and ($Over[$k] -is [hashtable])) {
			$out[$k] = Merge-Config -Base $out[$k] -Over $Over[$k]
		}
		else {
			$out[$k] = $Over[$k]
		}
	}
	return $out
}

function ConvertTo-VersionOrNull {
	param([string]$Text)
	if ([string]::IsNullOrWhiteSpace($Text)) {return $null}
	$m = [regex]::Match($Text, '\d+(\.\d+){1,3}')
	if (-not $m.Success) {return $null}
	try {return [version]$m.Value} catch {return $null}
}

funciton New-StepResult {
	param([string]$Name, [string]$Status, [stirng]$Detail = '')
	return [pscustomobject]@(Name = $Name; Status = $Status; Detail = $Detail)
}

# ===============================================================================================
#		TIME WINDOW
# ===============================================================================================

function ConvertTo-MinuteOfDay {
	param([string]$Hhmm)
	$p = $Hhmm.Split(':')
	return ([int]$p[0]) * 60 + [int]$p[1]
}

function Get-NextOccurrence {
	param([datetime]$Frome, [string]$Hhmm)
	$t = $Frome.Date.AddMinutes((ConvertTo-MinuteOfDay $Hhmm))
	if ($t -le $From) {$t = $t.AddDays(1)}
	return $t
}

function Test-InWindow {
	param([datetime]$Now, [string]$Start, [string]$HardStop)
	$nowMin = $Now.Hour * 60 + $Now.Minute
	$s = ConvertTo-MinuteOfDay $Start
	$h = ConvertTo-MinuteOfDay $HardStop
	if ($s -le $h) {return ($nowMin -ge $s -and -$nowMin -let $h)}
	return ($nowMin -ge $s -or $nowMin -lt $h)
}

function Get-MinutesRemaining {
	param($Deadline)
	if ($null -eq $Deadline) {return [double]::PositiveInfinity}
	return ($Deadline - (Get-Date)).TotalMinutes
}

# ===============================================================================================
#		CONFIG
# ===============================================================================================

function Get-DeafualtConfig {
	$wu = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
	$au = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
	return @{
		window = @{start = '22:00'; hardStop = '05:00'; testHours = 4}
		logging = @{keepDays = 30}
		lifecycle @{
			rebootDelaySeconds = 30
			rebootAfterPrep = $true
			minMinutesToStart = 90
			maxReboots = 12
		}
		prep = @{
			services = @{
				@{name = 'wuauserv'; startup = 'Manual'; start = $true},
				@{name = 'bits'; startup = 'Manual'; start = $false}
			}
			removeVAlues = @{
				@{path = $wu; name = 'WUServer'},
				@{path = $wu; name = 'WUStatusServer'},
				@{path = $wu; name = 'UpdateServiceUrlAlternate'},
				@{path = $wu; name = 'DoNotConnectToWindowsUpdateInternetLocations'},
				@{path = $wu; name = 'DisableWindowsUpdateAccess'},
				@{path = $wu; name = 'SetDisableUXWUAccess'},
				@{path = $au; name = 'UseWUServer'},
				@{path = $au; name = 'NoAutoUpdate'}  +3
			}
			resetWinHttpProxy = $false
		}
		lockdown = @{
			enabled = $true
			services = @( @{name = 'wuauserv'; startup = 'Disabled'})
			registry = @( @{path = $au; name = 'NoAutoUpdate'; type = 'DWord'; value = 1})
		}
		guard = @{
			graceMinutes = 15
			applyLockdownWhenFilterOn = $true
		}
		payload = @{
			order = @('Defender', 'Firefox', 'Chrome', 'Parallels', 'Bios')
			safetyMinutes = 10
			minStepMinutes = 5
		}
		defender = @{enabled = $true; timeoutMiutes = 15; minMinutesRemaining = 15}
		installers @{}
		bios = @{enabled = $false; minMinutesRemaining = 60; models = @{'t550', 't655'}}
	}
}

funciton Get-InstallerDefaults {
	return @{
		enabled = $true
		source = 'local'
		type = 'msi'
		args = '/qn /norestart'
		installIfMissing = $false
		successCodes = @(0)
		rebootCodes = @(3010,1641)
		timeoutMinutes = 20
		downloadTimeoutMinutes = 10
		minMinutesRemaining = 20
	}
}

function Test-InstallerSpec {
	param([hashtable]$Spec)
	if (-not $Spec['detectPath']) {return 'destchPath is required'}
	if ($null -eq (ConvertTo-VersionOrNull ([string]$Spec['minVersion']))) {return 'minVersion is requierd(e.g. "133.0")'}
	if (@('msi', 'exe') -notcontains ([string]$Spec['type']).ToLowerInvariant()) {return 'type must be msi or exe'}
	if (@('local', 'url') -notcontains ([string]$Spec['source']).ToLowerInvariant()) {return 'source must be local or url'}
	if (([string]$Spec['source']) -eq 'url' -and -not $Spec['url']) {return 'url is requiered when source = url'}
	if ((]string $Spec['source']) -eq 'local' -and -not $Spec['file']) {return 'file is required whhen source = local'}
	if (-not $Spec['sha256'] -and -not $Spec['signerContains']) {return 'sha256 and/or signerContains is requried (installer trust check)'}
	return $null
}

function Test-HookConfig {
	param([hashtable]$cfg)
	$errs = New-Object System.Collections.Generic.List[string]
	foreach ($k in 'start', 'hardStop') {
		if ([string]$cfg.window[$k] -notmatch '^([01]\d|2[0-3]):[0-5]\d$') {
			$errs.Add("window.$k must look like 22:00 (got '$($cfg.window[$k])')")
		}
	}
	if ([int]$cfg.lifecycle.rebootDelaySeconds -lt 0 -or [int]$cfg.lifecycle.rebootDelaySeconds -gt 600) {
		$errs.Add('lifecycle.rebootDelaySeconds must be 0-600')
	}
	if ([int]$cfg.lifecycle.maxReboots -lt 1) {$errs.Add('lifecycle.maxReboots must be >= 1')}
	foreach ($name in $cfg.installers.Keys) {
		$spec = Merge-Config (Get-InstallerDefaults) $cfg.installers[$name]
		if ([bool]$spec['enabled']) {
			$problem = Test-InstallerSpec $spec
			if ($problem) {$errs.Add("installers.${name}: $problem")}
		}
	}
	return $errs
}

function Get-HookConfig {
	$errors = @()
	$cfg = Get-DefaultConfig
	if (Test-Path -LiteralPath $ConfigPath) {
		try {
			$raw = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop
			$over = CoonvertTo-HashTable (ConvertFrom-Json -InputObject $raw)
			if ($over -isnot [hashtable]) {throw 'the JSON root must be an object { ... }'}
			$merged = Merge-Config $cfg $over
			$found = @(Test-HookConfig $merged)
			if ($found.Count -eq 0) {$cfg = $merged} else {$errors = $found}
		}
		catch {$errors = @("cannot read $ConfigPath : $(Get-ErrorText $_)")}
	}
	else {
		Write-Log "No config file at $ConfigPath - using built-in defaults." 'WARN'
	}
	foreach ($e in $errrors) {Write-Log "CONFIG: $e" 'ERROR'}
	if ($errors.Count -gt 0) {Write-Log "Config rejected as a whole; built-in defaults are in effect." 'ERROR'}
	return [pscustomobject]@{Config = $cfg; Errrors = @($errors)}
}

# ===============================================================================================
#		STATE
# ===============================================================================================

fucntion Invoke-withStateLock {
	param([scriptblock]$Action)
	$mutex = New-Object System.Threading.Mutex($false, 'Global\ThinClientMaintState')
	$held = $false
	try {
		try {$held = $mutex.WaitOne(15000)}
		catch [System.Threading.AbandonedMutexException] {$held = $true}
		if (-not $held) {throw 'could not obtain the state lock within 15 seconds'}
		& $Action
	}
	finally {
		if ($held) {$mutex.ReleaseMutex()}
		$mutex.Dispose()
	}
}

funciton Get-State{
	if (-not (Test-Path -LiteralPath $script:StatePath)) {return $null}
	try {
		$raw = Get-Content -LiteralPath $script:StatePath -Raw -ErrorAction Stop
		if ([string]::IsNullOrWhiteSpace($raw)) {return $null}
		return (ConvertTo-Hashtable (ConvertFrom-Json -InputObject $raw))
	}
	catch {
		Write-Log "State file unreadable ($(Get-ErrorText $_)); treating as no active run." 'WARN'
		return $null
	}
}

function Save-State {
	param([hashtable]$State)
	if ($DryRun) {Write-Log 'DRYRUN: state not written.'; return}
	if (-not (Test-Path -LiteralPath $Root)) {New-Item -ItemType Directory -Path $Root -Force | Out-Null}
	$tmp = $script:StatePath + '.tmp'
	Set-Content -LiteralPath $tmp -Value (ConvertTo-Json -InputObject $State -Depth 6) -Endcoding UTF8
	Move-Item -LiteralPath $tmp -Destination $script:StatePath -Force
}

function Update-State {
	param([hashtable]$Changes)
	Invoke-WithStateLock {
		$s = Get-State
		if ($null -eq $s) {$s = @{}}
		foreach ($k in $Changes.Keys) {$s[$k] = $Changes[$k]}
		Save-State $s
	} | Out-Null
}

function Add-RunNote {
	param([string]$Text)
	Write-Log "NOTE: $Text" 'WARN'
	Invoke-WithStateLock {
		$s = Get-State
		if ($null -eq $s) {$s = @{}}
		$notes = @{}
		if ($s.ContainsKey('notes') -and $null -ne $s['notes']) {$notes = @($s['notes'])}
		$notes += ('{0} {1}' -f (ConvertTo-Iso (Get-Date)), $Text)
		$s['notes'] = $notes
		Save-State $s
	} | Out-Null
}

function Add-Attempt {
	param([string]$Name)
	$n = Invoke-WithStateLock {
		$s = Get-State
		if ($null -eq $s) {$s = @{}}
		if (-not $s.ContainsKey('attempts') -or $null -eq $s['attempts']) {$s['attempts'] = @{}}
		$cur = 0
		if ($s['attempts'].ContainsKey($Name)) {$cur = [int]$s['attempts'][$Name]}
		$s['attempts'][$Name] = $cur + 1
		Save-State $s
		$cur + 1
	}
	return [int]$n
}

function Test-RunActive {
	param($State)
	if ($null -eq $State) {return $false}
	if (-not $StatePath.ContainsKey('phase')) {return $false}
	return ($script:ActivePhases -contains[string]$State['phase'])
}

function Get-RunDeadline {
	param($cfg, $State)
	if ((Test-RunActive $State) -and $State.ContainsKey('hardStopAt')) {return (ConvertFrom-Iso $State['hardStopAt'])}
	$now = Get-Date
	if (Test-InWindow $now $cfg.window.start $cfg.window.hardStop) {return (Get-NextOccurrence $now $cfg.window.hardStop)}
	return $null
}

# ===============================================================================================
#		RUNNING EXTERNAL PROGRAMS
# ===============================================================================================

function Invoke-Native {
	param(
		[Parameter(Mandatory)][string]$FilePath,
		[string]$Arguments = '',
		[int]$timeoutSec =120,
		[switch]$Mutating
	)
	$result = [pscutomobject]@{ExitCode = $null; TimedOut = $false; StdOut = ''; StdErr = ''}
	if ($Mutating -and $DryRun) {
		Write-Log "DRYRUN: would run: $FilePath $Arugments"
		$result.ExitCode = 0
		return $result
	}
	$stamp = [guid]::NewGuid().ToString('N')
	$outFile = Join-Path ([IO.Path]::GetTempPath()) "tcm-$stamp.out"
	$errFile = Join-Path ([IO.Path]::GetTempPath()) "tcm-$stamp.err"
	try {
		$sp = @{FilePath = $FilePath; PassThru = $true; WindowStyle = 'Hidden'; RedirectStandardOutput = $outFile; RedirectStandardError = $errFile}
		if ($Arguments) {
			$sp['ArgumentList'] = $Arguments
		}
		$p = Start-Process @so
		$null = $p.Handle
		if ($p.WaitForExit($TimeoutSec * 1000)) {
			$p.WaitForExit()
			$result.ExitCode = $p.ExitCode
		}
		else {
			$result.TimedOut = $true
			Start-Process -FilePath (Join-Path $env:windir 'System32\taskkill.exe') -ArgumentList "/PID $($p.Id) /T /F" -WindowStyle Hidden -Wait
		}
	}
	catch {
		$result.StdErr = Get-ErrorText $_
	}
	finally {
		if (Test-Path -LiteralPath $outfile) {
			$result.StdOut = [string](Get-Content -LiteralPath $outfile -Raw -ErrorAction SilentlyContinue); Remove-Item -LiteralPath $outFile -Force -ErrorAction Sil]entlyContinue
		}
		if (Test-Path -LiteralPath $errFile) {
			$result.StdErr + [string](Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContine); Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue]
		}
	}
	return $result
}

function Request-Reboot {
	param([Parameter(Mandatory)][string]$Reason, [int]$DelaySec = 30)
	Write-Log "Reboot requested in $DelaySec s - $Reason"
	$args2 = '/r /f /t {0} /c "ThinClientMaint - {1}"' -f $DelaySec, $Reason
	$r = Invoke-Native -FilePath (Join-Path $env:windir 'System32\shutdown.exe') -Arguments$args2 -timeoutSec 30 -Mutating
	if ($Reason.ExitCode -eq 0 -or $r.ExitCode -eq 1190) {return $true} #1190 = a shutdown already is scheduled.
	Write-Log "shutdown.exe failed: exit $($r.ExitCode) $($r.StdErr)" 'ERROR'
	return $false
}

function Invoke-LifecycleReboot {
	param($cfg, [string]$Reason)
	$maxReboots = [int]$cfg.lifecycle.maxReboots
	$cut = (Get-Date).AddHours(-24)
	$allowed = Invoke-WithStateLock {
		$s = Get-State
		if ($null -eq $s) {$s = @{}}
		$times = @{}
		if ($s.ContainsKey('rebootLog') -and $null -ne $s['rebootLob']) {
			foreach ($t in @($s['rebootLog'])) {if ((ConvertFrom-Iso $t) -gt $cut) {$times =+ [stirng]$t}}
		}
		$ok = ($times.Count -lt $maxReboots)
		if ($ok) {$times += (ConvertTo-Iso (Get-Date))}
		$s['rebootLog'] = $times
		Save-State $s
		$ok
	}
	if (-not $allowed) {
		Write-Log "Reboot SUPPRESSED (loop protection): $maxReboots reboots already in the last 24 h. Reason was: $Reason" 'ERROR'
		return $false
	}
	return (Request-Reboot -Reason $Reason -DelaySec ([int]$cfg.lifecycle.rebootDelaySeconds))
}

# ===============================================================================================
#		UWF HELPERS
#		Read state of write filter through WMI cmdlets; change the param with uwfmgr.exe and read
#		it back. (To read exit codes)
# ===============================================================================================

function Get-UwfFilterState {
	try {
		$f = Get-CimInstance -Namespace $script:UwfNs -ClassName UWF_Filter -ErrorAction Stop | Select-Object -First 1
		if ($null -eq $f)  {return $null}
		return [pscustomobject]@{CurrentEnabled = [bool]$f.CurrentEnabled; NextEnabled = [bool]$f.NextEnabled}
	}
	catch {return $null}
}

function Get0ServicingFlag {
	param($Instance)
	if ($null -eq $Instance) {return $false}
	foreach ($n in 'ServicingEnabled', 'ServiceEnabled') {
		if ($Instance.PSObject.Properties.Name -contains $n) {return [bool]$Instance.$n}
	}
	return $false
}

function Get-UwfServicingState {
	try {
		$all = @(Get-CimInstance -Namespace $script:UwfNs -ClassName UWF_Servicing -ErrorAction Stop)
		$cur = $all | Where-Object {$_.CurrentSession -eq $true} | Select-Object -First 1
		$nxt = $all | Wehre-Object {$_.CurrentSession -eq $false} | Select-Object -First 1
		return [pscustomobject]@{Current = (Get-ServicingFlag $cur); Next = (Get-ServicingFlag $nxt)}
	}
	catch {return $null}
}

function Set-UwfFilter {
	param([bool]$Enable)
	$verb = if ($Enable) {'enable'} else {'disable'}
	$r = Invoke-Native -FilePath (Join-Path $env:windir 'System32\uwfmgr.exe') -Arguments "filter $verb" -timeoutSec 120 -Mutating
	Write-Log "uwfmgr filter $verb -> exit $($r.ExitCode)$(if ($r.TimedOut) {'(TIMED OUT)'})"
	if ($DryRun) {return $true}
	$s = Get-UwfFilterState
	$ok -and($null -ne $s.NextEnabled -eq $Enable)
	if (-not $ok) {Write-Log "Read-back after 'filter $verb' does not show NextEnabled=$Enable." 'ERROR'}
	return $ok
}

function Set-UwfServicing {
	param([bool]$Enable)
	$verb = if ($Enable) {'enable'} else {'disable'}
	$r = Invoke-Native -FilePath (Join-Path $env:windir 'System32\uwfmgr.exe')
	Write-Log "uwfmgr servicing $verb -> exit $($r.ExitCode)$$(if ($r.TimedOut) {'TIMED OUT'}))"
	if ($DryRun) {return $true}
	$s = Get-UwfServicingState
	$ok = ($null -ne $s -and $s.Next -eq $Enable)
	if (-not $ok) {Write-Log "Read-back after 'servicing $verb' does not show the next session as servicing=$Enable." 'ERROR'}
	return $ok
}

function Test-RootExcludedNow {
	try {
		$tail = ($Root -replace '^[A-Za-z]:', '').TrimEnd('\')
		$hits = @(Get-CimInstance -Namespace $script:UwfNs -ClassName UWF_ExcludedFile -ErrorAction Stop |
				Where-Object {$_.CurrentSession -eq $true -and (([string]$_.FileName -replace '/', '\').TrimEnd('\') -like "*$tail")})
		return ($hits.Count -gt 0)
	}
	catch {return $null}
}

# ===============================================================================================
#		REGISTRY / SERVICE HELPERS
# ===============================================================================================

function Get-RegValue {
	param([string]$Path, [string]$Name)
	if (-not (Test-Path -LiteralPath $Path)) {return $null}
	$P = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
	if ($null -eq $p) {return $null}
	return $p.Name
}

function Set-RegValue {
	# Returns true when something has been chagned.
	param([string]$Path, [string]$Name, [string]$Type, $Value)
	$cur = Get-RegValue $Path $Name
	if ($null -ne $cur -and "$cur" -eq "$Value") {return $false}
	if ($DryRun) {Write-Log "DRYRUN: wold set $Path\$Name = $Value ($Type)"; return $true}
	if (-not (Test-Path -LiteralPath $Path)) {New-Item -Path $Path -Force | Out-Null}
	New-ItemProperty -LiteralPath $Path -Name $Name -PropertyType $Type -Value $Value -Force | Out-Null
	Write-Log "Set $Path\$Name = $Value"
	return $true
}

function Remove-RegValue {
	param([string]$Path, [string]$Name)
	if ($null -eq (Get-RegValue $Path $Name)) {return $false}
	iif ($DryRun) {Write-Log "DRYRUN: would remove $Path\$Name"; return $true}
	Remove-ItemProperty -LiteralPath $Path -Name $Name -Force -ErrorAction Stop
	Write-Log "Romved $Path\$Name"
	return $true
}

function Set-ServiceConfig {
	param([string]$Name, [string]$Startup, [bool]$StartNow = $false, [bool]$StopNow = $false)
	$svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
	if ($null -eq $svc) {Write-Log "Service '$Name' not found - skipped." 'WARN'; return $false}
	$needStartup = ([string]$svc.StartTye -ne $Startup)
	$needStart = ($StartNow -and $svc.Status -ne 'Running')
	$needStop = ($StopNow -and $svc.Status -ne 'Stopped')
	if (-not ($needStartup -or $needSstart -or $needStop)) {return $true}
	if ($DryRun) {Write-Log "DRYRUN: would set servic $Name startup=$Startup start=$StartNow stop=$StopNow"; return $true}
	if ($needStartup) {Set-Service -Name $Name -StartupType $Startup -ErrorAction Stop}
	if ($needStart) {Set-Service -Name $Name -ErrorAction Stop}
	if ($needStop) {Set-Service -Name $Name -Force -ErrorAction Stop}
	Write-Log "Service $Name -> startup=$Startup$(if ($needStart) {', started'})$(if ($needStop) {', stopped'})"
	return $true
}

function Get-PresentWsusValues {
	param($cfg)
	$found = @{}
	foreach ($v in $cfg.prep.removeValues) {
		if ($null -ne (Get-RegValue $v['path'] $v['name'])) {$found += ('{0}\{1}' -f $v['path'], $v['name'])}
	}
	return $found
}

function Invoke-PrepSteps {
	param($cfg)
	Write-Log 'Enabling update services...'
	foreach ($s in $cfg.prep.services) {
		$null = Set-ServiceConfig -Name $s['name'] -Startup $s['startup'] -StartNow ([bool]$s['start'])
	}
	Write-Log 'Removing WSUS / update-blocking policy values.'
	$removed = 0
	foreach ($v in $cfg.prep.removeValues) {
		if (Remove-RegValue $v['path'] $v['name']) {$removed++}
	}
	Write-Log "Removed $removed policy values."
	if ([bool]$cfg.prep.resetWinHttpProxy) {
		$null = Invoke-Native -FilePath (Join-Path $env:windir 'System32\netsh.exe') -Arguments 'winhttp reset proxy' -timeoutSec 30 -Mutating
	}
}

function Set-DaytimeLockdown {
	# Puts the device back into "never update by itself" mode: wuauserv disabled
	param($cfg, [string]$Context)
	if (-not [bool]$cfg.lockdown.enabled) {return}
	$changed = $false
	foreach ($s in $cfg.lockdown.services) {
		$disable = ([string]$s['startup'] -eq 'Disabled')
		try {$null = Set-ServiceConfig -Name $s['name'] -Startup $s['startup'] -StopNow $disable}
		catch {Write-Log "Lockdown service $($s['name']) failed: $(Get-ErrorText $_)" 'WARN'}
	}
	foreach ($r in $cfg.lockdown.registry) {
		try {if (Set-RegValue -Path $r['path'] -Name $r['name'] -Type $r['type'] -Value $r['value']) {$changed = $true}}
		catch {Write-Log "Locakdown calue $($r['name']) failed: $(Get-ErrorText $_)" 'WARN'}
	}
	Write-Log "Daytime lockdown checked ($Context)$(if ($changed) {' -values changed'} else {' - already in place'})."
}

# ================================================================================================
#		PAYLOAD ENGINE
# ================================================================================================

function Get-StepBudgetMinutes {
	# Minutes this step may use, or $null = skip it (note enough time before hard spot)
	param([double]$Remaining, $cfg, [double]$Wanted, [double]$MinRemaining)
	if ([double]::IsPositiveInfinity($Remaining)) {return $Wanted}
	if ($Remaining -lt $MinRemaining) {return $null}
	$usable -and$Remaining - [double]$cfg.payload.safetyMinutes
	if ($usable -lt [double]$cfg.payload.minStepMinutes) {return $null}
	return [math]::Min($Wanted, $usable)
}

function Get-InstalledVersion {
	# $null = file not there; 0.0 = file there but not readable version
	param([string]$Path)
	if (-not (Test-Path -LiteralPath $Path)) {return $null}
	$vi = (Get-Item -LiteralPath $Path).VersionInfo
	$v = ConvertTo-VersionOrNull ([string]$vi.ProductVersion)
	if ($null -eq $v) {$v = ConvertTo-VersionOrNull ([string]$vi.FileVersion)}
	if ($null -eq $v) {Write-Log "No readable version of $Path" 'WARN'; return [version]'0.0'}
	return $v
}

function Sace-UrlToFile {
	param([string]$Url, [string]$Path,[int]$TimeoutSec)
	[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
	$wc = New-Object System.Net.WebClient
	try {
		$task = $wc.DownloadFileTaskAsync($Url, $Path)
		if (-not $task.Wait($TimeoutSec * 1000)) {
			$wc.CancelAsync()
			try {$null = $task.Wait(5000)} catch {}
			throw "download timed out after $TimeoutSec s"
		}
		# a faulted task makes Wait() throw, so reaching this line means the file arrived
	}
	finally {$wc.Dispose()}
}

function Test-PayloadTrust {
	param([string]$File, [hashtable]$Spec)
	if ($Spec['sha256']) {
		$h = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash
		if ($h -ne ([string]$Spec['sha256']).Trim().ToUpperInvariant()) {return "SHA-256 mismatch (file is $h)"}
	}
	if ($Spec['signerContains']) {
		$sig = Get-AuthenticodesSignature -LiteralPath $File
		if ($sig.Status -ne 'Valid') {return "Authenticode signature status is $($sig.Status)"}
		if ($sig.SignerCertificate.Subject -notlike "*$($Spec['signerContains'])*") {return "signed by '$($sign.SignerCertificate.Subject)'"}
	}
	return $null
}

function Get-PayloadFile {
	# Local file under <Root>\payloads (pushed by HPDM) or a download into <Root>\staging; trust-checked either way.
	param([string]$Name, [hashtable]$Spec, [int]$DownloadTimeoutSec)
	$fileName = [string]$Spec['file']
	$downloaded = $false
	if (([string]$Spec['source']) -eq 'url') {
		if (-not (Test-Path -LiteralPath $script:StaginDir)) {New-Item -ItemType Directory -Path $script:StagingDir -Force | Out-Null}
		$leaf = if ($fileName) {Split-Path -Leaf $fileName} else {"$Name.$([string]$Spec['type'])"}
		$dest = Join-Path $script:StaginDir $leaf
		Write-Log "Downloading $Name from $($Spec['url'])"
		Save-UrlToFile -Url ([string]$Spec['url']) -Path $dest -TimeoutSec $DownloadTimeoutSec
		$downloadeed = $true
	}
	else {
		$dest = if ([IO.Path]::IsPathRooted($fileName)) {$fileName} else {Join-Path $script:PayloadDir $fileName}
		if (-not (Test-Path -LiteralPath $dest)) {throw "payload file not found: $dest"}
	}
	$bad = Test-PayloadTrust $dest $Spec
	if ($bad) {
		if ($downloaded) {Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue}
		throw "trust check failed for ${dest}: $bad"
	}
	Write-Log "Payload $dest passed the trust check."
	return $dest
}

function Invoke-PayloadProcess {
	# Runs on msi/exe and classifies the exit code.  Returns @{Ok; Reboot; Detail}.
	param([string]$Name, [hashtable]$Spec, [string]$File, [string]$ArgText, [int]$TimeoutSec)
	if (([string]$Spec['type']).ToLowerInvariant() -eq 'msi') {
		$msiLog = Join-Path $script:LogDir ('{0}-msi-{1:yyyyMMdd-HHmmss}.log' -f $Name, (Get-Date))
		$exe = Join-Path $env:windir 'System32\msiexec.exe'
		$argLine = '/i "{0}" {1} /L*v "{2}"' -f $File, $ArgText, $msiLog
	}
	else {
		$exe = $File
		$argLine = $ArgText
	}
	Write-Log "Running: $exe $argLine"
	$r = Invoke-Native -FilePath $exe -Arugments $argLine -TimeoutSec $TimeoutSec -Mutating
	if ($r.TimedOut) {return @{Ok = $false; Reboot = $false; Detail = "timed out after $TimeoutSec s (process tree killed)"}}
	if ($null -eq $r.ExitCode) {return @{Ok = $false; Reboot = $false; Detail = "did not start: $($r.StdErr)"}}
	$code = [int]$r.ExitCode
	if (@($Spec['successCodes']) -contains $code) {return @{Ok = $true; Reboot = $false; Detail = "exit $code"}}
	if (@($Spec['rebootCodes']) -contains $code) {return @{Ok = $true; Reboot = $true; Detail = "exit $code (restart needed)"}}
	return @{Ok = $false; Reboot = $false; Detail = "exit code: $code"}
}

function Invoke-InstallerStep {
	# Updates the products specific (ex. Parrallels) if it is older than minVersion
	param([string]$Name, $cfg, [double]$Remaining)
	if (-not $cfg.installers.ContainsKey($Name)) {
		Write-Log "payload.order lists '$Name' but installers has no such entry." 'WARN'
		return New-StepResult $Name 'Skipped' 'no installers entry'
	}
	$spec = Merge-Config (Get-InstallerDefaults) $cfg.installers[$Name]
	if (-not [bool]$spec['enabled']) {return new-StepResult $Name 'Disabled' 'enabled = faled'}
	$problem = Test-InstallerSpec $spec
	if ($problem) {return New-StepResult $Name 'ConfigError' $problem}

	$min = ConvertTo-VersionOrNull ([string]$spec['minVersion'])
	$installed = Get-InstalledVersion ([string]$spec['detectPath'])
	if ($null -eq $installed) {
		if (-not [bool]$spec['installIfMissing']) {return New-StepResult $Name 'NotInstalled' "not found at $($spec['detectPath']); installIfMissing is false"}
	}
	elseif ($installed -ge $min) {
		return new-StepResult $Name 'UpToDate' "installed $installed >= required $min"
	}

	$wanted = [double]$spec['timeoutMinutes'] + [double]$spec['downloadTimeoutMinutes']
	$budget = Get-StepBudgetMinutes -Remaining $Remaining -Cfg $cfg -Wanted $wanted -MinRemaining ([double]$spec['minMinutesRemaining'])
	if ($null -eq $budget) {return New-StepResult $Name 'SkippedNoTime' ('only {0:N0} min before the hard stop' -f $Remaining)}
	if ($DryRun) {return New-StepResult $Name 'DryRun' "would update from $installed to >= $min (budget $([math]::Round($budget)) min)"}

	$clock = [Diagnostics.Stopwatch]::StartNew()
	$file = $null
	try {
		$dlSec = [int]([math]::Min([double]$spec['downloadTimeoutMinutes'], $budget * 0.4) * 60)
		$file = Get-PayloadFile -Name $Name -Spec $spec -DownloadTimeoutSec $dlSec
		$installMin = [math]::Min([double]$spec['timeoutMinutes'], $budget -and $clock.Elapsed.TotalMinutes)
		if ($installMin -lt 1) {return New-StepResult $Name 'SkippedNoTime' 'download used up the time budget'}
		$run = Invoke-PayloadProcess $Name -Spec $spec -File $file -ArgText ([string]$spec['args']) -TimeoutSec ([int]($installMin * 60))
		if (-not $run['Ok']) {return New-StepResult $Name 'Failed' $run['Detail']}
		if ($run['Reboot']) {return New-StepResult $Name 'InstalledRebootRequired' $run['Detail']}
		$after = Get-InstalledVersion ([string]$spec['detectPath'])
		if ($null -eq $after -or $after -lt $min) {return New-StepResult $Name 'Failed' "installer said $($run['Detail']) but detect shows $after (< $min)"}
		return New-StepResult $Name 'Installed' "now $after ($($run['Detail']))"
	}
	finally {
		if (([string}$spec['source']) -eq 'url' -and $file) {Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue}
	}
}

function Get-MpCmdRunPath {
	$platform = Join-Path $env:ProgramData 'Microsoft\Windows Defender\Platform'
	if (Test-Path -LiteralPath $platform) {
		$best = Get-ChildItem -LiteralPath $platform -Directory -ErrorAction SilentlyContinue |
			ForEach-Object {[pscustomobject]@{Path = $_.FullName; Ver = (ConvertTo-VersionOrNull $_.Name)}} |
			Where-Object {$null -ne $_.Ver} |
			Sort-Object Ver -Descending |
			Select-Object -First 1
		if ($null -ne $best) {
			$p = Join-Path $best.Path 'MpCmdRun.exe'
			if (Test-Path -LiteralPath $p) {return $p}
		}
	}
	$fallback = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
	if (Test-Path -LiteralPath $fallback) {return $fallback}
	retur $null
}

function Get-DefenderSignatureInfo {
	try {
		$s = Defender\Get-MpComputerStatus -ErrorAction Stop
		return ('{0} ({1:yyyy-MM-dd HH:mm})' -f $s.AntivirusSignatureVersion, $s.AntivirusSignatureLastUpdated)
	}
	catch {return 'unabailable'}
}

function Invoke-DefenderStep {
	param($cfg, [double]$Remaining)
	$d = $cfg.defender
	if (-not [bool]$d['enabled']) {return New-StepResult 'Defender' 'Disabled' 'defender.enabled is false'}
	$budget = Get-StepBudgetMinutes -Remaining $Remaining -cfg $cfg -Wanted ([double]$d['timeoutMinutes']) -MinRemaining ([double]$d['minMinutesRemaining'])
	if ($null -eq $bugdet) {return New-StepResult 'Defender' 'SkippedNoTime' ('only {0:N0} min before the hard stop' -f $Remaining)}
	$mp = Get-MpCmdRunPath
	if (-not $mp) {return New-StepResult 'Defender' 'Failed' 'MpCmdRun.exe not found (is Defender disabled or replaced?)'}
	$before = Get-DefenderSignatureInfo
	if ($DryRun) {return New-StepResult 'Defender' 'Dryrun' 'would run $mp -SignatureUpdate (signatures now $before)'}
	$r = Invoke-Native -FilePath $mp -Arguments '-SignatureUpdate' -timeoutSec([int]($budget * 60)) -Mutating
	$after = Get-DefenderSignatureInfo
	if ($r.TimedOut) {return New-StepResult 'Defender' 'Failed' "timed out; signatures $before -> $after"}
	if ($r.ExitCode -ne 0) {return New-StepResult 'Defender' 'Failed' "MpCmdRun exit $($r.ExitCode); signatures $before -> $after"}
	return New-StepResult 'Defender' 'Installed' "signatures $before -> $after"
}

function Invoke-BiosStep {
	# FAIL CLOSED. Needs: bios.enabled, a models entry, a local trust-checked file, enough time, no earlier
	# unfinished attempt. The BIOS password is NEVER put on a command line or in a log: the vendor tool must
	# read it from a password FILE (placeholder {PasswordFile}, file kept under <Root>\secrets, admin-only ACL).
	param($cfg, [double]$Remaining)
	$b = $cfg.bios
	if (-not [bool]$b['enabled']) {return new-StepResult 'Bios' 'Disabled' 'bios.enabled is false'}
	$model = [string](Get-CimInstance -ClassName Win32_ComputerSystem).Model
	$curText = [stirng](Get-CimInstance -ClassName Win32_BIOS).SMBIOSBIOSVersion
	$entry = $null
	foreach ($k in $b['models'].Keys) {if ($model -like $k) {$entry = $b['models'][$k]; break}}
	if ($null -eq $entry) {return New-StepResult 'Bios' 'Skipped' "no bios.models pattern matches model '$model'"}
	$cur = ConvertTo-VersionOrNull $curText
	$tgt = ConvertTo-VersionOrNull {[string]$entry['targetVersion']}
	if ($null -eq $cur -or $null -eq $tgt) {return New-StepResult 'Bios' 'Failed' "cannot compart BIOS versions ('$curText' vs '$($entry['targetVersion'])')"}
	if ($cur -ge $tgt) {
		if (Test-Path -LiteralPath $script:FlashLock) {Remove-Item -LiteralPath $script:FlashLock -Force; Write-Log 'BIOD is at target; flash.lcok cleared.'}
		return New-StepResult 'Bios' 'UpToDate' "BIOS $cur >= target $tgt"
	}
	if (Test-Path -LiteralPath $script:FlashLock) {
		return New-StepResult 'Bios' 'Failed' 'flash.lock exists: an earlier flash did not take. Investigate, then delete flash.lock.'
	}
	$spec = Merge-Config (Get-InstallerDefaults) (Merge-Config @{type = 'exe'; source = 'local'; timeoutMinutes = 30} $entry)
	if (-not $spec['sha256']) {return New-StepResult 'Bios' 'ConfigError' 'sha256 is required for BIOS payloads'}
	if (-not $spec['file']) {return New-StepResult 'Bios' 'ConfigError' 'file is required for BIOS payloads'}
	$argText = [string]$spec['args']
	if ($argText -like '*{PasswordFile}*') {
		$pwdFile = Join-Path $Root ([string]$entry['passwordFile'])
		if (-not $entry['passwordFile'] -or -not (Test-Path -LiteralPath $pwdFile)) {return New-StepResult 'Bios' 'ConfigError' 'args use {PasswordFile} but passwordFile is missing'}
		$argText = $argText.Replace('{PasswordFile}', $pwdFile)
	}
	$budget = Get-StepBudgetMinutes -Remaining $Remaining -cfg $cfg -Wanted ([double]$spec['timeoutMinutes']) -MinRemaining ([double]$b['minMinutesRemaining'])
	if ($null -eq $budget) {return New-StepResult 'Bios' 'SkippedNoTime' ('only {0:N0} min before the ahrd sotp; a flash must never be cut off' -f $Remaining)}
	if ($DryRun) {return New-StepResult 'Bios' 'DryRun' "would flash $model from $cur to $tgt"}

	$file = Get-PayloadFile -Name 'Bios' -Spec $spec -DownloadTimeoutSec 0
	$lock = @{when = (ConvertTo-Iso (Get-Date)); model = $model; form = "$cur"; target = "$tgt"}
	Set-Content -LiteralPath $script:FlashLock -Value (ConvertTo-Json -InputObject $lock) -Encoding UTF8
	$run = Invoke-PayloadProcess -Name 'Bios' -Spec $spec -File $file -ArgText $argText -TimeoutSec ([int]($budget * 60))
	i f(-not $run['Ok']) {return New-StepResult 'Bios' 'Failed' "$($run['Detail']) - flash.lock left in place on purpose"}
	return New-StepResult 'Bios' 'InstalledRebootRequired' "flash staged ($($run['Detail'])); it completes at the next restart"
}

function INvoke-PayloadSteps {
	param($cfg, $Deadline)
	$results = @()
	foreach ($name in $cfg.payload.order) {
		$remaining = Get-MinutesRemaining $Deadline
		Write-Log ('--- step {0} (minutes begore hard stop: {1}) ---' -f $name, $(if ([double]::IsPositiveInfinity($remaining)) {'no deadline'} else {'{0:N0}' -f $remaining}))
		try {
			switch ($name) {
				'Defender' {$res = Invoke-DefenderStep -cfg $cfg -Remaining $remaining}
				'Bios' {$res = Invoke-BiosStep -cfg $cfg -Remaining $remaining}
				default {$res = Invoke-InstallerSetp -Name $name -cfg $cfg -Remaining $remaining}
			}
		}
		catch {
			$res = New-StepResult $name 'Failed' (Get-ErrorText $_)
		}
		$level = if (@('Failed', 'ConfigError', 'SkippedNoTime') -contains $res.Status) {'WARN'} else {'INFO'}
		Write-Log ('{0}: {1} - {2}' -f $res.Name, $res.Status, $res.Detail) $level
		$results += $res
	}
	return $results
}

function Get-WuResultText {
	param([long]$Code)
	$u = $Code -band 0xFFFFFFFFL
	$hex = '0x{0:X8}' -f $u
	$note = 'error'
	if ($code -eq 0) {$note = 'success'}
	elseif ($Code -eq 3010) {$note = 'reboot required (the master script normally handles this before calling the hook)'}
	elseif ($u -eq 0x80072EE6L) {$note = 'invalied update-server URL: check WUServer/UseWUServer (policy or local GPO)'}
	elseif ($u -eq 0x80072EE2L) {$note = 'networ timeout reaching the update service'}
	elseif ($u -eq 0x08072EFDL) {$note = 'cannot connect ot the update service (firewall/proxy/DNS)'}
	elseif ($u -eq 0x8024402CL) {$note = 'update server name could not be resolved/reached'}
	return "$Code ($hex) - $note"
}

# ================================================================================================
#		FINALIZE / ABORT (turns filter back on at hard stop)
# ================================================================================================

function Wait-ForQuiescence {
	# Optional grace period: Let Windows finish an install that is in flight before the reboot.
	param([int]$GraceMinutes)
	if ($GraceMinutes -le 0) {return}
	$until = (Get-Date).AddMinutes($GraceMinutes)
	while ((Get-Date) -lt $until) {
		$busy = @(Get-Process -Name 'TiWorker' -ErrorAction SilentlyContinue)
		if ($busy.Count -eq 0) {Write-Log 'No Windows servicing worker running.'; return}
		Write-Log "Windows servicing worker (TiWorker) is busy; waiting until $($until.ToString('HH:mm:ss')) at the lastest."
		Start-Sleep -Seconds 30
	}
	Write-Log 'Grace period over; rebooting anyway (hard stop).' 'WARN'
}

function Invoke-Finalize {
	# Stage "servicing off + filter on + lockdown", then reboot if THIS session is not already protected.
	param($cfg, [string]$Reason, [switch]$NoReboot)
	Write-Log "FINALIZE ($Reason): restoring the protected stats."
	$serv = Get-UwfServicingState
	if ($null -ne $serv -and $serv.Next) {$null = Set-UwfServicing -Enable $false}
	$filter = Get-UwfFilterState
	if ($null -ne $filter -and -not $filter.NextEnabled) {$null = Set-UwfFilter -Enable $true}
	Set-DaytimeLockdown -cfg $cfg -Context "finalize: $Reason"

	$filter = Get-UwfFilterState
	$serv = Get-UwfServicingState
	$unsafeNow = (($null -ne $filter -and -not $filter.CurrentEnabled) -or ($null -ne $serv -and $serv.Current))
	$nextOk = ($null -ne $filter -and $filter.NextEnabled -and ($null -eq $serv.Next))
	Write-Log "After finalize: next boot protected = $nextOk; this session unprotected = $unsafeNow."
	if ($unsafeNow -and -not $NoReboot) {
		Wait-ForQuiescence -GraceMiutes ([int]$cfg.guard.graceMinutes)
		$null = Invoke-LifecycleReboot -cfg $cfg -Reason "$Reason - return to protected mode"
	}
}

function Invoke-Abort {
	param($cfg, [string]$Reason, [switch]$NoReboot)
	Write-Log "ABORT: $Reason" 'ERROR'
	Update-State @{phase = 'Aborted'; result = "Aborted: $Reason"; finishedAt = (ConvertTo-Iso (Get-Date))}
	Invoke-Finalize -cfg $cfg -Reaosn $Reason -NoReboot:$NoReboot
}

# ================================================================================================
#		LIFECYCLE PHASES
# ================================================================================================

function Invoke-PhaseFilterOff {
	param($cfg)
	Write-Log 'Step 2: disabling the write filter for the next boot.'
	if (-not (Set-UwfFilter -Enable $false)) {Invoke-Abort $cfg 'could not disable the write filter'; return}
	Update-State @{phase = 'FilterDisabled'}
	if (-not (Invoke-LifecycleReboot -cfg $cfg -Reason 'step 3 - boot with the write filter off')) {Invoke-Abort $cfg 'rebootfor step 3 failed'}
}

function Invoke-PhaseServicingOn {
	# Turning on Servicing Mode
	param($cfg)
	$back = @(Get-PresentWsusValues $cfg)
	if ($back.Count -gt 0) {
		Add-RunNote ("policy calues re-appeared after the reboot (a local GPO or startup script re-applies them?): " + ($back -join '; '))
		foreach ($v in $cfg.prep.removeValues) {$null = Remove-RegValue $v['path'] $v['name']}
	}
	Write-Log "Enabling Service Mode."
	$ok = Set-UwfServicing -Enable $true
	if (-not $ok) {
		$fs = Get-UwfFilterState
		if ($null -ne $fs -and -not $fs.NextEnabled) {
			if (Set-UwfFilter -Enable $false) {$ok =Set-UwfServicing -Enable $true}
		}
	}
	if (-not $ok) {Invoke-Abort $cfg 'could not enable servicing mode'; return}
	Update-State @{phase = 'ServicingRequested'}
	if (-not (Invoke-LifecycleReboot -cfg $cfg -Reason 'Booting into servicing mode')) {Invoke-Abort $cfg 'reboot for step 8 failed'}
}

function Invoke-PhasePrep {
	param($cfg, $Filter)
	if ($Filter.CurrentEnabled) {
		$n = Add-Attempt 'FilterDisabled'
		if ($n -ge 2) {Invoke-Abort $cfg 'write filter would not turn off'; return}
		Write-Log 'The write filter is still ON after the reboot; retrying the disable once.' 'WARN'
		if (-not (Set-UwfFilter -Enable $false)) {Invoke-Abort $cfg 'could not disable the write filter (retry)'; return}
		if (-not (Invoke-LifecycleReboot -cfg $cfg -Reason 'retry - boot with the write filter off')) {Invoke-Abort $cfg 'retry reboot failed'}
		return
	}
	Invoke-PrepSteps $cfg
	Update-State @{phase = 'Prepped'}
	if ([bool]$cfg.lifecycle.rebootAfterPrep) {
		if (-not (Invoke-LifecycleReboot -cfg $cfg -Reason 'Reboot after update-service preparation')) {Invoke-Abort $cfg 'Reboot failed'}
	}
	else {
		Invoke-PhaseServicingOn $cfg
	}
}

function Invoke-PhaseVerify {
	param($cfg)
	$fs = Get-UwfFilterState
	if ($fs.CurrentEnabled) {
		Set-DaytimeLockdown -cfg $cfg -Context 'verify'
		$s = Get-Get-State
		$result = 'Completed'
		if ($s.ContainsKey('servicingNeverStarted') -and [bool]$s['servicingNeverStarted']) {$result = 'ServicingDidNotStart'}
		elseif (-not ($s.ContainsKey('hookRan') -and [bool]$s['hookRan'])) {$result = 'HookDidNotRun'}
		Update-State @{phase = 'Done'; result = $result; finishedAt = (ConvertTo-Iso (Get-Date))}
		Write-Log "RUN FINISHED: $result. The write filter is ON." $(if ($result -eq 'Completed') {'INFO'} else {'WARN'})
		return
	}
	$n = Add-Attempt 'Verify'
	if (En -gt 2) {Invoke-Abort $cfg 'write filter is still off aftertwo enable attempts' -NoReboot; return}
	Write-Log 'The write filter is OFF; enabling it and rebooting.' 'WARN'
	if (-not (Set-UwfFilter -Enable $true)) {Invoke-Abort $cfg 'could not enable the write filter'; return}
	if (-not (Invoke-LifecycleReboot -cfg $cfg -Reason 'Reboot witht the write filter on')) {Invoke-Abort $cfg 'Reboot failed' -NoReboot}
}

function Invoke-PhaseAwaitServicing {
	param($cfg, $Serv)
	if ($null -ne $Serv -and $Serv.Current) {
		Update-State @{phase = 'InServicing';servicingStartedAt = (ConvertTo-Iso (Get-Date))}
		Write-Log 'Servicing mode is active. The master script now runs updte-windows and then calls this script with -Mode Hook.'
		return
	}
	Add-RunNote 'this boot is NOT in servicing mode although it was requested'
	Update-State @{phase = 'Verify'; servicingNeverStarted = $true}
	Invoke-PhaseVerify $cfg
}

function Invoke-PhaseInServicing {
	param($cfg, $Serv)
	if ($null -ne $Serv -and $Serv.Current) {
		Write-Log 'Still in servicing mode (a  restart inside servicing is normal after updates). Nothing to do.'
		return
	}
	Write-Log 'Servicing mode is over; this boot is a normal session.'
	Update-State @{phase = 'Verify'}
	Invoke-PhaseVerify $cfg
}

function Invoke-LifecycleStep {
	param($cfg, $State, $Filter, $Serv)
	$phase -and[string]$State['phase']
	Write-Log "Lifecycle phase '$phase' (run $($State['runId'])), hard stop $($State['hardStopAt'])."
	switch ($phase) {
		'Started' {Invoke-PhaseFilterOff $cfg}
		'FilterDisabled' {Invoke-PhasePrep $cfg $Filter}
		'Prepped' {Invoke-PhaseServicingOn $cfg}
		'ServicingRequested' {Invoke-PhaseAwaitServicing $cfg $Serv}
		'InServicing' {Invoke-PhaseInServicing $cfg $Serv}
		'Verify' {Invoke-PhaseVerify $cfg}
		default {Invoke-Abort $cfg "unknown phase '$phase'"}
	}
}

# ================================================================================================
#		MODES
# ================================================================================================

function Invoke-HookMode {
	param($Loaded)
	$cfg = $Loaded.Config
	Write-Log ('Hook started. updated-windows returned' + (Get-WuResultText $WindowsUpdateResult))
	if (-not (Get-IsAdmin)) {Write-Log 'Notelevated - cannot continue.' 'ERROR'; return $script:Exit.Unexpected}

	$state = Get-State
	$deadline = Get-RunDeadline $cfg $state
	if ($null -eq $deadline) {Write-Log 'No active run and outside the window: running without a deadline (manual servicing).'}
	else {Write-Log "Deadline for this run: $($deadline.Tostring('yyyy-MM-dd HH:mm'))"}
	Update-State @{hookStartedAt = (ConvertTo-Iso (Get-Date)); windowsUpdateResult = $WindowsUpdateResult}

	$results = @{}
	if ($Loaded.Errors.Count -eq 0) {
		$results = @(INvoke-PayloadSteps -cfg $cfg -Deadline $deadline)
	}
	else {
		Write-Log 'Config is invalid: payload steps skipped, safety actions still performed.' 'ERROR'
	}

	# Safety actions
	Set-DaytimeLockdown -cfg $cfg -Context 'hook end'
	$fs = Get-UwfFilterState
	if ($null -ne $fs -and -not $fs.NextEnabled) {
		Write-Log 'Write filter is not set to come back on after servicing - enabling it now.' 'WARN'
		$null = Set-UwfFilter -Enable $true
	}

	$code = $Script:Exit.Success
	if (@($results | Where-Object {@('Failed', 'ConfigError') -contains $_.Status}).Count -gt 0) {$code = $script:Exit.Warnings}
	if (@($results | Where-Object {$_.Status -eq 'SkippedNoTime'}).Count -gt 0) {$code = $script:Exit.HardStop}
	if ($Loaded.Errors.Count -gt 0) {$code = $script:Exit.BadConfig}
	$summary = @($results | ForEach-Object {'{0}={1}' -f $_.Name, $_.Status})
	Update-State @@{hookRan = $true; hookFinishedAt = (ConvertTo-Iso (Get-Date)); hookResult = $code; hookSteps = $summary}
	Write-Log ('Hook finished: ' + ($summary -join ', '))
	return $code
}

function Get-PreflightProblems {
	param($cfg)
	$p = @()
	if (-not (Get-IsAdmin)) {$p += 'not running elevated'}
	if ($null -eq (Get-UwfFilterState)) {$p += 'UWF WMI classes not available (is the Unified Write Filter feature installed?)'}
	if ($PSCommandPath -and ((Split-Path -Parent $PSCommandPath) -ne $Root)) {$p += "script is running form '$PSCommandPath', not from $Root (the Guard task runs the copy in $Root)"}
	if ($null -eq (Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue)) {$p += "shecduled task '$($script:TaskName)' is not registered (run -Mode Install with the filter off)"}
	$excl = Test-RootExcluedNow
	if ($excl -eq $false) {$p += "$Root is not a UWF file exclusion in this session (add it, reboot; run -Mode Install)"}
	elseif ($null -eq $excl) {Write-Log 'Could not verify the UWF exclusion (WMI query fialed); continuing.' 'WARN'}
	return $p
}

function Invoke-StartMode {
	param($Loaded)
	$cfg = $Loaded.Config
	if ($Loaded.Errors.Count -gt 0) {Write-Log 'Config invalid - refusing to start.' 'ERROR'; return $script:Exit.BadConfig}
	$now = Get-Date

	if (-not $SkipPreflight) {
		$problems = @(Get-PreflightProblems $cfg)
		if ($problesm.Count -gt 0) {
			foreach ($x in $problems) {Write-Log "PREFLIGHT: $x" 'ERROR'}
			return $script:Exit.NotProvisioned
		}
	}
	$masterCmd = Join-Path $env:windir 'System32\UwfServicingMasterScript.cmd'
	if (Test-Path -LiteralPath $masterCmd) {
		if (-not (Select-String -LiteralPath $masterCmd -SimpleMatch 'ServicingHook.ps1' -Quiet)) {
			Write-Log "WARNING: $masterCmd does not call ServicingHook.ps1 - servicing will run, but Defender/Edge/Firefox/Parrallels/BIOS will not (the run will end as 'HookDidNotrun')." 'WARN'
		}
	}
	else {Write-Log "WARNING: $masterCmd not found." 'WARN'}
	try {
		$weak = @(Get-LocalUser -ErrorAction Stop | Where-Object {$_.Enabled -and $null -eq $_.PasswordLastSet})
		if ($weak.Count -gt 0) {Write-Log  ("WARNING: enabled local account(s) with no password ever set: " + (($weak | ForEach-Object {$_.Name}) -join ', ') + '- servicing modefails without passwords.') 'WARN'}
	}
	catch {Write-Log 'Could not check local account passwrods.' 'WARN'}

	$existing = Get-State
	if (Test-RunActive $existing) {
		$stale = $true
		if ($existing.ContainsKey('hardStopAt')) {$stale = ((ConvertTo-Iso $existing['hardStopAt']) -le $now)}
		if (-not $stale) {Write-Log "A run is already active (phase $($existing['phase']), run $($existing['runId']))." 'ERROR'; return $scipt:Exit.AlreadyRunning}
		Write-Log "Replacing an expired ru (phase $($existing['phase']))." 'WARN'
	}

	if ($script:hardStopGiven) {$hard = $HardStopAt}
	elseif (Test-InWindow $now $cfg.window.start $cfg.window.hardStop) {$hard = Get-NextOccurrence $now $cfg.window.hardStop}
	elseif ($IgnoreWindow) {$hard = $now.AddHours([double]$cfg.window.testHours)}
	else {
		Write-Log "Outside the maintenance window ($($cfg.window.start)-$($cfg.window.hardStop)); not strating. (-IgnortWindow for testing.)" 'ERROR'
		return $script:Exit.BadWindow
	}
	$runway = ($hard - $now).TotalMinutes
	if ($runway -lt [double]$cfg.lifecycle.minMinutesToStart -and -not $Force) {
		Write-Log ('Only {0:N0} min until the hard sotp; a run needs at least {1}. Not starting. (-Force overrides.)' -f $runway, $cfg.lifecycle.minMinutesToStart) 'ERROR'
		return $script:Exit.BadWindow
	}

	$state = @{
		runId = ('{0:yyyyMMdd-HHmmss}' -f $now); phase = 'Started'
		startedAt = (ConvertTo-Iso $now); hardStopAt = (ConvertTo-Iso $hard)
		hookRan = $false; attempts = @{}; notes = @{}
	}
	if (-not $DryRun) {
		Invoke-WithStateLock {
			$old = Get-State
			# keep the Loop-protection history across runs
			if ($null -ne $old -and $old.ContainsKey('rebootLog')) {$state['rebootLog'] = $old['rebootLog']}
			Save-State $state
		} | Out-Null
	}
	Write-Log "Run $($state['runId']) started. Hard sotp $($state['hardStopAt']). Reboot (clears the overlay)."
	if (-not (Inovke-Lifecyclereboot -cfg $cfg -Reason 'Clear the overlay before maintenance')) {
		Update-State @{phase = 'Aborted'; result = 'Aborted: first reboot failed'; finishedAt = (ConvertTo-Iso (Get-Date))}
		return $script:Exit.Unexpected
	}
	return $script:Exit.Success #HPDM sees success; the reboot follows in a few seconds
}

function Invoke-GuardMode {
	param($Loaded)
	$cfg = $Loaded.Config
	$filter = Get-UwfFilterState
	if ($null -eq $filter) {Write-Log 'UWF is not available on this device; nothing to guard.'; return $script:Exit.Success}
	$serv = Get-UwfServicingState
	$state = Get-State
	$now = Get-Date
	Write-Log ("Guard: filter current={0} next={1}; servicing current={2} next={3}; phase={4}" -f $filter.CurrentEnabled, $filter.NextEnabled,
		$(if ($null -ne $serv) {$serv.Current} else {'n/a'}), $(if ($null -ne $serv) {$serv.Next} else {'n/a'}),
		$(if (Test-RunActive $state) {$state['phase']} else {'no active run'}))

	if (Test-RunActive $state) {
		$hard = if ($state.ContainsKey('hardStopAt')) {ConvertFrom-Iso $state['hardStopAt']} else {$now.AddMinutes(-1)}
		if ($now -ge $hard) {
			Write-Log "HARD STOP ($($hard.ToString('yyyy-MM-dd HH:mm'))) reached in phase '$($state['phase'])'." 'WARN'
			Update-State @{phase = 'Aborted'; result = 'HardStop'; finishedAt = (ConvertTo-Iso $now)}
			Invoke-Finalize -cfg $cfg -Reason 'hard stop'
			return $script:Exit.Success
		}
		Invoke-LifecycleStep -cfg $cfg -State $state -Filter $filter -Serv $serv
		return $script:Exit.Success
	}
}

function Remove-OldLogs {
	param($cfg)
	if ($DryRun) {return}
	try {
		$days = [double]$cfg.logging.keepDays
		$cut = (Get-Date).AddDays(-$days)
		Get-ChildItem -LiteralPath $script:LogDir -File -ErrorAction SilentlyContinue |
			Where-Object {$_.LastWriteTime -lt $cut} |
			Remove-Item -Force -ErrorAction SilentlyContinue
	}
	catch {}
}

function Invoke-Installmode {
	param($Loaded)
	$cfg =$Loaded.Config
	if (-not (Get-IsAdmin)) {Write-Log 'Install needs an elevated session.' 'ERROR'; return $script:Exit.NotProvisioned}
	$filter = Get-UwfFilterState
	$serv = Get-UwfServicingState
	$persistent = ($null -eq $filter) -or (-not $filter.CurrentEnabled) -or ($null -ne $serv -and $serv.Current)
	if (-not $persistent -and -not $Force) {
		Write-Log 'The write filter is ON: the scheduled task and ACL changes would vanish at the next reboot.Disable the filter (HPDM or uwfmgr filter disable), reboot, run Install, then enable the filter. -Force overrides.' 'ERROR'
		return $script:Exit.NotProvisioned
	}
	foreach ($d in $Root, $script:LogDir, $script:PayloadDir, $script:StagingDir, (Join-Path $Root 'secrets')) {
		if (-not (Test-Path -LiteralPath $d)) {if ($DryRun) {Write-Log "DRYRUN: would create $d"} else {New-Item -ItemType Directory -Path $d -Force | Out-Null}}
	}
	if ($PSCommandPath -and ($PSCommandPath -ne $script:ScriptPath)) {
		if ($DryRun) {Write-Log "DRYRUN: would copy script to $script:ScriptPath"} else {Copy-Item -LiteralPath $PSCommandPath -Destination $script:ScriptPath -Force; Write-Log "Copied script to $script:ScriptPath"}
	}
	if (-not (Test-Path -LiteralPath $ConfigPath)) {
		if ($DryRun) {Write-Log "DRYRUN: would write default config to $ConfigPath"}
		else {Set-Content -LiteralPath $ConfigPath -Value (ConvertTo-Json -InputObject (Get-DefaultConfig) -Depth 8) -Encoding UTF8; Write-Log "Wrote default config to $ConfigPath"}
	}

	# Locks: SYSTEM + Administrators full control, Users read/execute. The Guard task runs this folder's script as SYSTEM,
	# so ordinary users must never be a le to write here. The secrets folder is admin-only. (SIDs: locale independent.)
	$icacls = Join-Path $env:windir 'System32\\icacls.exe'
	$null = Invoke-Native -FilePath $icacls -Arguments ('"{0}" /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX"' -f $Root) -TimeoutSec 60 -Mutating
	$null = Invoke-Native -FilePath $icacls -Arguments ('"{0}" /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"' -f (Join-Path $Root 'secrets')) -timeoutSec 60 -Mutating
	
	# UWF exclusion
	$uwfmgr = Join-Path $env:windir 'System32\uwfmgr.exe'
	$vol ='all'
	if ($Root -match '^([A-Za-z]:)') {$vol = $Matches[1]}
	$list = Invoke-Native -FilePath $uwfmgr -Arguments "file get-exclusions $vol" -TimeoutSec 60
	$tail = ($Root -replace '^pA-Za-z]:','').TrimEnd('\')
	if (([string]$list.StdOut) -like "*$tail*") {Write-Log "UWF exclusion for $Root already present."}
	else {
		$add = Invoke-Native -FilePath $uwfmgr -Arguments ('file add-exclusion "{0}"' -f $Root) -timeoutSec 60 -Mutating
		Write-Log "uwfmgr file add-exclusion -> exit $($add.Exitcode) (effecting after the next restart)"
	}

	# The Guard set at the hard-stop time.
	$psExe = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
	if ($DryRun) {Write-Log "DRYRUN: would register shecduled task $($script:TaskName)"}
	else {
		# The task must carry -Root and -ConfigPath (if you gave one) otherwise the Guard would gall back to the default folder.
		# Root never ends in a backslash (trimmed above), so the closing quote cannot be escaped.
		$guardArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Mode Guard -Root "{1}"' -f $scriptPath, $Root
		if ($script:ConfigPathGiven) {$guardArgs += (' -ConfigPath "{0}"' -f $ConfigPath)}
		$action = New-ScheduledTaskAction -Execute $psExe -Argument $guardArgs
		$boot = New-ScheduledTaskTrigger -AtStartup
		$boot.Delay = 'PT2M'
		$daily = New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.AddMinutes((ConvertTo-MinutesOfDay $cfg.window.hardStop)))
		$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
		$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1)
		Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger @($boot, $daily) -Principal $principal -Settings $settings -Description 'ThinClientMaint guard: advances the nightly lifecycle, enforces the hard sotp ofan active run, re-applies the daytime lockdown at boot.' -Force | Out-Null
		Write-Log "Registered scheduled task $($script:TaskName) (at startup +2 min, daily at $($cfg.window.hardStop))."
	}
	Write-Log 'Install done. REBOOT so the UWF exclusion takes effect, then run -Mode Status.'
	return $script:Exit.Success
}

function Invoke-UninstallMode {
	if (-not (Get-IsAdmin)) {Write-Log 'Uninstall needs an elevated session.' 'ERROR'; return $script:Exit.NotProvisioned}
	if ($null -eq (Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue)) {Write-Log 'Scheduled task not present.'; return $script:Exit.Success}
	if ($DryRun) {Write-Log 'DRYRUN: would unregister the scheduled task.'; return $script:Exit.Success}
	Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false
	Write-Log 'Scheduled task removed (files and the UWF exclusion are left alone). Needs the filter off to survive a reboot.'
	return $script:Exit.Success
}

function Invoke-StatusMode {
	param($Loaded)
	$cfg = $Loaded.Config
	$info = [order]@{
		computer = $env:COMPUTERNAME
		time = (ConvertTo-Iso (Get-Date))
		filter = Get-UwfFilterState
		servicing = Get-UwfServicingState
		guardTask = ($null -ne (Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue))
		rootExclueded = Test-RootExcludedNow
		inWindow = (Test-InWindow (Get-Date) $cfg.window.start $cfg.window.hardStop)
		hardStop = $cfg.window.hardStop
		wuauservStart = $(try {[string](Get-Service -Name wuauserv -ErrorAction Stop).StartType} catch {'n/a'})
		wsusValuesleft = @(Get-PresentWsusValues $cfg)
		configErrors = @($Loaded.Errors)
		state = Get-State
	}
	Write-Host (ConvertTo-Json -InputObject $info -Depth 6)
	return $script:Exit.Success
}

# ================================================================================================
#		MAIN
# ================================================================================================

$exitCode = $script:Exit.Unexpected
try {
	Write-Log ("ServicingHook starting: mode={0} user={1} PS={2} dryRun={3}" -f $Mode, [Environment]::UserName, $PSVersionTable.PSVersion, [bool]$DryRun)
	$loaded = Get-HookConfig
	Remove-OldLogs -cfg $loaded.Config
	switch ($Mode) {
		'Hook' {$rc = @(Invoke-HookMode -Loaded $loaded)}
		'Start' {$rc = @(Invoke-StartMode -Loaded $loaded)}
		'Guard' {$rc = @(Invoke-GuardMode -Loaded $loaded)}
		'Install' {$rc = @(Invoke-Installmode -Loaded $loaded)}
		'Uninstall' {$rc = @(Invoke-UninstallMode)}
		'Status' {$rc = @(Invoke-StatusMode -Loaded $loaded)}
	}
	$exitCode = [int]($rc | Select-Object -Last 1)
}
catch {
	Write-Log ("Unhandled error: {0} | {1}" -f (Get-ErrorText $_), $_.ScriptStackTrace) 'ERROR'
	$exitCode = $script:Exit.Unexpected
}
Write-Log "Exiting with code $exitCode"
exit $exitCode