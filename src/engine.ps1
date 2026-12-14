<#
    WinResearch - one-window setup for a Windows 10/11 research / malware-analysis VM.
    Debloat, performance + privacy tweaks, Quick Access / OneDrive removal, a visible
    Defender on/off toggle, and a one-click analysis-tool installer. Self-elevates to admin.

    For isolated lab VMs you own. Everything is logged in the window and to
    C:\ProgramData\WinResearch\WinResearch.log. Nothing here hides itself or Defender's UI.

    Run it straight from the web (self-downloads + elevates):
      irm https://raw.githubusercontent.com/z3r0s6/WinResearch/main/WinResearch.ps1 | iex
#>

param(
    [switch]$NoGui,      # load functions only (used by the background worker runspace)
    # ---- engine mode (used by WinResearch.exe; prints "L|Color|text" / "S|key|0-1|when" lines) ----
    [string]$Run,        # comma list of module/app keys to run, e.g. -Run bloat,debloat,app_7zip
    [switch]$Status,     # print the done/not-done state of every module + app
    [switch]$Startup,    # banner + wallpaper + status + Defender status (exe start-up)
    [string]$Defender    # off | on | status
)
$script:EngineMode = [bool]($Run -or $Status -or $Startup -or $Defender)

# ---------- self-elevate (works for a local file AND for `irm ... | iex`) ----------
$SelfUrl = 'https://raw.githubusercontent.com/z3r0s6/WinResearch/main/WinResearch.ps1'
$id = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
$script:IsAdmin = $id.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($script:EngineMode -and -not $script:IsAdmin -and -not $Status) {
    [Console]::Out.WriteLine('L|Orange|WinResearch engine must run as Administrator.'); exit 1
}
if (-not $script:EngineMode -and -not $script:IsAdmin) {
    $self = $PSCommandPath
    if (-not $self) {
        # launched from memory (irm | iex): download a copy so the elevated run has a real file
        $self = Join-Path $env:TEMP 'WinResearch.ps1'
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest $SelfUrl -OutFile $self -UseBasicParsing -Headers @{ 'User-Agent' = 'Mozilla/5.0 WinResearch' } -ErrorAction Stop
        } catch { Write-Host "WinResearch: download failed - $($_.Exception.Message)"; Start-Sleep 5; exit 1 }
    }
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$self`""
    exit
}
# The background worker dot-sources THIS file (. <path> -NoGui). When started via `irm | iex`
# in an already-admin shell there is no file path, so fetch a copy to %TEMP% for the worker.
$script:SelfPath = $PSCommandPath
if (-not $script:SelfPath) {
    $script:SelfPath = Join-Path $env:TEMP 'WinResearch.ps1'
    if (-not (Test-Path $script:SelfPath)) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest $SelfUrl -OutFile $script:SelfPath -UseBasicParsing -Headers @{ 'User-Agent' = 'Mozilla/5.0 WinResearch' } -ErrorAction Stop
        } catch {}
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$ErrorActionPreference = 'Continue'
$Root = 'C:\ProgramData\WinResearch'; New-Item -ItemType Directory -Path $Root -Force | Out-Null
$LogFile = Join-Path $Root 'WinResearch.log'
$PolDef  = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender'

# ---------- shared helpers ----------
$script:LogBox = $null
$script:LogQueue = $null     # when set (worker runspace), Log enqueues instead of touching the UI
$script:ForceRun = $false
$script:WK = $null           # active background worker (runspace + timer), or $null when idle
function Log($msg, $color = 'Gainsboro') {
    $line = "$(Get-Date -Format 'HH:mm:ss')  $msg"
    try { Add-Content -Path $LogFile -Value $line } catch {}
    if ($script:EngineMode) { [Console]::Out.WriteLine("L|$color|$line"); return }
    if ($script:LogQueue) { $script:LogQueue.Enqueue(@{ L = $line; C = $color }); return }
    if ($script:LogBox) {
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.SelectionColor = [System.Drawing.Color]::FromName($color)
        $script:LogBox.AppendText("$line`r`n")
        $script:LogBox.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }
}
function Reg($path, $name, $val, $type = 'DWord') {
    try {
        if (-not (Test-Path $path)) { New-Item -Path $path -Force -ErrorAction Stop | Out-Null }
        New-ItemProperty -Path $path -Name $name -Value $val -PropertyType $type -Force -ErrorAction Stop | Out-Null
    } catch { Log "  reg skip (protected): $(Split-Path $path -Leaf)\$name" 'Khaki' }
}
function SvcDisable($name) {
    $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$name"
    if (Test-Path $k) {
        Stop-Service $name -Force -ErrorAction SilentlyContinue -WarningAction SilentlyContinue
        try { Set-ItemProperty $k Start 4 -ErrorAction Stop } catch { & sc.exe config $name start= disabled | Out-Null }
        Log "  service disabled: $name"
    }
}
function TaskOff($path) {
    $p = (Split-Path $path -Parent) + '\'; $n = Split-Path $path -Leaf
    if (Get-ScheduledTask -TaskPath $p -TaskName $n -ErrorAction SilentlyContinue) {
        Disable-ScheduledTask -TaskPath $p -TaskName $n -ErrorAction SilentlyContinue | Out-Null
        Log "  task disabled: $n"
    }
}

function Set-Wallpaper {
    # build candidates safely - $PSScriptRoot is empty when run via `irm | iex`
    $cands = @()
    if ($PSScriptRoot) { $cands += (Join-Path $PSScriptRoot 'wallpaper.jpg') }
    if ($Root)         { $cands += (Join-Path $Root 'wallpaper.jpg') }
    $cands += 'C:\Users\Public\wallpaper.jpg'
    $img = $cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    if (-not $img) {
        # fallback: no bundled wallpaper -> download the Z3R0S6 Research VM wallpaper
        $url = 'https://i.postimg.cc/662jLTLZ/Research-Lab.jpg'
        $dl  = Join-Path $Root 'wallpaper.jpg'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $ProgressPreference = 'SilentlyContinue'
        $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) WinResearch'
        $ok = $false
        foreach ($try in 1..2) {
            try {
                Log "wallpaper.jpg not found locally; downloading ($try/2) from $url ..." 'Gray'
                Invoke-WebRequest $url -OutFile $dl -UseBasicParsing -TimeoutSec 25 -Headers @{ 'User-Agent' = $ua } -ErrorAction Stop
                $ok = $true; break
            } catch { Log "  attempt $try failed: $($_.Exception.Message)" 'Gray' }
        }
        if ($ok) { $img = $dl; Log 'wallpaper downloaded.' 'Gray' }
        else { Log 'wallpaper download failed; skipping wallpaper.' 'Gray'; return }
    }
    $pics = [Environment]::GetFolderPath('MyPictures')
    $dest = Join-Path $pics 'Research-Lab.jpg'          # keep it in the user's Pictures folder
    Copy-Item $img $dest -Force
    Copy-Item $img (Join-Path $Root 'wallpaper.jpg') -Force -ErrorAction SilentlyContinue
    Reg 'HKCU:\Control Panel\Desktop' 'WallpaperStyle' '10' 'String'   # 10 = Fill
    Reg 'HKCU:\Control Panel\Desktop' 'TileWallpaper' '0' 'String'
    if (-not ('WinResWp' -as [type])) {
        Add-Type -MemberDefinition '[DllImport("user32.dll", CharSet=CharSet.Auto)] public static extern int SystemParametersInfo(int a,int b,string c,int d);' -Name 'WinResWp' -Namespace '' -PassThru | Out-Null
    }
    [WinResWp]::SystemParametersInfo(20, 0, $dest, 3) | Out-Null   # 20 = SPI_SETDESKWALLPAPER, 3 = update+notify
    Log "Wallpaper set + saved to Pictures: $dest" 'LightGreen'
}

function Set-TaskbarShells {
    # Pin cmd + PowerShell to the taskbar (always), plus the VS x64/x86 dev prompts if VS is installed.
    # Uses the supported LayoutModification.xml taskbar layout -> applies at next sign-in.
    Log '  creating + pinning our own shells (cmd + PowerShell [+ VS x64/x86 build prompts])...'
    # Build OUR OWN shortcuts in a user-readable Start Menu folder. We do NOT reuse Visual Studio's
    # own Native Tools shortcuts - they live in a folder the standard user is denied read on, so the
    # taskbar layout engine (runs as the user) can't resolve them. Ours run cmd /k vcvarsXX.bat directly.
    $dir = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\WinResearch Shells'
    New-Item -ItemType Directory -Force $dir | Out-Null
    $cmdExe = "$env:WINDIR\System32\cmd.exe"
    $pins = @('        <taskbar:DesktopApp DesktopApplicationID="Microsoft.Windows.Explorer" />')
    try {
        $ws = New-Object -ComObject WScript.Shell
        $cmdLnk = Join-Path $dir 'Command Prompt.lnk'
        $s = $ws.CreateShortcut($cmdLnk); $s.TargetPath = $cmdExe; $s.Save()
        $pins += "        <taskbar:DesktopApp DesktopApplicationLinkPath=`"$cmdLnk`" />"
        $psLnk = Join-Path $dir 'Windows PowerShell.lnk'
        $s = $ws.CreateShortcut($psLnk); $s.TargetPath = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"; $s.Save()
        $pins += "        <taskbar:DesktopApp DesktopApplicationLinkPath=`"$psLnk`" />"
        # VS build prompts: our own shortcuts -> cmd /k vcvarsXX.bat (only if VS's vcvars are present)
        $vcA = 'C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build'
        if (Test-Path (Join-Path $vcA 'vcvars64.bat')) {
            $l = Join-Path $dir 'x64 Native Tools Command Prompt.lnk'
            $s = $ws.CreateShortcut($l); $s.TargetPath = $cmdExe; $s.Arguments = "/k `"$vcA\vcvars64.bat`""; $s.IconLocation = "$cmdExe,0"; $s.Save()
            $pins += "        <taskbar:DesktopApp DesktopApplicationLinkPath=`"$l`" />"; Log '  + x64 Native Tools (vcvars64)'
        }
        if (Test-Path (Join-Path $vcA 'vcvars32.bat')) {
            $l = Join-Path $dir 'x86 Native Tools Command Prompt.lnk'
            $s = $ws.CreateShortcut($l); $s.TargetPath = $cmdExe; $s.Arguments = "/k `"$vcA\vcvars32.bat`""; $s.IconLocation = "$cmdExe,0"; $s.Save()
            $pins += "        <taskbar:DesktopApp DesktopApplicationLinkPath=`"$l`" />"; Log '  + x86 Native Tools (vcvars32)'
        }
    } catch { Log "  could not create shell shortcuts: $($_.Exception.Message)" 'Khaki'; return }
    # This VM's Start Menu folder can deny standard users read; new subfolders inherit that deny, so the
    # taskbar engine (runs as the user) can't resolve our .lnks. Force-grant BUILTIN\Users read+execute.
    try { & icacls.exe "$dir" '/grant' '*S-1-5-32-545:(OI)(CI)RX' '/T' '/C' '/Q' | Out-Null; Log '  granted Users read on the shells folder' } catch {}
    $pinXml = $pins -join "`r`n"
    # Win 10 only: an empty Start tile grid (no tiles, no promo pins). Win 11 ignores this XML part.
    $startXml = ''
    if ((Get-OSBuild) -lt 22000) {
        $startXml = '  <LayoutOptions StartTileGroupCellWidth="6" />' + "`r`n" +
                    '  <DefaultLayoutOverride><StartLayoutCollection><defaultlayout:StartLayout GroupCellWidth="6" /></StartLayoutCollection></DefaultLayoutOverride>'
    }
    $xml = @"
<?xml version="1.0" encoding="utf-8"?>
<LayoutModificationTemplate Version="1"
  xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification"
  xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout"
  xmlns:start="http://schemas.microsoft.com/Start/2014/StartLayout"
  xmlns:taskbar="http://schemas.microsoft.com/Start/2014/TaskbarLayout">
$startXml
  <CustomTaskbarLayoutCollection PinListPlacement="Replace">
    <defaultlayout:TaskbarLayout>
      <taskbar:TaskbarPinList>
$pinXml
      </taskbar:TaskbarPinList>
    </defaultlayout:TaskbarLayout>
  </CustomTaskbarLayoutCollection>
</LayoutModificationTemplate>
"@
    # stable machine-wide copy for the policy to point at
    $xmlStable = Join-Path $Root 'LayoutModification.xml'
    Set-Content -Path $xmlStable -Value $xml -Encoding UTF8
    # per-user copy: applies on a FRESH profile's first logon
    $shellDir = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Shell'
    New-Item -ItemType Directory -Force $shellDir | Out-Null
    Set-Content -Path (Join-Path $shellDir 'LayoutModification.xml') -Value $xml -Encoding UTF8
    # machine policy: applies to the CURRENT/existing profile at next logon (taskbar only; Start is NOT locked)
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'StartLayoutFile' $xmlStable 'ExpandString'
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'LockedStartLayout' 0
    Log '  taskbar layout set (policy + per-user) - sign out / reboot to see the pinned shells' 'Gray'
}

# ---------- modules ----------
function Do-RemoveBloat {
    Log '=== Remove bloat apps (Win 10 + 11) ===' 'DeepSkyBlue'
    # the Widgets process holds a lock on its package - stop it or removal fails
    Get-Process *Widget* -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    $bloat = @(
        'Microsoft.549981C3F5F10','Microsoft.WindowsCamera','Microsoft.GetHelp','Microsoft.Getstarted',
        'Microsoft.BingWeather','Microsoft.BingNews','Microsoft.BingFinance','Microsoft.BingSports','Microsoft.BingSearch',
        'Microsoft.Microsoft3DViewer','Microsoft.3DBuilder','Microsoft.Print3D','Microsoft.MicrosoftOfficeHub',
        'Microsoft.MicrosoftSolitaireCollection','Microsoft.MixedReality.Portal','Microsoft.Office.OneNote','Microsoft.Office.Sway',
        'Microsoft.People','Microsoft.SkypeApp','Microsoft.Wallet','Microsoft.WindowsAlarms',
        'microsoft.windowscommunicationsapps','Microsoft.WindowsFeedbackHub','Microsoft.WindowsMaps',
        'Microsoft.WindowsSoundRecorder','Microsoft.Xbox.TCUI','Microsoft.XboxApp','Microsoft.XboxGameOverlay',
        'Microsoft.XboxGamingOverlay','Microsoft.XboxIdentityProvider','Microsoft.XboxSpeechToTextOverlay',
        'Microsoft.YourPhone','Microsoft.ZuneMusic','Microsoft.ZuneVideo','Microsoft.MSPaint','Microsoft.Messaging',
        'Microsoft.OneConnect','Microsoft.GamingApp','Microsoft.Todos','Microsoft.NetworkSpeedTest','Microsoft.CommsPhone',
        'Microsoft.PowerAutomateDesktop','MicrosoftTeams','MSTeams','Clipchamp.Clipchamp',
        # --- Windows 11 extras (incl. 22H2-26H2) ---
        'Microsoft.WidgetsPlatformRuntime','MicrosoftWindows.Client.WebExperience','Microsoft.Windows.DevHome',
        'Microsoft.OutlookForWindows','MicrosoftCorporationII.QuickAssist','MicrosoftCorporationII.MicrosoftFamily',
        'Microsoft.StartExperiencesApp','MicrosoftWindows.CrossDevice',
        'Microsoft.MicrosoftStickyNotes','Microsoft.ScreenSketch',
        # --- promo apps / pinned "install me" stubs (LinkedIn, Spotify, games, social) ---
        '7EE7776C.LinkedInforWindows','SpotifyAB.SpotifyMusic','Disney.37853FC22B2CE','Facebook.Facebook*',
        'Facebook.InstagramBeta','BytedancePte.Ltd.TikTok','AmazonVideo.PrimeVideo','king.com.*',
        '*.Netflix','*.Twitter','*.HiddenCity','*.MarchofEmpires','*.Asphalt8Airborne','*.DisneyMagicKingdoms',
        'Microsoft.MicrosoftJournal','Microsoft.Windows.Photos.DLC*','Microsoft.ZuneVideo',
        # --- Microsoft Store (removed on request; App Installer/winget is kept) ---
        'Microsoft.WindowsStore','Microsoft.StorePurchaseApp','Microsoft.Services.Store.Engagement'
    )
    foreach ($a in $bloat) {
        foreach ($p in @(Get-AppxPackage -Name $a -AllUsers -ErrorAction SilentlyContinue)) {
            try { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop; Log "  removed $($p.Name)" }
            catch { try { Remove-AppxPackage -Package $p.PackageFullName -ErrorAction Stop; Log "  removed (user) $($p.Name)" } catch {} }
        }
        Get-AppxProvisionedPackage -Online | Where-Object DisplayName -like $a | ForEach-Object {
            Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction SilentlyContinue | Out-Null
        }
    }
    Log 'Store, Sticky Notes, Snip & Sketch removed. Kept: Calculator, Photos, Notepad, Terminal, App Installer (winget), codecs.' 'Gray'
    Clear-StartPins
}

function Get-OSBuild { $b = 0; [void][int]::TryParse("$((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuild)", [ref]$b); $b }

# Remove every Start menu pin/tile (incl. LinkedIn / To Do / School Essentials promo tiles).
function Clear-StartPins {
    Log '  clearing all Start menu pins...'
    if ((Get-OSBuild) -lt 22000) {
        # Win 10: write the layout (empty tile grid + our taskbar shells), lock Start to it once so
        # Explorer rebuilds the tile grid from it, then unlock so pins can be added again by hand.
        Set-TaskbarShells
        $pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer'
        Reg $pol 'LockedStartLayout' 1
        Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 6
        Reg $pol 'LockedStartLayout' 0
        Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 3
        if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
        Log '  Win 10: Start tiles cleared (you can still pin things yourself)' 'Gray'
    } else {
        # Win 11: ConfigureStartPins policy with an empty list, then drop the cached pin file so
        # Start rebuilds from the (empty) policy instead of the default promo pins.
        $s = 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\Start'
        Reg $s 'ConfigureStartPins' '{"pinnedList":[]}' 'String'
        Reg $s 'ConfigureStartPins_ProviderSet' 1
        $ls = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\LocalState'
        foreach ($f in 'start2.bin', 'start.bin') { Remove-Item (Join-Path $ls $f) -Force -ErrorAction SilentlyContinue }
        Stop-Process -Name StartMenuExperienceHost -Force -ErrorAction SilentlyContinue
        Log '  Win 11: Start pins cleared (applies fully after sign-out / restart)' 'Gray'
    }
}

function Do-OneDrive {
    Log '=== Remove OneDrive (full) ===' 'DeepSkyBlue'
    Stop-Process -Name OneDrive,FileCoAuth -Force -ErrorAction SilentlyContinue
    # Use OneDriveSetup.exe only - OneDrive.exe itself refuses to run elevated ("can't be run using
    # full administrator rights" popup on Win 11). Win 10 keeps it in SysWOW64/System32; per-user
    # installs keep a copy in the versioned LocalAppData folder.
    $setups = @("$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe")
    $setups += @(Get-ChildItem "$env:LOCALAPPDATA\Microsoft\OneDrive\*\OneDriveSetup.exe" -ErrorAction SilentlyContinue | ForEach-Object FullName)
    $hasOd = (Test-Path "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe") -or (Test-Path "${env:ProgramFiles}\Microsoft OneDrive\OneDrive.exe") -or (Test-Path "${env:ProgramFiles(x86)}\Microsoft OneDrive\OneDrive.exe")
    if ($hasOd) {
        $p = $setups | Where-Object { Test-Path $_ } | Select-Object -First 1
        if ($p) { Start-Process $p '/uninstall' -Wait; Log "  uninstalled via $(Split-Path $p -Leaf)" }
    } else { Log '  OneDrive app not installed - cleaning leftovers only' 'Gray' }
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive' 'DisableFileSyncNGSC' 1
    Remove-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' 'OneDrive' -ErrorAction SilentlyContinue
    # remove from Explorer navigation pane
    $clsid = '{018D5C66-4533-4307-9B53-224DE2ED1FE6}'
    foreach ($r in "HKCU:\SOFTWARE\Classes\CLSID\$clsid","HKCU:\SOFTWARE\Classes\Wow6432Node\CLSID\$clsid") {
        Reg $r 'System.IsPinnedToNameSpaceTree' 0
    }
    Remove-Item "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\$clsid" -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item "HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\$clsid" -Recurse -Force -ErrorAction SilentlyContinue
    Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like '*OneDrive*' } | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
    foreach ($d in "$env:LOCALAPPDATA\Microsoft\OneDrive","$env:PROGRAMDATA\Microsoft OneDrive","$env:SystemDrive\OneDriveTemp","$env:USERPROFILE\OneDrive") {
        if (Test-Path $d) { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
    Log '  OneDrive uninstalled, sidebar entry + tasks + leftover folders removed'
}

function Do-Debloat {
    Log '=== Core debloat (telemetry, services, tasks) ===' 'DeepSkyBlue'
    $svcs = 'DiagTrack','dmwappushservice','MapsBroker','lfsvc','RetailDemo','XblAuthManager','XblGameSave',
            'XboxNetApiSvc','XboxGipSvc','WMPNetworkSvc','Fax','wisvc','PhoneSvc','WalletService',
            'MessagingService','PcaSvc','diagnosticshub.standardcollector.service','WbioSrvc','SEMgrSvc',
            'icssvc','DoSvc','SysMain','TrkWks','WpcMonSvc','RmSvc','TabletInputService','stisvc',
            'SharedAccess','CDPSvc','WerSvc',
            # extra idle-footprint trims (fewer running processes/threads on a lab VM)
            'Spooler','PrintNotify','WpnService','OneSyncSvc','CscService','AJRouter','RemoteRegistry',
            'WbioSrvc','SensorService','SensrSvc','ScDeviceEnum','SCardSvr','AppVClient','WaaSMedicSvc'
    foreach ($s in $svcs) { SvcDisable $s }
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'AllowCortana' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'DisableWebSearch' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'ConnectedSearchUseWeb' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowTelemetry' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'LimitDiagnosticLogCollection' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'LimitDumpCollection' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo' 'DisabledByGroupPolicy' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableActivityFeed' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\SQMClient\Windows' 'CEIPEnable' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'AITEnable' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'Disabled' 1
    # per-user telemetry / personalization off
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0
    Reg 'HKCU:\Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 0
    Reg 'HKCU:\Software\Microsoft\Input\TIPC' 'Enabled' 0
    Reg 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1
    Reg 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1
    Reg 'HKCU:\Software\Microsoft\InputPersonalization\TrainedDataStore' 'HarvestContacts' 0
    Reg 'HKCU:\Software\Microsoft\Personalization\Settings' 'AcceptedPrivacyPolicy' 0
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_TrackProgs' 0
    Reg 'HKCU:\Software\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableSoftLanding' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableConsumerAccountStateContent' 1
    # Delivery Optimization off (no peer-to-peer update sharing)
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 0
    # location tracking off
    Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' 'Value' 'Deny' 'String'
    Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Sensor\Overrides\{BFA794E4-F964-4FDB-90F6-51056BFE4B44}' 'SensorPermissionState' 0
    Reg 'HKLM:\SYSTEM\Maps' 'AutoUpdateEnabled' 0
    # --- Settings > Privacy > App permissions: turn every one OFF ---
    Log '  denying all App permissions (Settings > Privacy > App permissions)'
    $caps = 'location','webcam','microphone','userNotificationListener','appointments','contacts',
            'phoneCall','phoneCallHistory','email','userDataTasks','chat','radios','bluetoothSync',
            'documentsLibrary','picturesLibrary','videosLibrary','broadFileSystemAccess','cellularData',
            'gazeInput','activity','userAccountInformation','graphicsCaptureProgrammatic',
            'graphicsCaptureWithoutBorder','downloadsFolder','musicLibrary','humanInterfaceDevice',
            'wifiData','serialCommunication','usb','bluetooth','appDiagnostics'
    foreach ($c in $caps) {
        Reg "HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\$c" 'Value' 'Deny' 'String'
        Reg "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\$c" 'Value' 'Deny' 'String'
    }
    # enforce + grey out the toggles via AppPrivacy policy (2 = Force Deny)
    $ap = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy'
    foreach ($n in 'LetAppsAccessLocation','LetAppsAccessCamera','LetAppsAccessMicrophone','LetAppsAccessCallHistory',
        'LetAppsAccessContacts','LetAppsAccessCalendar','LetAppsAccessEmail','LetAppsAccessMessaging',
        'LetAppsAccessPhone','LetAppsAccessRadios','LetAppsAccessTasks','LetAppsAccessAccountInfo',
        'LetAppsAccessMotion','LetAppsAccessTrustedDevices','LetAppsAccessNotifications','LetAppsAccessCellularData',
        'LetAppsSyncWithDevices','LetAppsGetDiagnosticInfo','LetAppsActivateWithVoice','LetAppsActivateWithVoiceAboveLock',
        'LetAppsAccessHumanPresence','LetAppsAccessGazeInput','LetAppsAccessBackgroundSpatialPerception',
        'LetAppsAccessGraphicsCaptureProgrammatic','LetAppsAccessGraphicsCaptureWithoutBorder') { Reg $ap $n 2 }
    # background apps off (global) - also cuts resident processes
    Reg $ap 'LetAppsRunInBackground' 2
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1
    foreach ($t in '\Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser',
                   '\Microsoft\Windows\Application Experience\ProgramDataUpdater',
                   '\Microsoft\Windows\Customer Experience Improvement Program\Consolidator',
                   '\Microsoft\Windows\Customer Experience Improvement Program\UsbCeip',
                   '\Microsoft\Windows\Feedback\Siuf\DmClient',
                   '\Microsoft\Windows\DiskDiagnostic\Microsoft-Windows-DiskDiagnosticDataCollector',
                   '\Microsoft\Windows\Windows Error Reporting\QueueReporting',
                   '\Microsoft\Windows\Maps\MapsUpdateTask',
                   '\Microsoft\Windows\Autochk\Proxy') { TaskOff $t }
}

function Do-Atlas {
    Log '=== Atlas-style performance + privacy tweaks ===' 'DeepSkyBlue'
    Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 38
    Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' 'SystemResponsiveness' 10
    Reg 'HKLM:\SOFTWARE\Microsoft\FTH' 'Enabled' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Task Scheduler\Maintenance' 'WakeUp' 0
    Reg 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1
    Reg 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 0
    & fsutil.exe behavior set disablelastaccess 1 | Out-Null
    & fsutil.exe 8dot3name set 1 | Out-Null
    & powercfg.exe /hibernate off 2>&1 | Out-Null
    & powercfg.exe -setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c 2>&1 | Out-Null
    & powercfg.exe -change -standby-timeout-ac 0 2>&1 | Out-Null
    & powercfg.exe -change -monitor-timeout-ac 0 2>&1 | Out-Null
    Log '  High performance power plan, no sleep, hibernation off'
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' | Where-Object { $_.PSChildName -notmatch 'Xbl|Xbox' } | ForEach-Object {
        $s = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        if ($s -and $s.PSObject.Properties['Start'] -and $s.PSObject.Properties['ImagePath'] -and "$($s.ImagePath)" -match 'svchost\.exe') {
            try { Set-ItemProperty $_.PSPath 'SvcHostSplitDisable' 1 -Type DWord -ErrorAction Stop } catch {}
        }
    }
    Log '  service host split disabled (fewer svchost processes)'
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 3
    Reg 'HKCU:\Control Panel\Desktop' 'MenuShowDelay' '0' 'String'
    Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '0' 'String'
    Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' '0' 'String'
    Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' '0' 'String'
    Reg 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'AllowClipboardHistory' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SettingSync' 'DisableSettingSync' 2
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\FindMyDevice' 'AllowFindMyDevice' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE' 'DisablePrivacyExperience' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient' 'EnableMulticast' 0
    $cdm = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    foreach ($n in 'ContentDeliveryAllowed','FeatureManagementEnabled','SubscribedContentEnabled',
        'OemPreInstalledAppsEnabled','PreInstalledAppsEnabled','SilentInstalledAppsEnabled',
        'SystemPaneSuggestionsEnabled','SoftLandingEnabled','RotatingLockScreenOverlayEnabled',
        'SubscribedContent-338388Enabled','SubscribedContent-338389Enabled','SubscribedContent-310093Enabled') { Reg $cdm $n 0 }
    # --- Windows 11 shell tweaks (harmless no-ops on Windows 10) ---
    # classic (Win 10) right-click context menu - easier for analysis work
    $ctx = 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32'
    try { New-Item $ctx -Force | Out-Null; Set-ItemProperty $ctx '(Default)' '' -ErrorAction SilentlyContinue } catch {}
    # show "End Task" in the taskbar right-click menu
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced\TaskbarDeveloperSettings' 'TaskbarEndTask' 1
    # remove Home + Gallery from the Explorer nav pane
    Reg 'HKCU:\Software\Classes\CLSID\{f874310e-b6b7-47dc-bc84-b9e6b38f5903}' 'System.IsPinnedToNameSpaceTree' 0
    Reg 'HKCU:\Software\Classes\CLSID\{e88865ea-0e1c-4e20-9aa6-edcd0212c87c}' 'System.IsPinnedToNameSpaceTree' 0
    # hide Widgets, Chat and Task View buttons on the taskbar
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarDa' 0
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarMn' 0
    # Win 11 Start menu: kill the "Recommended" section (recent files + app ads) and iris/personalized-site recommendations
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecommendedSection' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecommendedPersonalizedSites' 1
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_IrisRecommendations' 0
    # --- trim background processes / RAM ---
    # Edge: no background mode, no startup boost (kills the idle msedge.exe processes)
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'BackgroundModeEnabled' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StartupBoostEnabled' 0
    # Store: remove it + no silent background app downloads (winget/App Installer stays)
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' 'RemoveWindowsStore' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' 'AutoDownload' 2
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'PreInstalledAppsEverEnabled' 0
    # disable the Windows reserved-storage set-aside (frees a few GB)
    try { Set-WindowsReservedStorageState -State Disabled -ErrorAction SilentlyContinue | Out-Null } catch {}
    # memory manager: clear the pagefile at shutdown off (keep), large system cache off
    Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' 'LargeSystemCache' 0
    # pin cmd + PowerShell (and VS dev prompts if VS is already installed) to the taskbar
    Set-TaskbarShells
    & bcdedit.exe /set bootmenupolicy legacy 2>&1 | Out-Null
    & bcdedit.exe /timeout 10 2>&1 | Out-Null
}

function Do-QuickAccess {
    Log '=== Remove Quick Access + recent history ===' 'DeepSkyBlue'
    $adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $exp = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer'
    Reg $adv 'LaunchTo' 1
    Reg $exp 'ShowRecent' 0
    Reg $exp 'ShowFrequent' 0
    Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'HubMode' 1
    Reg $adv 'Start_TrackDocs' 0
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoRecentDocsHistory' 1
    Reg $adv 'HideFileExt' 0    # show file name extensions
    Reg $adv 'Hidden' 1         # show hidden files/folders
    Remove-Item "$env:APPDATA\Microsoft\Windows\Recent\*" -Recurse -Force -ErrorAction SilentlyContinue
    Log '  Quick Access removed, opens to This PC, recent cleared, extensions + hidden items shown'
}

function Do-Cleanup {
    Log '=== Remove upgrade leftovers + clean component store ===' 'DeepSkyBlue'
    Remove-Item 'C:\Windows\SoftwareDistribution\Download\*' -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($d in 'C:\$WINDOWS.~BT','C:\$WINDOWS.~WS','C:\$GetCurrent') {
        if (Test-Path -LiteralPath $d) { & cmd.exe /c "rd /s /q `"$d`"" 2>&1 | Out-Null }
    }
    if (Test-Path C:\Windows.old) {
        Log '  Windows.old present - run Disk Cleanup (Previous Installations) to remove it.' 'Khaki'
    }
    Log '  running DISM component cleanup (can take a while)...'
    & dism.exe /Online /Cleanup-Image /StartComponentCleanup /NoRestart 2>&1 | Select-Object -Last 1 | ForEach-Object { Log "  $_" }
}

function Do-NoUpdate {
    Log '=== Stop Windows Update (hard block, lab) ===' 'DeepSkyBlue'
    # dead WSUS redirect - client can't reach any update server
    $wu = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'; $au = "$wu\AU"
    Reg $wu 'WUServer' 'http://127.0.0.1:8530' 'String'
    Reg $wu 'WUStatusServer' 'http://127.0.0.1:8530' 'String'
    Reg $wu 'DoNotConnectToWindowsUpdateInternetLocations' 1
    Reg $wu 'DisableWindowsUpdateAccess' 1
    Reg $au 'UseWUServer' 1
    Reg $au 'NoAutoUpdate' 1
    Reg $au 'AUOptions' 1
    # pause feature + quality updates until 2077
    $ux = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); $end = '2077-01-01T00:00:00Z'
    foreach ($n in 'PauseFeatureUpdatesStartTime','PauseQualityUpdatesStartTime','PauseUpdatesStartTime') { Reg $ux $n $now 'String' }
    foreach ($n in 'PauseFeatureUpdatesEndTime','PauseQualityUpdatesEndTime','PauseUpdatesExpiryTime') { Reg $ux $n $end 'String' }
    Reg $ux 'FlightSettingsMaxPauseDays' 3650
    # lock services + tasks, wipe staged downloads
    foreach ($s in 'wuauserv','UsoSvc','WaaSMedicSvc','uhssvc','BITS','DoSvc') {
        Stop-Service $s -Force -ErrorAction SilentlyContinue -WarningAction SilentlyContinue
        $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$s"
        if (Test-Path $k) { try { Set-ItemProperty $k Start 4 -ErrorAction Stop } catch { & sc.exe config $s start= disabled | Out-Null } }
    }
    foreach ($tp in '\Microsoft\Windows\UpdateOrchestrator\','\Microsoft\Windows\WindowsUpdate\','\Microsoft\Windows\InstallService\','\Microsoft\Windows\WaaSMedic\') {
        Get-ScheduledTask -TaskPath $tp -ErrorAction SilentlyContinue | Disable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null
    }
    Remove-Item 'C:\Windows\SoftwareDistribution\Download\*' -Recurse -Force -ErrorAction SilentlyContinue
    Log '  dead update server, paused to 2077, services+tasks off, staged downloads wiped'
}

function Do-Copilot {
    Log '=== Remove Copilot + Recall + Windows AI ===' 'DeepSkyBlue'
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1
    Reg 'HKCU:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1
    Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowCopilotButton' 0
    # Edge sidebar / Copilot button
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'HubsSidebarEnabled' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StandaloneHubsSidebarEnabled' 0
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'DiscoverPageContextMenuEnabled' 0
    # Windows AI: hide the AI settings page, Recall, Notepad AI
    Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'SettingsPageVisibility' 'hide:aicomponents' 'String'
    Reg 'HKLM:\SOFTWARE\Policies\WindowsNotepad' 'DisableAIFeatures' 1
    Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1
    try {
        if (Get-WindowsOptionalFeature -Online -FeatureName Recall -ErrorAction SilentlyContinue) {
            Disable-WindowsOptionalFeature -Online -FeatureName Recall -NoRestart -ErrorAction SilentlyContinue | Out-Null
            Log '  Recall optional feature disabled'
        }
    } catch {}
    if (Get-Service -Name WSAIFabricSvc -ErrorAction SilentlyContinue) { try { Set-Service WSAIFabricSvc -StartupType Disabled -ErrorAction SilentlyContinue } catch {} }
    # remove the Copilot / CoreAI app(s) if present
    foreach ($n in 'Microsoft.Copilot','Microsoft.Windows.Ai.Copilot.Provider','Microsoft.Windows.Copilot','MicrosoftWindows.Client.CoPilot','MicrosoftWindows.Client.CoreAI','Microsoft.AIFabric*') {
        foreach ($p in @(Get-AppxPackage -Name $n -AllUsers)) {
            try { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop; Log "  removed $($p.Name)" }
            catch { foreach ($q in @(Get-AppxPackage -Name $n)) { try { Remove-AppxPackage -Package $q.PackageFullName -ErrorAction Stop; Log "  removed (user) $($q.Name)" } catch {} } }
        }
        Get-AppxProvisionedPackage -Online | Where-Object DisplayName -eq $n | ForEach-Object { Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction SilentlyContinue | Out-Null }
    }
    Log '  Copilot + Recall + Windows AI disabled by policy; AI apps removed'
}

function Do-App-VS {
    Log '=== Install Visual Studio Community 2022 (Desktop C++ / cl.exe) ===' 'DeepSkyBlue'
    $msvc = 'C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Tools\MSVC'
    if ((Test-Path $msvc) -and (@(Get-ChildItem $msvc -Directory -EA SilentlyContinue).Count -gt 0)) {
        Log '  already installed - skipping download; pinning the x64/x86 dev prompts' 'LightGreen'
        Set-TaskbarShells
        return
    }
    WT-Init
    $boot = Join-Path $env:TEMP 'vs_community.exe'
    Log '  downloading the Visual Studio bootstrapper...'
    try { WT-Dl 'https://aka.ms/vs/17/release/vs_community.exe' $boot }
    catch { Log "  download failed: $($_.Exception.Message)" 'Orange'; return }
    Log '  installing - this pulls several GB and can take 20-60 min.' 'Yellow'
    Log '  the window stays responsive; "Visual Studio Installer" shows progress.' 'Gray'
    [System.Windows.Forms.Application]::DoEvents()
    # NativeDesktop workload = IDE + MSVC; VC.Tools.x86.x64 ships ALL four cross-compilers
    # (Hostx64\x64, Hostx64\x86, Hostx86\x64, Hostx86\x86) + Windows SDK + MSBuild + nmake
    $vsArgs = @(
        '--quiet','--wait','--norestart','--nocache',
        '--add','Microsoft.VisualStudio.Workload.NativeDesktop','--includeRecommended',
        '--add','Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
        '--add','Microsoft.VisualStudio.Component.VC.CMake.Project'
    )
    try {
        $p = Start-Process $boot -ArgumentList $vsArgs -Wait -PassThru -ErrorAction Stop
        if ($p.ExitCode -in 0,3010) { Log '  Visual Studio Community installed (cl.exe + x64/x86 cross-compilers)' 'LightGreen' }
        elseif ($p.ExitCode -in 1602,1618) { Log '  install cancelled or another install was running' 'Orange' }
        else { Log "  VS installer exit code $($p.ExitCode) - open 'Visual Studio Installer' to check" 'Orange' }
    } catch { Log "  install error: $($_.Exception.Message)" 'Orange' }
    Remove-Item $boot -Force -ErrorAction SilentlyContinue
    Log '  build from a "Developer Command Prompt for VS 2022" (has cl.exe on PATH)' 'Gray'
    # now that the VS dev prompts exist, (re)pin shells incl. x64/x86 Native Tools prompts
    Set-TaskbarShells
}

function Do-Sysinternals {
    Log '=== Install Sysinternals Suite ===' 'DeepSkyBlue'
    $desktop = [Environment]::GetFolderPath('Desktop')
    $dest = Join-Path $desktop 'Sysinternals'
    $zip  = Join-Path $env:TEMP 'SysinternalsSuite.zip'
    $have = (Test-Path $dest) -and (@(Get-ChildItem $dest -Filter *.exe -ErrorAction SilentlyContinue).Count -gt 50)
    if ($have) {
        Log '  already extracted on Desktop, skipping download'
    } else {
        Log '  downloading ~360 MB from Microsoft - the window may be busy 1-2 min...' 'Yellow'
        [System.Windows.Forms.Application]::DoEvents()
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        try { Invoke-WebRequest 'https://download.sysinternals.com/files/SysinternalsSuite.zip' -OutFile $zip -UseBasicParsing -ErrorAction Stop }
        catch { Log "  download failed: $($_.Exception.Message)" 'Orange'; return }
        if (Test-Path $dest) { Remove-Item $dest -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory $dest -Force | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $dest)
        Remove-Item $zip -Force -ErrorAction SilentlyContinue
    }
    $exes = @(Get-ChildItem $dest -Filter *.exe -ErrorAction SilentlyContinue)
    Log "  $($exes.Count) tools in $dest"
    # accept EULA for every tool (no first-run popup)
    $base = 'HKCU:\Software\Sysinternals'; New-Item $base -Force | Out-Null; Set-ItemProperty $base 'EulaAccepted' 1 -Type DWord
    foreach ($e in $exes) { $k = Join-Path $base $e.BaseName; New-Item $k -Force | Out-Null; Set-ItemProperty $k 'EulaAccepted' 1 -Type DWord }
    foreach ($f in 'Process Explorer','Process Monitor','Autoruns','TCPView','Handle','PsExec','PsExec64','ProcDump','Sysmon','VMMap','RAMMap','ZoomIt') {
        $k = Join-Path $base $f; New-Item $k -Force | Out-Null; Set-ItemProperty $k 'EulaAccepted' 1 -Type DWord
    }
    # add to machine PATH
    $p = [Environment]::GetEnvironmentVariable('Path','Machine')
    if ($p -notlike "*$dest*") { [Environment]::SetEnvironmentVariable('Path', "$p;$dest", 'Machine') }
    # desktop shortcut to Process Explorer
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut((Join-Path $desktop 'Process Explorer.lnk')); $sc.TargetPath = "$dest\procexp64.exe"; $sc.Save()
    # remove 3D Objects from This PC
    foreach ($view in 'SOFTWARE','SOFTWARE\Wow6432Node') {
        Remove-Item "HKLM:\$view\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace\{0DB7E03F-FC29-4DC6-9020-FF41B59E513A}" -Recurse -Force -ErrorAction SilentlyContinue
    }
    # pin Sysinternals folder under This PC (via reg.exe for REG_EXPAND_SZ + large DWORD)
    $g = '{53B1D2DD-5A6E-4F1B-9A77-5359541E5151}'; $cr = "HKCU\Software\Classes\CLSID\$g"
    & reg.exe add $cr /ve /d 'Sysinternals' /f | Out-Null
    & reg.exe add $cr /v 'System.IsPinnedToNameSpaceTree' /t REG_DWORD /d 1 /f | Out-Null
    & reg.exe add $cr /v 'SortOrderIndex' /t REG_DWORD /d 102 /f | Out-Null
    & reg.exe add "$cr\DefaultIcon" /ve /d "$dest\procexp64.exe,0" /f | Out-Null
    & reg.exe add "$cr\InProcServer32" /ve /t REG_EXPAND_SZ /d '%systemroot%\system32\shell32.dll' /f | Out-Null
    & reg.exe add "$cr\Instance" /v CLSID /d '{0E5AAE11-A475-4c5b-AB00-C66DE400274E}' /f | Out-Null
    & reg.exe add "$cr\Instance\InitPropertyBag" /v Attributes /t REG_DWORD /d 17 /f | Out-Null
    & reg.exe add "$cr\Instance\InitPropertyBag" /v TargetFolderPath /t REG_EXPAND_SZ /d $dest /f | Out-Null
    & reg.exe add "$cr\ShellFolder" /v FolderValueFlags /t REG_DWORD /d 40 /f | Out-Null
    & reg.exe add "$cr\ShellFolder" /v Attributes /t REG_DWORD /d 4034920525 /f | Out-Null
    & reg.exe add "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace\$g" /ve /d 'Sysinternals' /f | Out-Null
    Log '  EULA accepted, added to PATH, shortcut made, 3D Objects removed, pinned under This PC'
}

# ---------- shared helpers for the per-app installers (top-level, worker-visible) ----------
$script:WT_UA = @{ 'User-Agent' = 'Mozilla/5.0 WinResearch' }
function WT-Init { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; try { Add-Type -AssemblyName System.IO.Compression.FileSystem } catch {} }
function WT-Tmp { $t = Join-Path $env:TEMP 'wt-tools'; New-Item -ItemType Directory $t -Force | Out-Null; $t }
function WT-ToolsDir { $d = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools'; New-Item -ItemType Directory $d -Force | Out-Null; $d }
function WT-Dl($url, $out) {
    $last = $null
    for ($i = 1; $i -le 3; $i++) {
        try { Invoke-WebRequest $url -OutFile $out -UseBasicParsing -Headers $script:WT_UA -TimeoutSec 90 -ErrorAction Stop; return }
        catch { $last = $_; if ($i -lt 3) { Log "  download attempt $i failed, retrying..." 'Gray'; Start-Sleep -Seconds (3 * $i) } }
    }
    throw $last
}
function WT-Unzip($zip, $dest) {
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory $dest -Force | Out-Null
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $dest)
}
function WT-GhUrl($repo, $pat) {
    $r = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing -Headers $script:WT_UA
    ($r.assets | Where-Object { $_.name -match $pat } | Select-Object -First 1).browser_download_url
}
function WT-HasFiles($d) { (Test-Path $d) -and (@(Get-ChildItem $d -Recurse -File -ErrorAction SilentlyContinue).Count -gt 0) }
# ensure Desktop\Tools is on PATH and pinned under This PC (idempotent)
function WT-PinTools {
    $tools = WT-ToolsDir
    $p = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if ($p -notlike "*$tools*") { [Environment]::SetEnvironmentVariable('Path', "$p;$tools", 'Machine') }
    $gt = '{53B1D2DD-5A6E-4F1B-9A77-5359541E5152}'; $crt = "HKCU\Software\Classes\CLSID\$gt"
    & reg.exe add $crt /ve /d 'Tools' /f | Out-Null
    & reg.exe add $crt /v 'System.IsPinnedToNameSpaceTree' /t REG_DWORD /d 1 /f | Out-Null
    & reg.exe add $crt /v 'SortOrderIndex' /t REG_DWORD /d 101 /f | Out-Null
    & reg.exe add "$crt\DefaultIcon" /ve /t REG_EXPAND_SZ /d '%SystemRoot%\system32\imageres.dll,-112' /f | Out-Null
    & reg.exe add "$crt\InProcServer32" /ve /t REG_EXPAND_SZ /d '%systemroot%\system32\shell32.dll' /f | Out-Null
    & reg.exe add "$crt\Instance" /v CLSID /d '{0E5AAE11-A475-4c5b-AB00-C66DE400274E}' /f | Out-Null
    & reg.exe add "$crt\Instance\InitPropertyBag" /v Attributes /t REG_DWORD /d 17 /f | Out-Null
    & reg.exe add "$crt\Instance\InitPropertyBag" /v TargetFolderPath /t REG_EXPAND_SZ /d $tools /f | Out-Null
    & reg.exe add "$crt\ShellFolder" /v FolderValueFlags /t REG_DWORD /d 40 /f | Out-Null
    & reg.exe add "$crt\ShellFolder" /v Attributes /t REG_DWORD /d 4034920525 /f | Out-Null
    & reg.exe add "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace\$gt" /ve /d 'Tools' /f | Out-Null
}
# generic installer for a GitHub portable zip -> Desktop\Tools\<name>
function Install-GhPortable($name, $repo, $pat) {
    Log "=== Install $name ===" 'DeepSkyBlue'; WT-Init
    $force = [bool]$script:ForceRun
    $dst = Join-Path (WT-ToolsDir) $name
    if ((WT-HasFiles $dst) -and -not $force) { Log "  ${name}: already present, skip" 'Gray'; return }
    try {
        Log '  resolving latest release...'
        $u = WT-GhUrl $repo $pat
        if (-not $u) { throw 'no matching asset' }
        $z = Join-Path (WT-Tmp) "$name.zip"; WT-Dl $u $z
        WT-Unzip $z $dst; WT-PinTools
        Log "  ${name}: OK -> Desktop\Tools\$name" 'LightGreen'
    } catch { Log "  ${name}: FAILED - $($_.Exception.Message)" 'Orange' }
}

function Do-App-7zip {
    Log '=== Install 7-Zip ===' 'DeepSkyBlue'; WT-Init
    $force = [bool]$script:ForceRun; $sevenZ = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
    if ((Test-Path $sevenZ) -and -not $force) { Log '  7-Zip: already installed, skip' 'Gray'; return }
    try {
        Log '  downloading installer...'
        $e = Join-Path (WT-Tmp) '7z.exe'; WT-Dl 'https://www.7-zip.org/a/7z2409-x64.exe' $e
        Start-Process $e -ArgumentList '/S' -Wait
        $7fm = Join-Path $env:ProgramFiles '7-Zip\7zFM.exe'
        if (Test-Path $7fm) { $wsh = New-Object -ComObject WScript.Shell; $s = $wsh.CreateShortcut((Join-Path (WT-ToolsDir) '7-Zip.lnk')); $s.TargetPath = $7fm; $s.Save() }
        Log '  7-Zip: OK' 'LightGreen'
    } catch { Log "  7-Zip: FAILED - $($_.Exception.Message)" 'Orange' }
}
# real python.org install (NOT the MS Store "python.exe" stub in WindowsApps, which only opens the Store)
function Find-RealPython {
    Get-ChildItem 'C:\Program Files\Python3*\python.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
}
# delete the App Execution Alias stubs (python.exe / python3.exe) so typing "python" never opens the Store
function Remove-PyStoreStub {
    foreach ($n in 'python.exe', 'python3.exe') {
        $stub = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\$n"
        if (Test-Path $stub) { Remove-Item $stub -Force -ErrorAction SilentlyContinue; Log "  removed MS Store alias stub: $n" 'Gray' }
    }
}
function Do-App-Python {
    Log '=== Install Python 3.12 (python.org, not MS Store) ===' 'DeepSkyBlue'; WT-Init
    $force = [bool]$script:ForceRun
    Remove-PyStoreStub
    $have = Find-RealPython
    if ($have -and -not $force) { Log "  Python: already installed ($($have.FullName)), skip" 'Gray'; return }
    try {
        $ProgressPreference = 'SilentlyContinue'
        $e = Join-Path $env:TEMP 'py312.exe'
        Log '  downloading python-3.12.10-amd64.exe from python.org...'
        WT-Dl 'https://www.python.org/ftp/python/3.12.10/python-3.12.10-amd64.exe' $e
        Log '  installing silently (all users, adds to PATH)...'
        $p = Start-Process $e -ArgumentList '/quiet InstallAllUsers=1 PrependPath=1 Include_test=0' -Wait -PassThru
        Remove-Item $e -Force -ErrorAction SilentlyContinue
        $py = Find-RealPython
        if (-not $py) { throw "installer exit code $($p.ExitCode), python.exe not found in Program Files" }
        $ver = (& $py.FullName --version 2>&1) -join ' '
        Log "  Python: OK - $ver -> $($py.FullName) (on PATH for new windows)" 'LightGreen'
    } catch { Log "  Python: FAILED - $($_.Exception.Message)" 'Orange' }
}
function Do-App-NPP {
    Log '=== Install Notepad++ ===' 'DeepSkyBlue'; WT-Init
    $force = [bool]$script:ForceRun; $dir = Join-Path (WT-ToolsDir) 'Notepad++'; $sevenZ = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
    if ((Test-Path (Join-Path $dir 'notepad++.exe')) -and -not $force) { Log '  Notepad++: already present, skip' 'Gray'; return }
    if (-not (Test-Path $sevenZ)) { Log '  Notepad++ needs 7-Zip - installing it first...' 'Khaki'; Do-App-7zip }
    try {
        Log '  downloading portable...'
        $u = WT-GhUrl 'notepad-plus-plus/notepad-plus-plus' 'portable\.7z$'
        if (-not $u) { throw 'no asset' }
        $a = Join-Path (WT-Tmp) 'npp.7z'; WT-Dl $u $a
        if (Test-Path $sevenZ) { & $sevenZ x $a "-o$dir" -y | Out-Null; WT-PinTools; Log '  Notepad++: OK' 'LightGreen' }
        else { Log '  Notepad++: skipped (7-Zip missing, cannot extract .7z)' 'Orange' }
    } catch { Log "  Notepad++: FAILED - $($_.Exception.Message)" 'Orange' }
}
function Do-App-Sublime {
    Log '=== Install Sublime Text ===' 'DeepSkyBlue'; WT-Init
    $force = [bool]$script:ForceRun; $dir = Join-Path (WT-ToolsDir) 'SublimeText'
    if ((Test-Path (Join-Path $dir 'sublime_text.exe')) -and -not $force) { Log '  Sublime Text: already present, skip' 'Gray'; return }
    try {
        Log '  downloading portable...'
        $z = Join-Path (WT-Tmp) 'sublime.zip'; WT-Dl 'https://download.sublimetext.com/sublime_text_build_4192_x64.zip' $z
        WT-Unzip $z $dir; WT-PinTools
        Log '  Sublime Text: OK' 'LightGreen'
    } catch { Log "  Sublime Text: FAILED - $($_.Exception.Message)" 'Orange' }
}
function Do-App-HxD {
    Log '=== Install HxD ===' 'DeepSkyBlue'; WT-Init
    $force = [bool]$script:ForceRun; $dir = Join-Path (WT-ToolsDir) 'HxD'
    if ((Test-Path (Join-Path $dir 'HxD.exe')) -and -not $force) { Log '  HxD: already present, skip' 'Gray'; return }
    try {
        Log '  downloading...'
        $tmp = WT-Tmp; $z = Join-Path $tmp 'hxd.zip'; $got = $false
        try { WT-Dl 'https://mh-nexus.de/downloads/HxDSetup.zip' $z; $got = $true }
        catch {
            Log '  mh-nexus.de is down - trying Internet Archive mirror...' 'Khaki'
            try {
                $wb = Invoke-RestMethod 'https://archive.org/wayback/available?url=mh-nexus.de/downloads/HxDSetup.zip' -UseBasicParsing -Headers $script:WT_UA
                $snap = $wb.archived_snapshots.closest.url
                if ($snap) { $snap = $snap -replace '/web/(\d+)/', '/web/${1}id_/'; WT-Dl $snap $z; $got = $true }
            } catch {}
        }
        if (-not $got) { throw 'mh-nexus.de and the Archive mirror both failed - try again later' }
        $hx = Join-Path $tmp 'hxd'; WT-Unzip $z $hx
        $exe = Get-ChildItem $hx -Filter 'HxDSetup.exe' -Recurse | Select-Object -First 1
        if ($exe) {
            Start-Process $exe.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/PORTABLE=1', "/DIR=$dir" -Wait
            WT-PinTools; Log '  HxD: OK' 'LightGreen'
        } else { throw 'HxDSetup.exe not found in zip' }
    } catch { Log "  HxD: FAILED - $($_.Exception.Message)" 'Orange' }
}
function Find-CFF {
    foreach ($b in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $b) { continue }
        $p = Join-Path $b 'NTCore\Explorer Suite\CFF Explorer.exe'
        if (Test-Path $p) { return $p }
    }
    return $null
}
function Do-App-CFF {
    Log '=== Install CFF Explorer ===' 'DeepSkyBlue'; WT-Init
    $force = [bool]$script:ForceRun
    $tools = WT-ToolsDir
    $cffDir = Join-Path $tools 'Explorer Suite'
    $cffExe = Join-Path $cffDir 'CFF Explorer.exe'
    if ((Test-Path $cffExe) -and -not $force) { Log '  CFF Explorer: already present in Tools, skip' 'Gray'; return }
    try {
        Log '  downloading Explorer Suite...'
        $e = Join-Path (WT-Tmp) 'es.exe'; WT-Dl 'https://ntcore.com/files/ExplorerSuite.exe' $e
        Log '  installing into Desktop\Tools...'
        # one quoted arg string so the space in "Explorer Suite" (or the profile path) survives
        Start-Process $e -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /DIR=`"$cffDir`"" -Wait
        if (-not (Test-Path $cffExe)) {
            # installer ignored /DIR - copy the Program Files install into Tools instead
            $src = Find-CFF
            if ($src) {
                Log '  /DIR ignored - copying Explorer Suite into Tools...' 'Gray'
                if (Test-Path $cffDir) { Remove-Item $cffDir -Recurse -Force -ErrorAction SilentlyContinue }
                Copy-Item (Split-Path $src -Parent) $cffDir -Recurse -Force
            }
        }
        if (-not (Test-Path $cffExe)) { throw 'CFF Explorer.exe not found in Tools after install' }
        $wsh = New-Object -ComObject WScript.Shell; $s = $wsh.CreateShortcut((Join-Path $tools 'CFF Explorer.lnk')); $s.TargetPath = $cffExe; $s.Save()
        WT-PinTools; Log "  CFF Explorer: OK -> Desktop\Tools\Explorer Suite" 'LightGreen'
    } catch { Log "  CFF Explorer: FAILED - $($_.Exception.Message)" 'Orange' }
}
function Do-App-DIE     { Install-GhPortable 'DIE' 'horsicq/DIE-engine' '^die_win64_[0-9].*\.zip$' }
function Do-App-PEbear  { Install-GhPortable 'PE-bear' 'hasherezade/pe-bear' '_x64_win_.*\.zip$' }
function Do-App-FLOSS   { Install-GhPortable 'FLOSS' 'mandiant/flare-floss' 'windows\.zip$' }
function Do-App-Exeinfo { Install-GhPortable 'ExeinfoPE' 'ExeinfoASL/ASL' 'exeinfope\.zip$' }

function Do-App-x64dbg {
    Log '=== Install x64dbg ===' 'DeepSkyBlue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'; Add-Type -AssemblyName System.IO.Compression.FileSystem
    $force = [bool]$script:ForceRun
    $tools = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools'
    $dst = Join-Path $tools 'x64dbg'
    $exe = Join-Path $dst 'release\x96dbg.exe'
    if ((Test-Path $exe) -and -not $force) { Log '  x64dbg: already present, skip' 'Gray'; return }
    $UA = @{ 'User-Agent' = 'Mozilla/5.0 WinResearch' }
    try {
        New-Item -ItemType Directory $tools -Force | Out-Null
        $r = Invoke-RestMethod 'https://api.github.com/repos/x64dbg/x64dbg/releases/latest' -UseBasicParsing -Headers $UA
        $u = ($r.assets | Where-Object { $_.name -match '^snapshot_.*\.zip$' } | Select-Object -First 1).browser_download_url
        if (-not $u) { throw 'no snapshot asset' }
        $tmp = Join-Path $env:TEMP 'wt-apps'; New-Item -ItemType Directory $tmp -Force | Out-Null
        $z = Join-Path $tmp 'x64dbg.zip'
        Invoke-WebRequest $u -OutFile $z -UseBasicParsing -Headers $UA -ErrorAction Stop
        if (Test-Path $dst) { Remove-Item $dst -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory $dst -Force | Out-Null
        [System.IO.Compression.ZipFile]::ExtractToDirectory($z, $dst)
        Remove-Item $z -Force -ErrorAction SilentlyContinue
        if (Test-Path $exe) {
            $wsh = New-Object -ComObject WScript.Shell
            $s1 = $wsh.CreateShortcut((Join-Path $tools 'x64dbg.lnk')); $s1.TargetPath = $exe; $s1.Save()
            # remove any stray Desktop shortcut from older builds
            Remove-Item (Join-Path ([Environment]::GetFolderPath('Desktop')) 'x64dbg.lnk') -Force -ErrorAction SilentlyContinue
        }
        if (Get-Command WT-PinTools -ErrorAction SilentlyContinue) { WT-PinTools }
        Log '  x64dbg: OK -> Desktop\Tools\x64dbg' 'LightGreen'
    } catch { Log "  x64dbg: FAILED - $($_.Exception.Message)" 'Orange' }
}

function Do-NoWatermark {
    Log '=== Hide activation watermark ===' 'DeepSkyBlue'
    Reg 'HKCU:\Control Panel\Desktop' 'PaintDesktopVersion' 0
    Log '  PaintDesktopVersion=0 set (sign out or restart Explorer to apply; keeps your wallpaper)'
    Log '  note: if the nag persists on this build, only activating Windows removes it for good' 'Gray'
}

function Do-DarkTheme {
    Log '=== Dark theme ===' 'DeepSkyBlue'
    $pz = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    Reg $pz 'AppsUseLightTheme' 0
    Reg $pz 'SystemUsesLightTheme' 0
    Reg $pz 'EnableTransparency' 0
    Log '  dark mode set for apps + system (taskbar updates after Explorer refresh / sign-out)'
}

# ---------- "already done?" checks + run state ----------
$StateFile = Join-Path $Root 'state.json'
function Get-State { if (Test-Path $StateFile) { try { return (Get-Content $StateFile -Raw | ConvertFrom-Json) } catch {} } return (New-Object psobject) }
function Save-State($key) {
    $st = Get-State
    $st | Add-Member -NotePropertyName $key -NotePropertyValue (Get-Date -Format 'yyyy-MM-dd HH:mm') -Force
    $st | ConvertTo-Json | Set-Content $StateFile
}
# live heuristics: return $true if the module already looks applied on this system
$Applied = @{
    bloat    = { @(Get-AppxPackage -Name 'Microsoft.XboxGamingOverlay','Microsoft.BingWeather','Microsoft.YourPhone','Microsoft.SkypeApp').Count -eq 0 }
    debloat  = { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\DiagTrack' -EA SilentlyContinue).Start -eq 4 -and
                 (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' -EA SilentlyContinue).AllowCortana -eq 0 }
    atlas    = { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' -EA SilentlyContinue).Win32PrioritySeparation -eq 38 }
    quick    = { (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer' -EA SilentlyContinue).ShowRecent -eq 0 -and
                 (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -EA SilentlyContinue).LaunchTo -eq 1 -and
                 (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -EA SilentlyContinue).HideFileExt -eq 0 }
    onedrive = { (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive' -EA SilentlyContinue).DisableFileSyncNGSC -eq 1 -and
                 -not (Test-Path "$env:USERPROFILE\OneDrive") -and -not (Test-Path "$env:LOCALAPPDATA\Microsoft\OneDrive") }
    cleanup  = { -not (Test-Path 'C:\Windows.old') -and -not (Test-Path 'C:\$WINDOWS.~BT') }
    noupdate = { (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -EA SilentlyContinue).NoAutoUpdate -eq 1 -and
                 (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\wuauserv' -EA SilentlyContinue).Start -eq 4 }
    dark     = { (Get-ItemProperty 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize' -EA SilentlyContinue).AppsUseLightTheme -eq 0 }
    copilot  = { (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' -EA SilentlyContinue).TurnOffWindowsCopilot -eq 1 }
    nowm     = { (Get-ItemProperty 'HKCU:\Control Panel\Desktop' -EA SilentlyContinue).PaintDesktopVersion -eq 0 }
    app_7zip    = { Test-Path (Join-Path $env:ProgramFiles '7-Zip\7z.exe') }
    app_python  = { [bool](Find-RealPython) }   # ignores the MS Store stub on purpose
    app_npp     = { Test-Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\Notepad++\notepad++.exe') }
    app_sublime = { Test-Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\SublimeText\sublime_text.exe') }
    app_hxd     = { Test-Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\HxD\HxD.exe') }
    app_die     = { $d = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\DIE'; (Test-Path $d) -and (@(Get-ChildItem $d -Recurse -File -EA SilentlyContinue).Count -gt 0) }
    app_exeinfo = { $d = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\ExeinfoPE'; (Test-Path $d) -and (@(Get-ChildItem $d -Recurse -File -EA SilentlyContinue).Count -gt 0) }
    app_pebear  = { $d = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\PE-bear'; (Test-Path $d) -and (@(Get-ChildItem $d -Recurse -File -EA SilentlyContinue).Count -gt 0) }
    app_floss   = { $d = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\FLOSS'; (Test-Path $d) -and (@(Get-ChildItem $d -Recurse -File -EA SilentlyContinue).Count -gt 0) }
    app_cff     = { Test-Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\Explorer Suite\CFF Explorer.exe') }
    app_x64dbg  = { Test-Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Tools\x64dbg\release\x96dbg.exe') }
    app_vs      = { $d = 'C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Tools\MSVC'; (Test-Path $d) -and (@(Get-ChildItem $d -Directory -EA SilentlyContinue).Count -gt 0) }
    app_sysint  = { $d = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Sysinternals'; (Test-Path $d) -and (@(Get-ChildItem $d -Filter *.exe -EA SilentlyContinue).Count -gt 50) }
}
function Test-Applied($key) {
    $st = Get-State
    $recorded = [bool]($st.PSObject.Properties.Name -contains $key)
    $live = $false; if ($Applied.ContainsKey($key)) { try { $live = [bool](& $Applied[$key]) } catch {} }
    # apps: trust ONLY the live file check - a failed install must never read as installed
    if ($key -like 'app_*') { return @{ Done = $live; When = 'installed' } }
    $when = 'detected on system'
    if ($recorded) { $when = $st.$key }
    return @{ Done = ($recorded -or $live); When = $when }
}

# ---------- Defender (visible, policy-based) ----------
function Wait-Ms($ms) { $end = (Get-Date).AddMilliseconds($ms); while ((Get-Date) -lt $end) { Start-Sleep -Milliseconds 150; [System.Windows.Forms.Application]::DoEvents() } }
function Defender-Status {
    try { $s = Get-MpComputerStatus -ErrorAction Stop
        if ($s.RealTimeProtectionEnabled) {
            Log "DEFENDER: real-time protection is ON" 'LightGreen'
        } else {
            Log "DEFENDER: real-time protection is OFF (engine idle)" 'Orange'
        }
        $tp = if ($s.IsTamperProtected) { 'ON (blocks changes - turn off to toggle)' } else { 'off' }
        $pol = (Get-ItemProperty "$PolDef\Real-Time Protection" -ErrorAction SilentlyContinue).DisableRealtimeMonitoring
        Log "  tamper-protection=$tp   policy DisableRealtimeMonitoring=$pol" 'Gray'
        Log "  (line above = LIVE engine now; the policy value takes full effect after a reboot)" 'Gray'
    } catch { Log 'DEFENDER: engine not responding (may already be off).' 'Khaki' }
}
function Defender-Set([bool]$off) {
    if ($off) {
        try { if ((Get-MpComputerStatus -ErrorAction Stop).IsTamperProtected) {
            Log 'Tamper Protection is ON - turn it off first:' 'Orange'
            Log '  Windows Security > Virus & threat protection > Manage settings > Tamper Protection = Off' 'Orange'
            Start-Process 'windowsdefender://threatsettings'; return
        } } catch {}
        Log '=== Defender OFF ===' 'DeepSkyBlue'
        try { Set-MpPreference -DisableRealtimeMonitoring $true -DisableBehaviorMonitoring $true -DisableIOAVProtection $true `
                -DisableScriptScanning $true -DisableBlockAtFirstSeen $true -DisableArchiveScanning $true `
                -DisableIntrusionPreventionSystem $true -MAPSReporting 0 -SubmitSamplesConsent 2 -ErrorAction Stop
            Log '  real-time, cloud, behaviour and script scanning turned off' } catch { Log "  $($_.Exception.Message)" 'Khaki' }
        Reg $PolDef 'DisableAntiSpyware' 1
        Reg "$PolDef\Real-Time Protection" 'DisableRealtimeMonitoring' 1
        Log '  tray icon and notifications left ON so state stays visible' 'Gray'
        Log '  NOTE: Windows Security will show red "no AV / vulnerable" - that is the goal here.' 'Gray'
        Log '  >> Full effect after a REBOOT. Checking live engine in a few seconds... <<' 'Yellow'
        Wait-Ms 6000
    } else {
        Log '=== Defender ON ===' 'DeepSkyBlue'
        Remove-Item $PolDef -Recurse -Force -ErrorAction SilentlyContinue
        New-Item $PolDef -Force | Out-Null
        try { Set-MpPreference -DisableRealtimeMonitoring $false -DisableBehaviorMonitoring $false -DisableIOAVProtection $false `
                -DisableScriptScanning $false -DisableBlockAtFirstSeen $false -DisableArchiveScanning $false `
                -DisableIntrusionPreventionSystem $false -MAPSReporting 2 -SubmitSamplesConsent 1 -ErrorAction Stop
            Log '  protection restored' } catch { Log "  $($_.Exception.Message)" 'Khaki' }
        Log '  >> Re-enabling engine, checking in a few seconds (reboot for full effect)... <<' 'Yellow'
        Wait-Ms 6000
    }
    Defender-Status
}

# ---------- GUI ----------
$modules = @(
    @{ Key='bloat';   Text='Remove bloat apps + all Start pins (Xbox, Teams, LinkedIn...)'; Fn={ Do-RemoveBloat } }
    @{ Key='debloat'; Text='Debloat: telemetry, app permissions OFF, services + tasks'; Fn={ Do-Debloat } }
    @{ Key='atlas';   Text='Tweaks: performance, privacy, Win11 shell, power, boot menu'; Fn={ Do-Atlas } }
    @{ Key='quick';   Text='Remove Quick Access, show file extensions + hidden items'; Fn={ Do-QuickAccess } }
    @{ Key='onedrive';Text='Remove OneDrive'; Fn={ Do-OneDrive } }
    @{ Key='cleanup'; Text='Remove upgrade leftovers + clean component store'; Fn={ Do-Cleanup } }
    @{ Key='noupdate';Text='Stop Windows Update (no auto-updates on this lab VM)'; Fn={ Do-NoUpdate } }
    @{ Key='dark';    Text='Dark theme (apps + system)'; Fn={ Do-DarkTheme } }
    @{ Key='copilot'; Text='Remove Copilot + Recall + Windows AI'; Fn={ Do-Copilot } }
    @{ Key='nowm';    Text="Hide 'Activate Windows' watermark"; Fn={ Do-NoWatermark } }
)

# Apps: every analysis tool as its own opt-in checkbox; all run through the background worker
$apps = @(
    @{ Key='app_7zip';    Text='7-Zip  -  archiver'; Fn={ Do-App-7zip } }
    @{ Key='app_python';  Text='Python 3  -  interpreter + PATH'; Fn={ Do-App-Python } }
    @{ Key='app_npp';     Text='Notepad++  -  text editor'; Fn={ Do-App-NPP } }
    @{ Key='app_sublime'; Text='Sublime Text  -  code editor'; Fn={ Do-App-Sublime } }
    @{ Key='app_hxd';     Text='HxD  -  hex editor'; Fn={ Do-App-HxD } }
    @{ Key='app_die';     Text='Detect It Easy  -  packer / format ID'; Fn={ Do-App-DIE } }
    @{ Key='app_exeinfo'; Text='Exeinfo PE  -  PE identifier'; Fn={ Do-App-Exeinfo } }
    @{ Key='app_pebear';  Text='PE-bear  -  PE structure viewer'; Fn={ Do-App-PEbear } }
    @{ Key='app_floss';   Text='FLOSS  -  string deobfuscator'; Fn={ Do-App-FLOSS } }
    @{ Key='app_cff';     Text='CFF Explorer  -  PE editor'; Fn={ Do-App-CFF } }
    @{ Key='app_x64dbg';  Text='x64dbg  -  x64/x86 debugger'; Fn={ Do-App-x64dbg } }
    @{ Key='app_vs';      Text='Visual Studio Community  -  C++ / cl.exe (x64+x86, ~GBs)'; Fn={ Do-App-VS } }
    @{ Key='app_sysint';  Text='Sysinternals Suite  -  pinned to This PC (~360 MB)'; Fn={ Do-Sysinternals } }
)

# Real OS label. Win 11 still says "Windows 10" in ProductName (MS quirk) -> use the build number.
# Old Win 10 builds (<= 2004) have no DisplayVersion -> fall back to ReleaseId.
function Get-OSLabel {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $name = "$($cv.ProductName)"; $build = 0; [void][int]::TryParse("$($cv.CurrentBuild)", [ref]$build)
    if ($build -ge 22000) { $name = $name -replace 'Windows 10', 'Windows 11' }
    $ver = "$($cv.DisplayVersion)"; if (-not $ver) { $ver = "$($cv.ReleaseId)" }
    "$name $ver (build $build)".Trim()
}

# ---------- engine mode: driven by WinResearch.exe, no PowerShell window/GUI ----------
if ($script:EngineMode) {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
    $ErrorView = 'CategoryView'; $ProgressPreference = 'SilentlyContinue'
    function Emit-Status {
        foreach ($m in (@($modules) + @($apps))) {
            $c = Test-Applied $m.Key
            $d = 0; if ($c.Done) { $d = 1 }
            [Console]::Out.WriteLine("S|$($m.Key)|$d|$($c.When)")
        }
    }
    if ($Startup) {
        Log "WinResearch ready. OS: $(Get-OSLabel)" 'LightGreen'
        try { Set-Wallpaper } catch { Log "wallpaper skipped: $($_.Exception.Message)" 'Gray' }
        Emit-Status; Defender-Status
    }
    if ($Status) { Emit-Status }
    if ($Defender) {
        switch ($Defender.ToLower()) { 'off' { Defender-Set $true } 'on' { Defender-Set $false } default { Defender-Status } }
    }
    if ($Run) {
        $ran = 0
        foreach ($key in ($Run -split '[,; ]+' | Where-Object { $_ })) {
            $m = (@($modules) + @($apps)) | Where-Object { $_.Key -eq $key } | Select-Object -First 1
            if (-not $m) { Log "unknown item: $key" 'Khaki'; continue }
            try { & $m.Fn; if ($key -notlike 'app_*') { Save-State $key }; $ran++ }
            catch { Log "ERROR in ${key}: $($_.Exception.Message)" 'Orange' }
        }
        Log ''
        $tail = ''; if ($ran -gt 0) { $tail = 'Restart Windows to apply.' }
        Log "Finished: $ran item(s) processed. $tail" 'LightGreen'
        Emit-Status
    }
    exit 0
}

# ---- palette: monochrome brushed-steel on black (no coloured accent; contrast + weight do the work) ----
$C_BG    = [System.Drawing.Color]::FromArgb(10, 11, 13)     # near-black window
$C_PANE  = [System.Drawing.Color]::FromArgb(18, 20, 25)     # section panel
$C_PANE2 = [System.Drawing.Color]::FromArgb(24, 27, 33)     # raised surface (header / primary btn)
$C_LOG   = [System.Drawing.Color]::FromArgb(7, 8, 10)       # console inset
$C_TXT   = [System.Drawing.Color]::FromArgb(231, 235, 240)  # bright steel-white text
$C_MUT   = [System.Drawing.Color]::FromArgb(148, 156, 168)  # muted text (6.2:1 on the panes, WCAG AA)
$C_BORD  = [System.Drawing.Color]::FromArgb(36, 40, 48)     # hairline border
$C_ACC   = [System.Drawing.Color]::FromArgb(176, 186, 198)  # brushed-steel silver
$C_ACCH  = [System.Drawing.Color]::FromArgb(208, 215, 224)  # bright silver (hover)
$C_HOV   = [System.Drawing.Color]::FromArgb(32, 36, 43)     # primary btn hover
$C_GRN   = [System.Drawing.Color]::FromArgb(60, 107, 82)    # muted green
$C_RED   = [System.Drawing.Color]::FromArgb(143, 62, 54)    # muted red
$H_GRN   = [System.Drawing.Color]::FromArgb(76, 130, 101)
$H_RED   = [System.Drawing.Color]::FromArgb(170, 78, 69)
function New-Btn($text, $w, $back, $hover, $fore) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Height = 30; $b.Width = $w
    $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $back
    if ($fore) { $b.ForeColor = $fore } else { $b.ForeColor = 'White' }
    $b.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $b.Cursor = 'Hand'
    if ($hover) { $b.FlatAppearance.MouseOverBackColor = $hover; $b.FlatAppearance.MouseDownBackColor = $back }
    return $b
}
# graphite button with a steel outline - the real actions (Run / Install / Full setup)
function New-Primary($text, $w) {
    $b = New-Btn $text $w $C_PANE2 $C_HOV $C_TXT
    $b.FlatAppearance.BorderSize = 1; $b.FlatAppearance.BorderColor = $C_ACC
    return $b
}
# quiet bordered utility button
function New-Ghost($text, $w) {
    $b = New-Btn $text $w $C_PANE $C_PANE2 $C_MUT
    $b.FlatAppearance.BorderSize = 1; $b.FlatAppearance.BorderColor = $C_BORD
    return $b
}

if (-not $NoGui) {

$form = New-Object System.Windows.Forms.Form
$form.Text = 'WinResearch - research VM setup'
$form.ClientSize = New-Object System.Drawing.Size(890, 712)
$form.MinimumSize = New-Object System.Drawing.Size(760, 600)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $C_BG
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.ForeColor = $C_TXT
$form.AutoScroll = $true   # safety net on very short displays
try { $waH = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position).WorkingArea.Height
      if ($form.Height -gt $waH) { $form.Height = $waH } } catch {}

$fKick  = New-Object System.Drawing.Font('Segoe UI Semibold', 10.5)
$fSmall  = New-Object System.Drawing.Font('Segoe UI', 8.5)

# section heading: sentence case, UI font, no decorative stripe
function Add-Kicker($text, $x, $y) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $text; $lbl.Font = $fKick; $lbl.ForeColor = $C_ACC
    $lbl.Location = "$($x-10),$($y-2)"; $lbl.AutoSize = $true
    $form.Controls.Add($lbl)
}

# (1) HEADER BAND
$hdrBand = New-Object System.Windows.Forms.Panel
$hdrBand.Location = '0,0'; $hdrBand.Size = '890,48'; $hdrBand.BackColor = $C_PANE2; $hdrBand.Anchor = 'Top,Left,Right'
$form.Controls.Add($hdrBand)
$hdr = New-Object System.Windows.Forms.Label
$hdr.Text = 'WinResearch'; $hdr.Font = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)
$hdr.ForeColor = $C_TXT; $hdr.Location = '16,10'; $hdr.AutoSize = $true; $hdrBand.Controls.Add($hdr)
$tag = New-Object System.Windows.Forms.Label
$tag.Text = 'lab VM setup'; $tag.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$tag.ForeColor = $C_MUT; $tag.Location = '162,19'; $tag.AutoSize = $true; $hdrBand.Controls.Add($tag)
$pill = New-Object System.Windows.Forms.Label
$pill.Text = "ADMIN  -  $(Get-OSLabel)"; $pill.Location = '560,16'; $pill.Size = '312,16'
$pill.ForeColor = $C_MUT; $pill.Font = New-Object System.Drawing.Font('Segoe UI', 8.5); $pill.TextAlign = 'MiddleRight'; $pill.Anchor = 'Top,Right'
$hdrBand.Controls.Add($pill)
$rule = New-Object System.Windows.Forms.Panel
$rule.Location = '0,48'; $rule.Size = '890,1'; $rule.BackColor = $C_BORD; $rule.Anchor = 'Top,Left,Right'
$form.Controls.Add($rule)

# (2) SECTION KICKERS (two columns)
Add-Kicker 'System tweaks' 28 58
Add-Kicker 'Apps' 470 58
$appsNote = New-Object System.Windows.Forms.Label
$appsNote.Text = 'Installed to Desktop\Tools. Sysinternals gets its own folder.'; $appsNote.Location = '510,59'; $appsNote.Size = '362,16'
$appsNote.ForeColor = $C_MUT; $appsNote.Font = $fSmall; $form.Controls.Add($appsNote)

# (3) LEFT PANEL - system tweaks (default ON)
$panel = New-Object System.Windows.Forms.Panel
$panel.Location = '18,78'; $panel.Size = '424,250'; $panel.BackColor = $C_PANE
$form.Controls.Add($panel)
$checks = @{}
$py = 12
foreach ($m in $modules) {
    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Text = $m.Text; $cb.Location = "12,$py"; $cb.Size = '400,20'; $cb.Checked = $true
    $cb.ForeColor = $C_TXT; $cb.BackColor = $C_PANE
    $panel.Controls.Add($cb); $checks[$m.Key] = $cb; $py += 24
}

# (4) RIGHT PANEL - apps (opt-in, default OFF)
$appsPanel = New-Object System.Windows.Forms.Panel
$appsPanel.Location = '460,78'; $appsPanel.Size = '412,250'; $appsPanel.BackColor = $C_PANE
$form.Controls.Add($appsPanel)
$appChecks = @{}
$ay = 8
foreach ($a in $apps) {
    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Text = $a.Text; $cb.Location = "12,$ay"; $cb.Size = '388,17'; $cb.Checked = $false
    $cb.ForeColor = $C_TXT; $cb.BackColor = $C_PANE
    $appsPanel.Controls.Add($cb); $appChecks[$a.Key] = $cb; $ay += 18
}

# (5) ACTION ROW
$btnAll  = New-Ghost 'All' 46;        $btnAll.Location  = '18,338';  $form.Controls.Add($btnAll)
$btnAll.Add_Click({ foreach ($c in $checks.Values) { $c.Checked = $true } })
$btnNone = New-Ghost 'None' 50;       $btnNone.Location = '68,338';  $form.Controls.Add($btnNone)
$btnNone.Add_Click({ foreach ($c in $checks.Values) { $c.Checked = $false } })
$btnScan = New-Ghost 'Re-check status' 128; $btnScan.Location = '122,338'; $form.Controls.Add($btnScan)
$btnRun = New-Primary 'Run tweaks' 106; $btnRun.Location = '336,338'; $form.Controls.Add($btnRun)
$btnAppAll  = New-Ghost 'All' 46;  $btnAppAll.Location  = '460,338'; $form.Controls.Add($btnAppAll)
$btnAppAll.Add_Click({ foreach ($c in $appChecks.Values) { $c.Checked = $true } })
$btnAppNone = New-Ghost 'None' 50; $btnAppNone.Location = '510,338'; $form.Controls.Add($btnAppNone)
$btnAppNone.Add_Click({ foreach ($c in $appChecks.Values) { $c.Checked = $false } })
$btnApps = New-Primary 'Install apps' 128; $btnApps.Location = '744,338'; $form.Controls.Add($btnApps)

# (6) WINDOWS DEFENDER
Add-Kicker 'Windows Defender' 28 378
$defHint = New-Object System.Windows.Forms.Label
$defHint.Text = 'Turn Tamper Protection off first, then reboot to apply.'; $defHint.Location = '160,380'; $defHint.Size = '400,16'
$defHint.ForeColor = $C_MUT; $defHint.Font = $fSmall; $form.Controls.Add($defHint)
$defPanel = New-Object System.Windows.Forms.Panel
$defPanel.Location = '18,398'; $defPanel.Size = '854,46'; $defPanel.BackColor = $C_PANE
$form.Controls.Add($defPanel)
$bOff = New-Btn 'Defender OFF' 124 $C_RED $H_RED; $bOff.Location = '12,8'; $bOff.Add_Click({ Defender-Set $true })
$bOn  = New-Btn 'Defender ON' 116 $C_GRN $H_GRN; $bOn.Location = '144,8'; $bOn.Add_Click({ Defender-Set $false })
$bSt  = New-Ghost 'Status' 84; $bSt.Location = '268,8'; $bSt.Add_Click({ Defender-Status })
$bTp  = New-Ghost 'Open Tamper Protection' 182; $bTp.Location = '360,8'
$bTp.Add_Click({ Start-Process 'windowsdefender://threatsettings'; Log 'Opened Windows Security - set Tamper Protection = Off, then click Defender OFF.' 'Aqua' })
$defPanel.Controls.AddRange(@($bOff,$bOn,$bSt,$bTp))

# (7) ACTIVITY LOG
Add-Kicker 'Activity log' 28 456
$log = New-Object System.Windows.Forms.RichTextBox
$log.Location = '18,476'; $log.Size = '854,184'; $log.ReadOnly = $true; $log.BorderStyle = 'None'
$log.BackColor = $C_LOG; $log.ForeColor = [System.Drawing.Color]::FromArgb(206, 210, 216)
$log.Font = New-Object System.Drawing.Font('Consolas', 9.5); $log.WordWrap = $false; $log.DetectUrls = $false
$log.Anchor = 'Top,Bottom,Left,Right'
$form.Controls.Add($log); $script:LogBox = $log

# (8) BOTTOM BAR
$btnFull = New-Primary 'Full setup (all boxes)' 200; $btnFull.Location = '18,670'; $btnFull.Anchor = 'Bottom,Left'
$form.Controls.Add($btnFull)
$btnRestart = New-Btn 'Restart Windows' 160 $C_RED $H_RED; $btnRestart.Location = '712,670'; $btnRestart.Anchor = 'Bottom,Right'
$form.Controls.Add($btnRestart)

# Controls to lock while a background run is in progress
$script:BusyCtrls = @($btnRun, $btnApps, $btnAppAll, $btnAppNone, $btnFull, $btnScan, $btnAll, $btnNone, $btnRestart, $bOff, $bOn, $bSt, $bTp)
function Set-Busy($on) {
    foreach ($c in $script:BusyCtrls) { $c.Enabled = (-not $on) }
    foreach ($c in $checks.Values) { $c.Enabled = (-not $on) }
    foreach ($c in $appChecks.Values) { $c.Enabled = (-not $on) }
    if ($on) { $form.Text = 'WinResearch - WORKING, please wait...' } else { $form.Text = 'WinResearch - research VM setup' }
}

# Run the given module/app keys on a background runspace so the window never freezes.
function Start-Run($keys) {
    if ($script:WK) { Log 'A run is already in progress.' 'Khaki'; return }
    if (-not $keys -or @($keys).Count -eq 0) { Log 'Nothing selected.' 'Khaki'; return }

    Set-Busy $true
    $q = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue))
    $sync = [hashtable]::Synchronized(@{ Q = $q; Keys = $keys; Force = $false; Done = $false })
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'STA'; $rs.ThreadOptions = 'ReuseThread'; $rs.Open()
    $rs.SessionStateProxy.SetVariable('ScriptPath', $script:SelfPath)
    $rs.SessionStateProxy.SetVariable('Sync', $sync)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript({
        $ErrorActionPreference = 'Continue'; $ProgressPreference = 'SilentlyContinue'
        . $ScriptPath -NoGui                     # load functions only (no GUI)
        $script:LogQueue = $Sync.Q               # make Log stream back to the UI
        $script:ForceRun = $Sync.Force
        $ran = 0
        foreach ($key in $Sync.Keys) {
            $m = (@($modules) + @($apps)) | Where-Object { $_.Key -eq $key } | Select-Object -First 1
            if (-not $m) { continue }
            try { & $m.Fn; if ($key -notlike 'app_*') { Save-State $key }; $ran++ } catch { Log "ERROR in ${key}: $($_.Exception.Message)" 'Orange' }
        }
        Log ''
        $tail = ''; if ($ran -gt 0) { $tail = 'Restart Windows to apply.' }
        Log "Finished: $ran item(s) processed. $tail" 'LightGreen'
        $Sync.Done = $true
    })
    $async = $ps.BeginInvoke()
    $timer = New-Object System.Windows.Forms.Timer; $timer.Interval = 120
    $script:WK = @{ ps = $ps; rs = $rs; async = $async; sync = $sync; timer = $timer }
    $timer.Add_Tick({
        $w = $script:WK; if (-not $w) { return }
        while ($w.sync.Q.Count -gt 0) {
            $it = $w.sync.Q.Dequeue()
            $script:LogBox.SelectionStart = $script:LogBox.TextLength
            $script:LogBox.SelectionColor = [System.Drawing.Color]::FromName($it.C)
            $script:LogBox.AppendText("$($it.L)`r`n")
            $script:LogBox.ScrollToCaret()
        }
        if (($w.sync.Done -or $w.async.IsCompleted) -and $w.sync.Q.Count -eq 0) {
            $w.timer.Stop()
            try { $w.ps.EndInvoke($w.async) } catch { Log "worker error: $($_.Exception.Message)" 'Orange' }
            $w.ps.Dispose(); $w.rs.Dispose()
            $script:WK = $null
            Set-Busy $false
            Scan-Modules
        }
    })
    $timer.Start()
}
function Scan-Modules {
    Log '--- module status ---' 'DeepSkyBlue'
    foreach ($m in $modules) {
        $chk = Test-Applied $m.Key
        if ($chk.Done) { Log ("  {0,-12} ALREADY DONE ({1})" -f $m.Key, $chk.When) 'Khaki'; $checks[$m.Key].Checked = $false }
        else           { Log ("  {0,-12} not applied yet" -f $m.Key) 'Gainsboro'; $checks[$m.Key].Checked = $true }
    }
    foreach ($a in $apps) {
        $chk = Test-Applied $a.Key
        if ($chk.Done) { Log ("  {0,-12} INSTALLED" -f $a.Key) 'Khaki'; $appChecks[$a.Key].Checked = $false }
        else           { Log ("  {0,-12} not installed (opt-in)" -f $a.Key) 'Gray' }
    }
    Log "(done tweaks are unticked, apps are opt-in; Re-check status rescans the system)" 'Gray'
}
$btnRun.Add_Click({ $keys = @(); foreach ($m in $modules) { if ($checks[$m.Key].Checked) { $keys += $m.Key } }; Start-Run $keys })
$btnApps.Add_Click({ $keys = @(); foreach ($a in $apps) { if ($appChecks[$a.Key].Checked) { $keys += $a.Key } }; Start-Run $keys })
$btnScan.Add_Click({ Scan-Modules })
$btnFull.Add_Click({
    $msg = "Full setup will apply ALL system tweaks and install ALL apps (7-Zip, Python, Notepad++, Sublime, HxD, DIE, Exeinfo, PE-bear, FLOSS, CFF, x64dbg, Sysinternals ~360 MB).`n`nThis downloads several hundred MB. Continue?"
    if ([System.Windows.Forms.MessageBox]::Show($form, $msg, 'WinResearch - Full setup', 'YesNo', 'Warning') -ne 'Yes') { return }
    foreach ($c in $checks.Values) { $c.Checked = $true }
    foreach ($c in $appChecks.Values) { $c.Checked = $true }
    $keys = @(); foreach ($m in $modules) { $keys += $m.Key }; foreach ($a in $apps) { $keys += $a.Key }
    Start-Run $keys
})
$btnRestart.Add_Click({
    if ([System.Windows.Forms.MessageBox]::Show($form, 'Restart Windows now?','WinResearch','YesNo','Question') -eq 'Yes') {
        Log 'Restarting in 5 seconds...' 'Yellow'; & shutdown.exe /r /t 5 /c 'WinResearch restart'
    }
})

Log "WinResearch ready. OS: $(Get-OSLabel)" 'LightGreen'
Set-Wallpaper
Scan-Modules
Defender-Status
[void]$form.ShowDialog()

}   # end: if (-not $NoGui)
