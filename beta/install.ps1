# KeplerCrew client installer and updater (beta channel).
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (irm https://get.keplercrew.com/beta/install.ps1)"
# Running it again updates an existing install to the latest published stable or beta release.
# Env:
#   KEPLER_LICENSE_KEY  license key (otherwise the installer offers to keep the saved key or asks for one)
#   KEPLER_KEEP_KEY     set to 1 to keep a working saved key without asking
#   KEPLER_VERSION      optional version such as 1.0.0-beta.1 (default: latest)
#   KEPLER_CHANNEL      beta (default: stable and beta releases) or stable (stable only)
#   KEPLER_DRY_RUN      set to 1 to resolve and print the release without downloading
#   KEPLER_ACCEPT_STABLE set to 1 to install stable without asking when the license has no beta access
#   KEPLER_INSTALL_DIR  optional install directory (default: %LOCALAPPDATA%\Programs\KeplerCrew)
#   KEPLER_NO_LAUNCH    set to 1 to skip launching after install
#   KEPLER_ACCEPT_TERMS set to v1 to accept the KeplerCrew Licence Terms without a prompt
#   KEPLER_FORCE        set to 1 to reinstall even when already on the resolved version
#   KEPLER_PROGRESS_FILE optional path of the progress file the in-app updater reads
# Security: SAC/Code Integrity state is read only; no firewall or Windows
#   security policy is changed. SAC-enabled machines install signed bundles only.
# Author: aichargelabs.

param([switch]$Force)

function Test-KeplerInstallerGuard {
    param([switch]$Force)
    if ($env:KEPLER_INSIDE_RUN -eq '1') {
        throw 'This is running inside a Kepler task. Updating Kepler from a task would stop every run. Run the installer from your own terminal.'
    }
    $dataDir = $env:APEX_HOME
    if ([string]::IsNullOrWhiteSpace($dataDir)) {
        $homeDir = $env:USERPROFILE
        if ([string]::IsNullOrWhiteSpace($homeDir)) { $homeDir = $env:HOME }
        if (-not [string]::IsNullOrWhiteSpace($homeDir)) { $dataDir = Join-Path $homeDir '.kepler-trial' }
    }
    $busy = @()
    if (-not [string]::IsNullOrWhiteSpace($dataDir)) {
        $liveDir = Join-Path $dataDir 'state/live'
        try {
            foreach ($file in (Get-ChildItem -LiteralPath $liveDir -Filter '*.json' -File -ErrorAction Stop)) {
            try {
                $record = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                $status = [string]$record.apex_status
                $pidValue = 0
                if ($null -ne $record.pid) { $pidValue = [int]$record.pid }
                if (@('completed','failed','killed','done','idle','error','halted') -notcontains $status.ToLowerInvariant() -and $pidValue -gt 0) {
                    try { $process = Get-Process -Id $pidValue -ErrorAction Stop; if ($null -ne $record.pid_create_time -and [math]::Abs(($process.StartTime.ToUniversalTime() - [DateTimeOffset]::FromUnixTimeSeconds([long]$record.pid_create_time).UtcDateTime).TotalSeconds) -gt 2) { continue }; $busy += [string]$file.BaseName
                    if (-not [string]::IsNullOrWhiteSpace([string]$record.title)) { $busy[-1] = [string]$record.title } elseif (-not [string]::IsNullOrWhiteSpace([string]$record.cycle_id)) { $busy[-1] = [string]$record.cycle_id } } catch { }
                }
            } catch { }
            }
        } catch { }
    }
    if ($busy.Count -gt 0 -and -not $Force -and $env:KEPLER_FORCE_RUNNING -ne '1') {
        throw (('Kepler has live runs; let them finish first, or override with -Force or KEPLER_FORCE_RUNNING=1:') + [Environment]::NewLine + ($busy -join [Environment]::NewLine))
    }
}

try {
    Test-KeplerInstallerGuard -Force:$Force
}
catch {
    # Refused. Under iex the calling shell has to stay open with the message on
    # screen, so there is no exit here. A script started with -File runs in its
    # own process and sets the exit code there.
    $host.UI.WriteErrorLine($_.Exception.Message)
    $global:LASTEXITCODE = 3
    if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) { exit 3 }
    return
}

Write-Host 'KeplerCrew installer (beta channel)'
if ($env:KEPLER_CHANNEL -ne 'stable') {
    Write-Host 'To return to stable, run:'
    Write-Host 'powershell -NoProfile -ExecutionPolicy Bypass -Command "$env:KEPLER_CHANNEL=''stable''; $env:KEPLER_FORCE=1; iex (irm https://get.keplercrew.com/beta/install.ps1)"'
}

# Runtime PS version check (no #Requires to avoid breaking irm|iex on some hosts)
if ($PSVersionTable.PSVersion.Major -lt 5) {
    Write-Host 'PowerShell 5.0 or later is required. You are running version ' $PSVersionTable.PSVersion
    Write-Host 'Please upgrade: https://docs.microsoft.com/en-us/powershell/scripting/install/installing-powershell-on-windows'
    return
}

function Get-KeplerSmartAppControlState {
    # Read only. Turning SAC off is one-way without resetting Windows, so this
    # installer must never write VerifiedAndReputablePolicyState.
    try {
        $value = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' -Name 'VerifiedAndReputablePolicyState' -ErrorAction Stop).VerifiedAndReputablePolicyState
    }
    catch { return $null }
    switch ([int]$value) {
        0 { return 'Off' }
        1 { return 'On (enforce)' }
        2 { return 'On (evaluation)' }
        default { return ('Unknown state ' + $value) }
    }
}

function Get-KeplerCodeIntegrityBlocks {
    param([datetime]$StartedAt)
    # Events 3033/3077 identify Code Integrity/SAC refusal, not a firewall error.
    # Scope them to this launch so an older unrelated Kepler event cannot be
    # misreported as the cause of today's startup failure.
    try {
        return @(Get-WinEvent -FilterHashtable @{
                LogName = 'Microsoft-Windows-CodeIntegrity/Operational'
                Id = 3033, 3077
                StartTime = $StartedAt.AddSeconds(-2)
            } -ErrorAction Stop | Where-Object { $_.Message -match 'kepler' })
    }
    catch { return $null }
}

function Test-KeplerPathWritable {
    param([string]$Path)
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Test-Path -LiteralPath $Path)) {
            New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
        }
        $probe = Join-Path $Path ('kepler-write-probe-' + $PID + '.tmp')
        Set-Content -LiteralPath $probe -Value 'probe' -Encoding ascii -ErrorAction Stop
        Remove-Item -LiteralPath $probe -Force -ErrorAction Stop
        return $true
    }
    catch { return $false }
}

function Get-KeplerWriteAccessAction {
    param(
        [bool]$Writable,
        [bool]$CustomInstallDir,
        [bool]$AlreadyElevated,
        [bool]$Administrator,
        [bool]$HasScriptPath
    )
    if ($Writable) { return 'Continue' }
    if (-not $CustomInstallDir) { return 'FailDefault' }
    if ($AlreadyElevated) { return 'FailElevated' }
    if ($Administrator) { return 'FailAdministrator' }
    if (-not $HasScriptPath) { return 'FailScriptless' }
    return 'ElevateOnce'
}

function Test-KeplerSignatureGate {
    param([string]$Root)
    $files = @(Get-ChildItem -LiteralPath $Root -Recurse -Force -Include *.exe, *.dll -File -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) {
        throw 'No executable files were found in the downloaded bundle (error SIGN-NONE-BETA).'
    }
    $bad = @()
    foreach ($file in $files) {
        try {
            $status = (Get-AuthenticodeSignature -LiteralPath $file.FullName).Status
        }
        catch { $status = 'UnknownError' }
        if ([string]$status -ne 'Valid') {
            $relative = $file.FullName.Substring($Root.Length).TrimStart('\')
            $bad += ('  ' + $relative + ' -- ' + $status)
        }
    }
    if ($bad.Count -gt 0) {
        throw ('Windows Smart App Control requires a trusted Authenticode signature, but this bundle failed verification:' + "`n" + ($bad -join "`n") + "`n" +
            'The install stopped before replacing or running files. Keep Smart App Control, Defender, and Code Integrity enabled.' + "`n" +
            'Contact support@aichargelabs.com for a signed build (error SIGN-INVALID-BETA).')
    }
    Write-Host ('Signatures OK -- ' + $files.Count + ' executable file(s) verified.')
}

function Invoke-KeplerSacSignatureGate {
    param([string]$SacState, [string]$Root)
    if ($SacState -like 'On*') {
        Test-KeplerSignatureGate -Root $Root
        return $true
    }
    return $false
}

function Test-KeplerWideBind {
    param([string]$ScriptText)
    if ([string]::IsNullOrWhiteSpace($ScriptText)) { return $false }
    $wideBind = @(
        '(?i)(?:--host|--bind)\s+["'']?(?:0\.0\.0\.0|\[::\]|::|\*)',
        '(?i)(?:host|bind)\s*=\s*["'']?(?:0\.0\.0\.0|\[::\]|::|\*)',
        '(?i)IPAddress\]?\s*::\s*(?:Any|IPv6Any)',
        '(?i)(?<![\d.])0\.0\.0\.0(?![\d.])'
    )
    foreach ($pattern in $wideBind) {
        if ($ScriptText -match $pattern) { return $true }
    }
    return $false
}

function Wait-KeplerLoopbackHealth {
    param([int]$Attempts = 45, [int]$Seconds = 2)
    for ($attempt = 0; $attempt -lt $Attempts; $attempt++) {
        Start-Sleep -Seconds $Seconds
        foreach ($port in 8890..8899) {
            try {
                $health = Invoke-RestMethod -Uri ('http://127.0.0.1:' + $port + '/api/health') -TimeoutSec 2
                if ($null -ne $health -and ([string]$health.status -in @('ok', 'healthy'))) {
                    return $port
                }
            }
            catch { }
        }
    }
    return 0
}

function Show-KeplerStartFailureGuidance {
    param([string]$InstallDir, [string]$Version, [datetime]$StartedAt)
    $blocks = Get-KeplerCodeIntegrityBlocks -StartedAt $StartedAt
    Write-Host ''
    if ($null -ne $blocks -and @($blocks).Count -gt 0) {
        Write-Host 'Windows Code Integrity (Smart App Control / WDAC) blocked startup; this is not a firewall failure.'
        Write-Host ('  Windows refused a KeplerCrew ' + $Version + ' binary (events 3033/3077).')
        Write-Host '  Keep Smart App Control and Defender enabled. Contact support@aichargelabs.com for a signed build (error CI-BLOCKED-BETA).'
        return
    }
    Write-Host 'The backend did not confirm healthy on loopback ports 8890-8899.'
    Write-Host ('  For a chosen port: powershell -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $InstallDir 'run.ps1') + '" -Port 8905')
    Write-Host '  If antivirus quarantined a binary, leave it quarantined and contact support for a signed build.'
    Write-Host '  No firewall change is needed: KeplerCrew listens on 127.0.0.1 only.'
}

function Get-KeplerVersionOrder {
    param([string]$Version)
    $match = [regex]::Match($Version, '^(\d+)\.(\d+)\.(\d+)(?:-beta\.([1-9]\d*))?$')
    if (-not $match.Success) { return $null }
    $isBeta = $match.Groups[4].Success
    $betaNumber = [long]0
    if ($isBeta) { $betaNumber = [long]::Parse($match.Groups[4].Value) }
    return [pscustomobject]@{
        Major = [long]::Parse($match.Groups[1].Value)
        Minor = [long]::Parse($match.Groups[2].Value)
        Patch = [long]::Parse($match.Groups[3].Value)
        Stable = $(if ($isBeta) { 0 } else { 1 })
        Beta = $betaNumber
    }
}

function Compare-KeplerVersion {
    param([string]$Left, [string]$Right)
    $leftOrder = Get-KeplerVersionOrder -Version $Left
    $rightOrder = Get-KeplerVersionOrder -Version $Right
    if ($null -eq $leftOrder -or $null -eq $rightOrder) {
        throw ('Invalid KeplerCrew version in downgrade comparison: ' + $Left + ', ' + $Right)
    }
    foreach ($part in 'Major', 'Minor', 'Patch', 'Stable', 'Beta') {
        if ($leftOrder.$part -gt $rightOrder.$part) { return 1 }
        if ($leftOrder.$part -lt $rightOrder.$part) { return -1 }
    }
    return 0
}

# Licence key: an update keeps the saved key unless the customer pastes another
# one. A saved key that no longer works is explained and replaced, never a dead end.
function Get-KeplerAppKeyPath {
    # run.ps1 always starts the app with this data folder, and a key saved there
    # (Settings > License) wins over licenses\customer.key.
    if ([string]::IsNullOrWhiteSpace($env:USERPROFILE)) { return $null }
    return (Join-Path $env:USERPROFILE '.kepler-trial\license.key')
}

function Read-KeplerKeyFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return '' }
    try { return ([string](Get-Content -LiteralPath $Path -Raw -ErrorAction Stop)).Trim() }
    catch { return '' }
}

function Write-KeplerKeyFile {
    # User-only ACL, never world-readable. The previous file goes first: its ACL has
    # inheritance stripped, so writing over it can fail with "Access is denied".
    param([string]$Path, [string]$Key)
    # Fully qualified identity (DOMAIN\User). A bare user name is ambiguous -- when it
    # equals the machine name, icacls resolves it to the machine account and locks
    # the file out of future updates.
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
    if (Test-Path -LiteralPath $Path) {
        icacls $Path /grant ($me + ':(F)') | Out-Null
        Remove-Item -LiteralPath $Path -Force
    }
    Set-Content -LiteralPath $Path -Value $Key -NoNewline -Encoding ascii
    icacls $Path /inheritance:r /grant:r ($me + ':(R,W)') | Out-Null
}

function Save-KeplerLicenseKey {
    # Both places the app reads. Without the second one a new key is stored and then
    # ignored, because the app prefers its own copy. A first install has no app copy
    # yet; run.ps1 creates it from customer.key. The app copy is only replaced by a
    # key the customer chose, never by a silent fallback.
    param([string]$InstallerKeyPath, [string]$AppKeyPath, [string]$Key, [bool]$Chosen)
    # Always rewritten: the folder swap copies this file without its user-only ACL.
    Write-KeplerKeyFile -Path $InstallerKeyPath -Key $Key
    $appKey = Read-KeplerKeyFile -Path $AppKeyPath
    if ($Chosen -and -not [string]::IsNullOrWhiteSpace($appKey) -and $appKey -cne $Key) {
        # The files are already in place here: say it, never stop half way.
        try { Write-KeplerKeyFile -Path $AppKeyPath -Key $Key }
        catch { Write-Host ('Could not update the license key in the app (' + $_.Exception.Message + '). Change it there under Settings > License.') }
    }
}

function Test-KeplerLicenseKey {
    # Asks the licence server. A network failure throws; it never counts as a bad key.
    param([string]$Api, [string]$Key)
    $jsonApi = 'application/vnd.api+json'
    try {
        $answer = Invoke-RestMethod -Method Post -Uri ($Api + '/licenses/actions/validate-key') `
            -ContentType $jsonApi -Headers @{ Accept = $jsonApi } `
            -Body (@{ meta = @{ key = $Key } } | ConvertTo-Json)
    }
    catch {
        throw ('Could not check the license key with the license server: ' + $_.Exception.Message +
               ' Check your network and try again.')
    }
    $result = @{ Key = $Key; Valid = [bool]$answer.meta.valid; Code = [string]$answer.meta.code; Id = ''; Expiry = ''; Chosen = $false }
    if ($null -ne $answer.data) {
        $result.Id = [string]$answer.data.id
        if ($answer.data.attributes.expiry) {
            try {
                $when = ([DateTimeOffset]$answer.data.attributes.expiry).ToLocalTime()
                $result.Expiry = $when.ToString('d MMM yyyy', [Globalization.CultureInfo]::InvariantCulture)
            }
            catch { }
        }
    }
    return $result
}

function Get-KeplerLicenseProblem {
    param($Check)
    switch ($Check.Code) {
        'EXPIRED'   { if ($Check.Expiry) { return 'it expired on ' + $Check.Expiry + ' (EXPIRED)' } else { return 'it has expired (EXPIRED)' } }
        'SUSPENDED' { return 'it is suspended (SUSPENDED)' }
        'NOT_FOUND' { return 'it was not found, check that it was pasted whole (NOT_FOUND)' }
        default     { return 'the license server refused it (' + $Check.Code + ')' }
    }
}

function Select-KeplerLicenseKey {
    # Returns the check result of the key to install with. Chosen is true when the
    # customer picked it, false when a saved key was used without asking.
    param(
        [string]$EnvKey,
        [string[]]$SavedKeys,
        [bool]$Interactive,
        [bool]$KeepSaved,
        [scriptblock]$Checker,
        [scriptblock]$Reader
    )
    $contact = ' Contact support@aichargelabs.com.'
    if (-not [string]::IsNullOrWhiteSpace($EnvKey)) {
        Write-Host 'Validating license...'
        $check = & $Checker $EnvKey.Trim()
        if (-not $check.Valid) {
            throw ('License is not valid: the key in KEPLER_LICENSE_KEY cannot be used, ' + (Get-KeplerLicenseProblem $check) + '.' + $contact)
        }
        $check.Chosen = $true
        return $check
    }

    $saved = $null
    $problem = ''
    foreach ($candidate in @($SavedKeys | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
        Write-Host 'Validating license...'
        $check = & $Checker $candidate.Trim()
        if ($check.Valid) { $saved = $check; break }
        if (-not $problem) { $problem = Get-KeplerLicenseProblem $check }
    }

    if ($problem -and $null -ne $saved) {
        Write-Host ('The license key saved in the app cannot be used: ' + $problem + '.')
    }
    if ($null -ne $saved -and ($KeepSaved -or -not $Interactive)) {
        Write-Host 'Using the stored license key.'
        return $saved
    }
    if (-not $Interactive) {
        if ($problem) {
            throw ('License is not valid: the saved key cannot be used, ' + $problem +
                   '. Set KEPLER_LICENSE_KEY to a new key and run again.' + $contact)
        }
        throw 'Set KEPLER_LICENSE_KEY when running non-interactively.'
    }

    if ($null -ne $saved) {
        $until = if ($saved.Expiry) { ', valid until ' + $saved.Expiry } else { '' }
        Write-Host ('This machine has a working license key' + $until + '.')
        $question = 'Press Enter to use it, or paste a new license key'
        # A scheduled update has a console but nobody in front of it.
        $wait = 60
    }
    else {
        if ($problem) { Write-Host ('The saved license key cannot be used: ' + $problem + '.') }
        $question = 'Enter your KeplerCrew license key'
        $wait = 0
    }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $answer = & $Reader $question $wait
        $typed = ([string]$answer).Trim()
        if ([string]::IsNullOrWhiteSpace($typed)) {
            if ($null -ne $saved) {
                $saved.Chosen = ($null -ne $answer)
                Write-Host 'Using the stored license key.'
                return $saved
            }
            Write-Host 'A license key is required.'
            continue
        }
        Write-Host 'Validating license...'
        $check = & $Checker $typed
        if ($check.Valid) { $check.Chosen = $true; return $check }
        Write-Host ('That license key cannot be used: ' + (Get-KeplerLicenseProblem $check) + '.')
    }
    throw ('License is not valid: no working license key was entered. Nothing was changed.' + $contact)
}

# Licence terms: the customer accepts the KeplerCrew Licence Terms v1.0 right
# after the licence is validated and before anything is downloaded.
function Get-KeplerTermsInfo {
    return @{
        Version   = '1.0'
        Sha256    = '40ed07c80dbc02603e99136cee2dee1fa4adfc7fd300ca27124c98b259e52ac1'
        PageUrl   = 'https://get.keplercrew.com/terms/v1/'
        TextUrl   = 'https://get.keplercrew.com/terms/v1.txt'
        RecordUrl = 'https://admin.aichargelabs.com/api/metering/terms-acceptance'
    }
}

function Get-KeplerDeviceId {
    # A one-way hash of the Windows machine id; the raw id never leaves the machine.
    try {
        $guid = [string](Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name 'MachineGuid' -ErrorAction Stop)
        if ([string]::IsNullOrWhiteSpace($guid)) { return 'unknown' }
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes('keplercrew-device:' + $guid.Trim().ToLowerInvariant())) }
        finally { $sha.Dispose() }
        return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
    }
    catch { return 'unknown' }
}

function Read-KeplerTermsRecord {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) }
    catch { return $null }
}

function Test-KeplerTermsRecordCurrent {
    # True only for an acceptance of these exact terms under this licence.
    param($Record, [string]$LicenseId)
    if ($null -eq $Record -or [string]::IsNullOrWhiteSpace($LicenseId)) { return $false }
    $terms = Get-KeplerTermsInfo
    return (([string]$Record.terms_version -ceq $terms.Version) -and
        ([string]$Record.terms_sha256 -ceq $terms.Sha256) -and
        ([string]$Record.license_id -ceq $LicenseId))
}

function Show-KeplerTermsSummary {
    $terms = Get-KeplerTermsInfo
    Write-Host ''
    Write-Host '------------------------------------------------------------------------'
    Write-Host (' KeplerCrew Licence Terms v' + $terms.Version + '  -  AICHARGE LABS PRIVATE LIMITED')
    Write-Host '------------------------------------------------------------------------'
    Write-Host ' - Licensed to you, not sold. Keep your key private. No sharing or resale.'
    Write-Host ' - No copying, reverse engineering or bypassing licence controls.'
    Write-Host ' - KeplerCrew can change files and run commands where you allow it.'
    Write-Host '   Use version control and backups. Review all output before use.'
    Write-Host ' - You own what you build. AI output can be wrong; you check it.'
    Write-Host ' - You pay for any AI or third-party service you connect.'
    Write-Host ' - Provided "as is". Our liability is capped at fees paid in 12 months.'
    Write-Host ' - Indian law. Arbitration in Chennai.'
    Write-Host ''
    Write-Host (' Full terms: ' + $terms.PageUrl)
    Write-Host '------------------------------------------------------------------------'
}

function Show-KeplerTermsFullText {
    # Prints the exact terms text, but only when it matches the pinned hash.
    $terms = Get-KeplerTermsInfo
    try {
        $client = New-Object Net.WebClient
        $client.Proxy = [Net.WebRequest]::GetSystemWebProxy()
        $client.Proxy.Credentials = [Net.CredentialCache]::DefaultCredentials
        $bytes = $client.DownloadData($terms.TextUrl)
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = (($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '') }
        finally { $sha.Dispose() }
        if ($hash -ceq $terms.Sha256) {
            Write-Host ''
            Write-Host ([Text.Encoding]::ASCII.GetString($bytes))
            return
        }
        Write-Host ('The terms text did not match the expected version. Read it at ' + $terms.PageUrl)
    }
    catch {
        Write-Host ('Could not load the full terms here. Read them at ' + $terms.PageUrl)
    }
}

function Get-KeplerTermsDecision {
    # Returns how the terms were accepted, or throws so that nothing is installed.
    # $Reader returns one typed line; $Viewer shows the full terms. Tests inject both.
    param([string]$EnvValue, [bool]$Interactive, [scriptblock]$Reader, [scriptblock]$Viewer)
    $terms = Get-KeplerTermsInfo
    if (-not [string]::IsNullOrWhiteSpace($EnvValue)) {
        if ($EnvValue.Trim() -ieq 'v1') { return 'KEPLER_ACCEPT_TERMS=v1' }
        throw ('KEPLER_ACCEPT_TERMS is "' + $EnvValue.Trim() + '" but the current terms are v1. Read them at ' +
            $terms.PageUrl + ' and set KEPLER_ACCEPT_TERMS=v1 to accept. Nothing was installed (error TERMS-VERSION).')
    }
    if (-not $Interactive) {
        throw ('The KeplerCrew Licence Terms v' + $terms.Version + ' must be accepted before installing. Read them at ' +
            $terms.PageUrl + ' and set KEPLER_ACCEPT_TERMS=v1 to accept them. Nothing was installed (error TERMS-REQUIRED).')
    }
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $answer = (([string](& $Reader)).Trim() -replace '\s+', ' ')
        if ($answer -ieq 'I AGREE') { return 'I AGREE' }
        if ($answer -ieq 'V' -or $answer -ieq 'VIEW') {
            if ($null -ne $Viewer) { & $Viewer }
            continue
        }
        break
    }
    throw ('You did not accept the KeplerCrew Licence Terms v' + $terms.Version +
        '. Nothing was installed (error TERMS-DECLINED).')
}

function New-KeplerTermsRecord {
    param([string]$LicenseId, [string]$DeviceId, [string]$AcceptedText, [string]$Channel)
    $terms = Get-KeplerTermsInfo
    return [pscustomobject][ordered]@{
        terms_version   = $terms.Version
        terms_sha256    = $terms.Sha256
        terms_url       = $terms.PageUrl
        license_id      = $LicenseId
        device_id       = $DeviceId
        accepted_text   = $AcceptedText
        accepted_at     = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        installer       = 'install.ps1'
        channel         = $Channel
        recorded_remote = $false
    }
}

function Write-KeplerTermsRecord {
    param([string]$Path, $Record)
    try {
        New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
        Set-Content -LiteralPath $Path -Value ($Record | ConvertTo-Json) -Encoding ascii
    }
    catch {
        Write-Host ('Could not save the terms acceptance on this machine: ' + $_.Exception.Message)
    }
}

function Send-KeplerTermsRecord {
    # Records the acceptance with AiChargeLabs. A failure never blocks the install.
    param($Record, [string]$Key)
    $terms = Get-KeplerTermsInfo
    try {
        $body = [ordered]@{
            license_id    = [string]$Record.license_id
            terms_version = [string]$Record.terms_version
            terms_sha256  = [string]$Record.terms_sha256
            device_id     = [string]$Record.device_id
            accepted_text = [string]$Record.accepted_text
            accepted_at   = [string]$Record.accepted_at
            installer     = [string]$Record.installer
            channel       = [string]$Record.channel
        } | ConvertTo-Json -Compress
        $null = Invoke-RestMethod -Method Post -Uri $terms.RecordUrl -ContentType 'application/json' `
            -Headers @{ Authorization = ('License ' + $Key) } -Body $body -TimeoutSec 15
        return $true
    }
    catch { return $false }
}

function Write-KeplerProgress {
    # Progress reporting for the in-app update. With KEPLER_PROGRESS_FILE unset
    # nothing is written and nothing is printed, so the installer behaves exactly
    # as it did before. When it is set, one JSON object is written at every stage
    # (temporary file plus rename, so a reader never sees half an object) and the
    # app can show what the installer is doing. The license key is never part of
    # that object.
    param(
        [string]$Stage,
        [string]$Version = '',
        [string]$Archive = '',
        [long]$TotalBytes = 0,
        [string]$Detail = ''
    )
    $path = $env:KEPLER_PROGRESS_FILE
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    $record = [ordered]@{
        stage   = $Stage
        at      = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        version = $Version
    }
    if (-not [string]::IsNullOrWhiteSpace($Archive)) {
        $record['archive'] = $Archive
        $record['total_bytes'] = [long]$TotalBytes
    }
    if (-not [string]::IsNullOrWhiteSpace($Detail)) {
        $record['detail'] = $Detail
    }
    try {
        $dir = Split-Path $path -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $tmp = $path + '.tmp.' + $PID
        $json = $record | ConvertTo-Json -Compress
        # UTF-8 without a BOM: the reader is a JSON parser, a BOM would break it.
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tmp, $json, $utf8)
        # Move-Item -Force replaces the old file. The app reads this file every
        # couple of seconds, so a replace can be refused for a moment: try again.
        for ($try = 0; $try -lt 5; $try++) {
            try {
                Move-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop
                break
            }
            catch { Start-Sleep -Milliseconds 100 }
        }
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    catch { }
}

function Clear-KeplerPackedAppEnvironment {
    # The in-app updater runs this installer as a child of the running backend,
    # a packed program that keeps private runtime settings in its environment
    # (the folder it unpacked itself into). A backend started with those
    # settings looks for the old, deleted folder and exits at once, so the new
    # version must start without them.
    foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -eq '_MEIPASS2' -or $_.Name -like '_PYI_*' })) {
        Remove-Item -LiteralPath ('Env:' + $entry.Name) -ErrorAction SilentlyContinue
    }
}

function Install-KeplerCrew {
    $script:pinnedBundleError = $null
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    try {
        $installChannel = [string]$env:KEPLER_CHANNEL
        if ([string]::IsNullOrEmpty($installChannel)) { $installChannel = 'beta' }
        if ($installChannel -cne 'beta' -and $installChannel -cne 'stable') {
            throw 'KEPLER_CHANNEL must be "beta" or "stable".'
        }

        # Proxy support: use system credentials for outbound connections
        [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultCredentials

        # TLS hardening: add Tls12 (and Tls13 if available) instead of replacing all protocols
        $currentProtocol = [Net.ServicePointManager]::SecurityProtocol
        $currentProtocol = $currentProtocol -bor [Net.SecurityProtocolType]::Tls12
        try {
            $currentProtocol = $currentProtocol -bor [Net.SecurityProtocolType]::Tls13
        }
        catch {
            # Tls13 not available on older .NET versions
        }
        [Net.ServicePointManager]::SecurityProtocol = $currentProtocol

        $account = '11cdb180-ce9f-4b8b-82c6-ca59f9b2c512'
        # The installer accepts only the supported licensing authority.
        $keygenBase = 'https://licenses.aichargelabs.com/v1'
        if (-not [string]::IsNullOrWhiteSpace($env:KEPLER_KEYGEN_BASE) -and
            $env:KEPLER_KEYGEN_BASE.TrimEnd('/') -cne $keygenBase) {
            throw 'Unsupported licensing endpoint.'
        }
        $api = $keygenBase.TrimEnd('/') + '/accounts/' + $account
        $jsonApi = 'application/vnd.api+json'

        # 0. Resolve the install directory first -- an existing install supplies
        #    the stored license key and the installed version for update checks.
        $customInstallDir = -not [string]::IsNullOrWhiteSpace($env:KEPLER_INSTALL_DIR)
        $installDir = $env:KEPLER_INSTALL_DIR
        if ([string]::IsNullOrWhiteSpace($installDir)) {
            $installDir = Join-Path $env:LOCALAPPDATA 'Programs\KeplerCrew'
        }
        $licenseFile = Join-Path $installDir 'licenses\customer.key'
        $versionFile = Join-Path $installDir 'version.txt'
        $installed = $null
        if (Test-Path -LiteralPath $versionFile) {
            $installed = ([string](Get-Content -LiteralPath $versionFile -Raw)).Trim()
        }

        # The default per-user directory needs no administrator rights. Elevate
        # once only when a custom protected directory is actually unwritable.
        $writable = Test-KeplerPathWritable -Path $installDir
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $writeAction = Get-KeplerWriteAccessAction `
            -Writable $writable `
            -CustomInstallDir $customInstallDir `
            -AlreadyElevated ($env:KEPLER_ELEVATED -eq '1') `
            -Administrator $isAdmin `
            -HasScriptPath (-not [string]::IsNullOrWhiteSpace($PSCommandPath))
        if ($writeAction -ne 'Continue') {
            if ($writeAction -eq 'FailDefault') {
                throw ('The default per-user install directory is unexpectedly unwritable: "' +
                    $installDir + '". Check your LOCALAPPDATA permissions; the installer will not request ' +
                    'administrator rights for the default path (error DEFAULT-PATH-UNWRITABLE-BETA).')
            }
            if ($writeAction -eq 'FailElevated') {
                throw ('The elevated installer still cannot write to "' + $installDir + '". Choose a user-writable KEPLER_INSTALL_DIR.')
            }
            if ($writeAction -eq 'FailAdministrator') {
                throw ('"' + $installDir + '" is not writable even with administrator rights. Choose another KEPLER_INSTALL_DIR.')
            }
            if ($writeAction -eq 'FailScriptless') {
                throw ('"' + $installDir + '" needs administrator rights. Save beta/install.ps1 and run it from an elevated PowerShell, or use the default per-user directory.')
            }
            Write-Host ('"' + $installDir + '" needs administrator rights -- requesting UAC consent once...')
            $childArgs = '-NoProfile -ExecutionPolicy Bypass -Command "& { $env:KEPLER_ELEVATED = ''1''; & ''<PATH>'' }"'
            $childArgs = $childArgs.Replace('<PATH>', $PSCommandPath)
            try {
                Start-Process powershell -Verb RunAs -Wait -ArgumentList $childArgs | Out-Null
            }
            catch {
                throw ('Elevation was declined: ' + $_.Exception.Message + ' Nothing was changed.')
            }
            return
        }

        # Read-only security preflight. SAC is never disabled or reconfigured.
        $sacState = Get-KeplerSmartAppControlState
        if ($sacState -like 'On*') {
            Write-Host ('Smart App Control is ' + $sacState + ' -- the downloaded bundle must be Authenticode-signed.')
        }

        # 1. License key -- env var, the saved key, or a new one from the customer
        #    (never echoed, never left in shell history). 2. It is validated before
        #    anything is downloaded.
        Write-KeplerProgress -Stage 'validating' -Detail 'checking the license key'
        $appKeyFile = Get-KeplerAppKeyPath
        $license = Select-KeplerLicenseKey -EnvKey $env:KEPLER_LICENSE_KEY `
            -SavedKeys @((Read-KeplerKeyFile -Path $appKeyFile), (Read-KeplerKeyFile -Path $licenseFile)) `
            -Interactive (-not [Console]::IsInputRedirected) `
            -KeepSaved ($env:KEPLER_KEEP_KEY -eq '1') `
            -Checker { param($candidate) Test-KeplerLicenseKey -Api $api -Key $candidate } `
            -Reader {
                param($question, $wait)
                if ($wait -gt 0) {
                    # Returns nothing when no key is pressed in time.
                    Write-Host ($question + ' (' + $wait + ' s, then it is kept): ') -NoNewline
                    $deadline = (Get-Date).AddSeconds($wait)
                    while (-not [Console]::KeyAvailable) {
                        if ((Get-Date) -gt $deadline) { Write-Host ''; return $null }
                        Start-Sleep -Milliseconds 100
                    }
                    $secure = Read-Host -AsSecureString
                }
                else { $secure = Read-Host $question -AsSecureString }
                $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
                try { [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
                finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
            }
        $key = $license.Key
        Write-Host 'License OK.'
        # 2b. Licence terms: accepted before anything is downloaded. A decline
        #     stops here and nothing is installed.
        Write-KeplerProgress -Stage 'terms' -Detail 'licence terms v1.0'
        $licenseId = [string]$license.Id
        $termsFile = Join-Path $installDir 'licenses\terms-acceptance.json'
        $termsRecord = Read-KeplerTermsRecord -Path $termsFile
        if (Test-KeplerTermsRecordCurrent -Record $termsRecord -LicenseId $licenseId) {
            Write-Host ('KeplerCrew Licence Terms v' + $termsRecord.terms_version + ' already accepted (' + $termsRecord.accepted_at + ').')
        }
        else {
            Show-KeplerTermsSummary
            $acceptedText = Get-KeplerTermsDecision -EnvValue $env:KEPLER_ACCEPT_TERMS `
                -Interactive (-not [Console]::IsInputRedirected) `
                -Reader { Read-Host 'Type I AGREE to accept, V to read the full terms, anything else to cancel' } `
                -Viewer { Show-KeplerTermsFullText }
            $termsRecord = New-KeplerTermsRecord -LicenseId $licenseId -DeviceId (Get-KeplerDeviceId) `
                -AcceptedText $acceptedText -Channel 'beta'
            Write-Host ('Terms accepted (' + $acceptedText + ').')
        }
        if ($env:KEPLER_DRY_RUN -eq '1') {
            Write-Host 'Dry run: the terms acceptance is not recorded.'
        }
        elseif (-not [bool]$termsRecord.recorded_remote) {
            if (Send-KeplerTermsRecord -Record $termsRecord -Key $key) {
                $termsRecord.recorded_remote = $true
            }
            else {
                Write-Host 'Could not record the terms acceptance with AiChargeLabs right now. It is kept on this machine and sent on the next run.'
            }
            Write-KeplerTermsRecord -Path $termsFile -Record $termsRecord
        }

        # 3. Resolve the release (latest published stable or beta, or KEPLER_VERSION).
        #    Three different things can go wrong here and they need three different
        #    messages. A license that authenticates fine can still be refused the
        #    release catalog (policy forbids license-key auth), or be shown an EMPTY
        #    catalog (it lacks an entitlement the releases are gated on). Reporting
        #    either as "version not found" sends the customer hunting for a version
        #    problem that does not exist.
        Write-KeplerProgress -Stage 'resolving' -Detail 'finding the release'
        $auth = @{ Accept = $jsonApi; Authorization = ('License ' + $key) }
        try {
            $releaseData = (Invoke-RestMethod -Uri ($api + '/releases?limit=50') -Headers $auth).data
        }
        catch [Net.WebException] {
            $status = $null
            if ($null -ne $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            if ($status -eq 401 -or $status -eq 403) {
                throw ('Your license is valid but is not permitted to download releases (' + $status + '). ' +
                       'This is a license configuration problem, not a problem with your machine. ' +
                       'Contact support@aichargelabs.com and quote error RELEASE-AUTH-' + $status + '-BETA.')
            }
            throw ('Could not reach the release service' + $(if ($status) { ' (' + $status + ')' } else { '' }) +
                   '. Check your network and try again.')
        }
        $allReleases = $releaseData |
            Where-Object {
                $_.attributes.status -eq 'PUBLISHED' -and
                ($_.attributes.channel -eq $installChannel -or
                    ($installChannel -eq 'beta' -and $_.attributes.channel -eq 'stable'))
            }

        # An empty catalog is an entitlement problem, never a version problem.
        if ($null -eq $allReleases -or @($allReleases).Count -eq 0) {
            throw ('Your license is valid but is not entitled to any published release. ' +
                   'This is a license configuration problem, not a problem with your machine. ' +
                   'Contact support@aichargelabs.com and quote error RELEASE-NONE-BETA.')
        }

        # A license without beta access is shown stable releases only. Ask before the
        # beta command installs stable. An install already on beta is the normal update path.
        $hasBeta = @($allReleases | Where-Object { $_.attributes.channel -eq 'beta' }).Count -gt 0
        if ($installChannel -eq 'beta' -and -not $hasBeta -and [string]::IsNullOrWhiteSpace($env:KEPLER_VERSION)) {
            $installedChannel = ''
            $channelFile = Join-Path $installDir 'channel.txt'
            if (Test-Path -LiteralPath $channelFile) {
                $installedChannel = ([string](Get-Content -LiteralPath $channelFile -Raw)).Trim()
            }
            if ($installed -like '*-beta.*') { $installedChannel = 'beta' }
            if ($installedChannel -ne 'beta') {
                Write-Host 'You do not have beta access: no beta version is available to your license.'
                if ($env:KEPLER_ACCEPT_STABLE -eq '1') {
                    Write-Host 'Continuing with the stable version (KEPLER_ACCEPT_STABLE=1).'
                    $installChannel = 'stable'
                }
                elseif ($env:KEPLER_DRY_RUN -eq '1') {
                    Write-Host 'Dry run: a real install asks before it continues with the stable version.'
                }
                elseif ([Console]::IsInputRedirected) {
                    throw ('Nothing was installed. For beta access contact support@aichargelabs.com. ' +
                           'To install the stable version instead, set KEPLER_ACCEPT_STABLE=1 and run again.')
                }
                else {
                    $stableAnswer = Read-Host 'Would you like to proceed with the stable version? [y/N]'
                    if ($stableAnswer -notmatch '^\s*(y|yes)\s*$') {
                        throw 'Nothing was installed. For beta access contact support@aichargelabs.com.'
                    }
                    $installChannel = 'stable'
                }
            }
        }

        # Sort by the version string: numeric X.Y.Z first, then stable above every
        # beta of the same core, then beta.N by its integer N. attributes.semver is
        # deliberately not used because its prerelease metadata is not authoritative.
        $sortedReleases = $allReleases | Sort-Object -Property `
            @{ Expression = { $order = Get-KeplerVersionOrder $_.attributes.version; if ($null -ne $order) { $order.Major } else { 0 } }; Descending = $true }, `
            @{ Expression = { $order = Get-KeplerVersionOrder $_.attributes.version; if ($null -ne $order) { $order.Minor } else { 0 } }; Descending = $true }, `
            @{ Expression = { $order = Get-KeplerVersionOrder $_.attributes.version; if ($null -ne $order) { $order.Patch } else { 0 } }; Descending = $true }, `
            @{ Expression = { $order = Get-KeplerVersionOrder $_.attributes.version; if ($null -ne $order) { $order.Stable } else { 0 } }; Descending = $true }, `
            @{ Expression = { $order = Get-KeplerVersionOrder $_.attributes.version; if ($null -ne $order) { $order.Beta } else { 0 } }; Descending = $true }

        $wanted = $env:KEPLER_VERSION
        if (-not [string]::IsNullOrWhiteSpace($wanted)) {
            $wanted = $wanted.Trim().TrimStart('v')
            $release = $sortedReleases | Where-Object { $_.attributes.version -eq $wanted } | Select-Object -First 1
            if ($null -eq $release) {
                # The catalog is non-empty (checked above), so this really is a bad
                # version. Name the ones that ARE available, and point at the pin --
                # $env:KEPLER_VERSION survives for the whole PowerShell session, so a
                # pin set once keeps applying to every later install and update in
                # that window, long after the user has forgotten setting it.
                $available = ($sortedReleases | ForEach-Object { $_.attributes.version }) -join ', '
                throw ('Version "' + $wanted + '" is not available to your license. ' +
                       'Your license can install: ' + $available + '. ' +
                       'This version was requested because KEPLER_VERSION is set in this shell. ' +
                       'To install the latest instead, run:  $env:KEPLER_VERSION=$null  ' +
                       'and then re-run the install command.')
            }
        }
        else {
            $release = $sortedReleases | Select-Object -First 1
            if ($null -eq $release) {
                if ($installChannel -eq 'stable') {
                    throw ('No published stable release is available for your license. ' +
                           'Contact support@aichargelabs.com and quote error RELEASE-NONE-BETA.')
                }
                throw ('No published stable or beta release is available for your license. ' +
                       'Contact support@aichargelabs.com and quote error RELEASE-NONE-BETA.')
            }
        }
        $version = [string]$release.attributes.version

        # 3b. Downgrade guard: use the same prerelease-aware ordering as release selection.
        if (-not [string]::IsNullOrWhiteSpace($installed)) {
            $resolvedOrder = Get-KeplerVersionOrder -Version $version
            if ($null -eq $resolvedOrder) {
                throw ('Resolved KeplerCrew version "' + $version + '" could not be read.')
            }
            $installedOrder = Get-KeplerVersionOrder -Version $installed
            if ($null -eq $installedOrder) {
                Write-Host ('Installed version "' + $installed + '" could not be read; continuing without the downgrade check.')
            }
            else {
                $isDowngrade = (Compare-KeplerVersion -Left $installed -Right $version) -gt 0
                if ($isDowngrade -and $env:KEPLER_FORCE -ne '1') {
                    throw ('Downgrade refused: installed ' + $installed + ' is newer than ' + $version + '. Set KEPLER_FORCE=1 to allow downgrade.')
                }
            }
        }

        # 3c. Up-to-date handling runs after artifact resolution: a pinned release
        #    without this platform's bundle is an error even if already installed.
        if (-not [string]::IsNullOrWhiteSpace($installed) -and
            (($installed -ne $version) -or ($env:KEPLER_FORCE -eq '1'))) {
            if ($installed -eq $version) {
                Write-Host ('Reinstalling KeplerCrew ' + $version + '...')
            }
            else {
                Write-Host ('Updating KeplerCrew ' + $installed + ' -> ' + $version + '...')
            }
        }

        # 4. Resolve the Windows zip artifact of that release. License-key auth
        #    cannot LIST artifacts, so the filename follows the release convention.
        #    The singular endpoint answers 303 whose body carries the artifact
        #    metadata and whose Location is the signed download URL; redirects are
        #    handled manually so the Authorization header never reaches storage.
        $filename = 'KeplerCrew-win32-x64-' + $version + '.zip'
        $metaReq = [Net.HttpWebRequest]::Create($api + '/releases/' + $release.id + '/artifacts/' + $filename)
        $metaReq.Method = 'GET'
        $metaReq.Accept = $jsonApi
        $metaReq.Headers.Add('Authorization', 'License ' + $key)
        $metaReq.AllowAutoRedirect = $false
        # Apply proxy credentials to the request
        $metaReq.Proxy = [Net.WebRequest]::GetSystemWebProxy()
        $metaReq.Proxy.Credentials = [Net.CredentialCache]::DefaultCredentials

        $metaResp = $null
        try {
            $metaResp = $metaReq.GetResponse()
        }
        catch [Net.WebException] {
            $metaResp = $_.Exception.Response
            if ($null -ne $metaResp) {
                $statusCode = [int]$metaResp.StatusCode
                $statusClass = [Math]::Floor($statusCode / 100)
                if ($statusCode -eq 401 -or $statusCode -eq 403) {
                    # Do NOT tell the user to check their key: the key already passed
                    # validation and listed this release. Being refused the artifact is
                    # an entitlement problem on our side, and re-typing the key never
                    # fixes it.
                    throw ('Your license listed release ' + $version + ' but was refused its download (' +
                           $statusCode + '). This is a license configuration problem, not a problem with ' +
                           'your machine. Contact support@aichargelabs.com and quote error ARTIFACT-AUTH-' + $statusCode + '-BETA.')
                }
                elseif ($statusCode -eq 404) {
                    if (-not [string]::IsNullOrWhiteSpace($wanted)) {
                        $script:pinnedBundleError = 'KeplerCrew ' + $version + ' has no build for win32/x64 yet.'
                        throw $script:pinnedBundleError
                    }
                    throw ('Release ' + $version + ' has no Windows bundle (' + $filename + ' is missing for this platform). ' +
                           'Contact support@aichargelabs.com and quote error ARTIFACT-MISSING-' + $version + '-BETA.')
                }
                elseif ($statusClass -eq 4 -or $statusClass -eq 5) {
                    throw ('Service error (' + $statusCode + '). Please try again later.')
                }
            }
            if ($null -eq $metaResp) {
                throw ('Failed to connect to artifact service. Check your network.')
            }
        }

        # Handle 303 redirect directly (PS 5.1 does NOT throw on 303)
        $statusCode = [int]$metaResp.StatusCode
        if ($statusCode -eq 302 -or $statusCode -eq 303 -or $statusCode -eq 307 -or $statusCode -eq 308) {
            $location = [string]$metaResp.Headers['Location']
            $reader = New-Object IO.StreamReader($metaResp.GetResponseStream())
            $meta = $reader.ReadToEnd() | ConvertFrom-Json
            $reader.Close(); $metaResp.Close()

            if ([string]::IsNullOrWhiteSpace($location)) {
                throw ('The artifact endpoint returned no download location for ' + $filename)
            }
            $expected = [string]$meta.data.attributes.checksum

            # Checksum fail-closed: empty/missing checksum is fatal
            if ([string]::IsNullOrWhiteSpace($expected)) {
                throw ('Artifact metadata missing checksum - verification cannot proceed. Contact support.')
            }

            # Free-space check: need 2.5x artifact size free
            $artifactSize = [long]$meta.data.attributes.size
            # The artifact size for the progress file comes from the same metadata
            # answer. The licence server names it "filesize"; older answers say
            # "size". A missing or unreadable size means 0 (unknown).
            $artifactBytes = 0
            $parsedBytes = [long]0
            if ([long]::TryParse([string]$meta.data.attributes.filesize, [ref]$parsedBytes) -and $parsedBytes -gt 0) {
                $artifactBytes = $parsedBytes
            }
            else {
                $parsedBytes = [long]0
                if ([long]::TryParse([string]$meta.data.attributes.size, [ref]$parsedBytes) -and $parsedBytes -gt 0) {
                    $artifactBytes = $parsedBytes
                }
            }
            $installDrive = (Split-Path $installDir -Qualifier)
            $freeBytes = (Get-PSDrive -Name $installDrive.TrimEnd(':')).Free
            if ($artifactSize * 2.5 -gt $freeBytes) {
                throw ('Insufficient disk space. Need ' + [Math]::Ceiling($artifactSize * 2.5 / 1MB) + ' MB free on ' + $installDrive + ':, have ' + [Math]::Floor($freeBytes / 1MB) + ' MB.')
            }
        }
        else {
            throw ('Unexpected response from artifact endpoint: ' + $statusCode)
        }

        # Already on the resolved version? Persist the channel on a real no-op;
        # dry runs continue to the reporting block below without writing anything.
        if (($installed -eq $version) -and ($env:KEPLER_FORCE -ne '1') -and ($env:KEPLER_DRY_RUN -ne '1')) {
            Write-Host ('KeplerCrew ' + $version + ' is already installed and up to date.')
            Write-Host 'Set KEPLER_FORCE=1 to reinstall.'
            Save-KeplerLicenseKey -InstallerKeyPath $licenseFile -AppKeyPath $appKeyFile -Key $key -Chosen $license.Chosen
            Set-Content -LiteralPath (Join-Path $installDir 'channel.txt') -Value $installChannel -NoNewline -Encoding ascii
            Write-Host ('Channel set to ' + $installChannel + '.')
            Write-KeplerProgress -Stage 'done' -Version $version -Detail 'already up to date'
            return
        }
        if ($env:KEPLER_DRY_RUN -eq '1') {
            Write-Host ('Version:  ' + $version)
            Write-Host ('Channel:  ' + $installChannel)
            if (-not [string]::IsNullOrWhiteSpace($installed)) {
                Write-Host ('Installed: ' + $installed)
            }
            Write-Host ('Artifact: ' + $filename)
            Write-Host ('SHA256:   ' + $expected)
            Write-KeplerProgress -Stage 'done' -Version $version -Detail 'dry run'
            return
        }

        # 5. Download from the signed URL (time-limited, no credentials attached).
        #    Retry once if download fails (signed URL may have expired mid-stream).
        $downloadAttempt = 0
        $downloadSucceeded = $false
        $downloadDir = Join-Path $env:TEMP ('keplercrew-install-' + $PID)
        New-Item -ItemType Directory -Path $downloadDir -Force | Out-Null
        $zipPath = Join-Path $downloadDir $filename
        Write-KeplerProgress -Stage 'downloading' -Version $version -Archive $zipPath `
            -TotalBytes $artifactBytes -Detail ('downloading ' + $filename)
        # The PowerShell 5.1 progress bar slows the download down; it is noise here.
        $ProgressPreference = 'SilentlyContinue'

        while ($downloadAttempt -lt 2 -and -not $downloadSucceeded) {
            $downloadAttempt++
            if ($downloadAttempt -gt 1) {
                Write-Host 'Download failed, retrying with fresh signed URL...'
                # Re-request metadata to get a fresh signed URL
                $metaReq = [Net.HttpWebRequest]::Create($api + '/releases/' + $release.id + '/artifacts/' + $filename)
                $metaReq.Method = 'GET'
                $metaReq.Accept = $jsonApi
                $metaReq.Headers.Add('Authorization', 'License ' + $key)
                $metaReq.AllowAutoRedirect = $false
                $metaReq.Proxy = [Net.WebRequest]::GetSystemWebProxy()
                $metaReq.Proxy.Credentials = [Net.CredentialCache]::DefaultCredentials

                $metaResp = $metaReq.GetResponse()
                $statusCode = [int]$metaResp.StatusCode
                if ($statusCode -eq 302 -or $statusCode -eq 303 -or $statusCode -eq 307 -or $statusCode -eq 308) {
                    $location = [string]$metaResp.Headers['Location']
                    $reader = New-Object IO.StreamReader($metaResp.GetResponseStream())
                    $meta = $reader.ReadToEnd() | ConvertFrom-Json
                    $reader.Close(); $metaResp.Close()
                    $expected = [string]$meta.data.attributes.checksum
                }
                else {
                    throw ('Failed to refresh signed URL: ' + $statusCode)
                }
            }

            Write-Host ('Downloading KeplerCrew ' + $version + '...')
            try {
                Invoke-WebRequest -Uri $location -OutFile $zipPath -UseBasicParsing -TimeoutSec 300
                $downloadSucceeded = $true
            }
            catch {
                if ($downloadAttempt -ge 2) {
                    throw ('Download failed after retry: ' + $_.Exception.Message)
                }
                # Will retry
            }
        }

        # 6. Verify checksum.
        Write-KeplerProgress -Stage 'verifying' -Version $version -Detail 'checking the checksum'
        if (-not [string]::IsNullOrWhiteSpace($expected)) {
            # .NET directly, not Get-FileHash: that cmdlet's module fails to load when
            # Windows PowerShell inherits a PowerShell 7 PSModulePath (tool-launched shells).
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $fs = [System.IO.File]::OpenRead($zipPath)
            try { $actual = ([System.BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() }
            finally { $fs.Dispose(); $sha.Dispose() }
            if ($actual -ne $expected.ToLowerInvariant()) {
                throw ('Checksum mismatch -- download corrupted. Expected ' + $expected + ' got ' + $actual)
            }
            Write-Host 'Checksum OK.'
        }

        # 6b. Stop a running KeplerCrew from this install dir so files are not
        #     locked during extraction. Match processes by Path OR MainModule path
        #     (still never kill anything outside the install dir).
        #     Note: powershell.exe hosting run.ps1 cannot be path-matched;
        #     cwd locks are handled by the .old-swap approach.
        Write-KeplerProgress -Stage 'stopping' -Version $version -Detail 'stopping the running KeplerCrew'
        $prefix = $installDir.TrimEnd('\') + '\'
        $running = Get-Process -Name 'kepler-backend', 'kepler-engine', 'kepler', 'llama-server', 'whisper-server' -ErrorAction SilentlyContinue |
            Where-Object {
                $pathMatch = $_.Path -and $_.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
                $moduleMatch = $false
                try { $moduleMatch = $_.MainModule.FileName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } catch { }
                $pathMatch -or $moduleMatch
            }
        if ($running) {
            Write-Host 'Stopping the running KeplerCrew...'
            $running | Stop-Process -Force
            $running | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 500
            # The launcher that started the old version (run.ps1 and its helper
            # jobs) cleans up once its backend is gone: it stops the model servers
            # written in the shared state files. Started too early, the new
            # version loses its own model server to that cleanup and never comes
            # up. Let the old launcher finish first; end it after 30 seconds.
            $launcherDir = [regex]::Escape($installDir.TrimEnd('\'))
            $oldLaunchers = @()
            $launcherDeadline = (Get-Date).AddSeconds(30)
            do {
                $oldLaunchers = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
                    Where-Object {
                        $_.ProcessId -ne $PID -and ($_.Name -in @('powershell.exe', 'pwsh.exe')) -and
                        $_.CommandLine -and ($_.CommandLine -match $launcherDir) -and
                        ($_.CommandLine -match '(run|assistant-start|voice-start)\.ps1')
                    })
                if ($oldLaunchers.Count -eq 0) { break }
                Start-Sleep -Milliseconds 500
            } while ((Get-Date) -lt $launcherDeadline)
            foreach ($launcher in $oldLaunchers) {
                try { Stop-Process -Id $launcher.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
            }
        }

        # 7. Extract to staging dir, validate, then atomic swap.
        Write-KeplerProgress -Stage 'installing' -Version $version -Detail ('installing to ' + $installDir)
        Write-Host ('Installing to ' + $installDir + '...')
        $stagingDir = $installDir + '.new-' + $PID
        if (Test-Path -LiteralPath $stagingDir) { Remove-Item -Recurse -Force -LiteralPath $stagingDir }
        # Windows PowerShell 5.1's Expand-Archive fails on archives that contain an
        # entry larger than 2GB (the bundled assistant model is ~2.7GB) - it produces
        # an empty output with no error, which would surface as the run.ps1 check
        # below. Extract via the .NET API instead: it handles zip64 and large entries.
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $stagingDir)
        Remove-Item -LiteralPath $zipPath -Force

        # Validate run.ps1 exists in extraction
        $extractedRunScript = Join-Path $stagingDir 'run.ps1'
        if (-not (Test-Path -LiteralPath $extractedRunScript)) {
            throw ('Extraction failed: run.ps1 not found in the archive.')
        }

        # SAC-enabled Windows will refuse unsigned native code. Verify before
        # swapping the current install, and never suggest weakening that policy.
        $null = Invoke-KeplerSacSignatureGate -SacState $sacState -Root $stagingDir

        # KeplerCrew is local-only. A wide bind would create a real network
        # exposure and must not be "fixed" by adding a firewall exception.
        if (Test-KeplerWideBind -ScriptText ([string](Get-Content -LiteralPath $extractedRunScript -Raw))) {
            throw 'The bundle launcher requests a non-loopback bind. Installation stopped (error BIND-WIDE-BETA).'
        }

        # Preserve licenses directory from current install (if exists)
        $licenseDir = Join-Path $installDir 'licenses'
        $stagingLicenseDir = Join-Path $stagingDir 'licenses'
        if ((Test-Path -LiteralPath $licenseDir) -and -not (Test-Path -LiteralPath $stagingLicenseDir)) {
            New-Item -ItemType Directory -Path $stagingLicenseDir -Force | Out-Null
        }
        if (Test-Path -LiteralPath $licenseFile) {
            Copy-Item -LiteralPath $licenseFile -Destination $stagingLicenseDir -Force
        }

        # Perform the swap: rename current to .old, then .new into place.
        # Use ABSOLUTE paths rooted at install dir's parent to avoid CWD dependence.
        $installParent = Split-Path $installDir -Parent
        $oldDir = $installDir + '.old'
        $tempDir = Join-Path $installParent 'keplercrew-old-temp'
        $swapSucceeded = $false
        # Windows will not rename a folder that any process is standing in. Step
        # out of the install folder first (the in-app updater starts here).
        try {
            $here = (Get-Location).ProviderPath
            if ($here -and $here.TrimEnd('\').StartsWith($installDir.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
                Set-Location -LiteralPath $installParent
            }
        }
        catch { }
        try {
            if (Test-Path -LiteralPath $installDir) {
                if (Test-Path -LiteralPath $oldDir) {
                    Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                Rename-Item -LiteralPath $installDir -NewName $tempDir -ErrorAction Stop
                Rename-Item -LiteralPath $tempDir -NewName (Split-Path $oldDir -Leaf) -ErrorAction Stop
            }
            Rename-Item -LiteralPath $stagingDir -NewName (Split-Path $installDir -Leaf) -ErrorAction Stop
            $swapSucceeded = $true
        }
        catch {
            $renameError = $_.Exception.Message
            # Another process (a terminal left in the folder, the updater that
            # started this run) still stands in the install folder, so the folder
            # itself cannot be renamed. Its contents can: move the old files out
            # and the new files in, and put the old ones back if that fails.
            $contentsSwapped = $false
            $restoreFailed = $false
            if ((Test-Path -LiteralPath $installDir) -and (Test-Path -LiteralPath $stagingDir)) {
                $movedIn = New-Object System.Collections.Generic.List[string]
                try {
                    if (Test-Path -LiteralPath $oldDir) {
                        Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction Stop
                    }
                    New-Item -ItemType Directory -Path $oldDir -Force | Out-Null
                    foreach ($item in (Get-ChildItem -LiteralPath $installDir -Force)) {
                        Move-Item -LiteralPath $item.FullName -Destination (Join-Path $oldDir $item.Name) -Force -ErrorAction Stop
                    }
                    foreach ($item in (Get-ChildItem -LiteralPath $stagingDir -Force)) {
                        Move-Item -LiteralPath $item.FullName -Destination (Join-Path $installDir $item.Name) -Force -ErrorAction Stop
                        $movedIn.Add($item.Name)
                    }
                    Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
                    $contentsSwapped = $true
                }
                catch {
                    $renameError = $renameError + ' | ' + $_.Exception.Message
                    # Put the old version back exactly as it was: new files go
                    # back to the staging folder first, then the old files return.
                    foreach ($name in $movedIn) {
                        try {
                            Move-Item -LiteralPath (Join-Path $installDir $name) -Destination (Join-Path $stagingDir $name) -Force -ErrorAction Stop
                        }
                        catch { $restoreFailed = $true }
                    }
                    if (Test-Path -LiteralPath $oldDir) {
                        foreach ($item in (Get-ChildItem -LiteralPath $oldDir -Force)) {
                            $back = Join-Path $installDir $item.Name
                            $restored = $false
                            for ($try = 0; $try -lt 3 -and -not $restored; $try++) {
                                try {
                                    if (Test-Path -LiteralPath $back) {
                                        # The new files are back in staging, so this is the
                                        # old item that never left (its move was refused
                                        # half way). Keep it and drop the partial copy.
                                        if ($movedIn -contains $item.Name) { break }
                                        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
                                    }
                                    else {
                                        Move-Item -LiteralPath $item.FullName -Destination $back -Force -ErrorAction Stop
                                    }
                                    $restored = $true
                                }
                                catch { Start-Sleep -Milliseconds 300 }
                            }
                            if (-not $restored) { $restoreFailed = $true }
                        }
                        if (-not $restoreFailed -and -not (Get-ChildItem -LiteralPath $oldDir -Force)) {
                            Remove-Item -LiteralPath $oldDir -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
            }
            if ($restoreFailed) {
                # Never start a half restored install. Say exactly where the
                # previous version is kept.
                Write-Host ('Swap failed: ' + $renameError)
                Write-Host ('The previous version could not be put back. Its files are kept in: ' + $oldDir)
                Write-Host ('The new version is kept in: ' + $stagingDir)
                throw ('Installation failed during swap (error SWAP-RESTORE). Close every KeplerCrew window and any terminal open in the KeplerCrew folder, then run the installer again.')
            }
            if ($contentsSwapped) {
                $swapSucceeded = $true
            }
            else {
                # Swap failed - the old version stays in place
                Write-Host ('Swap failed: ' + $renameError)
                Write-Host ('Staging directory left at: ' + $stagingDir)
                # The running KeplerCrew was stopped for this update: start the
                # version that is still installed, so the app is not left down.
                $oldRun = Join-Path $installDir 'run.ps1'
                if ($running -and (Test-Path -LiteralPath $oldRun) -and ($env:KEPLER_NO_LAUNCH -ne '1')) {
                    try {
                        Clear-KeplerPackedAppEnvironment
                        Start-Process powershell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $oldRun + '"') -WorkingDirectory $installParent
                        Write-Host 'The installed version was started again.'
                    }
                    catch { }
                }
                throw ('Installation failed during swap (error SWAP-FAILED). Close any terminal or program that is open in the KeplerCrew folder and try again.')
            }
        }

        # Clean up .old on success
        if ($swapSucceeded -and (Test-Path -LiteralPath $oldDir)) {
            Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        # Update installDir reference after swap
        $installDir = $env:KEPLER_INSTALL_DIR
        if ([string]::IsNullOrWhiteSpace($installDir)) {
            $installDir = Join-Path $env:LOCALAPPDATA 'Programs\KeplerCrew'
        }
        $versionFile = Join-Path $installDir 'version.txt'
        $licenseFile = Join-Path $installDir 'licenses\customer.key'

        # Record the selected channel after the swap so updates cannot lose it.
        Set-Content -LiteralPath (Join-Path $installDir 'channel.txt') -Value $installChannel -NoNewline -Encoding ascii
        Write-Host ('Channel set to ' + $installChannel + '.')

        # Write version.txt LAST, only after swap succeeded
        Set-Content -LiteralPath $versionFile -Value $version -NoNewline -Encoding ascii

        # 8. Store the license for the launcher and the app -- user-only ACL.
        $licenseDir = Join-Path $installDir 'licenses'
        Save-KeplerLicenseKey -InstallerKeyPath $licenseFile -AppKeyPath $appKeyFile -Key $key -Chosen $license.Chosen

        # The folder swap replaced licenses\, so keep the terms acceptance next to the key.
        Write-KeplerTermsRecord -Path (Join-Path $licenseDir 'terms-acceptance.json') -Record $termsRecord

        Write-Host ('KeplerCrew ' + $version + ' installed.')

        # 9. Register the 'kepler' command -- newer bundles ship kepler.cmd; older
        #    archives without it skip this block so installs keep working unchanged.
        $keplerCmd = Join-Path $installDir 'kepler.cmd'
        if (Test-Path -LiteralPath $keplerCmd) {
            try {
                $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
                if ($null -eq $userPath) { $userPath = '' }
                $onPath = $false
                foreach ($entry in $userPath.Split(';')) {
                    if ($entry.Trim().TrimEnd('\') -eq $installDir.TrimEnd('\')) { $onPath = $true; break }
                }
                if (-not $onPath) {
                    [Environment]::SetEnvironmentVariable('Path', ($userPath.TrimEnd(';') + ';' + $installDir), 'User')
                }
                Write-Host 'The kepler command is registered - in a NEW terminal try: kepler open | kepler status | kepler stop'
            }
            catch {
                Write-Host ('Could not register the kepler command on PATH: ' + $_.Exception.Message)
            }
        }

        # 10. Launch, then verify the backend on loopback only.
        $runScript = Join-Path $installDir 'run.ps1'
        if ((Test-Path -LiteralPath $runScript) -and ($env:KEPLER_NO_LAUNCH -ne '1')) {
            Write-KeplerProgress -Stage 'starting' -Version $version -Detail 'starting KeplerCrew'
            Write-Host 'Starting KeplerCrew...'
            Clear-KeplerPackedAppEnvironment
            $launchStartedAt = Get-Date
            # The key is saved now. Handing the variable on would lock Settings > License
            # in the app until its next start.
            $envKey = $env:KEPLER_LICENSE_KEY
            $env:KEPLER_LICENSE_KEY = $null
            try {
                Start-Process powershell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $runScript + '"') -WorkingDirectory $installDir
            }
            finally { $env:KEPLER_LICENSE_KEY = $envKey }
            $healthyOn = Wait-KeplerLoopbackHealth
            if ($healthyOn -gt 0) {
                Write-Host ('Backend healthy on 127.0.0.1:' + $healthyOn + ' -- UI: http://127.0.0.1:' + $healthyOn + '/')
            }
            else {
                Show-KeplerStartFailureGuidance -InstallDir $installDir -Version $version -StartedAt $launchStartedAt
            }
        }
        else {
            Write-KeplerProgress -Stage 'starting' -Version $version -Detail 'launch skipped (KEPLER_NO_LAUNCH)'
            Write-Host ('Run it any time: powershell -NoProfile -ExecutionPolicy Bypass -File "' + $runScript + '"')
        }

        Write-KeplerProgress -Stage 'done' -Version $version -Detail ('KeplerCrew ' + $version + ' installed')
    }
    catch {
        if ($null -ne $script:pinnedBundleError) { return }
        # Error path safe under iex: do NOT exit (closes customer's console)
        # Print multi-line error in red with support contact
        $host.UI.WriteErrorLine('')
        $host.UI.WriteErrorLine('=== KeplerCrew Installation Failed ===')
        $host.UI.WriteErrorLine('')
        $host.UI.WriteErrorLine($_.Exception.Message)
        $host.UI.WriteErrorLine('')
        $host.UI.WriteErrorLine('Please try again or contact support@aichargelabs.com')
        $host.UI.WriteErrorLine('')
        # Run as a file (the in-app updater does this) there is no customer
        # console to keep open, and the caller needs the exit code.
        if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) { exit 1 }
        return
    }
}

if ($env:KEPLER_INSTALLER_TEST_ONLY -ne '1') {
    Install-KeplerCrew
    if ($null -ne $script:pinnedBundleError) {
        throw $script:pinnedBundleError
    }
}
