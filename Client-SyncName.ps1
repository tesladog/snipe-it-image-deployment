<#
.SYNOPSIS
    Snipe-IT client (run as a FILE, elevated, in a logged-in user session):
        powershell -ExecutionPolicy Bypass -File C:\Scripts\Client-SyncName.ps1

    Configs (a device uses at least 2, or 3 when it has its own scripts/overrides):
        1. LOCAL bootstrap  C:\Scripts\image-files\client-config.json   (edit offline in the image)
           + optional USB override  <USB root>\snipeit-client-config.json  (AllowUsbConfig = true)
        2. MASTER           <share>\client\configs\master.json           (all devices)
        3. DEVICE           <share>\client\configs\devices\<Name>.json   (only if it exists)

    Flow: keep device awake -> reach server -> self-update check -> ask for Snipe-IT name
          -> PRE-rename scripts -> rename -> POST-rename scripts -> report -> restart per RestartMode.
    If the configs list PostReboot scripts, a scheduled task ("SnipeItSync-Resume") is created before the
    restart; after the restart the client resumes by itself (-Resume), runs those scripts, reports, and removes the task.
    State is kept in C:\ProgramData\SnipeItSync\state.json.
#>
param(
    [string]$ConfigPath = "C:\Scripts\image-files\client-config.json",
    [switch]$NoUpdate,
    [switch]$Resume          # used by the scheduled task that continues setup after the restart
)

$ClientVersion = "1.5.0"

$script:Cfg           = $null
$script:CfgJson       = ""
$script:StickyUsb     = $null
$script:UsbConfigPath = $null
$script:UsbAnnounced  = $false
$script:Remote        = @{}
$script:Ui            = $null
$script:Choice        = $null
$script:AllowClose    = $false
$script:PostRan       = $false
$script:UpdateChecked = $false
$script:UpdateExit    = 0
$script:Stage         = 'initial'
$script:NonInteractive = (-not [Environment]::UserInteractive)
$script:Steps         = New-Object System.Collections.ArrayList
$script:Ctx           = @{ Guid = ""; Serial = ""; Old = ""; New = ""; Model = ""; Mfr = ""; Renamed = $false; Configs = "local" }
$RunDir               = "C:\ProgramData\SnipeItSync\run"
$StateFile            = "C:\ProgramData\SnipeItSync\state.json"
$TaskName             = "SnipeItSync-Resume"
$WinlogonKey          = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"
$PasswordlessKey      = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device"

# Settings the share-side master/device configs are allowed to change
$RemoteKeys = @('RestartMode', 'RestartDelaySeconds', 'RestartPromptText', 'NoticeText',
                'RunScripts', 'RunScriptsWhenNameUnchanged', 'ScriptTimeoutSeconds',
                'ReportMode', 'ReportIncludeOutput', 'ReportOutputLines',
                'ResumeRunAs', 'MaxResumeRuns',
                'AutoLogonUser', 'AutoLogonPassword', 'AutoLogonDomain')

# ======================================================================
# Config
# ======================================================================
function New-DefaultConfig {
    return [ordered]@{
        # --- bootstrap (local / USB only) ---
        ServerHost                  = ""           # set in client-config.json (or a USB config)
        ShareName                   = ""
        BaseFolder                  = ""
        ShareRoot                   = ""
        ShareUser                   = ""
        SharePassword               = ""
        AllowUsbConfig              = $true
        UsbConfigFileName           = "snipeit-client-config.json"
        PersistUsbConfig            = $false
        ShareWaitSeconds            = 600
        ResponseTimeoutSeconds      = 60
        ShowGui                     = $true
        PreventSleep                = $true
        AllowAutoUpdate             = $true
        UpdateFileName              = "Client-SyncName.ps1"
        UpdateMode                  = "Match"      # Match = follow whatever version is published (also older ones) | Newer = only move forward
        RequireUpdateHash           = $true
        EnableLogging               = $true
        LogFile                     = "C:\ProgramData\SnipeItSync\ClientSync.log"
        # --- behavior (master.json / device json override these) ---
        RestartMode                 = "Prompt"     # Prompt | Auto | None
        RestartDelaySeconds         = 15
        RestartPromptText           = ""
        NoticeText                  = ""
        RunScripts                  = $true
        RunScriptsWhenNameUnchanged = $true
        ScriptTimeoutSeconds        = 900
        ReportMode                  = "Always"     # Always | ErrorsOnly | Never
        ReportIncludeOutput         = $true
        ReportOutputLines           = 15
        ResumeRunAs                 = "Admins"     # Admins (at logon, shows window) | System (at startup, no window)
        MaxResumeRuns               = 6
        AutoLogonUser               = ""           # local admin to log on as after the restart (blank = off)
        AutoLogonPassword           = ""
        AutoLogonDomain             = "."          # "." = this computer
    }
}

function Read-JsonFile {
    param([string]$Path)
    try {
        return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

function Merge-Config {
    param($Base, $Override)
    if ($null -eq $Override) { return $Base }
    foreach ($p in $Override.PSObject.Properties) { $Base[$p.Name] = $p.Value }
    return $Base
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

# Order: defaults < local < share master/device (whitelisted) < USB
function Get-EffectiveConfig {
    $cfg = Merge-Config (New-DefaultConfig) (Read-JsonFile $ConfigPath)
    foreach ($k in @($script:Remote.Keys)) { $cfg[$k] = $script:Remote[$k] }

    if ($cfg.AllowUsbConfig) {
        if ($null -eq $script:StickyUsb) {
            foreach ($root in (Get-UsbRoots)) {
                $p = Join-Path $root ([string]$cfg.UsbConfigFileName)
                $found = $false
                try { $found = Test-Path -LiteralPath $p } catch { }
                if ($found) {
                    $usb = Read-JsonFile $p
                    if ($null -ne $usb) {
                        $script:StickyUsb     = $usb      # once found, keep using it even if the stick is pulled
                        $script:UsbConfigPath = $p
                        break
                    }
                }
            }
        }
        if ($null -ne $script:StickyUsb) { $cfg = Merge-Config $cfg $script:StickyUsb }
    }
    return $cfg
}

# Returns $true when the effective config changed
function Update-Config {
    $new  = Get-EffectiveConfig
    $json = $new | ConvertTo-Json -Compress
    if ($json -eq $script:CfgJson) { return $false }
    $script:Cfg     = $new
    $script:CfgJson = $json

    if ($script:UsbConfigPath -and -not $script:UsbAnnounced) {
        $script:UsbAnnounced = $true
        Set-Status "USB config loaded" "Using settings from $($script:UsbConfigPath)"
        if ($new.PersistUsbConfig) {
            try {
                $dir = Split-Path -Path $ConfigPath -Parent
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
                if (Test-Path -LiteralPath $ConfigPath) { Copy-Item -LiteralPath $ConfigPath -Destination "$ConfigPath.bak" -Force }
                $toSave = Merge-Config (New-DefaultConfig) (Read-JsonFile $ConfigPath)
                $toSave = Merge-Config $toSave $script:StickyUsb
                [System.IO.File]::WriteAllText($ConfigPath, ($toSave | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
                Write-ClientLog "USB config saved into $ConfigPath (backup: $ConfigPath.bak)"
            }
            catch { Write-ClientLog "Could not persist USB config: $($_.Exception.Message)" "WARN" }
        }
    }
    return $true
}

function Get-SharePaths {
    $root = [string]$script:Cfg.ShareRoot
    if ([string]::IsNullOrWhiteSpace($root)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$script:Cfg.ServerHost) -and -not [string]::IsNullOrWhiteSpace([string]$script:Cfg.ShareName)) {
            $root = "\\$($script:Cfg.ServerHost)\$($script:Cfg.ShareName)\$($script:Cfg.BaseFolder)"
        }
    }
    $root = $root.TrimEnd('\')
    return @{ Root = $root; Client = "$root\client"; Server = "$root\server"; Config = "$root\client\configs" }
}

function Test-ShareReady {
    param([hashtable]$Paths)
    if ([string]::IsNullOrWhiteSpace($Paths.Root)) { return $false }
    return ((Test-Path -LiteralPath $Paths.Client) -and (Test-Path -LiteralPath $Paths.Server))
}

function Connect-Share {
    param([hashtable]$Paths)
    if ([string]::IsNullOrWhiteSpace($Paths.Root)) { return }
    $user = [string]$script:Cfg.ShareUser
    if ([string]::IsNullOrWhiteSpace($user)) { return }
    $unc  = $Paths.Root -replace '^(\\\\[^\\]+\\[^\\]+).*$', '$1'
    $pass = [string]$script:Cfg.SharePassword
    $netArgs = @('use', $unc)
    if ($pass) { $netArgs += $pass }
    $netArgs += "/user:$user"
    $netArgs += '/persistent:no'
    try { & net.exe @netArgs 2>&1 | Out-Null } catch { }
}

# ======================================================================
# Keep the device awake
# ======================================================================
function Set-SleepBlock {
    param([bool]$Enable)
    try {
        if (-not ([System.Management.Automation.PSTypeName]'SnipeSync.Power').Type) {
            Add-Type -Namespace SnipeSync -Name Power -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
        }
        if ($Enable) {
            # ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED
            [void][SnipeSync.Power]::SetThreadExecutionState([uint32]2147483651)
            Write-ClientLog "Sleep prevention ON (device stays awake until setup finishes)."
        }
        else {
            [void][SnipeSync.Power]::SetThreadExecutionState([uint32]2147483648)
            Write-ClientLog "Sleep prevention OFF."
        }
    }
    catch {
        Write-ClientLog "Could not change sleep prevention: $($_.Exception.Message)" "WARN"
    }
}

# ======================================================================
# Logging + UI
# ======================================================================
function Write-ClientLog {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] [$Level] $Message"
    Write-Host $line
    $enable = $true
    $file   = "C:\ProgramData\SnipeItSync\ClientSync.log"
    if ($null -ne $script:Cfg) { $enable = [bool]$script:Cfg.EnableLogging; $file = [string]$script:Cfg.LogFile }
    if ($enable) {
        try {
            $logDir = Split-Path -Path $file -Parent
            if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
            Add-Content -Path $file -Value $line -Encoding utf8 -ErrorAction SilentlyContinue
        } catch { }
    }
}

function Initialize-Ui {
    if (-not [bool]$script:Cfg.ShowGui -or $script:NonInteractive) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        [System.Windows.Forms.Application]::EnableVisualStyles()

        $f = New-Object System.Windows.Forms.Form
        $f.Text            = "Device Setup  (client v$ClientVersion)"
        $f.Size            = New-Object System.Drawing.Size(660, 520)
        $f.StartPosition   = "CenterScreen"
        $f.TopMost         = $true
        $f.FormBorderStyle = "FixedDialog"
        $f.ControlBox      = $false
        $f.MaximizeBox     = $false
        $f.MinimizeBox     = $false
        $f.Add_FormClosing({ param($s, $e) if (-not $script:AllowClose) { $e.Cancel = $true } })

        $head = New-Object System.Windows.Forms.Label
        $head.Location = New-Object System.Drawing.Point(20, 15)
        $head.Size     = New-Object System.Drawing.Size(610, 36)
        $head.Font     = New-Object System.Drawing.Font("Segoe UI", 16, [System.Drawing.FontStyle]::Bold)
        $f.Controls.Add($head)

        $detail = New-Object System.Windows.Forms.Label
        $detail.Location = New-Object System.Drawing.Point(20, 58)
        $detail.Size     = New-Object System.Drawing.Size(610, 48)
        $detail.Font     = New-Object System.Drawing.Font("Segoe UI", 10)
        $f.Controls.Add($detail)

        $bar = New-Object System.Windows.Forms.ProgressBar
        $bar.Location = New-Object System.Drawing.Point(20, 112)
        $bar.Size     = New-Object System.Drawing.Size(610, 18)
        $bar.Style    = "Marquee"
        $bar.MarqueeAnimationSpeed = 30
        $f.Controls.Add($bar)

        $log = New-Object System.Windows.Forms.TextBox
        $log.Location   = New-Object System.Drawing.Point(20, 142)
        $log.Size       = New-Object System.Drawing.Size(610, 205)
        $log.Multiline  = $true
        $log.ReadOnly   = $true
        $log.ScrollBars = "Vertical"
        $log.Font       = New-Object System.Drawing.Font("Consolas", 9)
        $f.Controls.Add($log)

        $panel = New-Object System.Windows.Forms.FlowLayoutPanel
        $panel.Location = New-Object System.Drawing.Point(20, 356)
        $panel.Size     = New-Object System.Drawing.Size(610, 50)
        $f.Controls.Add($panel)

        $notice = New-Object System.Windows.Forms.Label
        $notice.Location  = New-Object System.Drawing.Point(20, 414)
        $notice.Size      = New-Object System.Drawing.Size(610, 50)
        $notice.Font      = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
        $notice.ForeColor = [System.Drawing.Color]::DarkBlue
        $f.Controls.Add($notice)

        $f.Show()
        $f.Refresh()
        $script:Ui = @{ Form = $f; Head = $head; Detail = $detail; Bar = $bar; Log = $log; Panel = $panel; Notice = $notice }
    }
    catch {
        $script:Ui = $null
        Write-ClientLog "Could not create the progress window (no desktop session?): $($_.Exception.Message). Using console." "WARN"
    }
}

function Close-Ui {
    if ($null -ne $script:Ui) {
        $script:AllowClose = $true
        try { $script:Ui.Form.Close(); $script:Ui.Form.Dispose() } catch { }
        $script:Ui = $null
    }
}

function Set-Status {
    param([string]$Head, [string]$Detail = "", [string]$Level = "INFO")
    $msg = "$Head $Detail".Trim()
    Write-ClientLog $msg $Level
    if ($null -ne $script:Ui) {
        $script:Ui.Head.Text   = $Head
        $script:Ui.Detail.Text = $Detail
        if ($Level -eq "ERROR") { $script:Ui.Head.ForeColor = [System.Drawing.Color]::Firebrick }
        else { $script:Ui.Head.ForeColor = [System.Drawing.SystemColors]::ControlText }
        $script:Ui.Log.AppendText(("{0}  {1}`r`n" -f (Get-Date).ToString("HH:mm:ss"), $msg))
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Set-Detail {
    param([string]$Text)
    if ($null -ne $script:Ui) {
        $script:Ui.Detail.Text = $Text
        [System.Windows.Forms.Application]::DoEvents()
    }
}

# Bottom-of-window notice, e.g. "This device will restart automatically when setup finishes"
function Set-Notice {
    $text = [string]$script:Cfg.NoticeText
    if ([string]::IsNullOrWhiteSpace($text) -and ([string]$script:Cfg.RestartMode) -ieq 'Auto') {
        $text = "This device will restart automatically when setup is finished. Please do not turn it off."
    }
    if ($null -ne $script:Ui) {
        $script:Ui.Notice.Text = $text
        [System.Windows.Forms.Application]::DoEvents()
    }
}

# Sleep without freezing the window
function Wait-Ui {
    param([int]$Milliseconds = 1000)
    if ($null -eq $script:Ui) { Start-Sleep -Milliseconds $Milliseconds; return }
    $end = (Get-Date).AddMilliseconds($Milliseconds)
    while ((Get-Date) -lt $end) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 50
    }
}

function Show-Choice {
    param([string]$Head, [string]$Detail, [string[]]$Buttons, [string]$Level = "INFO", [string]$Default = "")
    Set-Status $Head $Detail $Level
    if ($null -eq $script:Ui) {
        if ($script:NonInteractive) {
            if ($Default) { return $Default }
            return $Buttons[0]
        }
        $answer = Read-Host "$Head - $Detail [$($Buttons -join '/')]"
        foreach ($b in $Buttons) { if ($b -ieq $answer) { return $b } }
        return $Buttons[0]
    }
    $script:Choice = $null
    $script:Ui.Bar.Visible = $false
    $script:Ui.Panel.Controls.Clear()
    foreach ($b in $Buttons) {
        $btn = New-Object System.Windows.Forms.Button
        $btn.Text = $b
        $btn.Tag  = $b
        $btn.Size = New-Object System.Drawing.Size(190, 38)
        $btn.Add_Click({ param($s, $e) $script:Choice = $s.Tag })
        $script:Ui.Panel.Controls.Add($btn)
    }
    while ($null -eq $script:Choice) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 100
    }
    $script:Ui.Panel.Controls.Clear()
    $script:Ui.Bar.Visible = $true
    return $script:Choice
}

# ======================================================================
# Auto-update (client script published in the project root on the share)
# ======================================================================
function Get-ScriptVersion {
    param([string]$Path)
    try {
        $t = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ($t -match '(?m)^\s*\$ClientVersion\s*=\s*"([^"]+)"') { return $Matches[1] }
    } catch { }
    return $null
}

# Returns $true when a newer client was installed AND already ran to completion
function Invoke-SelfUpdate {
    param([hashtable]$Paths)
    if ($NoUpdate -or -not [bool]$script:Cfg.AllowAutoUpdate) { return $false }

    $local = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($local)) {
        Write-ClientLog "Auto-update skipped (script was not started from a file)."
        return $false
    }

    $remote = Join-Path $Paths.Root ([string]$script:Cfg.UpdateFileName)
    if (-not (Test-Path -LiteralPath $remote)) {
        Write-ClientLog "No client update published at $remote."
        return $false
    }

    $rv = Get-ScriptVersion $remote
    $newer = $false
    try {
        if (([string]$script:Cfg.UpdateMode) -ieq 'Newer') { $newer = ([version]$rv -gt [version]$ClientVersion) }
        else { $newer = ([version]$rv -ne [version]$ClientVersion) }
    } catch {
        Write-ClientLog "Published client has no readable version ('$rv'); skipping update." "WARN"
        return $false
    }
    if (-not $newer) {
        Write-ClientLog "Client is up to date (v$ClientVersion, published v$rv)."
        return $false
    }

    Set-Status "Updating the setup tool" "Version $ClientVersion  ->  $rv"
    $tmp = "$local.new"
    try {
        Copy-Item -LiteralPath $remote -Destination $tmp -Force -ErrorAction Stop

        $hashFile = "$remote.sha256"
        if (Test-Path -LiteralPath $hashFile) {
            $expected = ((Get-Content -LiteralPath $hashFile -Raw).Trim() -split '\s+')[0]
            $actual   = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
            if ($expected -ine $actual) { throw "Hash mismatch (expected $expected, got $actual)." }
        }
        elseif ([bool]$script:Cfg.RequireUpdateHash) {
            throw "No $hashFile to verify the update against (RequireUpdateHash is on)."
        }
        else { Write-ClientLog "No .sha256 file, installing without hash check." "WARN" }

        $tokens = $null
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) { throw "Downloaded script has syntax errors: $($errs[0].Message)" }

        Copy-Item -LiteralPath $local -Destination "$local.bak" -Force -ErrorAction SilentlyContinue
        Move-Item -LiteralPath $tmp -Destination $local -Force -ErrorAction Stop
        Write-ClientLog "Client updated to v$rv (previous copy: $local.bak). Restarting the tool..."
    }
    catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Write-ClientLog "Auto-update failed, continuing with v${ClientVersion}: $($_.Exception.Message)" "WARN"
        return $false
    }

    # Hand over to the new copy; -NoUpdate prevents an update loop
    Close-Ui
    Set-SleepBlock $false
    $resumeArg = ""
    if ($Resume) { $resumeArg = " -Resume" }
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$local`" -NoUpdate$resumeArg -ConfigPath `"$ConfigPath`""
    $p = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argLine -Wait -PassThru
    $script:UpdateExit = $p.ExitCode
    return $true
}

# ======================================================================
# Server conversation
# ======================================================================
function Request-Name {
    param([hashtable]$Paths, [string]$Guid)
    $reqFile  = Join-Path $Paths.Client "$Guid.req"
    $tmpFile  = Join-Path $Paths.Client "$Guid.tmp"
    $respFile = Join-Path $Paths.Server "$Guid.resp"

    $payload = [ordered]@{
        MachineId     = $Guid
        SerialNumber  = $script:Ctx.Serial
        CurrentName   = $script:Ctx.Old
        Model         = $script:Ctx.Model
        Manufacturer  = $script:Ctx.Mfr
        ClientVersion = $ClientVersion
        Timestamp     = (Get-Date).ToString("o")
    } | ConvertTo-Json

    try {
        $payload | Out-File -FilePath $tmpFile -Encoding utf8 -Force -ErrorAction Stop
        Move-Item -LiteralPath $tmpFile -Destination $reqFile -Force -ErrorAction Stop
    }
    catch {
        Set-Status "Could not send request" $_.Exception.Message "WARN"
        return $null
    }

    Set-Status "Contacting server" "Looking up this device in Snipe-IT (serial $($script:Ctx.Serial))..."
    $timeout   = [int]$script:Cfg.ResponseTimeoutSeconds
    $sw        = [Diagnostics.Stopwatch]::StartNew()
    $lastCheck = Get-Date

    while ($sw.Elapsed.TotalSeconds -lt $timeout) {
        if (Test-Path -LiteralPath $respFile) {
            Wait-Ui 300
            try {
                $r = Get-Content -LiteralPath $respFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                Remove-Item -LiteralPath $respFile -Force -ErrorAction SilentlyContinue
                return $r
            }
            catch { }   # file may still be settling; try again
        }
        Wait-Ui 1000

        if (((Get-Date) - $lastCheck).TotalSeconds -ge 5) {
            $lastCheck = Get-Date
            $oldRoot = $Paths.Root
            if (Update-Config) {
                $newPaths = Get-SharePaths
                if ($newPaths.Root -ne $oldRoot) {
                    Set-Status "Settings changed" "Server location changed, restarting the request..."
                    Remove-Item -LiteralPath $reqFile -Force -ErrorAction SilentlyContinue
                    return $null
                }
            }
        }
    }

    Remove-Item -LiteralPath $reqFile -Force -ErrorAction SilentlyContinue
    Set-Status "No answer from the server" "Is the listener running on the server?" "WARN"
    return $null
}

function Send-Report {
    param([string]$Outcome, [string]$Message = "")
    $mode = ([string]$script:Cfg.ReportMode).Trim()
    if ($mode -ieq 'Never') {
        Write-ClientLog "Report not sent (ReportMode is Never in the master config)."
        return
    }
    if ($mode -ieq 'ErrorsOnly' -and $Outcome -eq 'Success') {
        Write-ClientLog "Report not sent (ReportMode is ErrorsOnly and nothing failed)."
        return
    }
    try {
        $paths = Get-SharePaths
        $steps = New-Object System.Collections.ArrayList
        foreach ($st in $script:Steps) {
            $copy = [ordered]@{}
            foreach ($k in $st.Keys) { $copy[$k] = $st[$k] }
            if (-not [bool]$script:Cfg.ReportIncludeOutput) { $copy['Output'] = '' }
            [void]$steps.Add($copy)
        }
        $rep = [ordered]@{
            MachineId     = $script:Ctx.Guid
            SerialNumber  = $script:Ctx.Serial
            OldName       = $script:Ctx.Old
            NewName       = $script:Ctx.New
            Model         = $script:Ctx.Model
            Manufacturer  = $script:Ctx.Mfr
            ClientVersion = $ClientVersion
            Configs       = $script:Ctx.Configs
            Stage         = $script:Stage
            Renamed       = $script:Ctx.Renamed
            Outcome       = $Outcome
            Message       = $Message
            Steps         = @($steps)
            Timestamp     = (Get-Date).ToString("o")
        }
        $tmp  = Join-Path $paths.Client "$($script:Ctx.Guid).tmp"
        $dest = Join-Path $paths.Client "$($script:Ctx.Guid).rep"
        ($rep | ConvertTo-Json -Depth 6) | Out-File -FilePath $tmp -Encoding utf8 -Force -ErrorAction Stop
        Move-Item -LiteralPath $tmp -Destination $dest -Force -ErrorAction Stop
        Write-ClientLog "Report sent to server: $Outcome"
    }
    catch {
        Write-ClientLog "Could not send report: $($_.Exception.Message)" "WARN"
    }
}

# ======================================================================
# Master + device configs from the share
# ======================================================================
function Import-RemoteConfigs {
    param([hashtable]$Paths, [string]$DeviceName)
    $safe = $DeviceName -replace '[\\/:*?"<>|]', '_'
    $plan = @{ Pre = (New-Object System.Collections.ArrayList); Post = (New-Object System.Collections.ArrayList); Reboot = (New-Object System.Collections.ArrayList) }
    $remote = @{}
    $used = "local"
    if ($script:UsbConfigPath) { $used = "local + USB" }

    $sources = @(
        @{ Scope = 'master'; File = (Join-Path $Paths.Config 'master.json') },
        @{ Scope = 'device'; File = (Join-Path $Paths.Config "devices\$safe.json") }
    )
    foreach ($s in $sources) {
        if (-not (Test-Path -LiteralPath $s.File)) {
            if ($s.Scope -eq 'master') {
                Set-Status "Master config missing" "Expected $($s.File). Using built-in defaults." "WARN"
            }
            else { Write-ClientLog "No device-specific config for '$DeviceName' (that is normal)." }
            continue
        }
        $j = Read-JsonFile $s.File
        if ($null -eq $j) { Set-Status "Config unreadable" "$($s.File) is not valid JSON; ignoring it." "WARN"; continue }

        $used += " + $($s.Scope)"
        Write-ClientLog "Loaded $($s.Scope) config: $($s.File)"
        if ($j.Settings) {
            foreach ($p in $j.Settings.PSObject.Properties) {
                if ($RemoteKeys -contains $p.Name) { $remote[$p.Name] = $p.Value }
            }
        }
        foreach ($i in @($j.PreRename))  { if ($i -and $i.Enabled -ne $false) { [void]$plan.Pre.Add(@{ Item = $i; Scope = $s.Scope; Root = $Paths.Root }) } }
        foreach ($i in @($j.PostRename)) { if ($i -and $i.Enabled -ne $false) { [void]$plan.Post.Add(@{ Item = $i; Scope = $s.Scope; Root = $Paths.Root }) } }
        foreach ($i in @($j.PostReboot)) { if ($i -and $i.Enabled -ne $false) { [void]$plan.Reboot.Add(@{ Item = $i; Scope = $s.Scope; Root = $Paths.Root }) } }
    }

    $script:Remote = $remote
    $script:Ctx.Configs = $used
    [void](Update-Config)
    Set-Notice
    Set-Status "Configuration loaded" $used
    return $plan
}

function Invoke-PlanScript {
    param($Entry, [string]$PhaseLabel, [int]$Index, [int]$Total)
    $item = $Entry.Item
    $name = [string]$item.Name
    if ([string]::IsNullOrWhiteSpace($name)) { $name = Split-Path ([string]$item.Path) -Leaf }

    $res = [ordered]@{
        Phase = $PhaseLabel; Scope = $Entry.Scope; Name = $name; Path = [string]$item.Path
        Status = 'NotRun'; ExitCode = $null; Seconds = 0; Output = ''; Error = ''
    }
    Set-Status "Running $PhaseLabel script $Index of $Total" "$name   ($($Entry.Scope) config)"
    $sw = [Diagnostics.Stopwatch]::StartNew()

    try {
        $src = [string]$item.Path
        if (-not [IO.Path]::IsPathRooted($src)) { $src = Join-Path $Entry.Root $src }
        if (-not (Test-Path -LiteralPath $src)) { throw "Script not found: $src" }
        if (-not (Test-Path -LiteralPath $RunDir)) { New-Item -ItemType Directory -Path $RunDir -Force | Out-Null }

        $runPath = $src
        if ($item.RunInPlace -ne $true) {
            $localDir = Join-Path $RunDir ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $localDir -Force | Out-Null
            $runPath = Join-Path $localDir (Split-Path $src -Leaf)
            Copy-Item -LiteralPath $src -Destination $runPath -Force -ErrorAction Stop
        }

        $argText = [string]$item.Arguments
        $ext = [IO.Path]::GetExtension($runPath).ToLowerInvariant()
        $exe = ""
        $argLine = ""
        switch ($ext) {
            '.ps1' {
                $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
                $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$runPath`" $argText"
            }
            '.bat' { $exe = "$env:SystemRoot\System32\cmd.exe"; $argLine = "/c `"`"$runPath`" $argText`"" }
            '.cmd' { $exe = "$env:SystemRoot\System32\cmd.exe"; $argLine = "/c `"`"$runPath`" $argText`"" }
            '.exe' { $exe = $runPath; $argLine = $argText }
            default { throw "Unsupported script type '$ext' (use .ps1, .bat, .cmd or .exe)" }
        }

        $outFile = Join-Path $RunDir ("out_" + [guid]::NewGuid().ToString('N') + ".txt")
        $errFile = Join-Path $RunDir ("err_" + [guid]::NewGuid().ToString('N') + ".txt")

        $sp = @{
            FilePath               = $exe
            PassThru               = $true
            WindowStyle            = 'Hidden'
            RedirectStandardOutput = $outFile
            RedirectStandardError  = $errFile
        }
        if ($argLine.Trim()) { $sp['ArgumentList'] = $argLine }

        $p = Start-Process @sp
        $null = $p.Handle   # keeps the exit code available

        $timeout = [int]$script:Cfg.ScriptTimeoutSeconds
        if ($item.TimeoutSeconds) { $timeout = [int]$item.TimeoutSeconds }

        $timedOut = $false
        while (-not $p.HasExited) {
            Wait-Ui 250
            if ($sw.Elapsed.TotalSeconds -gt $timeout) {
                $timedOut = $true
                try { $p.Kill() } catch { }
                break
            }
        }
        if (-not $timedOut) { $p.WaitForExit() }

        $outLines = [int]$script:Cfg.ReportOutputLines
        if ($outLines -lt 1) { $outLines = 15 }
        $tail = @()
        foreach ($f in @($outFile, $errFile)) {
            if (Test-Path -LiteralPath $f) { $tail += @(Get-Content -LiteralPath $f -Tail $outLines -ErrorAction SilentlyContinue) }
        }
        $res.Output = ($tail -join "`n")

        if ($timedOut) {
            $res.Status = 'TimedOut'
            $res.Error  = "Timed out after $timeout s"
        }
        else {
            $res.ExitCode = $p.ExitCode
            if ($p.ExitCode -eq 0 -or $p.ExitCode -eq 3010) { $res.Status = 'Success' }
            else { $res.Status = 'Failed'; $res.Error = "Exit code $($p.ExitCode)" }
        }
    }
    catch {
        $res.Status = 'Error'
        $res.Error  = $_.Exception.Message
    }

    $res.Seconds = [int]$sw.Elapsed.TotalSeconds
    $lvl = "INFO"
    if ($res.Status -ne 'Success') { $lvl = "WARN" }
    $doneText = "$($res.Status) $($res.Error)".Trim()
    Set-Status "Script finished: $name" $doneText $lvl
    return $res
}

# Returns $false when a script that must not fail did fail
function Invoke-Phase {
    param([array]$Items, [string]$PhaseLabel)
    $n = 0
    foreach ($entry in $Items) {
        $n++
        $r = Invoke-PlanScript -Entry $entry -PhaseLabel $PhaseLabel -Index $n -Total $Items.Count
        [void]$script:Steps.Add($r)
        if ($r.Status -ne 'Success' -and $entry.Item.ContinueOnError -eq $false) { return $false }
    }
    return $true
}

# ======================================================================
# Post-reboot stage: state file, resume task, restart flow
# ======================================================================
function Read-State { return (Read-JsonFile $StateFile) }

function Write-State {
    param($State)
    $dir = Split-Path -Path $StateFile -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    [System.IO.File]::WriteAllText($StateFile, ($State | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
}

function Unregister-ResumeTask {
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
}

function Clear-ResumeState {
    Unregister-ResumeTask
    Clear-AutoLogon
    Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
}

function Register-ResumeTask {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) { throw "The client must be started from a file to be able to resume after a restart." }
    $ps  = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $arg = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Resume -ConfigPath `"$ConfigPath`""
    $action   = New-ScheduledTaskAction -Execute $ps -Argument $arg
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 6)

    if (([string]$script:Cfg.ResumeRunAs) -ieq 'System') {
        $trigger   = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    }
    else {
        # Any member of the local Administrators group, elevated, in their own desktop session (survives the rename)
        $trigger = New-ScheduledTaskTrigger -AtLogOn
        try { $principal = New-ScheduledTaskPrincipal -GroupId "S-1-5-32-544" -RunLevel Highest }
        catch { $principal = New-ScheduledTaskPrincipal -GroupId "BUILTIN\Administrators" -RunLevel Highest }
    }
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Continues Snipe-IT device setup after the restart" -Force | Out-Null
}

# Saves where we are and schedules the continuation. Returns $true when it is armed.
function Register-Resume {
    param([string]$Target)
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $state = [pscustomobject]@{
            Stage        = 'AwaitingPostReboot'
            OldName      = $script:Ctx.Old
            ExpectedName = $Target
            ConfigName   = $Target
            Serial       = $script:Ctx.Serial
            BootTime     = $os.LastBootUpTime.ToString('o')
            Created      = (Get-Date).ToString('o')
            ResumeCount  = 0
            Done         = @()
        }
        Write-State $state
        Register-ResumeTask
        Enable-AutoLogon
        Set-Status "Post-reboot scripts scheduled" "They run automatically after the restart (resume mode: $($script:Cfg.ResumeRunAs))."
        return $true
    }
    catch {
        Set-Status "Could not schedule the post-reboot scripts" $_.Exception.Message "WARN"
        return $false
    }
}

# ---------- one-time auto logon so the post-restart stage can start by itself ----------
function Enable-AutoLogon {
    $user = ([string]$script:Cfg.AutoLogonUser).Trim()
    if ([string]::IsNullOrWhiteSpace($user)) { return }
    if (([string]$script:Cfg.ResumeRunAs) -ieq 'System') {
        Write-ClientLog "Auto logon not needed: the resume task runs as SYSTEM at startup."
        return
    }
    try {
        $wl   = Get-ItemProperty -Path $WinlogonKey -ErrorAction Stop
        $mine = ($null -ne $wl.PSObject.Properties['SnipeItSyncAutoLogon'])
        if ("$($wl.AutoAdminLogon)" -eq '1' -and -not $mine) {
            Set-Status "Auto logon" "Auto logon is already configured on this device, leaving it unchanged." "WARN"
            return
        }

        $domain = ([string]$script:Cfg.AutoLogonDomain).Trim()
        if ([string]::IsNullOrWhiteSpace($domain)) { $domain = "." }
        $short = $user
        if ($user -match '^(.*)\\(.+)$') { $domain = $Matches[1]; $short = $Matches[2] }

        # sanity checks on the account (warnings only)
        $acct = $null
        try { $acct = Get-LocalUser -Name $short -ErrorAction Stop } catch { }
        if ($null -eq $acct) {
            Set-Status "Auto logon account" "No local account named '$short' exists, so the device cannot log on by itself." "WARN"
        }
        elseif (-not $acct.Enabled) {
            Set-Status "Auto logon account" "The local account '$short' is disabled, so the device cannot log on by itself." "WARN"
        }
        else {
            $inAdmins = $false
            try { $inAdmins = (@(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | Where-Object { $_.Name -like "*\$short" }).Count -gt 0) } catch { }
            if (-not $inAdmins) {
                Set-Status "Auto logon account" "'$short' is not in the local Administrators group, so the resume task will not start for it." "WARN"
            }
        }

        # Windows 10/11 can ignore auto logon while "Windows Hello only" sign-in is enforced; relax it and restore it later
        $pl = Get-ItemProperty -Path $PasswordlessKey -Name DevicePasswordLessBuildVersion -ErrorAction SilentlyContinue
        if ($null -ne $pl -and [int]$pl.DevicePasswordLessBuildVersion -ne 0) {
            Set-ItemProperty -Path $WinlogonKey -Name SnipeItSyncPasswordLessWas -Value ([int]$pl.DevicePasswordLessBuildVersion) -Type DWord
            Set-ItemProperty -Path $PasswordlessKey -Name DevicePasswordLessBuildVersion -Value 0 -Type DWord
        }

        Set-ItemProperty -Path $WinlogonKey -Name AutoAdminLogon -Value "1" -Type String
        Set-ItemProperty -Path $WinlogonKey -Name DefaultUserName -Value $short -Type String
        Set-ItemProperty -Path $WinlogonKey -Name DefaultDomainName -Value $domain -Type String
        Set-ItemProperty -Path $WinlogonKey -Name DefaultPassword -Value ([string]$script:Cfg.AutoLogonPassword) -Type String
        Set-ItemProperty -Path $WinlogonKey -Name AutoLogonCount -Value 1 -Type DWord
        Set-ItemProperty -Path $WinlogonKey -Name SnipeItSyncAutoLogon -Value 1 -Type DWord
        Set-Status "Auto logon armed" "After the restart this device logs on once as '$short' so setup can continue."
    }
    catch {
        Set-Status "Could not set up auto logon" $_.Exception.Message "WARN"
    }
}

# Removes the password from the registry again (only if this script put it there)
function Clear-AutoLogon {
    try {
        $wl = Get-ItemProperty -Path $WinlogonKey -ErrorAction Stop
        if ($null -eq $wl.PSObject.Properties['SnipeItSyncAutoLogon']) { return }
        Set-ItemProperty -Path $WinlogonKey -Name AutoAdminLogon -Value "0" -Type String
        foreach ($n in @('DefaultPassword', 'AutoLogonCount', 'SnipeItSyncAutoLogon')) {
            Remove-ItemProperty -Path $WinlogonKey -Name $n -ErrorAction SilentlyContinue
        }
        if ($null -ne $wl.PSObject.Properties['SnipeItSyncPasswordLessWas']) {
            Set-ItemProperty -Path $PasswordlessKey -Name DevicePasswordLessBuildVersion -Value ([int]$wl.SnipeItSyncPasswordLessWas) -Type DWord -ErrorAction SilentlyContinue
            Remove-ItemProperty -Path $WinlogonKey -Name SnipeItSyncPasswordLessWas -ErrorAction SilentlyContinue
        }
        Write-ClientLog "Auto logon cleared (password removed from the registry)."
    }
    catch {
        Write-ClientLog "Could not clear auto logon: $($_.Exception.Message)" "WARN"
    }
}

# $true when the device has restarted since the state was saved
function Test-NewBoot {
    param($State)
    try {
        $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
        if ($boot -gt ([datetime]$State.BootTime).AddMinutes(1)) { return $true }
        # Fast Startup can hide a shutdown/power-on; a changed computer name proves a boot happened
        if (([string]$State.OldName) -ine ([string]$State.ExpectedName) -and $env:COMPUTERNAME -ieq ([string]$State.ExpectedName)) { return $true }
        return $false
    }
    catch { return $true }
}

function Get-ItemKey {
    param($Entry)
    return "$($Entry.Scope)|$($Entry.Item.Path)|$($Entry.Item.Arguments)"
}

# Shows the restart prompt / countdown according to RestartMode
function Invoke-RestartFlow {
    param([int]$Failed = 0, [string]$Extra = "")
    $mode = ([string]$script:Cfg.RestartMode).Trim()
    if ($script:NonInteractive -and $mode -ieq 'Prompt') { $mode = 'Auto' }   # nobody there to click a button

    if ($mode -ieq 'Auto') {
        $secs = [int]$script:Cfg.RestartDelaySeconds
        if ($secs -lt 1) { $secs = 1 }
        Set-Status "Restarting" "This device will restart in $secs seconds.$Extra"
        for ($n = $secs; $n -gt 0; $n--) {
            Set-Detail "This device will restart in $n second(s).$Extra"
            Wait-Ui 1000
        }
        Restart-Computer -Force
    }
    elseif ($mode -ieq 'None') {
        Set-Status "Setup complete" "Restart this device when convenient to finish applying changes.$Extra"
        Wait-Ui 6000
    }
    else {
        $detail = [string]$script:Cfg.RestartPromptText
        if ([string]::IsNullOrWhiteSpace($detail)) { $detail = "Setup finished. A restart is needed to finish applying changes." }
        if ($Failed -gt 0) { $detail += "  ($Failed script problem(s), see the log.)" }
        $detail += $Extra
        $c = Show-Choice "Setup complete" $detail @('Restart now', 'Restart later')
        if ($c -eq 'Restart now') { Restart-Computer -Force }
    }
}

function Wait-ForShare {
    $deadline  = (Get-Date).AddSeconds([int]$script:Cfg.ShareWaitSeconds)
    $lastCheck = Get-Date
    while ($true) {
        if (((Get-Date) - $lastCheck).TotalSeconds -ge 5) {
            $lastCheck = Get-Date
            [void](Update-Config)
        }
        $paths = Get-SharePaths
        $ok = (Test-ShareReady $paths)
        if (-not $ok) {
            Connect-Share $paths
            $ok = (Test-ShareReady $paths)
        }
        if ($ok) { return $paths }

        Set-Status "Waiting for the server" "Cannot reach $($paths.Root)." "WARN"
        if ((Get-Date) -gt $deadline) {
            $c = Show-Choice "Server not reachable" "Could not reach $($paths.Root)." @('Retry', 'Cancel') 'ERROR' 'Cancel'
            if ($c -eq 'Cancel') { return $null }
            $deadline = (Get-Date).AddSeconds([int]$script:Cfg.ShareWaitSeconds)
        }
        Wait-Ui 2000
    }
}

# The stage that runs after the restart (started by the scheduled task, or by hand)
function Invoke-Resume {
    $state = Read-State
    $script:Stage = 'post-reboot'
    Set-Status "Resuming setup" "Continuing after the restart (client v$ClientVersion)..."
    Clear-AutoLogon   # the one-time logon did its job; remove the password from the registry

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        [void](Show-Choice "Administrator rights needed" "Run this script from an elevated PowerShell." @('OK') 'ERROR')
        return 1
    }

    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $script:Ctx.Guid   = [guid]::NewGuid().ToString()
    $script:Ctx.Serial = [string]$state.Serial
    $script:Ctx.Old    = [string]$state.OldName
    $script:Ctx.New    = [string]$state.ExpectedName
    if ($cs) { $script:Ctx.Model = "$($cs.Model)".Trim(); $script:Ctx.Mfr = "$($cs.Manufacturer)".Trim() }

    # safety net against endless resume loops
    $state.ResumeCount = [int]$state.ResumeCount + 1
    Write-State $state
    if ($state.ResumeCount -gt [int]$script:Cfg.MaxResumeRuns) {
        $m = "Gave up resuming after $([int]$state.ResumeCount - 1) attempts."
        $state.Stage = 'Failed'
        Write-State $state
        Unregister-ResumeTask
        Send-Report 'PostRebootFailed' $m
        [void](Show-Choice "Setup stopped" $m @('OK') 'ERROR')
        return 1
    }

    if ($env:COMPUTERNAME -ine $script:Ctx.New) {
        Set-Status "Computer name check" "The name is '$($env:COMPUTERNAME)' but '$($script:Ctx.New)' was expected. Continuing anyway." "WARN"
    }

    $paths = Wait-ForShare
    if ($null -eq $paths) { return 1 }     # the task stays, so it tries again at the next logon/startup

    if (-not $script:UpdateChecked) {
        $script:UpdateChecked = $true
        if (Invoke-SelfUpdate $paths) { return $script:UpdateExit }
    }

    $plan = Import-RemoteConfigs -Paths $paths -DeviceName ([string]$state.ConfigName)
    $all  = @($plan.Reboot.ToArray())
    $todo = @($all | Where-Object { @($state.Done | Where-Object { $_ }) -notcontains (Get-ItemKey $_) })
    if ($todo.Count -eq 0) { Set-Status "Post-reboot scripts" "Nothing left to run." }

    $abort = $false
    $restartAfter = $false
    $ran = 0
    foreach ($entry in $todo) {
        $ran++
        $r = Invoke-PlanScript -Entry $entry -PhaseLabel 'post-reboot' -Index $ran -Total $todo.Count
        [void]$script:Steps.Add($r)
        $state.Done = @(@($state.Done | Where-Object { $_ }) + (Get-ItemKey $entry))
        Write-State $state
        if ($r.Status -ne 'Success' -and $entry.Item.ContinueOnError -eq $false) { $abort = $true; break }
        if ($r.Status -eq 'Success' -and $entry.Item.RestartAfter -eq $true) { $restartAfter = $true; break }
    }
    $remaining = $todo.Count - $ran

    if ($abort) {
        $state.Stage = 'Failed'
        Write-State $state
        Unregister-ResumeTask
        Send-Report 'PostRebootFailed' "A post-reboot script that must succeed failed; the remaining scripts were not run."
        [void](Show-Choice "Setup stopped" "A required post-reboot script failed. The remaining scripts were not run." @('OK') 'ERROR')
        return 1
    }

    if ($restartAfter -and $remaining -gt 0) {
        Send-Report 'InProgress' "Restarting to continue; $remaining post-reboot script(s) left."
        Enable-AutoLogon
        Invoke-RestartFlow -Failed 0 -Extra "  Setup continues automatically after the restart."
        return 0
    }

    $state.Stage = 'Done'
    Write-State $state
    Unregister-ResumeTask

    $failed  = @($script:Steps | Where-Object { $_.Status -ne 'Success' }).Count
    $outcome = "Success"
    if ($failed -gt 0) { $outcome = "CompletedWithErrors" }
    Send-Report $outcome "Post-reboot stage finished. $failed script(s) did not succeed."

    $needRestart = ($restartAfter -or (@($script:Steps | Where-Object { $_.ExitCode -eq 3010 }).Count -gt 0))
    if ($needRestart) { Invoke-RestartFlow -Failed $failed }
    else {
        Set-Status "Setup complete" "All post-reboot scripts have finished."
        Wait-Ui 6000
    }
    return 0
}

# ======================================================================
# Main
# ======================================================================
function Invoke-Main {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Set-Status "Device setup" "Starting (client v$ClientVersion)..."
    if (-not $isAdmin) {
        [void](Show-Choice "Administrator rights needed" "Run this script from an elevated PowerShell." @('OK') 'ERROR')
        return 1
    }

    Clear-ResumeState   # a fresh run replaces any older pending post-reboot stage

    $serial = (Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue).SerialNumber
    if ($null -ne $serial) { $serial = "$serial".Trim() }
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $script:Ctx.Serial = $serial
    $script:Ctx.Old    = $env:COMPUTERNAME
    $script:Ctx.Guid   = [guid]::NewGuid().ToString()
    if ($cs) { $script:Ctx.Model = "$($cs.Model)".Trim(); $script:Ctx.Mfr = "$($cs.Manufacturer)".Trim() }
    Write-ClientLog "Hostname '$($script:Ctx.Old)' | Serial '$serial' | Model '$($script:Ctx.Model)' | Request $($script:Ctx.Guid)"

    if ([string]::IsNullOrWhiteSpace($serial)) {
        [void](Show-Choice "No serial number" "Could not read a BIOS serial number from this device." @('OK') 'ERROR')
        return 1
    }

    # ---- 1. reach the server (re-checking config / USB while waiting) ----
    $resp      = $null
    $deadline  = (Get-Date).AddSeconds([int]$script:Cfg.ShareWaitSeconds)
    $lastCheck = Get-Date

    while ($null -eq $resp) {
        if (((Get-Date) - $lastCheck).TotalSeconds -ge 5) {
            $lastCheck = Get-Date
            [void](Update-Config)
        }
        $paths = Get-SharePaths
        $reachable = (Test-ShareReady $paths)
        if (-not $reachable) {
            Connect-Share $paths
            $reachable = (Test-ShareReady $paths)
        }

        if ($reachable) {
            if (-not $script:UpdateChecked) {
                $script:UpdateChecked = $true
                if (Invoke-SelfUpdate $paths) { return $script:UpdateExit }
            }
            $resp = Request-Name -Paths $paths -Guid $script:Ctx.Guid
        }
        else {
            $hint = "Cannot reach $($paths.Root)."
            if ([string]::IsNullOrWhiteSpace($paths.Root)) { $hint = "No server is configured yet (set ServerHost / ShareName / BaseFolder, or ShareRoot, in client-config.json)." }
            if ($script:Cfg.AllowUsbConfig) { $hint += " To change settings, plug in a USB drive containing $($script:Cfg.UsbConfigFileName)." }
            Set-Status "Waiting for the server" $hint "WARN"
        }

        if ($null -eq $resp) {
            if ((Get-Date) -gt $deadline) {
                $c = Show-Choice "Server not reachable" "Could not complete the lookup via $($paths.Root)." @('Retry', 'Cancel') 'ERROR' 'Cancel'
                if ($c -eq 'Cancel') { return 1 }
                $deadline = (Get-Date).AddSeconds([int]$script:Cfg.ShareWaitSeconds)
            }
            Wait-Ui 2000
        }
    }

    # ---- 2. interpret the answer ----
    if ($resp.Error) {
        $msg = "The server could not look this device up: $($resp.Error)"
        Send-Report 'ServerError' $msg
        [void](Show-Choice "Server problem" $msg @('OK') 'ERROR')
        return 1
    }
    $target = "$($resp.NewName)".Trim()
    if ([string]::IsNullOrWhiteSpace($target) -or $target -eq "NOT_FOUND") {
        $msg = "This device (serial $serial) was not found in Snipe-IT. Register it on the server and run setup again."
        Send-Report 'NotFound' $msg
        [void](Show-Choice "Device not registered" $msg @('OK') 'ERROR')
        return 1
    }
    if ($target.Length -gt 15) {
        Write-ClientLog "Target name '$target' exceeds 15 characters; truncating." "WARN"
        $target = $target.Substring(0, 15)
    }
    $script:Ctx.New = $target
    $nameMatches = ($script:Ctx.Old -ieq $target)
    Set-Status "Device found" "Snipe-IT name: $target   (asset tag $($resp.AssetTag))"
    Wait-Ui 1200

    # ---- 3. configs: master + device (local is already loaded) ----
    $plan = Import-RemoteConfigs -Paths (Get-SharePaths) -DeviceName $target
    Wait-Ui 800

    $runScripts = [bool]$script:Cfg.RunScripts
    if ($nameMatches -and -not [bool]$script:Cfg.RunScriptsWhenNameUnchanged) { $runScripts = $false }

    # ---- 4. scripts BEFORE the rename ----
    if ($runScripts) {
        if ($plan.Pre.Count -gt 0) {
            $ok = Invoke-Phase -Items $plan.Pre.ToArray() -PhaseLabel 'pre-rename'
            if (-not $ok) {
                Send-Report 'PreScriptFailed' 'A pre-rename script that must succeed failed.'
                [void](Show-Choice "Setup stopped" "A required pre-rename script failed. The computer was not renamed." @('OK') 'ERROR')
                return 1
            }
        }
        else { Set-Status "Pre-rename scripts" "None configured for this device." }
    }

    # ---- 5. rename ----
    if ($nameMatches) {
        Set-Status "Computer name" "Already named '$target'. No rename needed."
    }
    else {
        Set-Status "Renaming computer" "'$($script:Ctx.Old)'  ->  '$target'"
        try {
            Rename-Computer -NewName $target -Force -WarningAction SilentlyContinue -ErrorAction Stop
            $script:Ctx.Renamed = $true
            Set-Status "Computer renamed" "New name '$target' takes effect after a restart."
        }
        catch {
            $m = $_.Exception.Message
            Send-Report 'RenameFailed' $m
            [void](Show-Choice "Rename failed" $m @('OK') 'ERROR')
            return 1
        }
    }

    # ---- 6. scripts AFTER the rename ----
    if ($runScripts) {
        if ($plan.Post.Count -gt 0) {
            $script:PostRan = $true
            [void](Invoke-Phase -Items $plan.Post.ToArray() -PhaseLabel 'post-rename')
        }
        else { Set-Status "Post-rename scripts" "None configured for this device." }
    }

    # ---- 6b. post-reboot scripts: remember where we are and resume after the restart ----
    $rebootPlanned = $false
    if ($runScripts -and $plan.Reboot.Count -gt 0) {
        if (Register-Resume -Target $target) { $rebootPlanned = $true }
    }

    # ---- 7. report ----
    $failed = @($script:Steps | Where-Object { $_.Status -ne 'Success' }).Count
    $outcome = "Success"
    if ($failed -gt 0) { $outcome = "CompletedWithErrors" }
    $note = "$failed script(s) did not succeed."
    if ($rebootPlanned) { $note += " $($plan.Reboot.Count) post-reboot script(s) will run after the restart." }
    Send-Report $outcome $note

    # ---- 8. restart behavior (RestartMode from master/device config) ----
    $needRestart = ($script:Ctx.Renamed -or $script:PostRan -or $rebootPlanned)
    if ($needRestart) {
        $extra = ""
        if ($rebootPlanned) { $extra = "  Setup continues automatically after the restart." }
        Invoke-RestartFlow -Failed $failed -Extra $extra
    }
    else {
        Set-Status "All done" "No changes were needed."
        Wait-Ui 4000
    }
    return 0
}

$exitCode = 1
try {
    [void](Update-Config)

    # Is a post-reboot stage waiting for us?
    $pending = Read-State
    $runMode = 'main'
    if ($null -ne $pending -and $pending.Stage -eq 'AwaitingPostReboot') {
        if (Test-NewBoot $pending) { $runMode = 'resume' }
        elseif ($Resume) { $runMode = 'wait' }
    }
    elseif ($Resume) { $runMode = 'cleanup' }

    if ($runMode -eq 'wait') {
        Write-ClientLog "A post-reboot stage is pending but this device has not restarted yet. It will continue after the restart."
        $exitCode = 0
    }
    elseif ($runMode -eq 'cleanup') {
        Write-ClientLog "Resume requested but nothing is pending. Removing the resume task."
        Unregister-ResumeTask
        Clear-AutoLogon
        $exitCode = 0
    }
    else {
        if ([bool]$script:Cfg.PreventSleep) { Set-SleepBlock $true }
        Initialize-Ui
        Set-Notice
        if ($script:UsbConfigPath) { Set-Status "USB config loaded" "Using settings from $($script:UsbConfigPath)" }
        if ($runMode -eq 'resume') { $exitCode = Invoke-Resume } else { $exitCode = Invoke-Main }
    }
}
catch {
    Write-ClientLog "Unexpected error: $($_.Exception.Message)" "ERROR"
    $exitCode = 1
}
finally {
    Close-Ui
    Set-SleepBlock $false
    Remove-Item -LiteralPath $RunDir -Recurse -Force -ErrorAction SilentlyContinue
}
exit $exitCode
