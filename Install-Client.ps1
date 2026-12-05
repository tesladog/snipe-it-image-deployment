<#
.SYNOPSIS
    Sets up a client device: pulls Client-SyncName.ps1 and client-config.json from the server share.

        Client-SyncName.ps1   ->  C:\Scripts\
        client-config.json    ->  C:\Scripts\image-files\

    Run from an elevated PowerShell:
        powershell -ExecutionPolicy Bypass -File .\Install-Client.ps1
        powershell -ExecutionPolicy Bypass -File .\Install-Client.ps1 -RunNow

    Source files live in the project root on the share (the server menu puts them there):
        <ShareRoot>\Client-SyncName.ps1       (server menu option 5 - Publish a client update)
        <ShareRoot>\client-config.json        (server menu option 3 - saved to the project root)

    Re-running it is safe: it repairs/updates both files and keeps a .bak of what it replaced.
#>
param(
    [string]$ShareRoot,
    [string]$ShareUser,
    [string]$SharePassword,
    [string]$InstallDir = "C:\Scripts",
    [string]$ConfigDir,
    [int]$WaitSeconds = 120,
    [switch]$KeepExistingConfig,   # don't overwrite an existing local client-config.json
    [switch]$RunNow                # start the client when the install is done
)

# ---------------- constants ----------------
$ClientScriptName     = "Client-SyncName.ps1"
$ClientConfigName     = "client-config.json"
$LogFile              = "C:\ProgramData\SnipeItSync\Install.log"
# ----------------------------------------------------------------------------------

if ([string]::IsNullOrWhiteSpace($ConfigDir)) { $ConfigDir = Join-Path $InstallDir "image-files" }

function Say {
    param([string]$Message, [string]$Level = "INFO")
    $color = 'Gray'
    switch ($Level) {
        'OK'    { $color = 'Green' }
        'WARN'  { $color = 'Yellow' }
        'ERROR' { $color = 'Red' }
        'STEP'  { $color = 'Cyan' }
    }
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Write-Host "[$stamp] " -ForegroundColor DarkGray -NoNewline
    Write-Host ("[{0,-5}] " -f $Level) -ForegroundColor $color -NoNewline
    Write-Host $Message -ForegroundColor $color
    try {
        $dir = Split-Path -Path $LogFile -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
        Add-Content -Path $LogFile -Value "[$stamp] [$Level] $Message" -Encoding utf8 -ErrorAction SilentlyContinue
    } catch { }
}

function Read-JsonFile {
    param([string]$Path)
    try { return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop) }
    catch { return $null }
}

function Get-ScriptVersion {
    param([string]$Path)
    try {
        $t = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ($t -match '(?m)^\s*\$ClientVersion\s*=\s*"([^"]+)"') { return $Matches[1] }
    } catch { }
    return $null
}

# Copies via a .new file so a failed copy never leaves a half-written target; keeps a .bak of the old file
function Install-File {
    param([string]$Source, [string]$Target)
    $new = "$Target.new"
    try {
        Copy-Item -LiteralPath $Source -Destination $new -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $Target) { Copy-Item -LiteralPath $Target -Destination "$Target.bak" -Force -ErrorAction SilentlyContinue }
        Move-Item -LiteralPath $new -Destination $Target -Force -ErrorAction Stop
        try { Unblock-File -LiteralPath $Target -ErrorAction SilentlyContinue } catch { }
    }
    finally {
        Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-Install {
    Say "Snipe-IT client installer" "STEP"

    # ---- admin ----
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Say "Run this from an elevated (Administrator) PowerShell." "ERROR"
        return 1
    }

    # ---- work out where the server is: parameter > existing local config > built-in default ----
    $localConfigPath = Join-Path $ConfigDir $ClientConfigName
    $local = Read-JsonFile $localConfigPath
    # optional private settings file next to this script (keep it out of the repo): Install-Client.json
    $settings = $null
    if ($PSScriptRoot) {
        $settingsPath = Join-Path $PSScriptRoot "Install-Client.json"
        if (Test-Path -LiteralPath $settingsPath) { $settings = Read-JsonFile $settingsPath }
    }

    $root = $ShareRoot
    if ([string]::IsNullOrWhiteSpace($root) -and $null -ne $settings -and $settings.ShareRoot) { $root = [string]$settings.ShareRoot }
    if ([string]::IsNullOrWhiteSpace($root) -and $null -ne $local) {
        if ($local.ShareRoot) { $root = [string]$local.ShareRoot }
        elseif ($local.ServerHost) { $root = "\\$($local.ServerHost)\$($local.ShareName)\$($local.BaseFolder)" }
    }
    if ([string]::IsNullOrWhiteSpace($root)) {
        Say "No server share is configured. Pass -ShareRoot \\server\share\folder (plus -ShareUser / -SharePassword if the share needs a login), or put them in Install-Client.json next to this script." "ERROR"
        return 1
    }
    $root = $root.TrimEnd('\')

    $user = $ShareUser
    $pass = $SharePassword
    if ([string]::IsNullOrEmpty($user) -and $null -ne $settings -and $settings.ShareUser) {
        $user = [string]$settings.ShareUser
        $pass = [string]$settings.SharePassword
    }
    if ([string]::IsNullOrEmpty($user) -and $null -ne $local -and $local.ShareUser) {
        $user = [string]$local.ShareUser
        $pass = [string]$local.SharePassword
    }

    Say "Server share : $root"
    Say "Install to   : $InstallDir   (config: $ConfigDir)"

    # ---- connect + wait for the share ----
    $unc = $root -replace '^(\\\\[^\\]+\\[^\\]+).*$', '$1'
    $srcScript = Join-Path $root $ClientScriptName
    $srcConfig = Join-Path $root $ClientConfigName
    $deadline  = (Get-Date).AddSeconds($WaitSeconds)
    $reachable = $false
    while ($true) {
        if (-not (Test-Path -LiteralPath $root)) {
            if ($user) {
                $netArgs = @('use', $unc)
                if ($pass) { $netArgs += $pass }
                $netArgs += "/user:$user"
                $netArgs += '/persistent:no'
                try { & net.exe @netArgs 2>&1 | Out-Null } catch { }
            }
        }
        if (Test-Path -LiteralPath $root) { $reachable = $true; break }
        if ((Get-Date) -gt $deadline) { break }
        Say "Waiting for the server share (network or login not ready yet)..." "WARN"
        Start-Sleep -Seconds 3
    }
    if (-not $reachable) {
        Say "Could not reach $root after $WaitSeconds seconds. Check the network, the IP and the share login." "ERROR"
        return 1
    }
    Say "Share reachable." "OK"

    # ---- check the source files ----
    $problems = @()
    if (-not (Test-Path -LiteralPath $srcScript)) { $problems += "Missing $srcScript  (server menu option 5: Publish a client update)" }
    if (-not (Test-Path -LiteralPath $srcConfig)) { $problems += "Missing $srcConfig  (server menu option 3: save the bootstrap config to the project root)" }
    if ($problems.Count -gt 0) {
        foreach ($p in $problems) { Say $p "ERROR" }
        return 1
    }

    $hashFile = "$srcScript.sha256"
    if (Test-Path -LiteralPath $hashFile) {
        $expected = ((Get-Content -LiteralPath $hashFile -Raw).Trim() -split '\s+')[0]
        $actual   = (Get-FileHash -LiteralPath $srcScript -Algorithm SHA256).Hash
        if ($expected -ine $actual) {
            Say "The client script does not match its published hash. Republish it on the server (menu option 5). Nothing was installed." "ERROR"
            return 1
        }
        Say "Client script hash verified." "OK"
    }
    else {
        Say "No .sha256 file next to the client script, skipping the hash check." "WARN"
    }

    $tokens = $null
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($srcScript, [ref]$tokens, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) {
        Say "The client script on the share has syntax errors: $($errs[0].Message). Nothing was installed." "ERROR"
        return 1
    }
    if ($null -eq (Read-JsonFile $srcConfig)) {
        Say "The client config on the share is not valid JSON. Nothing was installed." "ERROR"
        return 1
    }

    # ---- install ----
    foreach ($d in @($InstallDir, $ConfigDir)) {
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -Path $d -ItemType Directory -Force | Out-Null
            Say "Created $d"
        }
    }

    $destScript = Join-Path $InstallDir $ClientScriptName
    $destConfig = Join-Path $ConfigDir $ClientConfigName

    try {
        Install-File $srcScript $destScript
        Say "Installed $destScript (v$(Get-ScriptVersion $destScript))" "OK"
    }
    catch {
        Say "Could not install the client script: $($_.Exception.Message)" "ERROR"
        return 1
    }

    if ($KeepExistingConfig -and (Test-Path -LiteralPath $destConfig)) {
        Say "Kept the existing $destConfig (-KeepExistingConfig)." "WARN"
    }
    else {
        try {
            Install-File $srcConfig $destConfig
            Say "Installed $destConfig" "OK"
        }
        catch {
            Say "Could not install the client config: $($_.Exception.Message)" "ERROR"
            return 1
        }
    }

    Say "Client install complete." "OK"
    Say "Run it with:  powershell -ExecutionPolicy Bypass -File `"$destScript`"" "INFO"

    if ($RunNow) {
        Say "Starting the client now..." "STEP"
        $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$destScript`" -ConfigPath `"$destConfig`""
        Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argLine
    }
    return 0
}

$code = 1
try { $code = Invoke-Install }
catch { Say "Unexpected error: $($_.Exception.Message)" "ERROR" }
exit $code
