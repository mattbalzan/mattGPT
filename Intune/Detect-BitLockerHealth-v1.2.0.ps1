<#
.SYNOPSIS
    Intune detection script - BitLocker health, configuration, escrow and conflict diagnostics.

.DESCRIPTION
    Read-only assessment of a Windows device's BitLocker posture. It checks the following areas:
      1. Device requirements   - OS edition, TPM, UEFI/Secure Boot, WinRE, partition layout, join and MDM state
      2. Volume status         - protection, encryption method, key protectors, suspended state, fixed data drives
      3. Settings config       - Intune MDM (BitLocker CSP), FVE policy key, MBAM/MDOP, Group Policy sources
      4. Running services      - BDESVC, TBS, dmwappushservice, IntuneManagementExtension, MBAMAgent
      5. Entra ID escrow       - recovery password protectors matched against BitLocker Management event 845/846
      6. Conflicts             - MBAM/GPO vs MDM, encryption method mismatch, startup PIN vs silent enablement,
                                 policy required but volume unprotected, MDM diagnostics errors

    Output:
      - Full log : %ProgramData%\Microsoft\IntuneManagementExtension\Logs\BitLockerDiag_<timestamp>.log
                   (this folder is included in Intune "Collect diagnostics")
      - STDOUT   : ONE condensed summary line for the Intune Remediations "Pre-remediation detection
                     output" column, e.g.
                     BitLocker NON-COMPLIANT (F:2 W:1 P:17) | OS C: On XtsAes256 TPM+RP | Escrow: OK |
                     Conflicts: GPO vs Intune | Issues: [F] WinRE disabled; [F] GPO vs Intune; [W] MBAM agent |
                     Log: BitLockerDiag_20261214_104205.log
                     Intune truncates this output at 2,048 characters, so it is capped below that.
      - Exit code: 0 = no FAIL findings, 1 = one or more FAIL findings (or WARN if $FailOnWarning = $true)

    Deploy as an Intune Remediation detection script:
      Run this script using the logged-on credentials : No  (runs as SYSTEM)
      Enforce script signature check                  : No  (or sign it)
      Run script in 64-bit PowerShell                 : Yes

    PowerShell compatibility:
      Requires Windows PowerShell 5.1 or later. If started from PowerShell 7+ (pwsh) or from a 32-bit
      host, it relaunches itself once in 64-bit Windows PowerShell 5.1, where the BitLocker, TrustedPlatformModule
      and SecureBoot modules load natively (they are not native PowerShell 7 modules).

.NOTES
    Version : 1.2.0
      1.2.0 - FIX Firmware: PEFirmwareType is not a persisted registry value; now uses kernel32
                GetFirmwareType() with Confirm-SecureBootUEFI fallback (Secure Boot check now runs).
              FIX TBS: false FAIL when Get-Service cannot return TBS; TPM stack health now taken from
                Get-Tpm (authoritative) with service registry fallback - reported as INFO, not FAIL.
              FIX CSP parsing: BitLocker ADMX-backed values live under PolicyManager\providers\<GUID>\
                default\Device\BitLocker, not under \current; encryption method / PIN / backup now parsed.
              NEW Startup PIN posture (TPM-only vs TPM+PIN) and Entra escrow policy check.
      1.1.0 - Condensed one-line STDOUT summary; full detail (incl. action list) kept in the IME log.
              PS 5.1+ support: relaunch from pwsh / 32-bit into 64-bit Windows PowerShell 5.1.
              Faster log writes (.NET append instead of Add-Content per line).
      1.0.0 - Initial release.
    The script makes NO changes to BitLocker, policy or the registry (apart from writing its own log).
    Text parsing of reagentc / dsregcmd assumes an English OS UI language; on other languages those
    checks report INFO rather than a false FAIL.
    Event-log escrow evidence is limited by log retention - the Intune/Entra portal is the source of truth.
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    # Internal - prevents a relaunch loop. Do not set when deploying.
    [switch]$NoRelaunch
)

#region ---------- Host guard: 64-bit Windows PowerShell 5.1 ----------
# Relaunch when running in PowerShell 7+ (Core) or in a 32-bit process on a 64-bit OS.
$isCore   = ($PSVersionTable.PSEdition -eq 'Core')
$isWow64  = ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64')
if (-not $NoRelaunch -and ($isCore -or $isWow64)) {
    $winPsDir = if ($isWow64) { 'SysNative' } else { 'System32' }
    $winPs    = Join-Path $env:WINDIR "$winPsDir\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path $winPs) {
        & $winPs -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $PSCommandPath -NoRelaunch
        exit $LASTEXITCODE
    }
    # Windows PowerShell not found - continue in the current host (results may be incomplete in pwsh).
}
#endregion

#region ---------- Configuration ----------
$ScriptVersion   = '1.2.0'
$FailOnWarning   = $false          # $true = WARN findings also return exit 1
$EventLookback   = 30              # days of event log to inspect
$LogRetention    = 10              # number of BitLockerDiag logs to keep
$LogDir          = Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs'
$LogFile         = Join-Path $LogDir ('BitLockerDiag_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

$MaxStdOut       = 2000            # Intune truncates detection output at 2,048 chars
$Utf8            = New-Object System.Text.UTF8Encoding($false)   # UTF-8 without BOM (PS 5.1 + 7)
$MdmBitLockerKey = 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\BitLocker'
$FveKey          = 'HKLM:\SOFTWARE\Policies\Microsoft\FVE'
$MbamPolicyKey   = 'HKLM:\SOFTWARE\Policies\Microsoft\FVE\MDOPBitLockerManagement'
$BlMgmtLog       = 'Microsoft-Windows-BitLocker/BitLocker Management'
$MdmDiagLog      = 'Microsoft-Windows-DeviceManagement-Enterprise-Diagnostics-Provider/Admin'

# BitLocker CSP / FVE encryption method values -> Get-BitLockerVolume EncryptionMethod names
$EncMap = @{ '3' = 'Aes128'; '4' = 'Aes256'; '6' = 'XtsAes128'; '7' = 'XtsAes256' }
#endregion

#region ---------- Logging helpers ----------
if (-not (Test-Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory -Force | Out-Null }

$Results = New-Object System.Collections.Generic.List[object]

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'PASS', 'WARN', 'FAIL', 'SECTION', 'DATA')][string]$Level = 'INFO'
    )
    if ($Level -eq 'SECTION') {
        $line = "`r`n==================== $Message ===================="
    }
    else {
        $line = '{0:yyyy-MM-dd HH:mm:ss} [{1,-4}] {2}' -f (Get-Date), $Level, $Message
    }
    [System.IO.File]::AppendAllText($LogFile, $line + [Environment]::NewLine, $Utf8)
}

function Add-Result {
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][ValidateSet('PASS', 'WARN', 'FAIL', 'INFO')][string]$Status,
        [string]$Detail = '',
        [string]$Fix = '',
        # Short label used in the condensed Intune output (defaults to Check)
        [string]$Short = ''
    )
    if (-not $Short) { $Short = $Check }
    $Results.Add([pscustomobject]@{
            Category = $Category
            Check    = $Check
            Status   = $Status
            Short    = $Short
            Detail   = $Detail
            Fix      = $Fix
        })
    Write-Log -Level $Status -Message ('[{0}] {1}: {2}' -f $Category, $Check, $Detail)
    if ($Fix) { Write-Log -Level 'INFO' -Message ('        -> Fix: {0}' -f $Fix) }
}

function Write-RegistryDump {
    param([string]$Path, [string]$Label)
    $item = Get-ItemProperty -Path $Path -ErrorAction SilentlyContinue
    if (-not $item) {
        Write-Log -Level DATA -Message "$Label ($Path): <not present>"
        return $null
    }
    Write-Log -Level DATA -Message "$Label ($Path):"
    $item.PSObject.Properties |
        Where-Object { $_.Name -notlike 'PS*' } |
        ForEach-Object { Write-Log -Level DATA -Message ('        {0} = {1}' -f $_.Name, $_.Value) }
    return $item
}

function Get-RegValue {
    param([string]$Path, [string]$Name)
    $p = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
    if ($p) { return $p.$Name }
    return $null
}

function Get-CspDataValue {
    # Extracts a value from BitLocker CSP ADMX-style XML: <data id="X" value="Y"/>
    param([string]$Xml, [string[]]$Id)
    if ([string]::IsNullOrWhiteSpace($Xml)) { return $null }
    foreach ($i in $Id) {
        $pattern = 'data\s+id="' + [regex]::Escape($i) + '"\s+value="([^"]*)"'
        $m = [regex]::Match($Xml, $pattern, 'IgnoreCase')
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return $null
}

# Log retention
Get-ChildItem -Path $LogDir -Filter 'BitLockerDiag_*.log' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    Select-Object -Skip $LogRetention |
    Remove-Item -Force -ErrorAction SilentlyContinue
#endregion

Write-Log -Level SECTION -Message "BitLocker Diagnostics v$ScriptVersion"
Write-Log -Message "Computer : $env:COMPUTERNAME"
Write-Log -Message "Context  : $([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"
Write-Log -Message "PS       : $($PSVersionTable.PSVersion) / 64-bit process: $([Environment]::Is64BitProcess)"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Add-Result 'Prereq' 'Elevation' 'FAIL' 'Script is not running elevated - TPM/BitLocker data will be incomplete.' 'Run as SYSTEM via Intune Remediations.'
}

#region ---------- 1. Device requirements ----------
Write-Log -Level SECTION -Message '1. DEVICE REQUIREMENTS'

# OS edition
$os        = Get-CimInstance -ClassName Win32_OperatingSystem
$editionId = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' 'EditionID'
$dispVer   = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' 'DisplayVersion'
$osDetail  = '{0} ({1}) {2} build {3}' -f $os.Caption, $editionId, $dispVer, $os.BuildNumber
if ($editionId -match 'Core|Home') {
    Add-Result 'Requirements' 'OS edition' 'FAIL' "$osDetail - Home edition does not support BitLocker CSP." 'Upgrade to Pro/Enterprise/Education.' 'Home edition'
}
else {
    Add-Result 'Requirements' 'OS edition' 'PASS' $osDetail
}

# TPM
$tpmOk = $false
try {
    $tpm     = Get-Tpm -ErrorAction Stop
    $tpmWmi  = Get-CimInstance -Namespace 'root\cimv2\security\microsofttpm' -ClassName Win32_Tpm -ErrorAction SilentlyContinue
    $specVer = if ($tpmWmi) { ($tpmWmi.SpecVersion -split ',')[0].Trim() } else { 'unknown' }
    $tpmDet  = 'Present={0} Ready={1} Enabled={2} Activated={3} Owned={4} Spec={5}' -f $tpm.TpmPresent, $tpm.TpmReady, $tpm.TpmEnabled, $tpm.TpmActivated, $tpm.TpmOwned, $specVer

    if (-not $tpm.TpmPresent) {
        Add-Result 'Requirements' 'TPM' 'FAIL' "No TPM detected. $tpmDet" 'Enable TPM/PTT/fTPM in firmware.' 'No TPM'
    }
    elseif (-not $tpm.TpmReady) {
        Add-Result 'Requirements' 'TPM' 'FAIL' "TPM present but not ready. $tpmDet" 'Check tpm.msc; clear/initialise TPM per your process.' 'TPM not ready'
    }
    else {
        $tpmOk = $true
        if ($specVer -like '1.2*') {
            Add-Result 'Requirements' 'TPM' 'WARN' "TPM 1.2 detected (silent encryption expects TPM 2.0). $tpmDet"
        }
        else {
            Add-Result 'Requirements' 'TPM' 'PASS' $tpmDet
        }
    }
}
catch {
    Add-Result 'Requirements' 'TPM' 'FAIL' "Unable to query TPM: $($_.Exception.Message)"
}

# Firmware / Secure Boot
# GetFirmwareType(): 1 = BIOS, 2 = UEFI, 0/3 = unknown. (PEFirmwareType is NOT a persisted registry value.)
$fwType = $null
try {
    if (-not ('BLDiag.Firmware' -as [type])) {
        Add-Type -Namespace 'BLDiag' -Name 'Firmware' -ErrorAction Stop -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool GetFirmwareType(out uint firmwareType);
'@
    }
    [uint32]$ft = 0
    if ([BLDiag.Firmware]::GetFirmwareType([ref]$ft)) { $fwType = [int]$ft }
}
catch {
    Write-Log -Level WARN -Message "GetFirmwareType P/Invoke failed: $($_.Exception.Message)"
}

# Secure Boot query doubles as a UEFI fallback (throws 'not supported on this platform' on legacy BIOS)
$sbState = $null; $sbError = $null
try { $sbState = Confirm-SecureBootUEFI -ErrorAction Stop }
catch { $sbError = $_.Exception.Message }

if (-not $fwType -or $fwType -notin 1, 2) {
    if ($null -ne $sbState) { $fwType = 2 }
    elseif ($sbError -match 'not supported') { $fwType = 1 }
}

if ($fwType -eq 2) {
    Add-Result 'Requirements' 'Firmware' 'PASS' 'UEFI'
    if ($sbState -eq $true) {
        Add-Result 'Requirements' 'Secure Boot' 'PASS' 'Enabled (required for PCR7 binding / silent encryption).'
    }
    elseif ($sbState -eq $false) {
        Add-Result 'Requirements' 'Secure Boot' 'WARN' 'Disabled - PCR7 binding unavailable; may prompt recovery or block silent encryption.' 'Enable Secure Boot in firmware.' 'Secure Boot off'
    }
    else {
        Add-Result 'Requirements' 'Secure Boot' 'WARN' "Unable to query: $sbError"
    }
}
elseif ($fwType -eq 1) {
    Add-Result 'Requirements' 'Firmware' 'FAIL' 'Legacy BIOS - TPM 2.0 requires UEFI native mode.' 'Convert disk with MBR2GPT and switch firmware to UEFI.' 'Legacy BIOS'
}
else {
    Add-Result 'Requirements' 'Firmware' 'INFO' ("Firmware type could not be determined (GetFirmwareType={0}; SecureBoot query: {1})." -f $fwType, $sbError)
}

# WinRE
$reInfo = (& "$env:WINDIR\System32\reagentc.exe" /info 2>&1 | Out-String)
$reMatch = [regex]::Match($reInfo, 'Windows RE status:\s+(\S+)')
if ($reMatch.Success) {
    if ($reMatch.Groups[1].Value -match 'Enabled') {
        Add-Result 'Requirements' 'WinRE' 'PASS' 'Enabled'
    }
    else {
        Add-Result 'Requirements' 'WinRE' 'FAIL' "WinRE status: $($reMatch.Groups[1].Value) - silent encryption fails without WinRE." 'Run: reagentc /enable (check Winre.wim and recovery partition).' 'WinRE disabled'
    }
}
else {
    Add-Result 'Requirements' 'WinRE' 'INFO' 'Could not parse reagentc output (non-English UI?). See raw output in log.'
    if ($reInfo) { Write-Log -Level DATA -Message $reInfo }
}

# Partition layout - separate system partition required
try {
    $osPart  = Get-Partition -DriveLetter $env:SystemDrive.TrimEnd(':') -ErrorAction Stop
    $sysPart = Get-Partition -DiskNumber $osPart.DiskNumber -ErrorAction Stop | Where-Object { $_.IsSystem -or $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' }
    if ($sysPart -and ($sysPart.PartitionNumber -notcontains $osPart.PartitionNumber)) {
        Add-Result 'Requirements' 'Partition layout' 'PASS' ('Separate system partition found (Disk {0}, Partition {1}).' -f $osPart.DiskNumber, (@($sysPart.PartitionNumber) -join ','))
    }
    else {
        Add-Result 'Requirements' 'Partition layout' 'FAIL' 'No separate system/EFI partition found.' 'Run: BdeHdCfg -target default (or re-image).' 'No system partition'
    }
}
catch {
    Add-Result 'Requirements' 'Partition layout' 'INFO' "Unable to evaluate: $($_.Exception.Message)"
}

# Join state
$dsreg = & "$env:WINDIR\System32\dsregcmd.exe" /status 2>$null
function Get-DsregValue {
    param([string]$Name)
    foreach ($l in $dsreg) {
        if ($l -match ('^\s*' + [regex]::Escape($Name) + '\s*:\s*(.+)$')) { return $Matches[1].Trim() }
    }
    return $null
}
$aadJoined    = Get-DsregValue 'AzureAdJoined'
$domainJoined = Get-DsregValue 'DomainJoined'
$tenantName   = Get-DsregValue 'TenantName'
$deviceId     = Get-DsregValue 'DeviceId'
$joinDetail   = 'EntraJoined={0} DomainJoined={1} Tenant={2} DeviceId={3}' -f $aadJoined, $domainJoined, $tenantName, $deviceId
if ($aadJoined -eq 'YES') {
    $jt = if ($domainJoined -eq 'YES') { 'Hybrid Entra joined' } else { 'Entra joined' }
    Add-Result 'Requirements' 'Join state' 'PASS' "$jt. $joinDetail"
}
elseif ($null -eq $aadJoined) {
    Add-Result 'Requirements' 'Join state' 'INFO' 'Could not parse dsregcmd output.'
}
else {
    Add-Result 'Requirements' 'Join state' 'FAIL' "Device is not Entra joined - recovery keys cannot escrow to Entra ID. $joinDetail" 'Complete Entra/Hybrid join.' 'Not Entra joined'
}

# MDM enrollment
$mdmEnroll = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction SilentlyContinue |
    ForEach-Object { Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue } |
    Where-Object { $_.ProviderID -eq 'MS DM Server' } |
    Select-Object -First 1
if ($mdmEnroll) {
    Add-Result 'Requirements' 'MDM enrollment' 'PASS' ('Enrolled to Intune (UPN: {0}).' -f $mdmEnroll.UPN)
}
else {
    Add-Result 'Requirements' 'MDM enrollment' 'FAIL' 'No Intune (MS DM Server) enrollment found.' 'Enroll device in Intune.' 'Not MDM enrolled'
}
#endregion

#region ---------- 2. Volume status ----------
Write-Log -Level SECTION -Message '2. VOLUME STATUS'

$osVol      = $null
$rpIds      = @()
try {
    $allVols = Get-BitLockerVolume -ErrorAction Stop
    foreach ($v in $allVols) {
        Write-Log -Level DATA -Message ('Volume {0} [{1}] Status={2} Protection={3} Method={4} Pct={5}% LockStatus={6} Protectors={7}' -f `
                $v.MountPoint, $v.VolumeType, $v.VolumeStatus, $v.ProtectionStatus, $v.EncryptionMethod, $v.EncryptionPercentage, $v.LockStatus,
            ((@($v.KeyProtector | ForEach-Object { $_.KeyProtectorType })) -join ','))
    }

    $osVol = $allVols | Where-Object { $_.VolumeType -eq 'OperatingSystem' } | Select-Object -First 1
    if (-not $osVol) { $osVol = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop }

    $protTypes = @($osVol.KeyProtector | ForEach-Object { $_.KeyProtectorType.ToString() })
    $rpIds     = @($osVol.KeyProtector | Where-Object { $_.KeyProtectorType -eq 'RecoveryPassword' } | ForEach-Object { $_.KeyProtectorId })

    # Protection state
    if ($osVol.ProtectionStatus -eq 'On') {
        Add-Result 'Volume' 'OS volume protection' 'PASS' ('{0} protected - {1}, {2}.' -f $osVol.MountPoint, $osVol.VolumeStatus, $osVol.EncryptionMethod)
    }
    elseif ($osVol.VolumeStatus -eq 'FullyEncrypted') {
        Add-Result 'Volume' 'OS volume protection' 'FAIL' ('{0} encrypted but protection SUSPENDED (protectors: {1}).' -f $osVol.MountPoint, ($protTypes -join ',')) 'Run: Resume-BitLocker -MountPoint C: (check for pending firmware/BIOS updates first).' 'Protection suspended'
    }
    elseif ($osVol.VolumeStatus -match 'InProgress') {
        Add-Result 'Volume' 'OS volume protection' 'WARN' ('{0} {1} ({2}%).' -f $osVol.MountPoint, $osVol.VolumeStatus, $osVol.EncryptionPercentage)
    }
    else {
        Add-Result 'Volume' 'OS volume protection' 'FAIL' ('{0} not protected - {1}.' -f $osVol.MountPoint, $osVol.VolumeStatus) 'Review conflicts/requirements sections and MDM event log.' 'OS drive not encrypted'
    }

    # Key protectors
    if ($osVol.VolumeStatus -ne 'FullyDecrypted') {
        if (-not ($protTypes -match '^Tpm')) {
            Add-Result 'Volume' 'TPM protector' 'FAIL' "No TPM-based protector (found: $($protTypes -join ','))." 'Add-BitLockerKeyProtector -MountPoint C: -TpmProtector' 'No TPM protector'
        }
        else {
            $tpmProt = ($protTypes -match '^Tpm') -join ','
            $pinNote = if ($tpmProt -match 'Pin') { 'user PIN set (TPM+PIN)' } else { 'TPM-only (no user PIN yet)' }
            Add-Result 'Volume' 'TPM protector' 'PASS' "$tpmProt - $pinNote"
        }

        if ($rpIds.Count -eq 0) {
            Add-Result 'Volume' 'Recovery password' 'FAIL' 'No numerical recovery password protector - nothing to escrow.' 'Add-BitLockerKeyProtector -MountPoint C: -RecoveryPasswordProtector' 'No recovery password'
        }
        elseif ($rpIds.Count -gt 1) {
            Add-Result 'Volume' 'Recovery password' 'WARN' ("{0} recovery passwords present ({1}) - confirm all are escrowed." -f $rpIds.Count, ($rpIds -join ', '))
        }
        else {
            Add-Result 'Volume' 'Recovery password' 'PASS' "ID $($rpIds[0])"
        }
    }

    # Fixed data drives
    foreach ($fd in ($allVols | Where-Object { $_.VolumeType -eq 'FixedData' })) {
        $st = if ($fd.ProtectionStatus -eq 'On') { 'PASS' } else { 'WARN' }
        Add-Result 'Volume' "Fixed drive $($fd.MountPoint)" $st ('{0}, Protection={1}, AutoUnlock={2}' -f $fd.VolumeStatus, $fd.ProtectionStatus, $fd.AutoUnlockEnabled)
    }
}
catch {
    Add-Result 'Volume' 'Get-BitLockerVolume' 'FAIL' "Unable to query BitLocker volumes: $($_.Exception.Message)"
}
#endregion

#region ---------- 3. Settings configuration ----------
Write-Log -Level SECTION -Message '3. SETTINGS CONFIGURATION'

$mdm  = Write-RegistryDump -Path $MdmBitLockerKey -Label 'Intune MDM BitLocker CSP (current)'
$fve  = Write-RegistryDump -Path $FveKey          -Label 'FVE policy key (written by GPO, MBAM and/or BitLocker CSP)'
$mbam = Write-RegistryDump -Path $MbamPolicyKey   -Label 'MBAM / MDOP policy'

$hasMdmPolicy = [bool]$mdm
if ($hasMdmPolicy) {
    Add-Result 'Config' 'Intune BitLocker policy' 'PASS' ('MDM BitLocker settings present: {0}' -f (($mdm.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' -and $_.Name -notlike '*_ProviderSet' -and $_.Name -notlike '*_WinningProvider' } | ForEach-Object { $_.Name }) -join ', '))
}
else {
    Add-Result 'Config' 'Intune BitLocker policy' 'WARN' 'No Intune BitLocker CSP settings found on the device.' 'Check policy assignment, device sync and MDM diagnostics.' 'No Intune BL policy'
}

# Key MDM values
$mdmRequireEnc   = if ($mdm) { $mdm.RequireDeviceEncryption } else { $null }
$mdmWarnOther    = if ($mdm) { $mdm.AllowWarningForOtherDiskEncryption } else { $null }
$mdmStdUser      = if ($mdm) { $mdm.AllowStandardUserEncryption } else { $null }
# ADMX-backed BitLocker CSP values are stored under the winning provider key, not under \current.
function Get-CspAdmxValue {
    param([string]$Name)
    if (-not $mdm) { return $null }
    $v = $mdm.$Name
    if ($v) { return $v }
    $prov = $mdm.("{0}_WinningProvider" -f $Name)
    if (-not $prov) { return $null }
    $pk = "HKLM:\SOFTWARE\Microsoft\PolicyManager\providers\$prov\default\Device\BitLocker"
    return (Get-RegValue $pk $Name)
}
$mdmEncXml       = Get-CspAdmxValue 'EncryptionMethodByDriveType'
$mdmStartupXml   = Get-CspAdmxValue 'SystemDrivesRequireStartupAuthentication'
$mdmRecoveryXml  = Get-CspAdmxValue 'SystemDrivesRecoveryOptions'
foreach ($n in 'EncryptionMethodByDriveType', 'SystemDrivesRequireStartupAuthentication', 'SystemDrivesRecoveryOptions') {
    $x = Get-CspAdmxValue $n
    Write-Log -Level DATA -Message ('CSP {0} = {1}' -f $n, $(if ($x) { $x } else { '<not set>' }))
}
$mdmRotation     = if ($mdm) { $mdm.ConfigureRecoveryPasswordRotation } else { $null }

$mdmOsEnc        = Get-CspDataValue $mdmEncXml @('EncryptionMethodWithXtsOsDropDown_Name')
$mdmPinUsage     = Get-CspDataValue $mdmStartupXml @('ConfigurePINUsageDropDown_Name', 'ConfigureTPMPINKeyUsageDropDown_Name')
$mdmReqAadBackup = Get-CspDataValue $mdmRecoveryXml @('OSRequireActiveDirectoryBackup_Name')
$silentMode      = ($mdmWarnOther -eq 0)

# Effective values from the FVE policy key (written by the CSP) - used where CSP XML is absent
$fvePinUse = if ($fve) { $fve.UseTPMPIN } else { $null }              # 0 = Do not allow, 1 = Require, 2 = Allow
$fveTpmUse = if ($fve) { $fve.UseTPM } else { $null }
$fveOsAad  = if ($fve) { $fve.OSActiveDirectoryBackup } else { $null }
if (-not $mdmOsEnc -and $fve -and $fve.EncryptionMethodWithXtsOs) { $mdmOsEnc = [string]$fve.EncryptionMethodWithXtsOs }

$pinMap = @{ 0 = 'Do not allow'; 1 = 'Require'; 2 = 'Allow' }
if ($null -ne $fvePinUse) {
    $pinTxt = $pinMap[[int]$fvePinUse]
    if ([int]$fvePinUse -eq 2) {
        Add-Result 'Config' 'Startup PIN policy' 'PASS' "TPM startup PIN = $pinTxt (silent TPM-only encryption + optional user PIN supported)."
    }
    elseif ([int]$fvePinUse -eq 1) {
        Add-Result 'Config' 'Startup PIN policy' 'WARN' "TPM startup PIN = Require - silent encryption cannot complete until a PIN is set." 'Set Compatible TPM startup PIN = Allow startup PIN with TPM.' 'PIN required'
    }
    else {
        Add-Result 'Config' 'Startup PIN policy' 'WARN' "TPM startup PIN = $pinTxt - users cannot add a TPM+PIN protector." 'Set Compatible TPM startup PIN = Allow startup PIN with TPM.' 'PIN not allowed'
    }
}
if ($hasMdmPolicy -and $fveOsAad -ne 1) {
    Add-Result 'Config' 'Entra ID escrow policy' 'WARN' 'OS drive recovery is not configured to save recovery information to Entra ID (FVE OSActiveDirectoryBackup not 1).' 'Enable OS drive recovery + Save BitLocker recovery information to Entra ID in the Intune policy.' 'No Entra escrow policy'
}
elseif ($fveOsAad -eq 1) {
    Add-Result 'Config' 'Entra ID escrow policy' 'PASS' ('OS recovery backup enabled (require-before-enable = {0}).' -f $(if ($fve.OSRequireActiveDirectoryBackup -eq 1) { 'Yes' } else { 'No' }))
}

Write-Log -Level DATA -Message ('MDM parsed: RequireDeviceEncryption={0} AllowWarningForOtherDiskEncryption={1} (silent={2}) AllowStandardUserEncryption={3} OSEncMethod={4} PINUsage={5} RequireBackupBeforeEnable={6} PasswordRotation={7}' -f `
        $mdmRequireEnc, $mdmWarnOther, $silentMode, $mdmStdUser, $mdmOsEnc, $mdmPinUsage, $mdmReqAadBackup, $mdmRotation)

if ($hasMdmPolicy -and $silentMode -and $mdmStdUser -ne 1) {
    Add-Result 'Config' 'Standard user silent encryption' 'WARN' 'Silent encryption configured but AllowStandardUserEncryption is not 1 - devices with standard-user primary users may not encrypt.' 'Set "Allow standard user encryption" = Allow in the Intune policy.' 'Std user encryption off'
}

# MBAM presence
$mbamSvc      = Get-Service -Name 'MBAMAgent' -ErrorAction SilentlyContinue
$mbamProduct  = Test-Path 'HKLM:\SOFTWARE\Microsoft\MBAM'
$hasMbam      = [bool]($mbam -or $mbamSvc -or $mbamProduct)
if ($hasMbam) {
    Add-Result 'Config' 'MBAM / MDOP' 'WARN' ('MBAM components detected (PolicyKey={0} AgentService={1} ProductKey={2}).' -f [bool]$mbam, [bool]$mbamSvc, $mbamProduct)
}
else {
    Add-Result 'Config' 'MBAM / MDOP' 'PASS' 'No MBAM agent or MDOP policy detected.'
}

# Group Policy sources for BitLocker settings
$gpoBitLocker = New-Object System.Collections.Generic.List[string]
if ($domainJoined -eq 'YES') {
    $gpXml = Join-Path $env:TEMP ('gpresult_{0}.xml' -f [guid]::NewGuid())
    try {
        & "$env:WINDIR\System32\gpresult.exe" /scope computer /x $gpXml /f 2>&1 | Out-Null
        if (Test-Path $gpXml) {
            [xml]$rsop = Get-Content -Path $gpXml -Raw
            $gpoNames = @{}
            foreach ($g in $rsop.SelectNodes("//*[local-name()='ComputerResults']/*[local-name()='GPO']")) {
                $gid = $g.SelectSingleNode(".//*[local-name()='Identifier']")
                $gnm = $g.SelectSingleNode("*[local-name()='Name']")
                if ($gid -and $gnm) { $gpoNames[$gid.InnerText] = $gnm.InnerText }
            }
            $pols = $rsop.SelectNodes("//*[local-name()='Policy'][*[local-name()='Category' and (contains(., 'BitLocker') or contains(., 'MBAM'))]]")
            foreach ($p in $pols) {
                $pName  = $p.SelectSingleNode("*[local-name()='Name']").InnerText
                $pState = $p.SelectSingleNode("*[local-name()='State']")
                $pGid   = $p.SelectSingleNode("*[local-name()='GPO']/*[local-name()='Identifier']")
                $src    = if ($pGid -and $gpoNames.ContainsKey($pGid.InnerText)) { $gpoNames[$pGid.InnerText] } else { 'unknown GPO' }
                $entry  = '{0} = {1} (GPO: {2})' -f $pName, $(if ($pState) { $pState.InnerText } else { '?' }), $src
                $gpoBitLocker.Add($entry)
                Write-Log -Level DATA -Message "GPO BitLocker setting: $entry"
            }
        }
        else {
            Write-Log -Level WARN -Message 'gpresult did not produce output (no DC line-of-sight?).'
        }
    }
    catch {
        Write-Log -Level WARN -Message "gpresult parsing failed: $($_.Exception.Message)"
    }
    finally {
        Remove-Item -Path $gpXml -Force -ErrorAction SilentlyContinue
    }
}

# Local Group Policy (Registry.pol)
$localPol = Join-Path $env:WINDIR 'System32\GroupPolicy\Machine\Registry.pol'
if (Test-Path $localPol) {
    $polText = [System.Text.Encoding]::Unicode.GetString([System.IO.File]::ReadAllBytes($localPol))
    if ($polText -match 'Policies\\Microsoft\\FVE') {
        $gpoBitLocker.Add('Local Group Policy (Registry.pol) contains FVE settings')
        Write-Log -Level DATA -Message 'Local Group Policy Registry.pol contains Software\Policies\Microsoft\FVE values.'
    }
}

if ($gpoBitLocker.Count -gt 0) {
    Add-Result 'Config' 'Group Policy BitLocker settings' 'WARN' ('{0} BitLocker/MBAM GPO setting(s) applied - see log for detail.' -f $gpoBitLocker.Count) '' 'GPO BL settings'
}
else {
    Add-Result 'Config' 'Group Policy BitLocker settings' 'PASS' 'No BitLocker/MBAM Group Policy settings detected.'
}

# MDMWinsOverGP (informational - does not govern BitLocker CSP)
$mdmWins = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\ControlPolicyConflict' 'MDMWinsOverGP'
Add-Result 'Config' 'MDMWinsOverGP' 'INFO' ("Value={0}. Note: applies to Policy CSP areas; do not rely on it to resolve BitLocker CSP vs GPO conflicts." -f $mdmWins)
#endregion

#region ---------- 4. Services ----------
Write-Log -Level SECTION -Message '4. SERVICES'

$svcChecks = @(
    @{ Name = 'BDESVC';                    Desc = 'BitLocker Drive Encryption Service'; Critical = $true;  MustRun = $false }
    @{ Name = 'dmwappushservice';          Desc = 'Device Management WAP Push';         Critical = $true;  MustRun = $false }
    @{ Name = 'IntuneManagementExtension'; Desc = 'Intune Management Extension';        Critical = $false; MustRun = $true  }
)
foreach ($s in $svcChecks) {
    $svc = Get-Service -Name $s.Name -ErrorAction SilentlyContinue
    if (-not $svc) {
        $st = if ($s.Critical) { 'FAIL' } else { 'WARN' }
        Add-Result 'Services' $s.Desc $st "Service '$($s.Name)' not found."
        continue
    }
    $detail = 'Status={0} StartType={1}' -f $svc.Status, $svc.StartType
    if ($svc.StartType -eq 'Disabled') {
        Add-Result 'Services' $s.Desc 'FAIL' "$detail - service is disabled." "Set-Service -Name $($s.Name) -StartupType Manual"
    }
    elseif ($s.MustRun -and $svc.Status -ne 'Running') {
        Add-Result 'Services' $s.Desc 'WARN' "$detail - expected Running." "Start-Service -Name $($s.Name)"
    }
    else {
        Add-Result 'Services' $s.Desc 'PASS' $detail
    }
}
# TPM Base Services - Get-Tpm success is the authoritative test of the TPM stack.
$tbsSvc = Get-Service -Name 'TBS' -ErrorAction SilentlyContinue
$tbsReg = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\TBS' -ErrorAction SilentlyContinue
if ($tbsSvc -and $tbsSvc.StartType -eq 'Disabled') {
    Add-Result 'Services' 'TPM Base Services' 'FAIL' 'TBS service is disabled.' 'Set-Service -Name TBS -StartupType Automatic' 'TBS disabled'
}
elseif ($tbsSvc) {
    Add-Result 'Services' 'TPM Base Services' 'PASS' ('Status={0} StartType={1}' -f $tbsSvc.Status, $tbsSvc.StartType)
}
elseif ($tpmOk) {
    Add-Result 'Services' 'TPM Base Services' 'INFO' ('TBS not returned by Get-Service (registry key present: {0}); TPM stack functional - Get-Tpm reports Ready.' -f [bool]$tbsReg)
}
else {
    Add-Result 'Services' 'TPM Base Services' 'WARN' ('TBS not returned by Get-Service (registry key present: {0}) and TPM not ready.' -f [bool]$tbsReg) '' 'TBS/TPM issue'
}

if ($mbamSvc) {
    Add-Result 'Services' 'MBAM Agent' 'WARN' ('MBAMAgent Status={0} StartType={1} - competing BitLocker management agent.' -f $mbamSvc.Status, $mbamSvc.StartType) 'Uninstall MBAM client once Intune owns BitLocker.' 'MBAM agent present'
}
#endregion

#region ---------- 5. Escrow to Entra ID ----------
Write-Log -Level SECTION -Message '5. RECOVERY KEY ESCROW (ENTRA ID)'

$since    = (Get-Date).AddDays(-$EventLookback)
$blEvents = @(Get-WinEvent -FilterHashtable @{ LogName = $BlMgmtLog; StartTime = $since } -ErrorAction SilentlyContinue)
$ev845    = @($blEvents | Where-Object { $_.Id -eq 845 })   # backup to Entra ID succeeded
$ev846    = @($blEvents | Where-Object { $_.Id -eq 846 })   # backup to Entra ID failed

Write-Log -Level DATA -Message ("BitLocker Management events (last {0} days): total={1} 845(success)={2} 846(failed)={3}" -f $EventLookback, $blEvents.Count, $ev845.Count, $ev846.Count)
foreach ($e in ($blEvents | Where-Object { $_.Id -in 845, 846 -or $_.LevelDisplayName -in 'Error', 'Warning' } | Select-Object -First 25)) {
    Write-Log -Level DATA -Message ('  {0:yyyy-MM-dd HH:mm:ss} ID={1} {2}: {3}' -f $e.TimeCreated, $e.Id, $e.LevelDisplayName, (($e.Message -replace '\s+', ' ').Trim()))
}

if ($aadJoined -ne 'YES') {
    Add-Result 'Escrow' 'Entra ID backup' 'FAIL' 'Device is not Entra joined - escrow to Entra ID is not possible.' '' 'Escrow: not joined'
}
elseif ($rpIds.Count -eq 0) {
    Add-Result 'Escrow' 'Entra ID backup' 'FAIL' 'No recovery password protector exists on the OS volume.' '' 'Escrow: no RP'
}
else {
    foreach ($id in $rpIds) {
        $bare    = $id.Trim('{', '}')
        $idShort = $bare.Substring(0, [Math]::Min(8, $bare.Length))
        $okEvt   = $ev845 | Where-Object { $_.Message -match [regex]::Escape($bare) } | Select-Object -First 1
        $failEvt = $ev846 | Where-Object { $_.Message -match [regex]::Escape($bare) } | Select-Object -First 1
        if ($okEvt) {
            Add-Result 'Escrow' "Protector $id" 'PASS' ('Backed up to Entra ID at {0:yyyy-MM-dd HH:mm} (event 845).' -f $okEvt.TimeCreated) '' "Escrow $idShort OK"
        }
        elseif ($failEvt) {
            Add-Result 'Escrow' "Protector $id" 'FAIL' ('Entra ID backup FAILED at {0:yyyy-MM-dd HH:mm} (event 846): {1}' -f $failEvt.TimeCreated, (($failEvt.Message -replace '\s+', ' ').Trim())) "Run: BackupToAAD-BitLockerKeyProtector -MountPoint $env:SystemDrive -KeyProtectorId '$id'" "Escrow $idShort FAILED"
        }
        elseif ($ev845.Count -gt 0) {
            Add-Result 'Escrow' "Protector $id" 'WARN' 'Event 845 exists but not for this protector ID (key may have been rotated/re-added).' "Run: BackupToAAD-BitLockerKeyProtector -MountPoint $env:SystemDrive -KeyProtectorId '$id'" "Escrow $idShort unverified"
        }
        else {
            Add-Result 'Escrow' "Protector $id" 'WARN' "No escrow evidence in the last $EventLookback days (log may have rolled over). Verify in Intune > Device > Recovery keys." "Run: BackupToAAD-BitLockerKeyProtector -MountPoint $env:SystemDrive -KeyProtectorId '$id'" "Escrow $idShort unverified"
        }
    }
}

if ($mdmReqAadBackup -eq 'true') {
    Add-Result 'Escrow' 'Require backup before enable' 'INFO' 'Policy requires recovery info to be stored before BitLocker is enabled - escrow failures will block encryption.'
}
#endregion

#region ---------- 6. Conflicts ----------
Write-Log -Level SECTION -Message '6. CONFLICT ANALYSIS'
$conflicts = 0

# 6a. MBAM vs Intune
if ($hasMbam -and $hasMdmPolicy) {
    $conflicts++
    Add-Result 'Conflict' 'MBAM vs Intune' 'FAIL' 'Both MBAM and Intune BitLocker policy are present - two management authorities.' 'Unlink MBAM GPO / remove MBAM client, keep one authority (Intune).' 'MBAM vs Intune'
}

# 6b. GPO vs Intune
if ($gpoBitLocker.Count -gt 0 -and $hasMdmPolicy) {
    $conflicts++
    Add-Result 'Conflict' 'Group Policy vs Intune' 'FAIL' ('BitLocker GPO settings applied alongside Intune policy: {0}' -f (($gpoBitLocker | Select-Object -First 5) -join ' | ')) 'Remove BitLocker settings from GPO (or exclude device) so Intune is the single source.' 'GPO vs Intune'
}

# 6c. Encryption method: MDM vs FVE vs actual volume
$fveOsEnc = if ($fve) { [string]$fve.EncryptionMethodWithXtsOs } else { $null }
if ($mdmOsEnc -and $fveOsEnc -and $mdmOsEnc -ne $fveOsEnc) {
    $conflicts++
    Add-Result 'Conflict' 'Encryption method (policy)' 'FAIL' ('MDM requires {0} but FVE policy key holds {1} - another source is overwriting.' -f $EncMap[$mdmOsEnc], $EncMap[$fveOsEnc]) 'Find and remove the competing GPO/MBAM setting.' 'Enc method policy mismatch'
}
if ($mdmOsEnc -and $osVol -and $osVol.VolumeStatus -ne 'FullyDecrypted') {
    $actual = $osVol.EncryptionMethod.ToString()
    if ($EncMap[$mdmOsEnc] -and $actual -ne $EncMap[$mdmOsEnc]) {
        $conflicts++
        Add-Result 'Conflict' 'Encryption method (volume)' 'FAIL' ('Volume encrypted with {0}; Intune requires {1}. Intune reports this as error/not compliant.' -f $actual, $EncMap[$mdmOsEnc]) 'Align the policy with the existing method, or plan decrypt/re-encrypt (escrow key first).' 'Enc method volume mismatch'
    }
    else {
        Add-Result 'Conflict' 'Encryption method (volume)' 'PASS' "Volume method $actual matches policy."
    }
}

# 6d. Startup PIN required vs silent encryption
$fvePin = $fvePinUse
if ($silentMode -and ($mdmPinUsage -eq '1' -or $fvePin -eq 1)) {
    $conflicts++
    Add-Result 'Conflict' 'Startup PIN vs silent encryption' 'FAIL' ('Silent encryption is enabled but a TPM+PIN is REQUIRED (MDM={0}, FVE UseTPMPIN={1}). Silent enablement cannot set a PIN.' -f $mdmPinUsage, $fvePin) 'Set startup PIN to Allowed/Blocked for silent, or use a user-driven PIN workflow.' 'PIN required vs silent'
}

# 6e. Policy requires encryption but volume unprotected
if ($mdmRequireEnc -eq 1 -and $osVol -and $osVol.ProtectionStatus -ne 'On') {
    $conflicts++
    Add-Result 'Conflict' 'Policy vs volume state' 'FAIL' ('RequireDeviceEncryption=1 but {0} protection is {1} ({2}).' -f $osVol.MountPoint, $osVol.ProtectionStatus, $osVol.VolumeStatus) 'Review requirement failures above and MDM diagnostics events below.' 'Policy requires enc, drive unprotected'
}

# 6f. AD DS backup required on a cloud-only device
$fveAdReq = if ($fve) { $fve.OSRequireActiveDirectoryBackup } else { $null }
if ($fveAdReq -eq 1 -and $domainJoined -ne 'YES' -and ($hasMbam -or $gpoBitLocker.Count -gt 0)) {
    $conflicts++
    Add-Result 'Conflict' 'AD DS backup requirement' 'FAIL' 'GPO/MBAM requires AD DS backup before enabling BitLocker on a non-domain-joined device.' 'Remove the GPO/MBAM recovery setting; use Intune recovery options with Entra ID backup.' 'AD DS backup req on cloud device'
}

# 6g. Suspended protection with reboot count
if ($osVol -and $osVol.ProtectionStatus -eq 'Off' -and $osVol.VolumeStatus -eq 'FullyEncrypted') {
    Add-Result 'Conflict' 'Suspended protection' 'WARN' 'Protection suspended - often caused by firmware/BIOS updates or third-party tools.' 'Resume-BitLocker after updates complete.'
}

# 6h. MDM diagnostics errors related to BitLocker
$mdmEvents = @(Get-WinEvent -FilterHashtable @{ LogName = $MdmDiagLog; Level = 2; StartTime = $since } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'BitLocker' })
if ($mdmEvents.Count -gt 0) {
    $conflicts++
    Add-Result 'Conflict' 'MDM policy errors' 'FAIL' ("{0} BitLocker-related MDM error event(s) in the last {1} days. Latest: {2}" -f $mdmEvents.Count, $EventLookback, (($mdmEvents[0].Message -replace '\s+', ' ').Trim())) 'Check for duplicate Endpoint Security + Device Configuration BitLocker policies and conflicting values in Intune.' 'MDM BitLocker errors'
    foreach ($e in ($mdmEvents | Select-Object -First 15)) {
        Write-Log -Level DATA -Message ('  {0:yyyy-MM-dd HH:mm:ss} ID={1}: {2}' -f $e.TimeCreated, $e.Id, (($e.Message -replace '\s+', ' ').Trim()))
    }
}

if ($conflicts -eq 0) {
    Add-Result 'Conflict' 'Overall' 'PASS' 'No local BitLocker policy conflicts detected.'
}
Add-Result 'Conflict' 'Intune-side duplicates' 'INFO' 'Duplicate Endpoint Security / Device Configuration assignments are only visible in Intune (Device > Device configuration > per-setting status).'
#endregion

#region ---------- Summary & exit ----------
Write-Log -Level SECTION -Message 'SUMMARY'
$fail = @($Results | Where-Object { $_.Status -eq 'FAIL' })
$warn = @($Results | Where-Object { $_.Status -eq 'WARN' })
$pass = @($Results | Where-Object { $_.Status -eq 'PASS' })

$statusWord = if ($fail.Count -gt 0) { 'NON-COMPLIANT' } elseif ($warn.Count -gt 0) { 'WARNINGS' } else { 'HEALTHY' }

# OS volume token: "OS C: On XtsAes256 TPM+RP"
if ($osVol) {
    $protToken = @()
    if ($protTypes -match '^Tpm') { $protToken += 'TPM' }
    if ($rpIds.Count -gt 0)       { $protToken += 'RP' }
    if ($protToken.Count -eq 0)   { $protToken += 'none' }
    $osToken = 'OS {0} {1} {2} {3}' -f $osVol.MountPoint, $osVol.ProtectionStatus, $osVol.EncryptionMethod, ($protToken -join '+')
    if ($osVol.VolumeStatus -match 'InProgress') { $osToken += (' {0}%' -f $osVol.EncryptionPercentage) }
}
else {
    $osToken = 'OS volume: unknown'
}

# Escrow token
$escrowRes = @($Results | Where-Object { $_.Category -eq 'Escrow' -and $_.Status -ne 'INFO' })
$escrowToken = 'OK'
if ($escrowRes.Count -eq 0) { $escrowToken = 'n/a' }
elseif (@($escrowRes | Where-Object { $_.Status -eq 'FAIL' }).Count -gt 0) { $escrowToken = 'FAILED' }
elseif (@($escrowRes | Where-Object { $_.Status -eq 'WARN' }).Count -gt 0) { $escrowToken = 'UNVERIFIED' }

# Conflict token
$conflictNames = @($Results | Where-Object { $_.Category -eq 'Conflict' -and $_.Status -eq 'FAIL' } | ForEach-Object { $_.Short })
$conflictToken = if ($conflictNames.Count -gt 0) { $conflictNames -join ', ' } else { 'None' }

# Issues token (FAIL first, then WARN) - short labels only
$issueItems = @($fail + $warn | ForEach-Object { '[{0}] {1}' -f $_.Status.Substring(0, 1), $_.Short })

$head = 'BitLocker {0} (F:{1} W:{2} P:{3}) | {4} | Escrow: {5} | Conflicts: {6}' -f `
    $statusWord, $fail.Count, $warn.Count, $pass.Count, $osToken, $escrowToken, $conflictToken
$tail = ' | Log: ' + (Split-Path -Path $LogFile -Leaf)

# Fit issues into the Intune output limit, appending "+N more" if needed
$issueText = ''
if ($issueItems.Count -gt 0) {
    $budget = $MaxStdOut - $head.Length - $tail.Length - 30
    $kept   = New-Object System.Collections.Generic.List[string]
    $used   = 0
    foreach ($item in $issueItems) {
        if (($used + $item.Length + 2) -gt $budget) { break }
        $kept.Add($item)
        $used += $item.Length + 2
    }
    $issueText = ' | Issues: ' + ($kept -join '; ')
    $more = $issueItems.Count - $kept.Count
    if ($more -gt 0) { $issueText += "; +$more more (see log)" }
}
$stdout = $head + $issueText + $tail
if ($stdout.Length -gt $MaxStdOut) { $stdout = $stdout.Substring(0, $MaxStdOut - 4) + ' ...' }

# ---- Full detail to log ----
Write-Log -Message "Intune output: $stdout"

$table = $Results | Format-Table Category, Check, Status, Detail -AutoSize -Wrap | Out-String -Width 250
[System.IO.File]::AppendAllText($LogFile, $table, $Utf8)

$actions = @($fail + $warn | Where-Object { $_.Fix })
if ($actions.Count -gt 0) {
    Write-Log -Level SECTION -Message 'ACTION LIST'
    $n = 0
    foreach ($a in $actions) {
        $n++
        Write-Log -Message ('{0,2}. [{1}] {2} -> {3}' -f $n, $a.Status, $a.Short, $a.Fix)
    }
}
Write-Log -Level SECTION -Message ('END - exit code {0}' -f $(if ($fail.Count -gt 0 -or ($FailOnWarning -and $warn.Count -gt 0)) { 1 } else { 0 }))

# ---- Condensed line to Intune ----
Write-Output $stdout

if ($fail.Count -gt 0 -or ($FailOnWarning -and $warn.Count -gt 0)) { exit 1 }
exit 0
#endregion
