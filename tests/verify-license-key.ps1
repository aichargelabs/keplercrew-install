# Licence key step of the installer: which key is used, when the customer is asked,
# and that a new key reaches both places the app reads.
param([Parameter(Mandatory = $true)][string]$InstallerPath)
$ErrorActionPreference = 'Stop'
$env:KEPLER_INSTALLER_TEST_ONLY = '1'
. (Resolve-Path $InstallerPath).Path

$script:failures = 0
function Assert-That { param([bool]$Ok, [string]$What)
    if ($Ok) { Write-Host ('ok   ' + $What) } else { $script:failures++; Write-Host ('FAIL ' + $What) } }

$checker = {
    param($k)
    switch ($k) {
        'good-old' { return @{ Key = $k; Valid = $true; Code = 'VALID'; Id = 'old'; Expiry = '31 Dec 2026' } }
        'good-new' { return @{ Key = $k; Valid = $true; Code = 'VALID'; Id = 'new'; Expiry = '' } }
        'expired'  { return @{ Key = $k; Valid = $false; Code = 'EXPIRED'; Id = 'x'; Expiry = '5 Dec 2026' } }
        'offline'  { throw 'Could not check the license key with the license server' }
        default    { return @{ Key = $k; Valid = $false; Code = 'NOT_FOUND'; Id = ''; Expiry = '' } }
    }
}
function Invoke-Case { param([string]$EnvKey, [string[]]$Saved, [bool]$Interactive = $true, [bool]$Keep = $false, [object[]]$Answers = @())
    $script:asked = @(); $script:answers = [Collections.Queue]::new(@($Answers))
    $reader = { param($q, $wait) $script:asked += $q; $script:wait = $wait; if ($script:answers.Count) { $script:answers.Dequeue() } else { '' } }
    $script:key = $null; $script:problem = ''
    try { $script:key = (Select-KeplerLicenseKey -EnvKey $EnvKey -SavedKeys $Saved -Interactive $Interactive -KeepSaved $Keep -Checker $checker -Reader $reader | ForEach-Object { $script:chosen = $_.Chosen; $_ }).Key }
    catch { $script:problem = $_.Exception.Message }
}

Invoke-Case -Saved @('', 'good-old')
Assert-That ($key -eq 'good-old' -and $asked.Count -eq 1 -and $asked[0] -like 'Press Enter to use it*' -and $chosen -and $wait -eq 60) 'working saved key: asked once, Enter keeps it'
Invoke-Case -Saved @('good-old') -Answers @($null)
Assert-That ($key -eq 'good-old' -and -not $chosen) 'nobody answers: goes on with the saved key'
Invoke-Case -Saved @('good-old') -Answers @(' good-new ')
Assert-That ($key -eq 'good-new') 'working saved key: a pasted key replaces it'
Invoke-Case -Saved @('good-old') -Answers @('typo', '')
Assert-That ($key -eq 'good-old' -and $asked.Count -eq 2) 'wrong new key, then Enter: the saved key stays'
Invoke-Case -Saved @('expired') -Answers @('good-new')
Assert-That ($key -eq 'good-new' -and $asked[0] -like 'Enter your*' -and $wait -eq 0) 'expired saved key: asks for a new one'
Invoke-Case -Saved @('expired', 'good-old')
Assert-That ($key -eq 'good-old') 'expired app key, working installer key: the working one is offered'
Invoke-Case -Saved @() -Answers @('good-new')
Assert-That ($key -eq 'good-new') 'first install: asks'
Invoke-Case -Saved @() -Answers @('a', 'b', 'c', 'good-new')
Assert-That ($null -eq $key -and $asked.Count -eq 3 -and $problem -like '*Nothing was changed*') 'three wrong keys stop'
Invoke-Case -Saved @('good-old') -Keep $true
Assert-That ($key -eq 'good-old' -and $asked.Count -eq 0) 'KEPLER_KEEP_KEY: never asks for a working key'
Invoke-Case -Saved @('expired') -Keep $true -Answers @('good-new')
Assert-That ($key -eq 'good-new') 'KEPLER_KEEP_KEY: still asks when the saved key is dead'
Invoke-Case -Saved @('good-old') -Interactive $false
Assert-That ($key -eq 'good-old' -and $asked.Count -eq 0) 'no terminal: the working saved key is used'
Invoke-Case -Saved @('expired', 'good-old') -Interactive $false
Assert-That ($key -eq 'good-old' -and -not $chosen) 'no terminal, dead app key: falls back without claiming it was chosen'
Invoke-Case -Saved @('expired') -Interactive $false
Assert-That ($asked.Count -eq 0 -and $problem -like '*expired on 5 Dec 2026*KEPLER_LICENSE_KEY*') 'no terminal, expired key: says why and what to do'
Invoke-Case -Saved @() -Interactive $false
Assert-That ($problem -like 'Set KEPLER_LICENSE_KEY*') 'no terminal, no key: says what to do'
Invoke-Case -EnvKey 'good-new' -Saved @('good-old')
Assert-That ($key -eq 'good-new' -and $asked.Count -eq 0) 'KEPLER_LICENSE_KEY wins without a question'
Invoke-Case -EnvKey 'expired' -Saved @('good-old')
Assert-That ($null -eq $key -and $problem -like '*KEPLER_LICENSE_KEY cannot be used*') 'dead KEPLER_LICENSE_KEY: refused, not swapped silently'
Invoke-Case -Saved @('offline') -Answers @('good-new')
Assert-That ($asked.Count -eq 0 -and $problem -like 'Could not check*') 'licence server unreachable: never treated as a bad key'

$work = Join-Path ([IO.Path]::GetTempPath()) ('kepler-key-test-' + [Guid]::NewGuid().ToString('N'))
try {
    $installer = Join-Path $work 'inst\licenses\customer.key'; $app = Join-Path $work 'home\license.key'
    Save-KeplerLicenseKey -InstallerKeyPath $installer -AppKeyPath $app -Key 'k1'
    Assert-That ((Read-KeplerKeyFile $installer) -ceq 'k1' -and -not (Test-Path $app)) 'first install writes the installer key only'
    New-Item -ItemType Directory -Force -Path (Split-Path $app) | Out-Null
    Set-Content -LiteralPath $app -Value 'k1'
    Save-KeplerLicenseKey -InstallerKeyPath $installer -AppKeyPath $app -Key 'k0' -Chosen $false
    Assert-That ((Read-KeplerKeyFile $app) -ceq 'k1') 'a silent fallback never replaces the key saved in the app'
    Save-KeplerLicenseKey -InstallerKeyPath $installer -AppKeyPath $app -Key 'k2' -Chosen $true
    Assert-That ((Read-KeplerKeyFile $installer) -ceq 'k2' -and (Read-KeplerKeyFile $app) -ceq 'k2') 'a new key reaches the installer copy and the app copy'
    Save-KeplerLicenseKey -InstallerKeyPath $installer -AppKeyPath $app -Key 'k3' -Chosen $true
    Assert-That ((Read-KeplerKeyFile $app) -ceq 'k3') 'a locked-down key file can be replaced again'
    $lock = [IO.File]::Open($app, 'Open', 'Read', 'Read')
    try { Save-KeplerLicenseKey -InstallerKeyPath $installer -AppKeyPath $app -Key 'k4' -Chosen $true; $survived = $true } catch { $survived = $false } finally { $lock.Dispose() }
    Assert-That ($survived -and (Read-KeplerKeyFile $installer) -ceq 'k4') 'a locked app key file is reported, the install goes on'
    foreach ($file in $installer, $app) {
        $acl = (Get-Item -LiteralPath $file).GetAccessControl()  # Get-Acl fails under a PowerShell 7 module path
        Assert-That ($acl.AreAccessRulesProtected -and @($acl.Access).Count -eq 1) ('only this user can read ' + (Split-Path -Leaf $file))
    }
}
finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
if ($script:failures) { throw ([string]$script:failures + ' licence key checks failed') }
Write-Host 'All licence key checks passed.'
