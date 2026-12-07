param(
    [ValidateSet('control','workers6','cnf','cnf-workers6','cnf-opt','cnf-opt-workers6')][string]$Mode = 'control',
    [string]$LarpExe, [string]$GameExe, [string]$TitleData, [string]$Csv,
    [switch]$CheckOnly, [int]$PipelineTimeoutSec = 180, [int]$WorldTimeoutSec = 180
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
function Get-InputPath([string]$value, [string]$prompt) {
    if (!$value) { $value = Read-Host $prompt }
    return (Resolve-Path -LiteralPath ($value.Trim().Trim('"'))).ProviderPath
}
$larpExe = Get-InputPath $LarpExe 'Full path to your bin\larp.exe'
$title = Get-InputPath $GameExe 'Full path to your game_scarlett_master.exe'
$dataControl = Get-InputPath $TitleData 'Full path to your initialized 7952987A title data folder (contains saves and storage)'
$bin = Split-Path -Parent $larpExe
$srcSavesRoot = Join-Path $dataControl 'saves\0009000000000001\00000000-0000-0000-0000-00007952987a'
$RunId = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$logs = Join-Path $here 'logs'
$preset = Join-Path $here 'preset\settings.ini'
$iniFile = Join-Path $here 'options.ini'
$vigemDll = Join-Path $PSScriptRoot 'Nefarius.ViGEm.Client.dll'
$save1904 = Join-Path $here 'route\save'
if (!$Csv) { $Csv = Join-Path $here 'route\drive.csv' }
$Csv = (Resolve-Path -LiteralPath $Csv).ProviderPath
$isCnf = $Mode -like 'cnf*'
$isOpt = $Mode -like 'cnf-opt*'

# 1. Pre-flight safety checks
$existingLarp = Get-Process -Name 'larp' -ErrorAction SilentlyContinue
if ($existingLarp) {
    $pids = ($existingLarp | ForEach-Object { $_.Id }) -join ', '
    throw "Another larp process is already running (PID: $pids). Close it before starting a benchmark."
}
$existingTitle = Get-Process -Name 'game_scarlett_master' -ErrorAction SilentlyContinue
if ($existingTitle) {
    $pids = ($existingTitle | ForEach-Object { $_.Id }) -join ', '
    throw "game_scarlett_master is already running (PID: $pids). Close it before starting a benchmark."
}

foreach ($req in @($larpExe, $title, $iniFile, $Csv, $vigemDll, (Join-Path $save1904 'v1\0'), $preset, (Join-Path $dataControl 'storage'))) {
    if (-not (Test-Path -LiteralPath $req)) {
        throw "Required path missing: $req"
    }
}


if (-not (Test-Path -LiteralPath $title)) {
    throw "Title executable missing at $title"
}

$opt = @{ frame_rate = '60'; stream_budget = 'default' }
foreach ($line in Get-Content -LiteralPath $iniFile) {
    $t = ($line -replace '[;#].*$', '').Trim()
    if (-not $t) { continue }
    $k, $v = $t -split '=', 2 | ForEach-Object { $_.Trim().ToLowerInvariant() }
    if ($null -eq $v -or -not $opt.ContainsKey($k)) { throw "${iniFile}: not an option: $line" }
    $opt[$k] = $v
}
if ($opt['frame_rate'] -ne '30') {
    throw "Expected options.ini frame_rate = 30, got $($opt['frame_rate'])"
}

# Preload CSV rows before launching or starting the stopwatch
$csvRows = @(Import-Csv -LiteralPath $Csv)
if ($csvRows.Count -eq 0) {
    throw "Replay CSV is empty: $Csv"
}

foreach ($container in @('Player~333dc56ddffd8ea0','SettingsProfileSettings~0b4e25fca06268d0')) {
    if (!(Test-Path -LiteralPath (Join-Path $srcSavesRoot $container) -PathType Container)) {
        throw "Missing $container in $srcSavesRoot. Select the title data folder from an initialized LARP install."
    }
}
if ($CheckOnly) {
    Add-Type -Path $vigemDll
    $testClient = [Nefarius.ViGEm.Client.ViGEmClient]::new()
    $testClient.Dispose()
    Write-Host "Ready: $($csvRows.Count) reports, route save, player profile, game, LARP and ViGEmBus."
    return
}
# 2. Fresh isolated data directory per run
$runDataRoot = Join-Path $here "bench-runs\$Mode-$RunId\data"
$runTitleDir = Join-Path $runDataRoot '7952987A'
$dstSavesRoot = Join-Path $runTitleDir 'saves\0009000000000001\00000000-0000-0000-0000-00007952987a'

if (Test-Path -LiteralPath $runDataRoot) { throw "Run directory already exists: $runDataRoot" }
New-Item -ItemType Directory -Force -Path $runTitleDir, $dstSavesRoot, $logs | Out-Null
Copy-Item -LiteralPath $preset -Destination (Join-Path $runTitleDir 'settings.ini') -Force
Copy-Item -LiteralPath (Join-Path $dataControl 'storage') -Destination (Join-Path $runTitleDir 'storage') -Recurse -Force

foreach ($container in @('Player~333dc56ddffd8ea0', 'SettingsProfileSettings~0b4e25fca06268d0')) {
    $srcC = Join-Path $srcSavesRoot $container
    if (-not (Test-Path -LiteralPath $srcC)) {
        throw "Required save profile container missing: $srcC"
    }
    Copy-Item -LiteralPath $srcC -Destination (Join-Path $dstSavesRoot $container) -Recurse -Force
}

$dstManualSave = Join-Path $dstSavesRoot 'SARC0003~f3a9b3e1a0576ae3'
New-Item -ItemType Directory -Force -Path $dstManualSave | Out-Null
Copy-Item -LiteralPath (Join-Path $save1904 'v1') -Destination (Join-Path $dstManualSave 'v1') -Recurse -Force

# 4. DPI-aware screenshot helper
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
if (-not ([System.Management.Automation.PSTypeName]'LarpBench.Win32Dpi').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace LarpBench {
    public static class Win32Dpi {
        [DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();
    }
}
'@
}
[void][LarpBench.Win32Dpi]::SetProcessDPIAware()

function Save-PrimaryScreenshot([string]$Path) {
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
    try {
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        try {
            $gfx.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        } finally {
            $gfx.Dispose()
        }
        $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally {
        $bmp.Dispose()
    }
}

function Strip-Ansi([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace ([char]27 + '\[[0-9;]*[A-Za-z]'), '')
}

function Parse-LogTimestamp([string]$Line) {
    $clean = Strip-Ansi $Line
    if ($clean -match '^\s*(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\s') {
        return [DateTimeOffset]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
    }
    return $null
}

# 3. Connect single virtual Xbox 360 controller BEFORE launching LARP
Add-Type -Path $vigemDll
$client = [Nefarius.ViGEm.Client.ViGEmClient]::new()
$pad = $null
$proc = $null

$logPath = Join-Path $logs "bench-$Mode-$RunId.log"
$errLogPath = "$logPath.err"
$metaPath = Join-Path $logs "bench-$Mode-$RunId-meta.json"
$shotWorld = Join-Path $logs "bench-$Mode-$RunId-01-world-loaded.png"
$shotPreReplay = Join-Path $logs "bench-$Mode-$RunId-02-pre-replay.png"
$shotPostReplay = Join-Path $logs "bench-$Mode-$RunId-03-post-replay.png"

$pipelineReadyUtc = $null
$pressAUtc = $null
$worldReadyUtc = $null
$replayStartUtc = $null
$throttleUtc = $null
$throttleElapsedMs = $null
$replayEndUtc = $null
$replayDurationS = $null
$exitCode = $null
$cleanExit = $false
$padSlotLine = $null

try {
    $pad = $client.CreateXbox360Controller()
    $pad.AutoSubmitReport = $false
    $pad.Connect()
    Write-Host "Virtual Xbox 360 controller connected (UserIndex=$($pad.UserIndex))"
    Start-Sleep -Seconds 2

    # 5. Configure environment and launch bin\larp.exe
    Get-ChildItem env:LARP_* | ForEach-Object { Remove-Item "env:$($_.Name)" }
    $env:LARP_CACHE_DIR = Join-Path $here 'cache'
    $env:LARP_DATA_DIR = $runDataRoot
    $env:LARP_FRAME_RATE = $opt['frame_rate']
    $env:LARP_CARD_TIMES = '0'
    $env:LARP_STAGING_STATS = '0'
    $env:LARP_TRIM_STAGING = '0'
    $env:LARP_DLSS_PATH = Join-Path $bin 'dlss'
    $env:LARP_FSR_PATH = Join-Path $bin 'fsr'
    if ($Mode -in @('workers6', 'cnf-workers6', 'cnf-opt-workers6')) {
        $env:LARP_SUBRENDER_WORKERS = '6'
    }
    if ($isOpt) {
        $env:LARP_RETAIN_DRAWN_PIPELINES = '2048'
    }
    $env:RUST_LOG = 'warn,larp=info,larp_gpu::pipeline::make=info,larp_gpu::host=info,larp_gpu::dlss=info,larp_gpu::rt=info,larp_gpu::nvprofile=info,larp_hle::modules::gameinput::sdl=info,larp_hle::modules::dstorage::store=info'

    $args_ = @('run', "`"$title`"", '--execute', '--console', 'series-s')
    if ($opt['stream_budget'] -ne 'default') {
        $args_ += @('--stream-budget', $opt['stream_budget'])
    }
    $args_ += @('--', '-skipToIIS')

    Set-Location -LiteralPath (Split-Path -Parent $bin)
    Write-Host "Launching mode=$Mode run_id=$RunId data=$runDataRoot log=$logPath"
    $proc = Start-Process -FilePath $larpExe -ArgumentList $args_ -NoNewWindow -PassThru `
        -RedirectStandardOutput $logPath -RedirectStandardError $errLogPath
    $null = $proc.Handle

    # 6. Readiness Gate 1: dstorage, controller slot=0, and pipeline warmup complete
    $gate1Deadline = [DateTime]::UtcNow.AddSeconds($PipelineTimeoutSec)
    $dstorageOk = $false
    $padSlotOk = $false
    $pipelineReady = $false
    $occludedWarned = $false

    while ([DateTime]::UtcNow -lt $gate1Deadline) {
        if ($proc.HasExited) {
            throw "larp.exe exited prematurely during Gate 1 with exit code $($proc.ExitCode)"
        }
        if (Test-Path -LiteralPath $errLogPath) {
            $lines = @(Get-Content -LiteralPath $errLogPath -ErrorAction SilentlyContinue)
            foreach ($raw in $lines) {
                $line = Strip-Ansi $raw
                if (-not $occludedWarned -and $line -match '0x087a0001') {
                    $occludedWarned = $true
                    Write-Warning "Swap chain reported occluded present (0x087a0001); keep game window visible on desktop."
                }
                if ($line -match 'dstorage store:\s+cannot be opened') {
                    throw "dstorage cache lock error: $line"
                }
                if (-not $dstorageOk -and $line -match 'dstorage store:\s+read\b') {
                    $dstorageOk = $true
                }
                if ($line -match 'host pads:\s+connected:\s+(.+)') {
                    $padInfo = $Matches[1]
                    if ($isCnf) {
                        if ($padInfo -match 'Xbox 360 Controller\s+slot=\d+') {
                            $padSlotOk = $true
                            $padSlotLine = $line.Trim()
                        } else {
                            Write-Warning "Additional host pad connected in CNF merged mode: $line"
                        }
                    } else {
                        if ($padInfo -match 'slot=0\b') {
                            if ($padInfo -match 'Xbox 360 Controller\s+slot=0\b') {
                                $padSlotOk = $true
                                $padSlotLine = $line.Trim()
                            } else {
                                throw "Another controller occupied slot=0 instead of virtual Xbox 360 Controller: $line"
                            }
                        } elseif ($padInfo -match 'Xbox 360 Controller\s+slot=(\d+)') {
                            throw "Virtual Xbox 360 Controller bound to slot=$($Matches[1]) instead of slot=0: $line"
                        }
                    }
                }
                if ($line -match 'every queued one is made, the title gets its input') {
                    $pipelineReady = $true
                    $pipelineReadyUtc = [DateTime]::UtcNow.ToString('o')
                }
            }
            if ($pipelineReady) {
                if (-not $padSlotOk) {
                    throw "Pipeline ready marker appeared before virtual Xbox 360 Controller slot=0 confirmation."
                }
                break
            }
        }
        Start-Sleep -Seconds 1
    }
    if (-not $pipelineReady) {
        throw "Pipeline readiness marker did not appear within $PipelineTimeoutSec s"
    }
    Write-Host "Gate 1 passed ($padSlotLine). Waiting 1s before pressing A..."
    Start-Sleep -Seconds 1

    # Press virtual A (4096)
    $pressADt = [DateTimeOffset]::UtcNow
    $pressAUtc = $pressADt.ToString('o')
    $pad.SetButtonsFull([uint16]4096)
    $pad.SubmitReport()
    Start-Sleep -Milliseconds 250
    $pad.ResetReport()
    $pad.SubmitReport()
    Write-Host "Pressed virtual A at $pressAUtc"

    # 7. Readiness Gate 2: DLSS feature made + 2 consecutive settled world-draw frames (>=12 fps, >=2000 draws, 0 being made)
    $gate2Deadline = [DateTime]::UtcNow.AddSeconds($WorldTimeoutSec)
    $worldReady = $false
    while ([DateTime]::UtcNow -lt $gate2Deadline) {
        if ($proc.HasExited) {
            throw "larp.exe exited prematurely during Gate 2 with exit code $($proc.ExitCode)"
        }
        if (Test-Path -LiteralPath $errLogPath) {
            $lines = @(Get-Content -LiteralPath $errLogPath -ErrorAction SilentlyContinue)
            $dlssMadeAfterA = $false
            $consecWorldDraws = 0
            foreach ($raw in $lines) {
                $line = Strip-Ansi $raw
                $ts = Parse-LogTimestamp $line
                if ($null -eq $ts -or $ts -lt $pressADt) { continue }
                if ($line -match 'DLSS:\s+feature made\b') {
                    $dlssMadeAfterA = $true
                }
                if ($line -match 'larp_gpu::host:\s+([0-9.]+)\s+fps,.*?\b(\d+)\s+draws/frame.*?\(0 being made\)') {
                    $fps = [double]$Matches[1]
                    $draws = [int]$Matches[2]
                    if ($fps -ge 12.0 -and $draws -ge 2000) {
                        $consecWorldDraws++
                    } else {
                        $consecWorldDraws = 0
                    }
                }
            }
            if ($dlssMadeAfterA -and $consecWorldDraws -ge 2) {
                $worldReady = $true
                break
            }
        }
        Start-Sleep -Seconds 1
    }
    if (-not $worldReady) {
        throw "World readiness gate (DLSS feature made + 2 consecutive >=12 fps & >=2000 draws/frame with 0 being made) timed out after $WorldTimeoutSec s"
    }

    Start-Sleep -Seconds 4
    $worldReadyUtc = [DateTime]::UtcNow.ToString('o')
    Save-PrimaryScreenshot -Path $shotWorld
    Write-Host "Gate 2 passed at $worldReadyUtc. Captured $shotWorld"

    # 8. Seat-in-Truck Sequence
    $pad.SetAxisValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Axis]::LeftThumbX, [int16]24000)
    $pad.SetAxisValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Axis]::LeftThumbY, [int16]0)
    $pad.SubmitReport()
    Start-Sleep -Milliseconds 500
    $pad.ResetReport()
    $pad.SubmitReport()

    Start-Sleep -Milliseconds 1500

    $pad.SetButtonsFull([uint16]32768) # Y
    $pad.SubmitReport()
    Start-Sleep -Milliseconds 300
    $pad.ResetReport()
    $pad.SubmitReport()

    Start-Sleep -Milliseconds 6500
    Save-PrimaryScreenshot -Path $shotPreReplay
    Write-Host "Seat-in-truck sequence complete. Captured $shotPreReplay"

    # 9. Timed Controller Replay
    $replayStartDt = [DateTime]::UtcNow
    $replayStartUtc = $replayStartDt.ToString('o')
    $timer = [Diagnostics.Stopwatch]::StartNew()

    foreach ($row in $csvRows) {
        if ($proc.HasExited) { throw "Game exited during replay. Discard this pass." }
        $targetMs = [double]$row.elapsed_us / 1000.0
        while (($left = $targetMs - $timer.Elapsed.TotalMilliseconds) -gt 0) {
            if ($left -gt 2) {
                Start-Sleep -Milliseconds ([int][math]::Min(10, [math]::Floor($left - 1)))
            } else {
                [Threading.Thread]::Yield() | Out-Null
            }
        }
        $rt = [byte]$row.right_trigger
        if ($null -eq $throttleUtc -and $rt -ge 50) {
            $throttleUtc = [DateTime]::UtcNow.ToString('o')
            $throttleElapsedMs = [math]::Round($timer.Elapsed.TotalMilliseconds, 2)
        }
        $pad.SetButtonsFull([uint16]$row.buttons)
        $pad.SetSliderValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Slider]::LeftTrigger, [byte]$row.left_trigger)
        $pad.SetSliderValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Slider]::RightTrigger, $rt)
        $pad.SetAxisValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Axis]::LeftThumbX, [int16]$row.left_x)
        $pad.SetAxisValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Axis]::LeftThumbY, [int16]$row.left_y)
        $pad.SetAxisValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Axis]::RightThumbX, [int16]$row.right_x)
        $pad.SetAxisValue([Nefarius.ViGEm.Client.Targets.Xbox360.Xbox360Axis]::RightThumbY, [int16]$row.right_y)
        $pad.SubmitReport()
    }
    $pad.ResetReport()
    $pad.SubmitReport()
    $replayDurationS = [math]::Round($timer.Elapsed.TotalSeconds, 4)
    if ($proc.HasExited) { throw "Game exited before replay ended. Discard this pass." }
    $replayEndUtc = [DateTime]::UtcNow.ToString('o')

    Save-PrimaryScreenshot -Path $shotPostReplay
    Write-Host "Replay complete in $replayDurationS s (throttle at $throttleElapsedMs ms). Captured $shotPostReplay"

    # 10. Clean Shutdown
    Start-Sleep -Seconds 2
    if (-not $proc.HasExited) {
        $proc.Refresh()
        [void]$proc.CloseMainWindow()
        if ($proc.WaitForExit(20000)) {
            $cleanExit = $true
        } else {
            Write-Warning "Process did not exit cleanly within 20s of CloseMainWindow; terminating."
            $proc.Kill()
            [void]$proc.WaitForExit(5000)
            $cleanExit = $false
        }
    } else {
        $cleanExit = ($proc.ExitCode -eq 0)
    }
    $exitCode = $proc.ExitCode
} finally {
    if ($null -ne $proc -and -not $proc.HasExited) {
        try {
            $proc.Refresh()
            [void]$proc.CloseMainWindow()
            if (-not $proc.WaitForExit(10000)) {
                $proc.Kill()
                [void]$proc.WaitForExit(5000)
            }
        } catch {}
    }
    if ($null -ne $pad) {
        try {
            $pad.ResetReport()
            $pad.SubmitReport()
            $pad.Disconnect()
        } catch {}
    }
    $client.Dispose()

    if (Test-Path -LiteralPath $errLogPath) {
        Get-Content -LiteralPath $errLogPath | Add-Content -LiteralPath $logPath
        Remove-Item -LiteralPath $errLogPath -Force
    }
}

$meta = [ordered]@{
    mode = $Mode
    run_id = $RunId
    larp_exe = $larpExe
    retain_drawn_pipelines = if ($isOpt) { 2048 } else { 0 }
    csv = $Csv
    data_dir = $runDataRoot
    log_path = $logPath
    screenshots = [ordered]@{
        world_loaded = $shotWorld
        pre_replay = $shotPreReplay
        post_replay = $shotPostReplay
    }
    pad_slot_line = $padSlotLine
    pipeline_ready_utc = $pipelineReadyUtc
    press_a_utc = $pressAUtc
    world_ready_utc = $worldReadyUtc
    replay_start_utc = $replayStartUtc
    throttle_utc = $throttleUtc
    throttle_elapsed_ms = $throttleElapsedMs
    replay_end_utc = $replayEndUtc
    replay_duration_s = $replayDurationS
    exit_code = $exitCode
    clean_exit = $cleanExit
}
$meta | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $metaPath -Encoding UTF8
Write-Host "Metadata written: $metaPath"
Write-Host "Screenshots:"
Write-Host "  world_loaded: $shotWorld"
Write-Host "  pre_replay:   $shotPreReplay"
Write-Host "  post_replay:  $shotPostReplay"
Write-Host "Summary: mode=$Mode run_id=$RunId clean_exit=$cleanExit exit_code=$exitCode throttle_ms=$throttleElapsedMs replay_s=$replayDurationS"
