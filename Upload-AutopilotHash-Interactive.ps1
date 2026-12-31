# AUTOPILOT-HASH-UPLOAD v2
#Requires -Version 5.1
<#
.SYNOPSIS
    Registers this PC in Windows Autopilot straight from OOBE, waits for the
    deployment profile, then restarts into the Autopilot enrollment.

.DESCRIPTION
    Talks to Microsoft Graph directly. Nothing is installed on the PC for the
    default sign-in: no NuGet provider, no PSGallery scripts, no Graph modules.

    Steps: check network -> read hardware hash -> sign in -> confirm tenant ->
    register (or fix the group tag if already registered) -> wait for profile ->
    restart.

.PARAMETER GroupTag
    Autopilot group tag. If omitted, you are asked after sign-in.

.PARAMETER TenantId
    Tenant domain or GUID, e.g. contoso.com. Locks the sign-in to that tenant
    and skips the "is this the right tenant?" question.

.PARAMETER SignIn
    Ask    = show the menu (default)
    Code   = show a code here, sign in on a phone or another PC
    Window = Microsoft sign-in window on this PC (downloads one Graph module)
    Csv    = no sign-in, save a CSV for manual import in Intune

.PARAMETER CsvFolder
    Where the CSV goes. Default: first USB drive, otherwise the log folder.

.PARAMETER RestartAfter
    Restart once the profile is assigned even if this PC is not in OOBE.

.PARAMETER NoRestart
    Never restart.

.NOTES
    Exit codes: 0 = registered, profile assigned
                1 = failed
                2 = registered, but no profile assigned yet
                3 = CSV saved, nothing uploaded
    Log: C:\ProgramData\AutopilotUpload\upload.log
#>
[CmdletBinding()]
param(
    [string]$GroupTag,
    [string]$TenantId = 'organizations',
    [ValidateSet('Ask', 'Code', 'Window', 'Csv')]
    [string]$SignIn = 'Ask',
    [string]$CsvFolder,
    [switch]$RestartAfter,
    [switch]$NoRestart,
    [int]$ImportTimeoutMinutes = 20,
    [int]$ProfileTimeoutMinutes = 30,
    [string]$LogPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# PowerShell 7 module paths leaking into Windows PowerShell 5.1 break built-in modules.
if ($PSVersionTable.PSEdition -ne 'Core') {
    $env:PSModulePath = (@($env:PSModulePath -split ';') | Where-Object { $_ -and $_ -notmatch '\\PowerShell\\7' }) -join ';'
}

$script:LoginHost = 'https://login.microsoftonline.com'
# Beta is used because deploymentProfileAssignmentStatus is not exposed in v1.0.
$script:GraphRoot = 'https://graph.microsoft.com/beta'
# "Microsoft Graph Command Line Tools", Microsoft's own public client.
$script:ClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
# The only two permissions requested.
$script:Scopes = @('DeviceManagementServiceConfig.ReadWrite.All', 'User.Read')
$script:Token = $null
$script:UseMg = $false

$dataRoot = $env:ProgramData
if (-not $dataRoot) { $dataRoot = [IO.Path]::GetTempPath() }
$script:WorkFolder = Join-Path $dataRoot 'AutopilotUpload'
if (-not $LogPath) { $LogPath = Join-Path $script:WorkFolder 'upload.log' }

#region Output helpers
function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    Write-Host $Message -ForegroundColor $Color
    try { Add-Content -Path $LogPath -Encoding UTF8 -Value ('[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date), $Message) } catch { Write-Verbose 'Log write failed.' }
}

function Write-Step {
    param([int]$Number, [string]$Text)
    Write-Host ''
    Write-Log "[$Number/6] $Text" 'Cyan'
}

function Read-YesNo {
    # Enter means yes.
    param([string]$Question)
    $answer = Read-Host "$Question [Y/n]"
    return ("$answer".Trim() -notmatch '^(n|no)$')
}
#endregion

#region Environment
function Test-IsAdmin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { return $true }   # cannot tell; reading the hash will fail clearly if not
}

function Test-InOobe {
    if ("$env:USERNAME" -like 'defaultuser*') { return $true }
    try { return ((Get-ItemProperty -Path 'HKLM:\SYSTEM\Setup' -Name OOBEInProgress).OOBEInProgress -eq 1) }
    catch { return $false }
}

function Test-Network {
    # 1. Captive portal and clock check over plain HTTP (works even if the clock is wrong).
    try {
        $probe = Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 15
        if ("$($probe.Content)" -notmatch 'Microsoft Connect Test') {
            Write-Log 'WARNING: this network shows a login page. Complete the Wi-Fi sign-in first.' 'Yellow'
        }
        $serverTime = [DateTimeOffset]::Parse("$(@($probe.Headers['Date'])[0])", [Globalization.CultureInfo]::InvariantCulture)
        $skew = [Math]::Abs(([DateTimeOffset]::UtcNow - $serverTime).TotalMinutes)
        if ($skew -gt 5) {
            Write-Log ("Clock is off by {0:N0} minutes. Syncing time..." -f $skew) 'Yellow'
            try {
                Start-Service w32time
                & w32tm.exe /resync /force | Out-Null
            }
            catch { Write-Log 'WARNING: time sync failed. If sign-in fails, set the date and time manually.' 'Yellow' }
        }
    }
    catch { Write-Verbose "Connectivity probe skipped: $($_.Exception.Message)" }

    # 2. The endpoint that actually matters.
    try {
        $config = Invoke-RestMethod -Uri "$script:LoginHost/organizations/v2.0/.well-known/openid-configuration" -UseBasicParsing -TimeoutSec 30
        if ($config.token_endpoint) { return $true }
        Write-Log 'The network answered with its own page instead of Microsoft.' 'Yellow'
        return $false
    }
    catch {
        Write-Log "Cannot reach login.microsoftonline.com: $($_.Exception.Message)" 'Yellow'
        return $false
    }
}

function Get-DeviceHash {
    $serial = "$((Get-CimInstance -ClassName Win32_BIOS).SerialNumber)".Trim()
    $detail = $null
    try {
        $detail = Get-CimInstance -Namespace 'root/cimv2/mdm/dmmap' -ClassName 'MDM_DevDetail_Ext01' -Filter "InstanceID='Ext' AND ParentID='./DevDetail'"
    }
    catch { throw "Could not read the hardware hash. Run from an administrator prompt. ($($_.Exception.Message))" }

    if (-not $detail -or -not $detail.DeviceHardwareData) { throw 'Windows returned an empty hardware hash. Restart the PC and try again.' }
    if (-not $serial) { throw 'This PC has no serial number in BIOS, so Autopilot cannot register it. Contact the manufacturer.' }

    $system = Get-CimInstance -ClassName Win32_ComputerSystem
    [pscustomobject]@{
        Serial = $serial
        Hash   = $detail.DeviceHardwareData
        Make   = "$($system.Manufacturer)".Trim()
        Model  = "$($system.Model)".Trim()
    }
}
#endregion

#region HTTP and Graph
function Get-HttpError {
    # Normalises web errors from Windows PowerShell 5.1, PowerShell 7 and Invoke-MgGraphRequest.
    param($ErrorRecord)
    $status = 0; $text = ''; $retryAfter = 0
    $response = $ErrorRecord.Exception.Response
    if ($response) {
        try { $status = [int]$response.StatusCode } catch { $status = 0 }
        try {
            if ($response.Headers.RetryAfter) { $retryAfter = [int]$response.Headers.RetryAfter.Delta.TotalSeconds }
            else { $retryAfter = [int]$response.Headers['Retry-After'] }
        }
        catch { $retryAfter = 0 }
    }
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { $text = $ErrorRecord.ErrorDetails.Message }
    elseif ($response -and $response.PSObject.Methods['GetResponseStream']) {
        try {
            $stream = $response.GetResponseStream()
            if ($stream.CanSeek) { $stream.Position = 0 }
            $text = (New-Object IO.StreamReader($stream)).ReadToEnd()
        }
        catch { $text = '' }
    }

    $code = ''; $message = $ErrorRecord.Exception.Message
    $start = $text.IndexOf('{')
    if ($start -ge 0) {
        try {
            $json = $text.Substring($start) | ConvertFrom-Json
            if ($json.error -is [string]) { $code = $json.error; $message = $json.error_description }
            elseif ($json.error) { $code = $json.error.code; $message = $json.error.message }
        }
        catch { Write-Verbose 'Error body was not JSON.' }
    }
    [pscustomobject]@{ Status = $status; Code = "$code"; Message = "$message"; RetryAfter = $retryAfter }
}

function Invoke-Graph {
    param(
        [ValidateSet('GET', 'POST', 'DELETE')][string]$Method = 'GET',
        [string]$Path,
        $Body,
        [switch]$AllowNotFound
    )
    $uri = "$script:GraphRoot/$Path"
    $json = $null
    if ($null -ne $Body) { $json = $Body | ConvertTo-Json -Depth 5 -Compress }

    for ($attempt = 1; ; $attempt++) {
        try {
            if ($script:UseMg) {
                $call = @{ Method = $Method; Uri = $uri; OutputType = 'PSObject' }
                if ($json) { $call.Body = $json; $call.ContentType = 'application/json' }
                return Invoke-MgGraphRequest @call
            }
            $call = @{ Method = $Method; Uri = $uri; Headers = @{ Authorization = "Bearer $script:Token" }; UseBasicParsing = $true; TimeoutSec = 60 }
            if ($json) { $call.Body = [Text.Encoding]::UTF8.GetBytes($json); $call.ContentType = 'application/json; charset=utf-8' }
            return Invoke-RestMethod @call
        }
        catch {
            $err = Get-HttpError $_
            if ($err.Status -eq 404 -and $AllowNotFound) { return $null }

            # A POST whose fate is unknown is not repeated, so nothing is registered twice.
            $retryable = @(429, 503) -contains $err.Status
            if ($Method -ne 'POST') { $retryable = $retryable -or $err.Status -eq 0 -or $err.Status -ge 500 }
            if ($retryable -and $attempt -lt 6) {
                Start-Sleep -Seconds ([Math]::Max($err.RetryAfter, 5 * $attempt))
                continue
            }
            if ($err.Status -eq 401) { throw 'The sign-in expired or was rejected. Run the script again.' }
            if ($err.Status -eq 403) {
                throw 'Access denied by Intune. The account needs the Intune Administrator role, or a custom role with the "Enrollment programs" permissions. If you use PIM, activate the role first and sign in again.'
            }
            throw "Graph $Method failed ($($err.Status) $($err.Code)): $($err.Message)"
        }
    }
}
#endregion

#region Sign-in
function Connect-WithCode {
    # Returns 'ok', or 'switch' if the technician wants the sign-in window instead.
    $scopeText = ($script:Scopes | ForEach-Object { "https://graph.microsoft.com/$_" }) -join ' '
    try {
        $device = Invoke-RestMethod -Method POST -UseBasicParsing -Uri "$script:LoginHost/$TenantId/oauth2/v2.0/devicecode" -Body @{ client_id = $script:ClientId; scope = $scopeText }
    }
    catch { throw "Microsoft did not start the sign-in: $(("$((Get-HttpError $_).Message)" -split '[\r\n]')[0])" }
    if (-not $device.user_code) { throw 'Microsoft did not return a sign-in code. Check the internet connection and run again.' }

    Write-Host ''
    Write-Host '   On your phone or another PC, open:  ' -NoNewline; Write-Host $device.verification_uri -ForegroundColor Green
    Write-Host '   Enter this code:                    ' -NoNewline; Write-Host $device.user_code -ForegroundColor Green
    Write-Host ''
    Write-Host '   Waiting for sign-in... (blocked by your company? press W for the sign-in window)'

    $interval = [Math]::Max(5, [int]$device.interval)
    $polls = [Math]::Floor([int]$device.expires_in / $interval)
    for ($i = 0; $i -lt $polls; $i++) {
        for ($s = 0; $s -lt $interval; $s++) {
            Start-Sleep -Seconds 1
            $key = $null
            try { if ([Console]::KeyAvailable) { $key = [Console]::ReadKey($true).KeyChar } } catch { $key = $null }
            if ("$key" -eq 'w') { return 'switch' }
        }
        try {
            $token = Invoke-RestMethod -Method POST -UseBasicParsing -Uri "$script:LoginHost/$TenantId/oauth2/v2.0/token" -Body @{
                grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; client_id = $script:ClientId; device_code = $device.device_code
            }
            $script:Token = $token.access_token
            return 'ok'
        }
        catch {
            $err = Get-HttpError $_
            if ($err.Code -eq 'authorization_pending' -or $err.Status -eq 0 -or $err.Status -ge 500) { continue }
            if ($err.Code -eq 'slow_down') { $interval += 5; continue }
            if ($err.Code -eq 'expired_token') { break }
            Write-Log "Code sign-in was refused: $($err.Code) $((("$($err.Message)") -split "`n")[0])" 'Yellow'
            if (Read-YesNo 'Use the sign-in window on this PC instead?') { return 'switch' }
            throw 'Sign-in was not completed.'
        }
    }
    throw 'The sign-in code expired. Run the script again.'
}

function Import-GraphAuthModule {
    $name = 'Microsoft.Graph.Authentication'
    if (Get-Module -ListAvailable -Name $name) { Import-Module $name; return }

    # Downloaded as a plain package: no NuGet provider and no PSGallery prompts.
    Write-Log "Downloading $name (one time, about a minute)..."
    $folder = Join-Path $script:WorkFolder "modules\$name"
    $zip = Join-Path $script:WorkFolder "$name.zip"
    if (Test-Path $folder) { Remove-Item $folder -Recurse -Force }
    Invoke-WebRequest -Uri "https://www.powershellgallery.com/api/v2/package/$name" -OutFile $zip -UseBasicParsing
    Expand-Archive -Path $zip -DestinationPath $folder -Force
    Remove-Item $zip -Force

    # Only load it if Microsoft really signed it.
    foreach ($file in (Get-ChildItem $folder -Recurse -Include '*.psd1', '*.psm1', '*.dll')) {
        $signature = Get-AuthenticodeSignature -FilePath $file.FullName
        $byMicrosoft = $signature.Status -eq 'Valid' -and $signature.SignerCertificate.Subject -match 'O=Microsoft Corporation'
        # Bundled third-party DLLs have other signers; those only must not be altered.
        $mustBeMicrosoft = $file.Extension -ne '.dll' -or $file.Name -like 'Microsoft.Graph.*'
        if ("$($signature.Status)" -eq 'HashMismatch' -or ($mustBeMicrosoft -and -not $byMicrosoft)) {
            throw "$($file.Name) is not validly signed by Microsoft. The module was not loaded."
        }
    }
    Import-Module (Join-Path $folder "$name.psd1")
}

function Connect-WithWindow {
    Import-GraphAuthModule
    Write-Log 'Opening the Microsoft sign-in window. If you do not see it, press Alt+Tab.' 'Yellow'
    $connect = @{ Scopes = $script:Scopes; ContextScope = 'Process'; NoWelcome = $true }
    if ($TenantId -ne 'organizations') { $connect.TenantId = $TenantId }
    Connect-MgGraph @connect | Out-Null
    $script:UseMg = $true
}

function Confirm-Tenant {
    $org = @((Invoke-Graph -Path 'organization?$select=id,displayName,verifiedDomains').value)[0]
    $domain = ($org.verifiedDomains | Where-Object { $_.isDefault } | Select-Object -First 1).name
    Write-Log "Signed in to tenant: $($org.displayName) ($domain)" 'Green'
    if ($TenantId -eq 'organizations' -and -not (Read-YesNo '   Register this PC in this tenant?')) {
        throw 'Stopped: wrong tenant. Nothing was uploaded.'
    }
}
#endregion

#region Autopilot
function Find-AutopilotDevice {
    param([string]$Serial, [string]$Id)
    $path = 'deviceManagement/windowsAutopilotDeviceIdentities'
    if (-not $Id) {
        $filter = [uri]::EscapeDataString("contains(serialNumber,'$($Serial.Replace("'", "''"))')")
        $match = @((Invoke-Graph -Path "$path`?`$filter=$filter").value) | Where-Object { $_ -and "$($_.serialNumber)".Trim() -eq $Serial } | Select-Object -First 1
        if (-not $match) { return $null }
        $Id = $match.id
    }
    # Only the single-device call can return the profile together with its status.
    return Invoke-Graph -Path "$path/$Id`?`$expand=deploymentProfile" -AllowNotFound
}

function Read-GroupTag {
    param($Existing)
    # A mistyped tag is the usual reason a PC never gets its profile, so show the ones in use.
    $used = @(); $next = 'deviceManagement/windowsAutopilotDeviceIdentities?$top=500'
    try {
        $all = @()
        for ($page = 1; $next -and $page -le 10; $page++) {
            $result = Invoke-Graph -Path $next
            $all += @($result.value)
            $next = "$($result.'@odata.nextLink')".Replace("$script:GraphRoot/", '')
        }
        $used = @($all | Where-Object { $_.groupTag } | Group-Object groupTag | Sort-Object Count -Descending)
        if ($used) { Write-Host "   Tags already in use: $(($used | Select-Object -First 12 | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', ')" }
    }
    catch { Write-Verbose 'Could not list group tags.' }

    $prompt = '   Group tag [Enter = none]'
    if ($Existing) {
        $current = $Existing.groupTag
        if (-not $current) { $current = '(none)' }
        $prompt = "   Group tag [Enter = keep $current]"
    }
    while ($true) {
        $tag = "$(Read-Host $prompt)".Trim()
        # $next is only left over in very large tenants, where the list is incomplete.
        if (-not $tag -or -not $used -or $next -or @($used.Name) -contains $tag) { return $tag }
        if (Read-YesNo "   No other PC uses the tag '$tag'. Use it anyway?") { return $tag }
    }
}

function Import-DeviceHash {
    # Returns the Autopilot registration ID, or '' if the tenant already owns the PC.
    param($Device, [string]$Tag)
    $path = 'deviceManagement/importedWindowsAutopilotDeviceIdentities'
    $import = Invoke-Graph -Method POST -Path $path -Body ([ordered]@{
            '@odata.type'      = '#microsoft.graph.importedWindowsAutopilotDeviceIdentity'
            groupTag           = $Tag
            serialNumber       = $Device.Serial
            productKey         = ''
            hardwareIdentifier = $Device.Hash
        })
    Write-Log 'Hash uploaded. Microsoft is processing it (usually 2 to 5 minutes)...'

    $state = $null
    $polls = $ImportTimeoutMinutes * 6
    for ($i = 1; $i -le $polls; $i++) {
        Start-Sleep -Seconds 10
        $state = (Invoke-Graph -Path "$path/$($import.id)").state
        if (@('complete', 'error', 'partial') -contains $state.deviceImportStatus) { break }
        if ($i % 6 -eq 0) { Write-Host "   ...still processing ($($i / 6) min)" }
    }

    if (@('complete', 'error', 'partial') -notcontains $state.deviceImportStatus) {
        throw "Microsoft did not finish processing in $ImportTimeoutMinutes minutes. Check Intune > Devices > Enrollment > Windows Autopilot > Devices for $($Device.Serial) before trying again."
    }
    try { Invoke-Graph -Method DELETE -Path "$path/$($import.id)" -AllowNotFound | Out-Null } catch { Write-Verbose 'Import record cleanup failed.' }

    if ($state.deviceImportStatus -eq 'complete') { return "$($state.deviceRegistrationId)" }
    switch ("$($state.deviceErrorCode)") {
        '806' { Write-Log 'Microsoft says this PC is already registered in this tenant.' 'Yellow'; return '' }
        '808' { throw 'This PC is registered in ANOTHER tenant (808 ZtdDeviceAssignedToOtherTenant). The previous owner must remove it from their Autopilot devices, or Microsoft Support can remove it with proof of purchase.' }
        default { throw "Registration failed: $($state.deviceErrorCode) $($state.deviceErrorName)" }
    }
}

function Start-AutopilotSync {
    # Best effort. Intune refuses a second sync within about 10 minutes, which is fine.
    try { Invoke-Graph -Method POST -Path 'deviceManagement/windowsAutopilotSettings/sync' | Out-Null } catch { Write-Verbose 'Sync request was not accepted.' }
}

function Wait-Registration {
    param([string]$Serial, [string]$Id)
    for ($i = 1; $i -le 30; $i++) {
        $found = $null
        if ($Id) { $found = Find-AutopilotDevice -Id $Id }
        if (-not $found) { $found = Find-AutopilotDevice -Serial $Serial }
        if ($found) { return $found }
        if ($i -eq 1) { Start-AutopilotSync }
        Start-Sleep -Seconds 20
    }
    return $null
}

function Wait-DeploymentProfile {
    # PreviousProfileId is set after a tag change: the old profile stays assigned for a
    # while, so give the new one five minutes to replace it.
    param([string]$Id, [string]$PreviousProfileId)
    $polls = $ProfileTimeoutMinutes * 3
    for ($i = 1; $i -le $polls; $i++) {
        $device = Find-AutopilotDevice -Id $Id
        if ("$($device.deploymentProfileAssignmentStatus)" -like 'assigned*') {
            $same = $PreviousProfileId -and "$($device.deploymentProfile.id)" -eq $PreviousProfileId
            if (-not $same -or $i -gt 15) {
                return [pscustomobject]@{ Name = "$($device.deploymentProfile.displayName)"; Unchanged = [bool]$same }
            }
        }
        if ("$($device.deploymentProfileAssignmentStatus)" -eq 'failed') {
            throw "Intune could not assign the profile: $($device.deploymentProfileAssignmentDetailedStatus)"
        }
        if ($i % 6 -eq 0) { Write-Host "   ...waiting for a profile ($($i / 3) min). Dynamic groups can be slow." }
        Start-Sleep -Seconds 20
    }
    return $null
}

function Save-HashCsv {
    param($Device, [string]$Tag)
    $folder = $CsvFolder
    if (-not $folder) {
        $usb = $null
        try { $usb = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=2' | Where-Object { $_.Size })[0].DeviceID } catch { $usb = $null }
        if ($usb) { $folder = "$usb\AutopilotHash" } else { $folder = $script:WorkFolder }
    }
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $file = Join-Path $folder (($Device.Serial -replace '[^A-Za-z0-9._-]', '_') + '.csv')
    Set-Content -Path $file -Encoding ASCII -Value @(
        'Device Serial Number,Windows Product ID,Hardware Hash,Group Tag'
        "$($Device.Serial),,$($Device.Hash),$Tag"
    )
    return $file
}
#endregion

function Invoke-Main {
    New-Item -ItemType Directory -Force -Path $script:WorkFolder, (Split-Path $LogPath) | Out-Null
    Write-Host ''
    Write-Log '=== Windows Autopilot registration v2 ===' 'White'
    if (-not (Test-IsAdmin)) { throw 'Run this from an administrator prompt (Shift+F10 at OOBE already is one).' }

    Write-Step 1 'Reading this PC'
    $device = Get-DeviceHash
    Write-Log "$($device.Make) $($device.Model), serial $($device.Serial)"

    Write-Step 2 'Signing in'
    $mode = $SignIn
    if ($mode -ne 'Csv' -and -not (Test-Network)) {
        Write-Log 'No internet. Connect Wi-Fi or LAN and run again, or save a CSV now.' 'Yellow'
        if (-not (Read-YesNo 'Save a CSV instead?')) { throw 'No internet connection.' }
        $mode = 'Csv'
    }
    if ($mode -eq 'Ask') {
        Write-Host '   1  Code: sign in on your phone or another PC (default, nothing installed here)'
        Write-Host '   2  Window: sign in on this PC (use if your company blocks code sign-in)'
        Write-Host '   3  CSV: no sign-in, save a file for manual import'
        switch ("$(Read-Host '   Choose [1]')".Trim()) { '2' { $mode = 'Window' } '3' { $mode = 'Csv' } default { $mode = 'Code' } }
    }
    if ($mode -eq 'Csv') {
        $tag = $GroupTag
        if (-not $tag) { $tag = "$(Read-Host '   Group tag [Enter = none]')".Trim() }
        $file = Save-HashCsv -Device $device -Tag $tag
        Write-Log "CSV saved: $file" 'Green'
        Write-Log 'Import it in Intune > Devices > Enrollment > Windows Autopilot > Devices > Import. Do not open it in Excel first.'
        return 3
    }
    if ($mode -eq 'Code' -and (Connect-WithCode) -eq 'switch') { $mode = 'Window' }
    if ($mode -eq 'Window') { Connect-WithWindow }
    Confirm-Tenant

    Write-Step 3 'Checking for an existing registration'
    $record = Find-AutopilotDevice -Serial $device.Serial
    if ($record) { Write-Log "Already registered in this tenant (group tag: '$($record.groupTag)')." 'Yellow' }
    else { Write-Log 'Not registered yet.' }

    Write-Step 4 'Registering'
    $tag = "$GroupTag".Trim()
    if (-not $tag) { $tag = Read-GroupTag -Existing $record }
    if ($tag -match '[",]') { throw 'A group tag cannot contain quotes or commas.' }

    $previousProfileId = ''
    if (-not $record) {
        $registrationId = Import-DeviceHash -Device $device -Tag $tag
        $record = Wait-Registration -Serial $device.Serial -Id $registrationId
        if (-not $record -and -not $registrationId) {
            throw "Microsoft says this PC is already registered here, but Intune does not list it. Check Intune > Devices > Enrollment > Windows Autopilot > Devices for $($device.Serial), select Sync there, and run again in 15 minutes. If it never appears, open a case with Microsoft Support."
        }
        if (-not $record) {
            throw "Microsoft accepted the PC but it is not listed in Intune yet. In 15 minutes check Intune > Devices > Enrollment > Windows Autopilot > Devices for $($device.Serial)."
        }
        Write-Log 'Registered in Windows Autopilot.' 'Green'
    }
    if ($tag -and "$($record.groupTag)" -ne $tag) {
        Invoke-Graph -Method POST -Path "deviceManagement/windowsAutopilotDeviceIdentities/$($record.id)/updateDeviceProperties" -Body @{ groupTag = $tag } | Out-Null
        Write-Log "Group tag changed: '$($record.groupTag)' -> '$tag'" 'Green'
        $previousProfileId = "$($record.deploymentProfile.id)"
        Start-AutopilotSync
    }

    Write-Step 5 'Waiting for the deployment profile'
    $assigned = Wait-DeploymentProfile -Id $record.id -PreviousProfileId $previousProfileId
    if (-not $assigned) {
        Write-Log "The PC is registered, but no deployment profile was assigned in $ProfileTimeoutMinutes minutes." 'Yellow'
        $rule = '(device.devicePhysicalIDs -any (_ -startsWith "[ZTDid]"))'
        $effectiveTag = $tag
        if (-not $effectiveTag) { $effectiveTag = $record.groupTag }
        if ($effectiveTag) { $rule = "(device.devicePhysicalIds -any (_ -eq ""[OrderID]:$effectiveTag""))" }
        Write-Log "Check in Intune that a deployment profile is assigned to a dynamic device group with this rule: $rule"
        Write-Log 'Do not continue OOBE yet. Fix the group, wait for "Assigned" in Intune, then restart this PC.'
        return 2
    }
    Write-Log "Profile assigned: $($assigned.Name)" 'Green'

    Write-Step 6 'Finishing'
    $restart = -not $NoRestart -and ($RestartAfter -or (Test-InOobe))
    if ($assigned.Unchanged) {
        Write-Log 'The profile did not change after the tag change. Make sure this is the one you want.' 'Yellow'
        $restart = $restart -and (Read-YesNo 'Restart now with this profile?')
    }
    if ($restart) {
        Write-Log 'Done. Restarting in 10 seconds. The Autopilot sign-in page comes next.' 'Green'
        & shutdown.exe /r /t 10 | Out-Null
    }
    elseif (Test-InOobe) { Write-Log 'Done. Restart this PC to start Autopilot.' 'Green' }
    else { Write-Log 'Done. Windows is already set up on this PC, so Autopilot runs after the next reset (Settings > System > Recovery > Reset this PC).' 'Green' }
    return 0
}

$exitCode = 1
try {
    $exitCode = @(Invoke-Main)[-1]
}
catch {
    Write-Host ''
    Write-Log "FAILED: $($_.Exception.Message)" 'Red'
}
finally {
    if ($script:UseMg) { try { Disconnect-MgGraph | Out-Null } catch { Write-Verbose 'Disconnect failed.' } }
    $script:Token = $null
}
exit $exitCode
