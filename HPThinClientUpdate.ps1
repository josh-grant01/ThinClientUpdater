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
		 'Status'		Prints a JSON health report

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
	AlreadyRunning = 51; BadWindow = 52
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
function Add-Log {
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

}

function Get-IsAdmin {

}

function ConvertTo-Iso {

}

function ConvertFrom-Iso {

}

function ConvertTo-Hashtable {

}

function Merge-Config

Set-Location -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"
Set-ItemProperty -Path . -Name "AutoAdminLogon" -Value "1"
Set-ItemProperty -Path . -Name "DefaultUsername" -Value "Admin"
Set-ItemProperty -Path . -Name "DefaultPassword" -Value ""

function CheckWriteFilter {
	params([bool]uwfilter)
	uwfilter = Get-WmiObject -Namespace "root\wmi" -Class "WMI_ThinClientWriteFilter"
}

