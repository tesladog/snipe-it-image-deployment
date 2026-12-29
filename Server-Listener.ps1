<#
.SYNOPSIS
    Snipe-IT server: color-coded listener + setup menu.

    Run the listener (leave the window alone):
        powershell -ExecutionPolicy Bypass -File C:\Scripts\Server-Listener.ps1
    Run the setup menu (configs, scripts, client updates):
        powershell -ExecutionPolicy Bypass -File C:\Scripts\Server-Listener.ps1 -Setup

    Project root on the share (example: \\SERVER\share\project):
        <root>\Client-SyncName.ps1            newest client script (clients auto-update from this)
        <root>\Client-SyncName.ps1.sha256     hash written by "Publish a client update"
        <root>\client-config.json             generated bootstrap config for new images
        <root>\client\                        client requests (*.req) and reports (*.rep)
        <root>\client\configs\master.json     master config   (config 2 - applies to ALL devices)
        <root>\client\configs\devices\<Name>.json   device config (config 3 - only if a device differs)
        <root>\server\                        server replies (*.resp)
        <root>\scripts\                       drop scripts here; menu option 4 finds the unused ones
        <root>\reports\                       saved client reports

    Every device uses at least 2 configs: its local bootstrap config + master.json.
    A device with its own scripts or overrides gets a 3rd: devices\<Name>.json.
#>
param(
    [switch]$Setup,
    [string]$ConfigPath = "C:\Scripts\server-config.json"
)

$DefaultUsbFileName = "snipeit-client-config.json"
$ImageConfigDefault = "C:\Scripts\image-files\client-config.json"
$ClientScriptName   = "Client-SyncName.ps1"
$ServerVersion      = "1.6.1"
$ServerScriptName   = "Server-Listener.ps1"
$DefaultGitHubRepo  = "tesladog/snipe-it-image-deployment"
$script:RelaunchRequested = $false
$script:LastUpdateNotice  = $null

$script:LevelColors = @{
    INFO   = 'Gray'
    OK     = 'Green'
    WARN   = 'Yellow'
    ERROR  = 'Red'
    REQ    = 'Cyan'
    API    = 'DarkCyan'
    REPORT = 'Magenta'
    HINT   = 'DarkYellow'
}
$script:LastUnused    = $null
$script:InListener    = $false
$script:StopRequested = $false
$script:KeysEnabled   = $false

# ======================================================================
# Colored output helpers
# ======================================================================
function Write-Title   { param([string]$T) Write-Host ""; Write-Host $T -ForegroundColor Cyan }
function Write-Good    { param([string]$T) Write-Host $T -ForegroundColor Green }
function Write-Bad     { param([string]$T) Write-Host $T -ForegroundColor Red }
function Write-Caution { param([string]$T) Write-Host $T -ForegroundColor Yellow }
function Write-Dim     { param([string]$T) Write-Host $T -ForegroundColor DarkGray }

# ======================================================================
# JSON / misc helpers
# ======================================================================
function Read-JsonFile {
    param([string]$Path)
    try {
        return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -Path $dir -ItemType Directory -Force | Out-Null
    }
    $json = $Object | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Cur {
    param($Obj, [string]$Name, $Default)
    if ($null -ne $Obj -and $null -ne $Obj.PSObject.Properties[$Name]) {
        return $Obj.PSObject.Properties[$Name].Value
    }
    return $Default
}

function Get-UsbRoots {
    $roots = @()
    try {
        $disks = Get-Disk -ErrorAction Stop | Where-Object { $_.BusType -eq 'USB' }
        foreach ($d in $disks) {
            $parts = $d | Get-Partition -ErrorAction SilentlyContinue
            foreach ($p in $parts) {
                if ("$($p.DriveLetter)" -match '^[A-Za-z]$') { $roots += "$($p.DriveLetter):\" }
            }
        }
    } catch { }
    try {
        Get-CimInstance Win32_LogicalDisk -Filter "DriveType=2" -ErrorAction SilentlyContinue | ForEach-Object { $roots += "$($_.DeviceID)\" }
    } catch { }
    return @($roots | Select-Object -Unique)
}

function Get-ScriptVersion {
    param([string]$Path)
    try {
        $t = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ($t -match '(?m)^\s*\$ClientVersion\s*=\s*"([^"]+)"') { return $Matches[1] }
    } catch { }
    return $null
}

function Test-ScriptSyntax {
    param([string]$Path)
    $tokens = $null
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) { return @($errs | ForEach-Object { $_.Message }) }
    return @()
}

# ======================================================================
# Prompts
# ======================================================================
function Ask {
    param([string]$Question, [string]$Default = "")
    $suffix = ""
    if ($Default -ne "") { $suffix = " [$Default]" }
    Write-Host "$Question$suffix : " -ForegroundColor Yellow -NoNewline
    $a = Read-Host
    if ([string]::IsNullOrWhiteSpace($a)) { return $Default }
    return $a.Trim()
}

function AskYesNo {
    param([string]$Question, [bool]$Default = $true)
    $hint = "y/N"
    if ($Default) { $hint = "Y/n" }
    Write-Host "$Question ($hint) : " -ForegroundColor Yellow -NoNewline
    $a = Read-Host
    if ([string]::IsNullOrWhiteSpace($a)) { return $Default }
    return ($a.Trim().ToLower() -in @('y', 'yes', 'true', '1'))
}

function AskNumber {
    param([string]$Question, [int]$Default)
    $a = Ask $Question "$Default"
    $n = 0
    if ([int]::TryParse($a, [ref]$n)) { return $n }
    return $Default
}

function Select-FromList {
    param([string]$Prompt, [object[]]$Items, [scriptblock]$Label)
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ("  [{0}] " -f ($i + 1)) -ForegroundColor Yellow -NoNewline
        Write-Host (& $Label $Items[$i])
    }
    $n = AskNumber "$Prompt (0 = cancel)" 0
    if ($n -lt 1 -or $n -gt $Items.Count) { return $null }
    return $Items[$n - 1]
}

function Split-ShareRoot {
    param([string]$Root)
    if ($Root -match '^\\\\([^\\]+)\\([^\\]+)\\?(.*)$') {
        return @{ Host = $Matches[1]; Share = $Matches[2]; Base = ($Matches[3]).TrimEnd('\') }
    }
    return @{ Host = ""; Share = ""; Base = "" }
}

# ======================================================================
# Server config + share layout
# ======================================================================
function Get-ServerCfg {
    $sc = Read-JsonFile $ConfigPath
    if ($null -eq $sc) { return $null }
    $root = ([string](Get-Cur $sc 'ShareRoot' '')).TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($root)) { return $null }

    # NameSource decides where device names come from: SnipeIt | Csv | Pattern | None
    $source = 'SnipeIt'
    switch (([string](Get-Cur $sc 'NameSource' 'SnipeIt')).ToLower()) {
        'csv'     { $source = 'Csv' }
        'pattern' { $source = 'Pattern' }
        'none'    { $source = 'None' }
    }
    if ($source -eq 'SnipeIt' -and [string]::IsNullOrWhiteSpace([string](Get-Cur $sc 'SnipeItUrl' ''))) { return $null }

    $scripts = [string](Get-Cur $sc 'ScriptsFolder' '')
    if ([string]::IsNullOrWhiteSpace($scripts)) { $scripts = "$root\scripts" }
    return [pscustomobject]@{
        ShareRoot     = $root
        ScriptsFolder = $scripts.TrimEnd('\')
        NameSource    = $source
        SnipeItUrl    = ([string](Get-Cur $sc 'SnipeItUrl' '')).TrimEnd('/')
        ApiKey        = [string](Get-Cur $sc 'ApiKey' '')
        NameCsv       = [string](Get-Cur $sc 'NameCsv' 'names.csv')
        NamePattern   = [string](Get-Cur $sc 'NamePattern' 'PC-{serial}')
        GitHubRepo    = [string](Get-Cur $sc 'GitHubRepo' $DefaultGitHubRepo)
        CheckUpdates  = [bool](Get-Cur $sc 'CheckUpdatesOnStart' $true)
        Client        = "$root\client"
        Server        = "$root\server"
        Reports       = "$root\reports"
        Configs       = "$root\client\configs"
        Devices       = "$root\client\configs\devices"
        Master        = "$root\client\configs\master.json"
    }
}

# $true when the config can be used (Snipe-IT needs a token, the other name sources do not)
function Test-ServerCfgUsable {
    param($Cfg)
    if ($null -eq $Cfg) { return $false }
    if ($Cfg.NameSource -eq 'SnipeIt' -and [string]::IsNullOrWhiteSpace($Cfg.ApiKey)) { return $false }
    return $true
}

# Sets a property on a script item even if it does not exist yet
function Set-ItemField {
    param($Item, [string]$Name, $Value)
    if ($null -ne $Item.PSObject.Properties[$Name]) { $Item.$Name = $Value }
    else { $Item | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
}

function Initialize-ShareFolders {
    param($Sc)
    foreach ($p in @($Sc.Client, $Sc.Server, $Sc.Reports, $Sc.ScriptsFolder, $Sc.Configs, $Sc.Devices)) {
        try {
            if (-not (Test-Path -LiteralPath $p)) { New-Item -Path $p -ItemType Directory -Force -ErrorAction Stop | Out-Null }
        }
        catch {
            Write-Caution "Could not create $p : $($_.Exception.Message)"
        }
    }
}

function New-DefaultMasterObject {
    return [ordered]@{
        Settings = [ordered]@{
            RestartMode                 = "Prompt"
            RestartDelaySeconds         = 15
            RestartPromptText           = "Setup finished. A restart is needed to finish applying changes."
            NoticeText                  = ""
            RunScripts                  = $true
            RunScriptsWhenNameUnchanged = $true
            ScriptTimeoutSeconds        = 900
            ReportMode                  = "Always"
            ReportIncludeOutput         = $true
            ReportOutputLines           = 15
            ReportSaveFiles             = $true
            ReportFolder                = "reports"
            ReportKeepDays              = 0
            ResumeRunAs                 = "Admins"
            MaxResumeRuns               = 6
            AutoLogonUser               = ""
            AutoLogonPassword           = ""
            AutoLogonDomain             = "."
        }
        PreRename  = @()
        PostRename = @()
        PostReboot = @()
    }
}

# Creates master.json if it is missing. Returns $true when it had to create it.
function Initialize-MasterConfig {
    param($Sc)
    if (-not (Test-Path -LiteralPath $Sc.Master)) {
        Write-JsonFile $Sc.Master (New-DefaultMasterObject)
        return $true
    }
    return $false
}

# Reads a master/device config into an editable ordered object
function Read-ConfigFile {
    param([string]$Path)
    $obj = [ordered]@{ Settings = [ordered]@{}; PreRename = @(); PostRename = @(); PostReboot = @() }
    $j = Read-JsonFile $Path
    if ($null -ne $j) {
        foreach ($p in $j.PSObject.Properties) {
            if ($p.Name -notin @('Settings', 'PreRename', 'PostRename', 'PostReboot')) { $obj[$p.Name] = $p.Value }
        }
        if ($j.Settings) {
            foreach ($p in $j.Settings.PSObject.Properties) { $obj.Settings[$p.Name] = $p.Value }
        }
        $obj.PreRename  = @($j.PreRename  | Where-Object { $_ })
        $obj.PostRename = @($j.PostRename | Where-Object { $_ })
        $obj.PostReboot = @($j.PostReboot | Where-Object { $_ })
    }
    return $obj
}

function Add-ItemToConfig {
    param($Obj, $Item, [string]$Phase)
    $key = 'PostRename'
    if ($Phase -eq 'Pre') { $key = 'PreRename' }
    if ($Phase -eq 'Reboot') { $key = 'PostReboot' }
    $list = New-Object System.Collections.ArrayList
    foreach ($e in @($Obj[$key])) { if ($e) { [void]$list.Add($e) } }
    [void]$list.Add($Item)
    $Obj[$key] = @($list)
}

# Master settings with defaults filled in for anything the file does not have yet
function Get-MasterSettings {
    param($Sc)
    $set = (New-DefaultMasterObject).Settings
    $obj = Read-ConfigFile $Sc.Master
    foreach ($k in @($obj.Settings.Keys)) { $set[$k] = $obj.Settings[$k] }
    return $set
}

function Get-ReportFolder {
    param($Sc, $Settings)
    $f = [string]$Settings.ReportFolder
    if ([string]::IsNullOrWhiteSpace($f)) { $f = "reports" }
    if ([IO.Path]::IsPathRooted($f)) { return $f.TrimEnd('\') }
    return (Join-Path $Sc.ShareRoot $f).TrimEnd('\')
}

# Deletes saved reports older than ReportKeepDays (0 = keep forever). Returns how many were removed.
function Remove-OldReports {
    param($Sc)
    try {
        $ms   = Get-MasterSettings $Sc
        $days = [int]$ms.ReportKeepDays
        if ($days -le 0) { return 0 }
        $dir = Get-ReportFolder $Sc $ms
        if (-not (Test-Path -LiteralPath $dir)) { return 0 }
        $cut = (Get-Date).AddDays(-$days)
        $old = @(Get-ChildItem -LiteralPath $dir -Filter "*.json" -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cut })
        foreach ($f in $old) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        return $old.Count
    }
    catch { return 0 }
}

# ======================================================================
# Script folder scanning
# ======================================================================
function Resolve-ScriptPath {
    param([string]$Path, [string]$Root)
    if ([IO.Path]::IsPathRooted($Path)) { return [IO.Path]::GetFullPath($Path) }
    return [IO.Path]::GetFullPath((Join-Path $Root $Path))
}

function ConvertTo-StoredPath {
    param([string]$Full, [string]$Root)
    $r = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    $f = [IO.Path]::GetFullPath($Full)
    if ($f.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) { return $f.Substring($r.Length) }
    return $f
}

function Get-AllScripts {
    param($Sc)
    $exts = @('.ps1', '.bat', '.cmd', '.exe')
    return @(Get-ChildItem -LiteralPath $Sc.ScriptsFolder -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $exts -contains $_.Extension.ToLower() } | Sort-Object FullName)
}

# Every script path referenced by master.json and any device config
function Get-ScriptReferences {
    param($Sc)
    $refs = @{}
    $files = @()
    if (Test-Path -LiteralPath $Sc.Master) { $files += $Sc.Master }
    if (Test-Path -LiteralPath $Sc.Devices) {
        $files += @(Get-ChildItem -LiteralPath $Sc.Devices -Filter "*.json" -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    }
    foreach ($f in $files) {
        $j = Read-JsonFile $f
        if ($null -eq $j) { continue }
        foreach ($i in (@($j.PreRename) + @($j.PostRename) + @($j.PostReboot))) {
            if ($i -and $i.Path) {
                try { $refs[(Resolve-ScriptPath ([string]$i.Path) $Sc.ShareRoot).ToLower()] = $f } catch { }
            }
        }
    }
    return $refs
}

function Get-UnusedScripts {
    param($Sc)
    if (-not (Test-Path -LiteralPath $Sc.ScriptsFolder)) { return @() }
    $refs = Get-ScriptReferences $Sc
    return @(Get-AllScripts $Sc | Where-Object { -not $refs.ContainsKey(([IO.Path]::GetFullPath($_.FullName)).ToLower()) })
}

# ======================================================================
# Snipe-IT lookup (asset ID, asset tag number, or name)
# ======================================================================
function Find-SnipeAsset {
    param($Sc, [string]$Query)
    $headers = @{ Accept = "application/json"; Authorization = "Bearer $($Sc.ApiKey)" }
    $found = New-Object System.Collections.ArrayList

    $n = 0
    if ([int]::TryParse($Query, [ref]$n)) {
        try {
            $a = Invoke-RestMethod -Uri "$($Sc.SnipeItUrl)/hardware/$n" -Headers $headers -Method Get -TimeoutSec 15 -ErrorAction Stop
            if ($a -and $a.id) { [void]$found.Add($a) }
        } catch { }
    }

    if ($found.Count -eq 0) {
        try {
            $url = "$($Sc.SnipeItUrl)/hardware?search=$([uri]::EscapeDataString($Query))&limit=25"
            $r = Invoke-RestMethod -Uri $url -Headers $headers -Method Get -TimeoutSec 15 -ErrorAction Stop
            $rows = @($r.rows | Where-Object { $_ })
            $exact = @($rows | Where-Object { "$($_.name)" -ieq $Query })
            if ($exact.Count -gt 0) { $rows = $exact }
            foreach ($row in $rows) { [void]$found.Add($row) }
        }
        catch {
            Write-Bad "Snipe-IT lookup failed: $($_.Exception.Message)"
        }
    }
    return $found.ToArray()
}

# ======================================================================
# GitHub: releases, downloads, server self-update, client version picker
# ======================================================================
function Get-GitHubRepo {
    $sc = Get-ServerCfg
    $r = $DefaultGitHubRepo
    if ($null -ne $sc -and $sc.GitHubRepo) { $r = [string]$sc.GitHubRepo }
    return $r.Trim().Trim('/')
}

function Set-Tls {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

function Invoke-GitHubApi {
    param([string]$Path)
    Set-Tls
    $headers = @{ 'User-Agent' = 'SnipeItDeploy'; 'Accept' = 'application/vnd.github+json' }
    return Invoke-RestMethod -Uri "https://api.github.com/repos/$(Get-GitHubRepo)/$Path" -Headers $headers -TimeoutSec 20 -ErrorAction Stop
}

# Windows PowerShell 5.1 can hand a JSON list back as ONE array object instead of separate items.
# This always returns the individual items (and flattens one level of nesting).
function Expand-Items {
    param($Data)
    $out = @()
    foreach ($d in @($Data)) {
        if ($d -is [System.Array]) { foreach ($x in $d) { if ($x) { $out += $x } } }
        elseif ($d) { $out += $d }
    }
    return $out
}

# Releases (newest first). Falls back to plain tags when the repo has no releases yet.
function Get-GitHubReleases {
    $list = @()
    try {
        $relData = Invoke-GitHubApi "releases?per_page=30"
        foreach ($r in @(Expand-Items $relData)) {
            if ($r -and -not $r.draft) {
                $assets = @()
                foreach ($a in @($r.assets)) {
                    if ($a) { $assets += [pscustomobject]@{ Name = [string]$a.name; Url = [string]$a.browser_download_url } }
                }
                $when = $null
                try { $when = [datetime]$r.published_at } catch { }
                $list += [pscustomobject]@{ Tag = [string]$r.tag_name; Name = [string]$r.name; Date = $when; Pre = [bool]$r.prerelease; Assets = $assets }
            }
        }
    }
    catch { Write-Caution "GitHub releases lookup failed: $($_.Exception.Message)" }

    if ($list.Count -eq 0) {
        try {
            $tagData = Invoke-GitHubApi "tags?per_page=30"
            foreach ($t in @(Expand-Items $tagData)) {
                if ($t) { $list += [pscustomobject]@{ Tag = [string]$t.name; Name = ""; Date = $null; Pre = $false; Assets = @() } }
            }
        } catch { }
    }
    return $list
}

function Get-LatestRelease {
    param($Releases)
    $stable = @($Releases | Where-Object { -not $_.Pre })
    if ($stable.Count -gt 0) { return $stable[0] }
    return $Releases[0]
}

function Get-GitHubFile {
    param([string]$Ref, [string]$File, [string]$Dest)
    Set-Tls
    $url = "https://raw.githubusercontent.com/$(Get-GitHubRepo)/$Ref/$File"
    try {
        Invoke-WebRequest -Uri $url -OutFile $Dest -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'SnipeItDeploy' } -ErrorAction Stop
    }
    catch {
        throw "Could not download $url : $($_.Exception.Message)"
    }
    if ((Get-Item -LiteralPath $Dest).Length -lt 100) { throw "Downloaded $File looks empty ($url)." }
}

# Gets a file for a release: the release ASSET with that exact name first (what you attach on the Releases page),
# then the file in the repo at the release's tag.
function Get-ReleaseFile {
    param($Release, [string]$File, [string]$Dest)
    Set-Tls
    $asset = $null
    foreach ($a in @($Release.Assets)) {
        if ($a -and ([string]$a.Name) -ieq $File) { $asset = $a; break }
    }
    if ($null -ne $asset) {
        try {
            Invoke-WebRequest -Uri $asset.Url -OutFile $Dest -UseBasicParsing -TimeoutSec 90 -Headers @{ 'User-Agent' = 'SnipeItDeploy' } -ErrorAction Stop
            if ((Get-Item -LiteralPath $Dest).Length -ge 100) { return }
        }
        catch { Write-Caution "The release asset $File could not be downloaded ($($_.Exception.Message)); trying the repo file instead." }
    }
    try { Get-GitHubFile $Release.Tag $File $Dest }
    catch { throw "$File is not attached to release '$($Release.Tag)' and was not found in the repo at that tag. $($_.Exception.Message)" }
}

function Get-VersionFromScript {
    param([string]$Path, [string]$VarName)
    try {
        $t = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ($t -match ('(?m)^\s*\$' + $VarName + '\s*=\s*"([^"]+)"')) { return $Matches[1] }
    } catch { }
    return $null
}

# Downloads one file from a release into %TEMP% and inspects it (version + syntax)
function Get-Candidate {
    param($Release, [string]$FileName, [string]$VersionVar)
    $tmp = Join-Path $env:TEMP ("snipeit_{0}_{1}" -f ($Release.Tag -replace '[^\w\.-]', '_'), $FileName)
    Get-ReleaseFile $Release $FileName $tmp
    return [pscustomobject]@{
        Release      = $Release
        Tag          = $Release.Tag
        File         = $tmp
        Version      = (Get-VersionFromScript $tmp $VersionVar)
        SyntaxErrors = @(Test-ScriptSyntax $tmp)
    }
}

function Select-GitHubRelease {
    param([switch]$Latest)
    Write-Dim "Contacting GitHub ($(Get-GitHubRepo))..."
    $rels = @(Get-GitHubReleases)
    if ($rels.Count -eq 0) {
        Write-Caution "No releases or tags found in $(Get-GitHubRepo) yet."
        if (AskYesNo "Use the 'main' branch instead?" $false) {
            return [pscustomobject]@{ Tag = 'main'; Name = 'main branch'; Date = $null; Pre = $true; Assets = @() }
        }
        return $null
    }
    if ($Latest) { return (Get-LatestRelease $rels) }
    return (Select-FromList "Which version?" $rels {
        param($r)
        $d = ""
        if ($r.Date) { $d = $r.Date.ToString('yyyy-MM-dd') }
        $pre = ""
        if ($r.Pre) { $pre = "  (pre-release)" }
        "{0,-14} {1}   {2}{3}" -f $r.Tag, $d, $r.Name, $pre
    })
}

# $null when the server script is current, otherwise the candidate (downloaded file + version)
function Test-ServerUpdate {
    $rels = @(Get-GitHubReleases)
    if ($rels.Count -eq 0) { return $null }
    $cand = Get-Candidate (Get-LatestRelease $rels) $ServerScriptName 'ServerVersion'
    if ($cand.SyntaxErrors.Count -gt 0 -or -not $cand.Version) { return $null }
    try { if ([version]$cand.Version -gt [version]$ServerVersion) { return $cand } } catch { }
    return $null
}

# Replaces this script with the downloaded one. In listener mode the listener then restarts itself.
function Install-ServerScript {
    param($Cand, [switch]$Yes)
    $target = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($target)) { Write-Bad "Cannot update: the script was not started from a file."; return $false }
    if ($Cand.SyntaxErrors.Count -gt 0) {
        Write-Bad "That version has syntax errors and was NOT installed:"
        $Cand.SyntaxErrors | Select-Object -First 3 | ForEach-Object { Write-Bad "  $_" }
        return $false
    }
    if (-not $Cand.Version) { Write-Bad "That version has no `$ServerVersion line, so it cannot be verified."; return $false }

    $older = $false
    try { $older = ([version]$Cand.Version -le [version]$ServerVersion) } catch { }
    if ($older) {
        Write-Caution "v$($Cand.Version) is the same as or older than the running v$ServerVersion."
        if (-not (AskYesNo "Install it anyway?" $false)) { return $false }
    }
    if (-not $Yes) {
        if (-not (AskYesNo "Replace $target with v$($Cand.Version) (release $($Cand.Tag))?" $true)) { return $false }
    }
    try {
        Copy-Item -LiteralPath $target -Destination "$target.bak" -Force -ErrorAction Stop
        Copy-Item -LiteralPath $Cand.File -Destination "$target.new" -Force -ErrorAction Stop
        Move-Item -LiteralPath "$target.new" -Destination $target -Force -ErrorAction Stop
    }
    catch {
        Write-Bad "Could not replace the script: $($_.Exception.Message)"
        return $false
    }
    Write-Good "Server script updated to v$($Cand.Version) (release $($Cand.Tag)). Previous copy: $target.bak"
    if ($Setup) {
        Write-Dim "Start the script again to use the new version."
        return $true
    }
    $script:RelaunchRequested = $true
    $script:StopRequested = $true
    Write-Good "The listener restarts itself in a moment."
    return $true
}

# Menu: update the server script, latest release or a version you pick
function Update-ServerScript {
    Write-Title "=== Update the server script from GitHub ==="
    Write-Dim "Running v$ServerVersion   Repo: $(Get-GitHubRepo)"
    $latestOnly = AskYesNo "Use the latest release? (No = pick a version from the list)" $true
    $rel = Select-GitHubRelease -Latest:$latestOnly
    if ($null -eq $rel) { Write-Dim "Cancelled."; return $false }
    try { $cand = Get-Candidate $rel $ServerScriptName 'ServerVersion' }
    catch { Write-Bad "Download failed: $($_.Exception.Message)"; return $false }
    Write-Host "Selected release $($rel.Tag): server script v$($cand.Version)"
    return (Install-ServerScript $cand)
}

# Checks GitHub for a newer server script.  -Startup waits for [U]; -Interactive asks; -Quiet only logs.
function Invoke-ServerUpdateCheck {
    param([switch]$Startup, [switch]$Interactive, [switch]$Quiet)
    $cand = $null
    try { $cand = Test-ServerUpdate }
    catch {
        if (-not $Quiet) { Write-SyncLog "Could not check GitHub for a server update: $($_.Exception.Message)" "WARN" }
        return
    }
    if ($null -eq $cand) {
        if ($Interactive) { Write-SyncLog "The server script is up to date (v$ServerVersion)." "OK" }
        return
    }
    if ($Interactive -or $Startup -or $script:LastUpdateNotice -ne $cand.Version) {
        $script:LastUpdateNotice = $cand.Version
        Write-SyncLog "Server update available: v$($cand.Version) (release $($cand.Tag)); you are running v$ServerVersion." "HINT"
    }
    if ($Startup -and $script:KeysEnabled) {
        Write-SyncLog "Press [U] within 10 seconds to update now, or any other key to skip." "HINT"
        $k = Wait-OrKey 10
        if ($k -eq 'U') { [void](Install-ServerScript $cand -Yes) }
    }
    elseif ($Interactive) {
        if (AskYesNo "Update the server script to v$($cand.Version) now?" $true) { [void](Install-ServerScript $cand -Yes) }
    }
    elseif (-not $Quiet) {
        Write-SyncLog "Press [U] any time to update." "HINT"
    }
}

# Menu: take a client version from GitHub and publish it to the share so devices pick it up
function Publish-ClientFromGitHub {
    Write-Title "=== Get a client version from GitHub and publish it ==="
    $sc = Get-ServerCfg
    if ($null -eq $sc) { Write-Bad "Create the server config first (menu option 1)."; return }

    $latestOnly = AskYesNo "Use the latest release? (No = pick a version from the list)" $true
    $rel = Select-GitHubRelease -Latest:$latestOnly
    if ($null -eq $rel) { Write-Dim "Cancelled."; return }

    try { $cand = Get-Candidate $rel $ClientScriptName 'ClientVersion' }
    catch { Write-Bad "Download failed: $($_.Exception.Message)"; return }
    if ($cand.SyntaxErrors.Count -gt 0) {
        Write-Bad "That client has syntax errors and was NOT published:"
        $cand.SyntaxErrors | Select-Object -First 3 | ForEach-Object { Write-Bad "  $_" }
        return
    }
    if (-not $cand.Version) { Write-Bad "That client has no `$ClientVersion line."; return }

    $dest = Join-Path $sc.ShareRoot $ClientScriptName
    $cur  = Get-ScriptVersion $dest
    Write-Host "Published on the share now: " -NoNewline
    if ($cur) { Write-Host "v$cur" -ForegroundColor White } else { Write-Host "nothing" -ForegroundColor DarkGray }
    Write-Host "Selected from GitHub      : v$($cand.Version)  (release $($rel.Tag))" -ForegroundColor White
    Write-Dim "Devices with UpdateMode 'Match' switch to exactly this version (even an older one); 'Newer' devices only move forward."
    Write-Caution "Test it on ONE device first. Every client runs what you publish."
    if (-not (AskYesNo "Publish v$($cand.Version) to $dest ?" $true)) { Write-Dim "Cancelled."; return }

    try {
        if (Test-Path -LiteralPath $dest) { Copy-Item -LiteralPath $dest -Destination "$dest.bak" -Force }
        Copy-Item -LiteralPath $cand.File -Destination $dest -Force -ErrorAction Stop
        $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
        [System.IO.File]::WriteAllText("$dest.sha256", $hash, (New-Object System.Text.UTF8Encoding($false)))
        Write-Good "Published client v$($cand.Version) -> $dest (hash file written)."
    }
    catch {
        Write-Bad "Publish failed: $($_.Exception.Message)"
        return
    }

    # optional extras from the same release
    if (AskYesNo "Also copy Install-Client.ps1 from this release to the project root?" $true) {
        try {
            $tmp = Join-Path $env:TEMP "snipeit_install_client.ps1"
            Get-ReleaseFile $rel "Install-Client.ps1" $tmp
            if (@(Test-ScriptSyntax $tmp).Count -gt 0) { throw "Install-Client.ps1 has syntax errors." }
            $idest = Join-Path $sc.ShareRoot "Install-Client.ps1"
            if (Test-Path -LiteralPath $idest) { Copy-Item -LiteralPath $idest -Destination "$idest.bak" -Force }
            Copy-Item -LiteralPath $tmp -Destination $idest -Force
            Write-Good "Copied Install-Client.ps1 -> $idest"
        }
        catch { Write-Caution "Could not copy Install-Client.ps1: $($_.Exception.Message)" }
    }
    foreach ($a in @($rel.Assets | Where-Object { $_.Name -like '*.exe' })) {
        if (AskYesNo "Copy the launcher $($a.Name) from this release to the project root?" $true) {
            try {
                Set-Tls
                $edest = Join-Path $sc.ShareRoot $a.Name
                Invoke-WebRequest -Uri $a.Url -OutFile $edest -UseBasicParsing -TimeoutSec 120 -Headers @{ 'User-Agent' = 'SnipeItDeploy' } -ErrorAction Stop
                Write-Good "Copied $($a.Name) -> $edest"
            }
            catch { Write-Caution "Could not copy $($a.Name): $($_.Exception.Message)" }
        }
    }
}

# ======================================================================
# Setup: server config
# ======================================================================
function New-ServerConfig {
    Write-Title "=== Server config ==="
    $cur = Read-JsonFile $ConfigPath

    $shareRoot = Ask "Project root on the share (UNC or local path, e.g. \\server\share\folder)" ([string](Get-Cur $cur 'ShareRoot' ''))
    if ([string]::IsNullOrWhiteSpace($shareRoot)) { Write-Bad "The project root is required. Nothing was saved."; return }
    $scripts = Ask "Scripts folder (drop scripts here)" ([string](Get-Cur $cur 'ScriptsFolder' "$($shareRoot.TrimEnd('\'))\scripts"))

    Write-Host ""
    Write-Host "Where do device names come from?"
    Write-Host "  1) " -ForegroundColor Yellow -NoNewline; Write-Host "Snipe-IT - look each device up by serial number in Snipe-IT"
    Write-Host "  2) " -ForegroundColor Yellow -NoNewline; Write-Host "CSV file - a list with a header row:  serial,name"
    Write-Host "  3) " -ForegroundColor Yellow -NoNewline; Write-Host "Pattern  - build the name, for example PC-{serial}"
    Write-Host "  4) " -ForegroundColor Yellow -NoNewline; Write-Host "None     - never rename; only run scripts and send reports"
    $curSrc = [string](Get-Cur $cur 'NameSource' 'SnipeIt')
    $defNum = "1"
    if ($curSrc -ieq 'Csv') { $defNum = "2" }
    if ($curSrc -ieq 'Pattern') { $defNum = "3" }
    if ($curSrc -ieq 'None') { $defNum = "4" }
    $pick = Ask "Choose" $defNum
    $source = "SnipeIt"
    if ($pick -eq "2") { $source = "Csv" }
    elseif ($pick -eq "3") { $source = "Pattern" }
    elseif ($pick -eq "4") { $source = "None" }

    $url     = [string](Get-Cur $cur 'SnipeItUrl' '')
    $key     = [string](Get-Cur $cur 'ApiKey' '')
    $csv     = [string](Get-Cur $cur 'NameCsv' 'names.csv')
    $pattern = [string](Get-Cur $cur 'NamePattern' 'PC-{serial}')

    if ($source -eq "SnipeIt") {
        $url = Ask "Snipe-IT API URL (e.g. http://snipeit.example.local/api/v1)" $url
        if ([string]::IsNullOrWhiteSpace($url)) { Write-Bad "The Snipe-IT API URL is required for this name source. Nothing was saved."; return }
        $label = "Snipe-IT API token"
        if ($key) { $label = "Snipe-IT API token (Enter keeps the current one)" }
        Write-Host "$label : " -ForegroundColor Yellow -NoNewline
        $newKey = Read-Host
        if (-not [string]::IsNullOrWhiteSpace($newKey)) { $key = $newKey.Trim() }
    }
    elseif ($source -eq "Csv") {
        $csv = Ask "CSV file (relative to the project root, or a full path)" $csv
        Write-Dim "Format: first line 'serial,name', then one device per line."
    }
    elseif ($source -eq "Pattern") {
        $pattern = Ask "Name pattern (tokens {serial} {model} {manufacturer}; letters, digits and hyphens, max 15 characters)" $pattern
    }
    else {
        Write-Dim "Devices keep their current names; the configured scripts still run."
    }

    $ghRepo  = Ask "GitHub repo for updates (owner/name)" ([string](Get-Cur $cur 'GitHubRepo' $DefaultGitHubRepo))
    $ghCheck = AskYesNo "Check GitHub for a newer server script when the listener starts?" ([bool](Get-Cur $cur 'CheckUpdatesOnStart' $true))
    $poll    = AskNumber "Poll interval (seconds)" ([int](Get-Cur $cur 'PollSeconds' 2))
    $logOn   = AskYesNo "Write a log file?" ([bool](Get-Cur $cur 'EnableLogging' $true))
    $logFile = Ask "Log file path" ([string](Get-Cur $cur 'LogFile' "C:\Logs\SnipeIt-ServerSync.log"))

    $cfg = [ordered]@{
        ShareRoot           = $shareRoot
        ScriptsFolder       = $scripts
        NameSource          = $source
        SnipeItUrl          = $url
        ApiKey              = $key
        NameCsv             = $csv
        NamePattern         = $pattern
        PollSeconds         = $poll
        ApiTimeoutSec       = 15
        GitHubRepo          = $ghRepo
        CheckUpdatesOnStart = $ghCheck
        EnableLogging       = $logOn
        LogFile             = $logFile
    }
    Write-JsonFile $ConfigPath $cfg
    Write-Good "Saved server config: $ConfigPath"

    $sc = Get-ServerCfg
    if ($null -ne $sc) {
        Initialize-ShareFolders $sc
        if (Initialize-MasterConfig $sc) { Write-Good "Created default master config: $($sc.Master)" }
    }
}

# ======================================================================
# Setup: master config (restart behavior, messages, defaults for ALL devices)
# ======================================================================
function New-MasterConfig {
    Write-Title "=== Master config (applies to ALL devices) ==="
    $sc = Get-ServerCfg
    if ($null -eq $sc) { Write-Bad "Create the server config first (menu option 1)."; return }
    Initialize-ShareFolders $sc

    $obj = Read-ConfigFile $sc.Master
    $set = (New-DefaultMasterObject).Settings
    foreach ($k in @($obj.Settings.Keys)) { $set[$k] = $obj.Settings[$k] }

    Write-Host ""
    Write-Host "What should a device do when setup finishes?"
    Write-Host "  1) " -ForegroundColor Yellow -NoNewline; Write-Host "Prompt - shows buttons: Restart now / Restart later"
    Write-Host "  2) " -ForegroundColor Yellow -NoNewline; Write-Host "Auto   - shows 'This device will restart when setup is finished', counts down, restarts (no choice)"
    Write-Host "  3) " -ForegroundColor Yellow -NoNewline; Write-Host "None   - no restart; the device just says setup is complete"
    $defNum = "1"
    if ($set.RestartMode -ieq 'Auto') { $defNum = "2" }
    if ($set.RestartMode -ieq 'None') { $defNum = "3" }
    $pick = Ask "Choose" $defNum
    $mode = "Prompt"
    if ($pick -eq "2") { $mode = "Auto" }
    if ($pick -eq "3") { $mode = "None" }
    $set['RestartMode'] = $mode

    if ($mode -eq "Auto") {
        $set['RestartDelaySeconds'] = AskNumber "Countdown before the restart (seconds)" ([int]$set.RestartDelaySeconds)
    }
    if ($mode -eq "Prompt") {
        $set['RestartPromptText'] = Ask "Message above the Restart buttons" ([string]$set.RestartPromptText)
    }
    $set['NoticeText'] = Ask "Notice shown at the bottom of the window during setup (blank = automatic)" ([string]$set.NoticeText)
    $set['RunScripts'] = AskYesNo "Run the pre/post rename scripts?" ([bool]$set.RunScripts)
    $set['RunScriptsWhenNameUnchanged'] = AskYesNo "Run scripts even if the name is already correct?" ([bool]$set.RunScriptsWhenNameUnchanged)
    $set['ScriptTimeoutSeconds'] = AskNumber "Default script timeout (seconds)" ([int]$set.ScriptTimeoutSeconds)

    Write-Host ""
    Write-Host "Post-restart scripts (they run after the restart)" -ForegroundColor Cyan
    Write-Host "  1) " -ForegroundColor Yellow -NoNewline; Write-Host "Admins - resume when an administrator logs on (shows the progress window)"
    Write-Host "  2) " -ForegroundColor Yellow -NoNewline; Write-Host "System - resume at startup as SYSTEM (no window, nobody needs to log on)"
    $resDef = "1"
    if ($set.ResumeRunAs -ieq 'System') { $resDef = "2" }
    $rr = Ask "Choose" $resDef
    $set['ResumeRunAs'] = "Admins"
    if ($rr -eq "2") { $set['ResumeRunAs'] = "System" }
    $set['MaxResumeRuns'] = AskNumber "Give up resuming after this many attempts" ([int]$set.MaxResumeRuns)

    Write-Host ""
    Write-Host "Auto logon after the restart (local admin account; used after the rename restart and for post-restart scripts)" -ForegroundColor Cyan
    Write-Caution "The password is stored in PLAIN TEXT in master.json on the share. Use a dedicated local admin account."
    Write-Dim "Only used when 'Admins' resume mode is chosen. Type - to turn auto logon off."
    $u = Ask "Local admin username (blank/- = off)" ([string]$set.AutoLogonUser)
    if ($u -eq '-') { $u = '' }
    $set['AutoLogonUser'] = $u
    if ([string]::IsNullOrWhiteSpace($u)) {
        $set['AutoLogonPassword'] = ""
    }
    else {
        $label = "Password for '$u'"
        if (-not [string]::IsNullOrEmpty([string]$set.AutoLogonPassword)) { $label += " (Enter keeps the current one)" }
        Write-Host "$label : " -ForegroundColor Yellow -NoNewline
        $sec   = Read-Host -AsSecureString
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        if (-not [string]::IsNullOrEmpty($plain)) { $set['AutoLogonPassword'] = $plain }
        $set['AutoLogonDomain'] = Ask "Account domain (. = the device itself)" ([string]$set.AutoLogonDomain)
    }

    Write-Host ""
    Write-Host "Reports" -ForegroundColor Cyan
    Write-Host "  1) " -ForegroundColor Yellow -NoNewline; Write-Host "Always     - every device sends a report when it finishes"
    Write-Host "  2) " -ForegroundColor Yellow -NoNewline; Write-Host "ErrorsOnly - devices only send a report when something failed"
    Write-Host "  3) " -ForegroundColor Yellow -NoNewline; Write-Host "Never      - devices send no reports"
    $rDef = "1"
    if ($set.ReportMode -ieq 'ErrorsOnly') { $rDef = "2" }
    if ($set.ReportMode -ieq 'Never') { $rDef = "3" }
    $rp = Ask "Choose" $rDef
    $set['ReportMode'] = "Always"
    if ($rp -eq "2") { $set['ReportMode'] = "ErrorsOnly" }
    if ($rp -eq "3") { $set['ReportMode'] = "Never" }

    if ($set['ReportMode'] -ne "Never") {
        $set['ReportIncludeOutput'] = AskYesNo "Include the last lines of each script's output in the report?" ([bool]$set.ReportIncludeOutput)
        if ([bool]$set['ReportIncludeOutput']) {
            $set['ReportOutputLines'] = AskNumber "How many output lines per script?" ([int]$set.ReportOutputLines)
        }
        $set['ReportSaveFiles'] = AskYesNo "Save each report as a file on the server?" ([bool]$set.ReportSaveFiles)
        if ([bool]$set['ReportSaveFiles']) {
            $set['ReportFolder']   = Ask "Report folder (relative to the project root, or a full path)" ([string]$set.ReportFolder)
            $set['ReportKeepDays'] = AskNumber "Delete reports older than N days (0 = keep forever)" ([int]$set.ReportKeepDays)
        }
    }

    $obj.Settings = $set
    Write-JsonFile $sc.Master $obj
    Write-Good "Saved master config: $($sc.Master)"
}

# ======================================================================
# Setup: client bootstrap config (config 1 of 2-3)
# ======================================================================
function New-ClientBootstrapConfig {
    Write-Title "=== Client bootstrap config ==="
    $sc = Get-ServerCfg
    if ($null -eq $sc) { Write-Bad "Create the server config first (menu option 1)."; return }
    $rootDefault = $sc.ShareRoot
    $parts = Split-ShareRoot $rootDefault

    $srvHost   = Ask "Server IP or hostname" $parts.Host
    $shareName = Ask "Share name" $parts.Share
    $base      = Ask "Project folder inside the share" $parts.Base
    $user      = Ask "Share username (blank = none)" ""
    $pass      = ""
    if ($user) { $pass = Ask "Share password" "" }

    Write-Host ""
    Write-Host "Where should it be saved?"
    Write-Host "  1) " -ForegroundColor Yellow -NoNewline; Write-Host "Project root on the share ($rootDefault\client-config.json)"
    Write-Host "  2) " -ForegroundColor Yellow -NoNewline; Write-Host "Image folder on this PC ($ImageConfigDefault)"
    Write-Host "  3) " -ForegroundColor Yellow -NoNewline; Write-Host "USB drive root ($DefaultUsbFileName) - overrides the image config at boot"
    Write-Host "  4) " -ForegroundColor Yellow -NoNewline; Write-Host "Custom path"
    $where = Ask "Choose" "1"

    $target  = Join-Path $rootDefault "client-config.json"
    $minimal = $false
    if ($where -eq "2") { $target = $ImageConfigDefault }
    elseif ($where -eq "3") {
        $usb = @(Get-UsbRoots)
        if ($usb.Count -eq 0) {
            $letter = Ask "No USB drive detected. Enter the drive root manually (e.g. E:\)" ""
        }
        else {
            for ($i = 0; $i -lt $usb.Count; $i++) { Write-Host "  [$($i + 1)] $($usb[$i])" }
            $n = AskNumber "Which drive?" 1
            if ($n -lt 1 -or $n -gt $usb.Count) { $n = 1 }
            $letter = $usb[$n - 1]
        }
        if ([string]::IsNullOrWhiteSpace($letter)) { Write-Caution "No drive chosen, cancelled."; return }
        $target  = Join-Path $letter $DefaultUsbFileName
        $minimal = AskYesNo "Write only the server/share fields? (recommended for USB overrides)" $true
    }
    elseif ($where -eq "4") {
        $target = Ask "Full path of the config file" $ImageConfigDefault
    }

    $cfg = [ordered]@{
        ServerHost    = $srvHost
        ShareName     = $shareName
        BaseFolder    = $base
        ShareUser     = $user
        SharePassword = $pass
    }
    if (-not $minimal) {
        $cfg["AllowUsbConfig"]         = AskYesNo "Allow the client to load a USB config?" $true
        $cfg["UsbConfigFileName"]      = Ask "USB config file name" $DefaultUsbFileName
        $cfg["PersistUsbConfig"]       = AskYesNo "Save a USB config into the image config once it is used?" $false
        $cfg["ShareWaitSeconds"]       = AskNumber "How long to wait for the server before giving up (seconds)" 600
        $cfg["ResponseTimeoutSeconds"] = AskNumber "How long to wait for each server reply (seconds)" 60
        $cfg["ShowGui"]                = AskYesNo "Show the progress window on the device?" $true
        $cfg["PreventSleep"]           = AskYesNo "Keep the device awake until setup is done?" $true
        $cfg["AllowAutoUpdate"]        = AskYesNo "Let the client update itself from the share?" $true
        $cfg["UpdateMode"]             = Ask "Client update mode: Match (follow whatever is published, even an older version) or Newer (only move forward)" "Match"
        $cfg["RequireUpdateHash"]      = AskYesNo "Only accept updates that match the published .sha256 hash?" $true
        $cfg["EnableLogging"]          = AskYesNo "Write a log file on the device?" $true
        $cfg["LogFile"]                = Ask "Device log file path" "C:\ProgramData\SnipeItSync\ClientSync.log"
    }

    try {
        if (Test-Path -LiteralPath $target) { Copy-Item -LiteralPath $target -Destination "$target.bak" -Force }
        Write-JsonFile $target $cfg
        Write-Good "Saved client config: $target"
        Write-Dim "Restart behavior and messages come from master.json, not from this file."
    }
    catch {
        Write-Bad "Could not save to $target : $($_.Exception.Message)"
    }
}

# ======================================================================
# Setup: configure a script (find unused, apply to all or one device)
# ======================================================================
function Add-ScriptFromFolder {
    Write-Title "=== Configure a script ==="
    $sc = Get-ServerCfg
    if ($null -eq $sc) { Write-Bad "Create the server config first (menu option 1)."; return }

    if (-not (Test-Path -LiteralPath $sc.ScriptsFolder)) {
        Write-Caution "Scripts folder not found: $($sc.ScriptsFolder)"
        if (AskYesNo "Create it now?" $true) { New-Item -Path $sc.ScriptsFolder -ItemType Directory -Force | Out-Null }
        else { return }
    }
    Initialize-ShareFolders $sc
    if (Initialize-MasterConfig $sc) { Write-Good "Created default master config: $($sc.Master)" }

    $list = @(Get-UnusedScripts $sc)
    if ($list.Count -eq 0) {
        Write-Caution "No unused scripts in $($sc.ScriptsFolder)."
        Write-Dim "Drop a .ps1 / .bat / .cmd / .exe into that folder and run this option again."
        if (-not (AskYesNo "Show ALL scripts in the folder instead?" $false)) { return }
        $list = @(Get-AllScripts $sc)
        if ($list.Count -eq 0) { Write-Caution "The folder has no scripts."; return }
    }
    else {
        Write-Good "Found $($list.Count) unused script(s):"
    }

    $pick = Select-FromList "Which script?" $list { param($f) $f.FullName }
    if ($null -eq $pick) { Write-Dim "Cancelled."; return }

    $item = [ordered]@{
        Name            = Ask "Name shown on the device screen" ([IO.Path]::GetFileNameWithoutExtension($pick.Name))
        Path            = ConvertTo-StoredPath $pick.FullName $sc.ShareRoot
        Arguments       = Ask "Arguments (optional)" ""
        TimeoutSeconds  = 0
        ContinueOnError = $true
        Enabled         = $true
    }
    Write-Host "  B = before the rename   A = after the rename   R = after the next restart (resumes automatically)" -ForegroundColor DarkGray
    $when = (Ask "Run it (B)efore, (A)fter the rename, or after the (R)estart" "A").ToUpper()
    $item.TimeoutSeconds  = AskNumber "Timeout (seconds)" 900
    $item.ContinueOnError = AskYesNo "Keep going if this script fails?" $true
    $phase = "Post"
    if ($when.StartsWith("B")) { $phase = "Pre" }
    if ($when.StartsWith("R")) {
        $phase = "Reboot"
        $item["RestartAfter"] = AskYesNo "Restart the device after this script, then continue with the next post-restart scripts?" $false
    }

    $scope = (Ask "Apply to (A)ll devices or (O)ne device" "A").ToUpper()

    if ($scope.StartsWith("O")) {
        if ($sc.NameSource -eq 'SnipeIt') {
            $q = Ask "Device asset ID or name (as in Snipe-IT)" ""
            if ([string]::IsNullOrWhiteSpace($q)) { Write-Dim "Cancelled."; return }
            Write-Dim "Looking up '$q' in Snipe-IT..."
            $hits = @(Find-SnipeAsset $sc $q)
            if ($hits.Count -eq 0) { Write-Bad "No device found for '$q'."; return }

            if ($hits.Count -gt 1) {
                $asset = Select-FromList "Which device?" $hits { param($a) ("{0}   (id {1}, tag {2}, serial {3})" -f $a.name, $a.id, $a.asset_tag, $a.serial) }
                if ($null -eq $asset) { Write-Dim "Cancelled."; return }
            }
            else { $asset = $hits[0] }
        }
        else {
            $dn = Ask "Device name exactly as the server gives it (name source: $($sc.NameSource))" ""
            if ([string]::IsNullOrWhiteSpace($dn)) { Write-Dim "Cancelled."; return }
            $asset = [pscustomobject]@{ name = $dn; id = 0; asset_tag = ""; serial = "" }
        }

        $devName = [string]$asset.name
        if ([string]::IsNullOrWhiteSpace($devName)) { Write-Bad "That device has no name, so no config can be keyed to it."; return }
        Write-Good ("Device: {0}   (id {1}, tag {2}, serial {3})" -f $devName, $asset.id, $asset.asset_tag, $asset.serial)
        if (-not (AskYesNo "Apply the script to this device only?" $true)) { Write-Dim "Cancelled."; return }

        $safe = $devName -replace '[\\/:*?"<>|]', '_'
        $file = Join-Path $sc.Devices "$safe.json"
        $obj  = Read-ConfigFile $file
        $obj['DeviceName'] = $devName
        $obj['AssetId']    = $asset.id
        $obj['AssetTag']   = [string]$asset.asset_tag
        $obj['Serial']     = [string]$asset.serial

        if (AskYesNo "Override the restart behavior for this device only?" $false) {
            $m = (Ask "Restart mode: (P)rompt, (A)uto or (N)one" "P").ToUpper()
            if ($m.StartsWith("A")) { $obj.Settings['RestartMode'] = "Auto" }
            elseif ($m.StartsWith("N")) { $obj.Settings['RestartMode'] = "None" }
            else { $obj.Settings['RestartMode'] = "Prompt" }
        }

        Add-ItemToConfig $obj $item $phase
        Write-JsonFile $file $obj
        Write-Good "Saved device config: $file"
        Write-Dim "This device now uses 3 configs: local + master + device."
    }
    else {
        $obj = Read-ConfigFile $sc.Master
        Add-ItemToConfig $obj $item $phase
        Write-JsonFile $sc.Master $obj
        Write-Good "Added to the master config (all devices): $($sc.Master)"
    }
}

# ======================================================================
# Setup: manage assigned scripts (edit, enable/disable, move, remove)
# ======================================================================
function Get-AssignedScripts {
    param($Sc)
    $list  = New-Object System.Collections.ArrayList
    $files = @()
    if (Test-Path -LiteralPath $Sc.Master) { $files += [pscustomobject]@{ Scope = 'ALL devices'; File = $Sc.Master } }
    if (Test-Path -LiteralPath $Sc.Devices) {
        foreach ($f in @(Get-ChildItem -LiteralPath $Sc.Devices -Filter "*.json" -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $files += [pscustomobject]@{ Scope = "DEVICE $([IO.Path]::GetFileNameWithoutExtension($f.Name))"; File = $f.FullName }
        }
    }
    $phases = @(
        @{ Key = 'PreRename';  Label = 'before rename' },
        @{ Key = 'PostRename'; Label = 'after rename' },
        @{ Key = 'PostReboot'; Label = 'after restart' }
    )
    foreach ($src in $files) {
        $obj = Read-ConfigFile $src.File
        foreach ($ph in $phases) {
            $arr = @($obj[$ph.Key])
            for ($i = 0; $i -lt $arr.Count; $i++) {
                [void]$list.Add([pscustomobject]@{ Scope = $src.Scope; File = $src.File; Key = $ph.Key; Label = $ph.Label; Index = $i; Item = $arr[$i] })
            }
        }
    }
    return $list.ToArray()
}

function Invoke-ScriptAction {
    param($Sc, $Sel)
    Write-Host ""
    Write-Host "Selected: $($Sel.Item.Name)   [$($Sel.Scope), runs $($Sel.Label)]" -ForegroundColor Cyan
    Write-Host "  E) Edit name / arguments / timeout / keep-going"
    Write-Host "  P) Change when it runs (before rename / after rename / after restart)"
    Write-Host "  T) Enable or disable it"
    Write-Host "  U) Move up (runs earlier)      D) Move down (runs later)"
    Write-Host "  X) Remove it from this config"
    Write-Host "  B) Back"
    $a = (Ask "Action" "B").ToUpper()
    if ([string]::IsNullOrWhiteSpace($a) -or $a -eq "B") { return }

    $obj  = Read-ConfigFile $Sel.File
    $list = New-Object System.Collections.ArrayList
    foreach ($e in @($obj[$Sel.Key])) { if ($e) { [void]$list.Add($e) } }
    if ($Sel.Index -ge $list.Count) { Write-Bad "That config changed since the list was drawn. Back to the list."; return }
    $item    = $list[$Sel.Index]
    $changed = $false
    $removed = $false
    $removedPath = ""

    if ($a -eq "E") {
        Set-ItemField $item 'Name' (Ask "Name shown on the device screen" ([string]$item.Name))
        $v = Ask "Arguments (- = clear)" ([string]$item.Arguments)
        if ($v -eq '-') { $v = '' }
        Set-ItemField $item 'Arguments' $v
        $t = 900
        if ($item.TimeoutSeconds) { $t = [int]$item.TimeoutSeconds }
        Set-ItemField $item 'TimeoutSeconds' (AskNumber "Timeout (seconds)" $t)
        Set-ItemField $item 'ContinueOnError' (AskYesNo "Keep going if this script fails?" ($item.ContinueOnError -ne $false))
        if ($Sel.Key -eq 'PostReboot') {
            Set-ItemField $item 'RestartAfter' (AskYesNo "Restart the device after this script, then continue afterwards?" ($item.RestartAfter -eq $true))
        }
        $changed = $true
    }
    elseif ($a -eq "P") {
        Write-Host "  B = before the rename   A = after the rename   R = after the next restart" -ForegroundColor DarkGray
        $np = (Ask "New phase (B / A / R)" "A").ToUpper()
        $newKey = 'PostRename'
        if ($np.StartsWith('B')) { $newKey = 'PreRename' }
        elseif ($np.StartsWith('R')) { $newKey = 'PostReboot' }
        if ($newKey -eq $Sel.Key) { Write-Dim "It already runs then."; return }
        $list.RemoveAt($Sel.Index)
        $target = New-Object System.Collections.ArrayList
        foreach ($e in @($obj[$newKey])) { if ($e) { [void]$target.Add($e) } }
        if ($newKey -eq 'PostReboot') { Set-ItemField $item 'RestartAfter' ($item.RestartAfter -eq $true) }
        [void]$target.Add($item)
        $obj[$newKey] = @($target)
        $changed = $true
    }
    elseif ($a -eq "T") {
        $nowEnabled = ($item.Enabled -ne $false)
        Set-ItemField $item 'Enabled' (-not $nowEnabled)
        if ($nowEnabled) { Write-Caution "Disabled. It stays in the config but devices skip it." } else { Write-Good "Enabled." }
        $changed = $true
    }
    elseif ($a -eq "U" -or $a -eq "D") {
        $j = $Sel.Index - 1
        if ($a -eq "D") { $j = $Sel.Index + 1 }
        if ($j -lt 0 -or $j -ge $list.Count) { Write-Dim "It is already at the end of the list."; return }
        $tmp = $list[$Sel.Index]
        $list[$Sel.Index] = $list[$j]
        $list[$j] = $tmp
        $changed = $true
    }
    elseif ($a -eq "X") {
        if (-not (AskYesNo "Remove '$($item.Name)' from $($Sel.Scope)?" $false)) { return }
        $removedPath = [string]$item.Path
        $list.RemoveAt($Sel.Index)
        $changed = $true
        $removed = $true
    }
    else {
        Write-Caution "Pick E, P, T, U, D, X or B."
        return
    }

    if (-not $changed) { return }
    $obj[$Sel.Key] = @($list)
    Write-JsonFile $Sel.File $obj
    Write-Good "Saved $($Sel.File)"

    if ($removed) {
        # a device config with nothing left in it only adds noise: offer to delete it
        if ($Sel.File -ne $Sc.Master) {
            $fresh = Read-ConfigFile $Sel.File
            $left  = @($fresh.PreRename).Count + @($fresh.PostRename).Count + @($fresh.PostReboot).Count
            if ($left -eq 0 -and $fresh.Settings.Count -eq 0) {
                if (AskYesNo "That device config is now empty. Delete it so the device uses just local + master again?" $true) {
                    Remove-Item -LiteralPath $Sel.File -Force -ErrorAction SilentlyContinue
                    Write-Good "Deleted the empty device config."
                }
            }
        }
        # the script file stays in the scripts folder unless nothing else uses it and you say so
        try {
            $full = Resolve-ScriptPath $removedPath $Sc.ShareRoot
            $refs = Get-ScriptReferences $Sc
            if ((Test-Path -LiteralPath $full) -and -not $refs.ContainsKey($full.ToLower())) {
                Write-Dim "The script file is still in the scripts folder, so it shows up as 'unused' in menu option 4."
                if (AskYesNo "Delete the script file $full too?" $false) {
                    Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
                    Write-Good "Deleted the script file."
                }
            }
        } catch { }
    }
}

function Edit-AssignedScripts {
    Write-Title "=== Manage assigned scripts ==="
    $sc = Get-ServerCfg
    if ($null -eq $sc) { Write-Bad "Create the server config first (menu option 1)."; return }
    while ($true) {
        $all = @(Get-AssignedScripts $sc)
        if ($all.Count -eq 0) {
            Write-Caution "No scripts are assigned yet. Use menu option 4 to assign one."
            return
        }
        Write-Host ""
        for ($i = 0; $i -lt $all.Count; $i++) {
            $e = $all[$i]
            $state = ""
            $color = 'Gray'
            if ($e.Item.Enabled -eq $false) { $state = "   [DISABLED]"; $color = 'DarkGray' }
            Write-Host ("  [{0}] " -f ($i + 1)) -ForegroundColor Yellow -NoNewline
            Write-Host ("{0,-24} {1,-14} {2}  ({3}){4}" -f $e.Scope, $e.Label, $e.Item.Name, $e.Item.Path, $state) -ForegroundColor $color
        }
        $n = AskNumber "Pick a script to change (0 = back)" 0
        if ($n -lt 1 -or $n -gt $all.Count) { return }
        Invoke-ScriptAction $sc $all[$n - 1]
    }
}

# ======================================================================
# Setup: publish a client update
# ======================================================================
function Publish-ClientUpdate {
    Write-Title "=== Publish a client update ==="
    $sc = Get-ServerCfg
    if ($null -eq $sc) { Write-Bad "Create the server config first (menu option 1)."; return }

    $here = $PSScriptRoot
    if ([string]::IsNullOrWhiteSpace($here)) { $here = "C:\Scripts" }
    $src = Ask "Path of the NEW client script" (Join-Path $here $ClientScriptName)
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { Write-Bad "File not found: $src"; return }

    $ver = Get-ScriptVersion $src
    if ([string]::IsNullOrWhiteSpace($ver)) { Write-Bad "No `$ClientVersion = `"x.y.z`" line found in that script. Add one and bump it."; return }

    $problems = @(Test-ScriptSyntax $src)
    if ($problems.Count -gt 0) {
        Write-Bad "That script has syntax errors and was NOT published:"
        $problems | Select-Object -First 5 | ForEach-Object { Write-Bad "  $_" }
        return
    }

    $dest = Join-Path $sc.ShareRoot $ClientScriptName
    $cur  = Get-ScriptVersion $dest
    if ($cur) {
        Write-Dim "Currently published: $cur   New: $ver"
        $isNewer = $false
        try { $isNewer = ([version]$ver -gt [version]$cur) } catch { }
        if (-not $isNewer) {
            Write-Caution "The new version is not higher than the published one, so clients will NOT update."
            if (-not (AskYesNo "Publish anyway?" $false)) { Write-Dim "Cancelled."; return }
        }
    }
    else { Write-Dim "Nothing published yet. New version: $ver" }

    Write-Caution "Reminder: test the new script on ONE device first. Every client will run what you publish."
    if (-not (AskYesNo "Publish version $ver to $dest ?" $true)) { Write-Dim "Cancelled."; return }

    try {
        if (Test-Path -LiteralPath $dest) { Copy-Item -LiteralPath $dest -Destination "$dest.bak" -Force }
        Copy-Item -LiteralPath $src -Destination $dest -Force -ErrorAction Stop
        $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
        [System.IO.File]::WriteAllText("$dest.sha256", $hash, (New-Object System.Text.UTF8Encoding($false)))
        Write-Good "Published $ver -> $dest"
        Write-Good "Hash file written: $dest.sha256"
        Write-Dim "Clients pick it up the next time they run. The previous copy is kept as $ClientScriptName.bak."
    }
    catch {
        Write-Bad "Publish failed: $($_.Exception.Message)"
    }
}

# ======================================================================
# Setup: status
# ======================================================================
function Show-Status {
    Write-Title "=== Status ==="
    Write-Host "Server script v$ServerVersion   GitHub repo: $(Get-GitHubRepo)"
    $sc = Get-ServerCfg
    if ($null -eq $sc) { Write-Bad "No server config yet - run menu option 1."; return }

    Write-Host "Project root : " -NoNewline; Write-Host $sc.ShareRoot -ForegroundColor White
    if (Test-Path -LiteralPath $sc.ShareRoot) { Write-Good "  share reachable" } else { Write-Bad "  share NOT reachable" }
    Write-Host "Name source  : $($sc.NameSource)" -ForegroundColor White

    Write-Host "Config 1 (local bootstrap on each device / image):" -ForegroundColor Cyan
    $boot = Join-Path $sc.ShareRoot "client-config.json"
    if (Test-Path -LiteralPath $boot) { Write-Good "  generated copy: $boot" } else { Write-Caution "  no generated copy at $boot (menu option 3 makes one)" }

    Write-Host "Config 2 (master, all devices):" -ForegroundColor Cyan
    if (Test-Path -LiteralPath $sc.Master) {
        $m = Read-ConfigFile $sc.Master
        Write-Good "  $($sc.Master)"
        Write-Host "  Restart mode: $($m.Settings['RestartMode'])   Pre: $(@($m.PreRename).Count)   Post: $(@($m.PostRename).Count)   After restart: $(@($m.PostReboot).Count)"
        $rs = Get-MasterSettings $sc
        Write-Host "  Reports: mode $($rs.ReportMode), save files $($rs.ReportSaveFiles), folder $(Get-ReportFolder $sc $rs), keep days $($rs.ReportKeepDays)"
        if ([string]$rs.AutoLogonUser) {
            $pw = "NOT set"
            if (-not [string]::IsNullOrEmpty([string]$rs.AutoLogonPassword)) { $pw = "set" }
            Write-Host "  Auto logon after restart: $($rs.AutoLogonUser) (password $pw), resume mode $($rs.ResumeRunAs)"
        }
        else { Write-Host "  Auto logon after restart: off" }
    }
    else { Write-Bad "  MISSING: $($sc.Master)   (devices will run on defaults; menu option 2 creates it)" }

    Write-Host "Config 3 (per-device, optional):" -ForegroundColor Cyan
    $devFiles = @()
    if (Test-Path -LiteralPath $sc.Devices) { $devFiles = @(Get-ChildItem -LiteralPath $sc.Devices -Filter "*.json" -File -ErrorAction SilentlyContinue) }
    if ($devFiles.Count -eq 0) { Write-Dim "  none" }
    foreach ($f in $devFiles) {
        $d = Read-ConfigFile $f.FullName
        Write-Good "  $($f.Name)   Pre: $(@($d.PreRename).Count)   Post: $(@($d.PostRename).Count)   After restart: $(@($d.PostReboot).Count)"
    }

    Write-Host "Client auto-update:" -ForegroundColor Cyan
    $pub = Join-Path $sc.ShareRoot $ClientScriptName
    $pv = Get-ScriptVersion $pub
    if ($pv) { Write-Good "  published version $pv" } else { Write-Caution "  nothing published (menu option 5)" }

    Write-Host "Scripts folder:" -ForegroundColor Cyan
    if (Test-Path -LiteralPath $sc.ScriptsFolder) {
        $un = @(Get-UnusedScripts $sc)
        if ($un.Count -gt 0) { Write-Caution "  $($un.Count) unused: $(($un | ForEach-Object { $_.Name }) -join ', ')" }
        else { Write-Good "  every script is assigned" }
    }
    else { Write-Caution "  folder missing: $($sc.ScriptsFolder)" }
}

function Start-SetupMenu {
    while ($true) {
        Write-Host ""
        Write-Host "================ Device deployment setup ================" -ForegroundColor Cyan
        $exitLabel = "Exit"
        if ($script:InListener) { $exitLabel = "Back to the listener" }
        $items = @(
            "Server config (share, name source, Snipe-IT, scripts folder, GitHub)",
            "Master config - ALL devices (restart, auto logon, reports, defaults)",
            "Generate a CLIENT bootstrap config (project root / image / USB)",
            "Assign a script (finds unused scripts, applies to all or one device)",
            "Manage assigned scripts (edit / enable-disable / move / remove)",
            "Publish a client update from a local file",
            "GitHub: update the SERVER script (latest release, or pick a version)",
            "GitHub: get a CLIENT version and publish it to the share",
            "Show status",
            $exitLabel
        )
        for ($i = 0; $i -lt $items.Count; $i++) {
            Write-Host (" {0}) " -f ($i + 1)).PadLeft(5) -ForegroundColor Yellow -NoNewline
            Write-Host $items[$i]
        }
        Write-Host "Choose : " -ForegroundColor Yellow -NoNewline
        $c = Read-Host
        switch ($c) {
            "1"  { New-ServerConfig }
            "2"  { New-MasterConfig }
            "3"  { New-ClientBootstrapConfig }
            "4"  { Add-ScriptFromFolder }
            "5"  { Edit-AssignedScripts }
            "6"  { Publish-ClientUpdate }
            "7"  { if (Update-ServerScript) { return } }
            "8"  { Publish-ClientFromGitHub }
            "9"  { Show-Status }
            "10" { return }
            default { Write-Caution "Pick 1-10." }
        }
    }
}

# ======================================================================
# Entry: setup mode or listener
# ======================================================================
if ($Setup) {
    Start-SetupMenu
    return
}

$SC               = $null
$headers          = $null
$PollSeconds      = 2
$ApiTimeoutSec    = 15
$EnableLogging    = $true
$LogFile          = "C:\Logs\SnipeIt-ServerSync.log"
$publishedVersion = $null

function Write-SyncLog {
    param([string]$Message, [string]$Level = "INFO")
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $color = 'Gray'
    if ($script:LevelColors.ContainsKey($Level)) { $color = $script:LevelColors[$Level] }
    Write-Host "[$stamp] " -ForegroundColor DarkGray -NoNewline
    Write-Host ("[{0,-6}] " -f $Level) -ForegroundColor $color -NoNewline
    Write-Host $Message -ForegroundColor $color
    if ($EnableLogging) {
        $logDir = Split-Path -Path $LogFile -Parent
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
        Add-Content -Path $LogFile -Value "[$stamp] [$Level] $Message" -Encoding utf8 -ErrorAction SilentlyContinue
    }
}

# Write to .tmp then rename so the client never reads a half-written file
function Write-Reply {
    param([string]$MachineId, [object]$Obj)
    $tmp  = Join-Path $SC.Server "$MachineId.tmp"
    $dest = Join-Path $SC.Server "$MachineId.resp"
    ($Obj | ConvertTo-Json) | Out-File -FilePath $tmp -Encoding utf8 -Force -ErrorAction Stop
    Move-Item -LiteralPath $tmp -Destination $dest -Force -ErrorAction Stop
    Write-SyncLog "Wrote response file: $dest" "OK"
}

# Logs a hint when new, unassigned scripts show up in the scripts folder
function Watch-Scripts {
    try {
        $cur = Get-ServerCfg
        if ($null -eq $cur -or -not (Test-Path -LiteralPath $cur.ScriptsFolder)) { return }
        $names = @(Get-UnusedScripts $cur | ForEach-Object { $_.Name } | Sort-Object)
        $key = $names -join '|'
        if ($key -ne $script:LastUnused) {
            $script:LastUnused = $key
            if ($names.Count -gt 0) {
                Write-SyncLog "Unassigned script(s) in the scripts folder: $($names -join ', ')  -> press [M] and choose 'Configure a script'." "HINT"
            }
        }
    } catch { }
}

# Works out the name for a device according to NameSource (SnipeIt | Csv | Pattern | None)
function Resolve-DeviceName {
    param($Req)
    $res = [ordered]@{ Name = "NOT_FOUND"; AssetTag = ""; AssetId = 0; Found = $false }
    $serial = [string]$Req.SerialNumber

    if ($SC.NameSource -eq 'SnipeIt') {
        $url = "$($SC.SnipeItUrl)/hardware/byserial/$([uri]::EscapeDataString($serial))"
        Write-SyncLog "Querying Snipe-IT API: $url" "API"
        $r = Invoke-RestMethod -Uri $url -Method Get -Headers $headers -TimeoutSec $ApiTimeoutSec -ErrorAction Stop
        $rows = @($r.rows)
        if ($r.total -gt 0 -and $rows.Count -gt 0) {
            if ($rows.Count -gt 1) { Write-SyncLog "Serial '$serial' matched $($rows.Count) assets; using the first." "WARN" }
            $res.Name     = [string]$rows[0].name
            $res.AssetTag = [string]$rows[0].asset_tag
            $res.AssetId  = $rows[0].id
            $res.Found    = -not [string]::IsNullOrWhiteSpace($res.Name)
            Write-SyncLog "Matched asset ID $($res.AssetId) (tag '$($res.AssetTag)') -> name '$($res.Name)'" "OK"
        }
        else { Write-SyncLog "Snipe-IT returned 0 matches for serial '$serial'" "WARN" }
    }
    elseif ($SC.NameSource -eq 'Csv') {
        $path = [string]$SC.NameCsv
        if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $SC.ShareRoot $path }
        if (-not (Test-Path -LiteralPath $path)) { throw "Name list not found: $path" }
        $hit = Import-Csv -LiteralPath $path -ErrorAction Stop | Where-Object { "$($_.serial)".Trim() -ieq $serial } | Select-Object -First 1
        if ($hit -and -not [string]::IsNullOrWhiteSpace("$($hit.name)")) {
            $res.Name  = "$($hit.name)".Trim()
            $res.Found = $true
            Write-SyncLog "Name list: serial '$serial' -> name '$($res.Name)'" "OK"
        }
        else { Write-SyncLog "Serial '$serial' is not in the name list $path" "WARN" }
    }
    elseif ($SC.NameSource -eq 'Pattern') {
        $name = [string]$SC.NamePattern
        $name = $name.Replace('{serial}', $serial).Replace('{model}', [string]$Req.Model).Replace('{manufacturer}', [string]$Req.Manufacturer)
        $name = ($name -replace '[^A-Za-z0-9-]', '')
        if ($name.Length -gt 15) { $name = $name.Substring(0, 15) }
        if ([string]::IsNullOrWhiteSpace($name)) { Write-SyncLog "The name pattern produced an empty name for serial '$serial'." "WARN" }
        else {
            $res.Name  = $name
            $res.Found = $true
            Write-SyncLog "Pattern '$($SC.NamePattern)' -> name '$name'" "OK"
        }
    }
    else {
        $res.Name  = [string]$Req.CurrentName
        $res.Found = -not [string]::IsNullOrWhiteSpace($res.Name)
        Write-SyncLog "Name source is None: no rename, device keeps '$($res.Name)' (scripts still run)." "INFO"
    }
    return $res
}

# (Re)loads server-config.json and runs the startup checks.
# Returns $false (and keeps the previous settings) if the config is missing or has no token.
function Import-ServerSettings {
    param([string]$Reason = "Starting")
    $cfg = Get-ServerCfg
    if (-not (Test-ServerCfgUsable $cfg)) { return $false }

    $raw = Read-JsonFile $ConfigPath
    $script:SC            = $cfg
    $script:PollSeconds   = [int](Get-Cur $raw 'PollSeconds' 2)
    $script:ApiTimeoutSec = [int](Get-Cur $raw 'ApiTimeoutSec' 15)
    $script:EnableLogging = [bool](Get-Cur $raw 'EnableLogging' $true)
    $script:LogFile       = [string](Get-Cur $raw 'LogFile' "C:\Logs\SnipeIt-ServerSync.log")
    $script:headers = @{
        "Accept"        = "application/json"
        "Authorization" = "Bearer $($cfg.ApiKey)"
        "Content-Type"  = "application/json"
    }

    if ($Reason -eq "Starting") {
        Write-SyncLog "Starting Server Listener v$ServerVersion (name source: $($cfg.NameSource), config=$ConfigPath, PID=$PID)..." "INFO"
    }
    else {
        Write-SyncLog "Settings reloaded from $ConfigPath (name source: $($cfg.NameSource))." "OK"
    }

    Initialize-ShareFolders $cfg
    if (Initialize-MasterConfig $cfg) { Write-SyncLog "Master config was missing, created a default: $($cfg.Master)" "WARN" }
    foreach ($dir in @($cfg.Client, $cfg.Server, $cfg.Reports, $cfg.Configs)) {
        if (Test-Path -LiteralPath $dir) { Write-SyncLog "Verified share access: $dir" "OK" }
        else { Write-SyncLog "Cannot access: $dir" "ERROR" }
    }

    $script:publishedVersion = Get-ScriptVersion (Join-Path $cfg.ShareRoot $ClientScriptName)
    if ($script:publishedVersion) { Write-SyncLog "Published client version: $($script:publishedVersion)" "INFO" }
    else { Write-SyncLog "No client script published in the project root yet (menu option 5), so clients cannot auto-update." "HINT" }

    $pruned = Remove-OldReports $cfg
    if ($pruned -gt 0) { Write-SyncLog "Removed $pruned report(s) older than the retention set in the master config." "INFO" }

    if ($cfg.NameSource -eq 'SnipeIt') {
        try {
            $me = Invoke-RestMethod -Uri "$($cfg.SnipeItUrl)/users/me" -Headers $script:headers -Method Get -TimeoutSec $script:ApiTimeoutSec -ErrorAction Stop
            Write-SyncLog "Snipe-IT API token OK (user '$($me.username)')." "OK"
        }
        catch {
            Write-SyncLog "Snipe-IT API check FAILED: $($_.Exception.Message). Token length in config: $($cfg.ApiKey.Length). Fix ApiKey in $ConfigPath (menu option 1)." "ERROR"
        }
    }
    else {
        Write-SyncLog "Snipe-IT is not used (name source: $($cfg.NameSource))." "INFO"
    }
    return $true
}

# ---------- keyboard shortcuts while the listener is scanning ----------
function Show-KeyHint {
    if ($script:KeysEnabled) {
        Write-SyncLog "Keys:  [M] setup menu / edit configs   [S] status   [R] reload settings   [U] check GitHub for an update   [Q] quit   [H] this help" "HINT"
    }
    else {
        Write-SyncLog "Keyboard shortcuts are not available in this window. Run the script with -Setup in another window to edit configs." "INFO"
    }
}

# Waits up to $Seconds; returns the key name as soon as one is pressed, otherwise $null
function Wait-OrKey {
    param([int]$Seconds)
    $end = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $end) {
        if ($script:KeysEnabled) {
            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    return $k.Key.ToString()
                }
            }
            catch { $script:KeysEnabled = $false }
        }
        Start-Sleep -Milliseconds 100
    }
    return $null
}

function Open-ListenerMenu {
    Write-SyncLog "Setup menu opened. New requests wait until you choose 'Back to the listener'." "HINT"
    $script:InListener = $true
    try { Start-SetupMenu }
    catch { Write-SyncLog "Menu error: $($_.Exception.Message)" "ERROR" }
    $script:InListener = $false

    if (-not (Import-ServerSettings -Reason "Reload")) {
        Write-SyncLog "Server config is missing or has no token, keeping the previous settings." "WARN"
    }
    Write-SyncLog "Back to the listener." "OK"
    Show-KeyHint
}

function Invoke-HotKey {
    param([string]$Key)
    try {
        switch ($Key) {
            'M' { Open-ListenerMenu }
            'S' { Show-Status }
            'R' {
                if (-not (Import-ServerSettings -Reason "Reload")) {
                    Write-SyncLog "Server config is missing or has no token, keeping the previous settings." "WARN"
                }
            }
            'U' { Invoke-ServerUpdateCheck -Interactive }
            'H' { Show-KeyHint }
            'Q' {
                if (AskYesNo "Stop the listener?" $false) { $script:StopRequested = $true }
                else { Write-SyncLog "Still listening." "INFO" }
            }
            default { }
        }
    }
    catch {
        Write-SyncLog "Key action failed: $($_.Exception.Message)" "ERROR"
    }
}

# ---------- start ----------
$first = Get-ServerCfg
if (-not (Test-ServerCfgUsable $first)) {
    Write-Caution "No usable server config at $ConfigPath - starting setup."
    Start-SetupMenu
}
if (-not (Import-ServerSettings -Reason "Starting")) {
    Write-Bad "Still no usable server config. Exiting."
    return
}

try { if ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) { $script:KeysEnabled = $true } } catch { }

Write-SyncLog "Listening for *.req and *.rep files in $($SC.Client) every $PollSeconds s." "INFO"
Show-KeyHint
if ($SC.CheckUpdates) { Invoke-ServerUpdateCheck -Startup }

$lastScan  = (Get-Date).AddMinutes(-10)
$lastPrune = Get-Date
$lastUpdateCheck = Get-Date

while (-not $script:StopRequested) {
    try {
        if (((Get-Date) - $lastScan).TotalSeconds -ge 60) {
            $lastScan = Get-Date
            Watch-Scripts
        }
        if (((Get-Date) - $lastPrune).TotalHours -ge 6) {
            $lastPrune = Get-Date
            $pruned = Remove-OldReports $SC
            if ($pruned -gt 0) { Write-SyncLog "Removed $pruned report(s) older than the retention set in the master config." "INFO" }
        }
        if ($SC.CheckUpdates -and ((Get-Date) - $lastUpdateCheck).TotalHours -ge 12) {
            $lastUpdateCheck = Get-Date
            Invoke-ServerUpdateCheck -Quiet
        }

        if (Test-Path -LiteralPath $SC.Client) {
            $all = @(Get-ChildItem -LiteralPath $SC.Client -File -ErrorAction Stop)

            # ---------- name requests ----------
            foreach ($file in @($all | Where-Object { $_.Extension -ieq '.req' })) {
                $MachineId = $null
                Write-SyncLog "Picked up request file: $($file.Name)" "REQ"
                Start-Sleep -Milliseconds 300
                try {
                    $RequestData  = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                    $SerialNumber = $RequestData.SerialNumber
                    $MachineId    = $RequestData.MachineId
                    $CurrentName  = $RequestData.CurrentName

                    # MachineId is used in a file path, so it must be a valid GUID
                    $null = [guid]::Parse($MachineId)

                    Write-SyncLog "Request -> serial '$SerialNumber' | current name '$CurrentName' | model '$($RequestData.Model)' | client v$($RequestData.ClientVersion)" "REQ"
                    if ($publishedVersion -and $RequestData.ClientVersion) {
                        try {
                            if ([version]$RequestData.ClientVersion -lt [version]$publishedVersion) {
                                Write-SyncLog "Client is on v$($RequestData.ClientVersion); latest published is v$publishedVersion (it will update itself next run)." "HINT"
                            }
                        } catch { }
                    }

                    $found = Resolve-DeviceName $RequestData
                    $SnipeItName     = $found.Name
                    $AssetTag        = [string]$found.AssetTag
                    $AssetId         = $found.AssetId
                    $HasDeviceConfig = $false
                    if ($found.Found) {
                        $safe = $SnipeItName -replace '[\\/:*?"<>|]', '_'
                        $masterOk = Test-Path -LiteralPath $SC.Master
                        try { $HasDeviceConfig = Test-Path -LiteralPath (Join-Path $SC.Devices "$safe.json") } catch { }
                        $count = 1 + [int]$masterOk + [int]$HasDeviceConfig
                        $lvl = "OK"
                        if (-not $masterOk) { $lvl = "WARN" }
                        Write-SyncLog "Configs for '$SnipeItName': local (on device) + master [$masterOk] + device [$HasDeviceConfig] = $count of 3" $lvl
                    }
                    else { $SnipeItName = "NOT_FOUND" }

                    Write-Reply $MachineId ([PSCustomObject]@{
                        NewName         = $SnipeItName
                        AssetTag        = $AssetTag
                        AssetId         = $AssetId
                        HasDeviceConfig = $HasDeviceConfig
                        Timestamp       = (Get-Date).ToString("o")
                    })
                }
                catch {
                    Write-SyncLog "Error processing '$($file.Name)': $($_.Exception.Message)" "ERROR"
                    if ($SC.NameSource -eq 'SnipeIt' -and $_.Exception.Message -match '401') {
                        Write-SyncLog "Snipe-IT rejected the API token (401). Token length in config: $($SC.ApiKey.Length). Re-enter it in setup option 1, then restart the listener." "HINT"
                    }
                    if ($MachineId) {
                        try {
                            Write-Reply $MachineId ([PSCustomObject]@{
                                NewName   = "NOT_FOUND"
                                Error     = $_.Exception.Message
                                Timestamp = (Get-Date).ToString("o")
                            })
                        } catch {
                            Write-SyncLog "Could not write error reply: $($_.Exception.Message)" "ERROR"
                        }
                    }
                }
                finally {
                    Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                    Write-SyncLog "Cleaned up request file: $($file.Name)" "INFO"
                }
            }

            # ---------- client reports ----------
            foreach ($file in @($all | Where-Object { $_.Extension -ieq '.rep' })) {
                Start-Sleep -Milliseconds 200
                try {
                    $rep = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                    $label = [string]$rep.NewName
                    if ([string]::IsNullOrWhiteSpace($label)) { $label = [string]$rep.SerialNumber }
                    $safe = $label -replace '[^\w\.-]', '_'
                    $ms   = Get-MasterSettings $SC
                    $dest = $null
                    if ([bool]$ms.ReportSaveFiles) {
                        $repDir = Get-ReportFolder $SC $ms
                        if (-not (Test-Path -LiteralPath $repDir)) { New-Item -Path $repDir -ItemType Directory -Force | Out-Null }
                        $dest = Join-Path $repDir ("{0}_{1}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $safe)
                        Copy-Item -LiteralPath $file.FullName -Destination $dest -Force -ErrorAction Stop
                    }

                    $lvl = "REPORT"
                    if ($rep.Outcome -eq "Success") { $lvl = "OK" }
                    elseif ($rep.Outcome -eq "CompletedWithErrors") { $lvl = "WARN" }
                    elseif ($rep.Outcome -eq "InProgress") { $lvl = "REPORT" }
                    else { $lvl = "ERROR" }
                    Write-SyncLog "REPORT [$($rep.Stage)] from '$($rep.OldName)' (serial $($rep.SerialNumber)) -> '$($rep.NewName)': $($rep.Outcome) | renamed=$($rep.Renamed) | configs: $($rep.Configs) $($rep.Message)" $lvl

                    foreach ($s in @($rep.Steps)) {
                        if ($s) {
                            $sl = "ERROR"
                            if ($s.Status -eq 'Success') { $sl = "OK" }
                            elseif ($s.Status -eq 'TimedOut') { $sl = "WARN" }
                            Write-SyncLog "    [$($s.Phase)] $($s.Name) ($($s.Scope)) -> $($s.Status) (exit $($s.ExitCode), $($s.Seconds)s) $($s.Error)" $sl
                            if ($s.Status -ne 'Success' -and $s.Output) {
                                $lastLines = @(("$($s.Output)" -split "`n") | Where-Object { $_ } | Select-Object -Last 3)
                                if ($lastLines.Count -gt 0) { Write-SyncLog "        output: $($lastLines -join ' | ')" "WARN" }
                            }
                        }
                    }
                    if ($dest) { Write-SyncLog "Saved report: $dest" "INFO" }
                    else { Write-SyncLog "Report not saved to disk (ReportSaveFiles is off in the master config)." "INFO" }
                }
                catch {
                    Write-SyncLog "Error processing report '$($file.Name)': $($_.Exception.Message)" "ERROR"
                }
                finally {
                    Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
        else {
            Write-SyncLog "Client folder unreachable: $($SC.Client)" "ERROR"
        }
    }
    catch {
        Write-SyncLog "Polling loop error: $($_.Exception.Message)" "ERROR"
    }

    $key = Wait-OrKey $PollSeconds
    if ($key) { Invoke-HotKey $key }
}

Write-SyncLog "Listener stopped." "INFO"

if ($script:RelaunchRequested) {
    if ($env:SNIPEIT_LAUNCHER) { exit 100 }     # the launcher exe starts the new script
    Write-SyncLog "Restarting the listener with the updated script..." "OK"
    Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
}
