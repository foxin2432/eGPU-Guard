<#
    eGPU-Switch.ps1  -  a menu around the schedule: opt out, or change the settings.

    1  Skip tonight           pause once; expires by itself at midnight
    2  Cancel the skip        tonight runs as scheduled again
    3  Turn everything off    disables all scheduled tasks (asks for admin once)
    4  Turn everything on     re-enables them (asks for admin once)
    5  Show status
    7  Settings               edit times, nights and the GPU match, then re-register
    Q  Quit

    This script holds no rules of its own: behaviour lives in eGPU-Guard.ps1 (called here) and
    the values live in eGPU-Guard.config.psd1 (edited here via eGPU-Config.ps1). The pause state
    is read back from `-Action Status` rather than re-derived, so the "expires at midnight" rule
    exists in exactly one place, and the times shown come from the config file rather than a
    hard-coded string.
#>

$ErrorActionPreference = 'Stop'

$base = $PSScriptRoot
if (-not $base -and $PSCommandPath) { $base = Split-Path -Parent $PSCommandPath }
$guard = Join-Path $base 'eGPU-Guard.ps1'
$installer = Join-Path $base 'install-eGPU-Guard.ps1'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

if (-not (Test-Path -LiteralPath $guard)) {
    Write-Host "eGPU-Guard.ps1 not found next to this script ($base)" -ForegroundColor Red
    exit 1
}

# The settings file is the single source of truth for times, nights and the device match, so the
# menu reads it instead of hard-coding "23:58" into its own labels.
. (Join-Path $base 'eGPU-Config.ps1')
$configPath = Get-GuardConfigPath -Root $base

function Invoke-Guard {
    param([string]$Action)
    # Out-Host, not a bare call: a native command's stdout becomes part of THIS function's
    # output stream, so a caller that captures the return value ("$null = Invoke-Guard Status")
    # would silently swallow everything the action printed. Out-Host writes straight to the
    # console and leaves the exit code as the function's only pipeline output.
    & $ps -NoProfile -ExecutionPolicy Bypass -File $guard -Action $Action | Out-Host
    return $LASTEXITCODE
}

function Get-GuardScheduleState {
    # A non-admin often sees only Notify. Its weekly trigger and embedded -Body still
    # let us compare both times and the nights with the settings on disk.
    param($Config, [array]$Tasks, [datetime]$Now)
    $notify = @($Tasks | Where-Object { $_.TaskName -match '^eGPU-Guard-\d{3,4}-Notify$' })
    $disable = @($Tasks | Where-Object { $_.TaskName -match '^eGPU-Guard-\d{3,4}-Disable$' })
    if ($notify.Count -gt 1 -or $disable.Count -gt 1) { return 'Schedule unknown (multiple tasks, check installation)' }
    if (-not $notify.Count) { return 'Schedule unknown (reminder task missing or inaccessible)' }
    $visible = $notify + $disable
    $off = @($visible | Where-Object { $_.State -eq 'Disabled' }).Count
    if ($off -eq $visible.Count) {
        if ($disable.Count) { return 'Schedule OFF' }
        return 'Schedule appears OFF (reminder disabled, disconnect task not visible)'
    }
    if ($off) { return 'Schedule inconsistent (one task is disabled)' }
    $mask = 0
    foreach ($day in $Config.Days) { $mask = $mask -bor (1 -shl [int][DayOfWeek]$day) }
    $pending = 'Settings pending application (registered schedule differs)'
    foreach ($task in $visible) {
        if ($task.State -notin 'Ready', 'Running', 'Queued' -or -not $task.Triggers -or @($task.Triggers).Count -ne 1) {
            return 'Schedule unknown (cannot verify task state or triggers)'
        }
        $trigger = $task.Triggers[0]
        $start = [datetime]::MinValue
        if (-not $trigger.DaysOfWeek -or -not [datetime]::TryParse([string]$trigger.StartBoundary,
            [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$start)) {
            return 'Schedule unknown (cannot read weekly trigger)'
        }
        if ($trigger.Enabled -eq $false) { return 'Schedule inactive (trigger disabled)' }
        if ($trigger.WeeksInterval -and $trigger.WeeksInterval -ne 1) { return $pending }
        $isNotify = $task.TaskName -like '*-Notify'
        $expected = if ($isNotify) { $Config.NotifyTime } else { $Config.DisableTime }
        if ($start.ToString('HH:mm:ss', [cultureinfo]::InvariantCulture) -ne "${expected}:00" -or
            [int]$trigger.DaysOfWeek -ne $mask) { return $pending }
        if ($isNotify) {
            if (-not $task.Actions -or @($task.Actions).Count -ne 1 -or $task.Actions[0].Arguments -notmatch '(?:^|\s)-Body\s+"([^"]*)"') {
                return 'Schedule unknown (cannot verify reminder text)'
            }
            $body = '{0} will stop the {1}. Save your work / close games now.' -f $Config.DisableTime, $Config.MatchDescription
            if ($Matches[1] -cne $body) { return $pending }
        }
        if ($start.Date -gt $Now.Date) { return 'No schedule today (trigger starts later)' }
    }
    $source = if (-not $disable.Count) { ' (inferred from reminder, disconnect task not visible)' } else { '' }
    if (-not ($mask -band (1 -shl [int]$Now.DayOfWeek))) { return "No schedule today$source" }
    $time = $Config.DisableTime
    if ([string]::CompareOrdinal($Now.ToString('HH:mm', [cultureinfo]::InvariantCulture), $time) -gt 0) {
        return "Scheduled time $time has passed$source"
    }
    return "Scheduled at $time$source"
}

function Get-GuardMenuState {
    param($Config, [array]$Tasks, [string[]]$StatusLines, [datetime]$Now = (Get-Date))
    try { $summary = @(Get-GuardScheduleState $Config $Tasks $Now) }
    catch { $summary = @('Schedule unknown (cannot read task details)') }
    $status = $StatusLines -join "`n"
    if ($status -match '\bpausedTonight=(True|False)\b') {
        if ($Matches[1] -eq 'True') { $summary += 'PAUSED' }
    } else { $summary += 'pause state unknown' }
    if ($status -match '\bdeviceStatus=(\w+)\b') {
        $device = $Matches[1]
        switch ($device) {
            'Started'      { $summary += 'eGPU running now' }
            'Absent'       { $summary += 'no eGPU detected now' }
            'Disconnected' { $summary += 'eGPU disconnected now' }
            default        { $summary += "eGPU $device now" }
        }
    } else { $summary += 'device status unknown' }
    return $summary -join ' | '
}

function Get-TonightState {
    $c = Get-GuardConfig -Path $configPath -Quiet
    try { $tasks = @(Get-ScheduledTask -TaskName 'eGPU-Guard-*' -ErrorAction SilentlyContinue) }
    catch { $tasks = @() }
    try { $out = @(& $ps -NoProfile -ExecutionPolicy Bypass -File $guard -Action Status 2>&1) }
    catch { $out = @() }
    Get-GuardMenuState -Config $c -Tasks $tasks -StatusLines $out
}

function Read-Days {
    # Accepts 3-letter or full English names, comma separated; empty means "keep as is".
    param($Current)
    $default = (@($Current) -join ',')
    $map = @{}
    foreach ($name in [Enum]::GetNames([DayOfWeek])) {
        $map[$name] = $name
        $map[$name.Substring(0, 3)] = $name
    }
    while ($true) {
        $raw = Read-Host ("  Nights (comma separated) [{0}]" -f $default)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $Current }
        $out = @()
        foreach ($part in ($raw -split ',')) {
            $name = $map[$part.Trim()]
            if (-not $name) {
                Write-Host ("  Invalid day '{0}'. Use e.g. Sun,Monday." -f $part.Trim()) -ForegroundColor Red
                $out = @()
                break
            }
            if ($out -notcontains $name) { $out += $name }
        }
        if ($out.Count) { return $out }
    }
}

function Read-Value {
    # Empty input keeps the current value. A wrong value is reported and the old one kept, so a
    # typo can never be written into the file.
    param([string]$Label, $Current, [string]$Pattern, [string]$Example, [scriptblock]$Convert)
    $shown = if ($Current -is [bool]) { if ($Current) { 'yes' } else { 'no' } } else { [string]$Current }
    while ($true) {
        $v = Read-Host ("  {0} [{1}]" -f $Label, $shown)
        if ([string]::IsNullOrWhiteSpace($v)) { return $Current }
        $v = $v.Trim()
        if (-not $Pattern -or $v -match $Pattern) {
            if (-not $Convert) { return $v }
            $converted = & $Convert $v
            if ($null -ne $converted) { return $converted }
        }
        Write-Host ("    expected {0}, e.g. {1}" -f $Label, $Example) -ForegroundColor Red
    }
}

function Invoke-Settings {
    $c = Get-GuardConfig -Path $configPath -Quiet
    Clear-Host
    Write-Host ''
    Write-Host ('  Settings  ({0})' -f $configPath) -ForegroundColor Cyan
    Write-Host '  --------------------------------------' -ForegroundColor DarkGray
    Write-Host '  Press Enter to keep the value shown in brackets.'
    Write-Host ''
    Write-Host ('  Current: disconnect {0}, reminder {1}, nights {2}' -f $c.DisableTime, $c.NotifyTime, (@($c.Days) -join ','))
    Write-Host ('           GPU "{0}" (VEN_{1}&{2}), reminder {3}s, sound {4}' -f $c.MatchDescription, $c.MatchVendorId, $c.MatchDeviceId, $c.NotifySeconds, $(if ($c.NotifySound) { 'yes' } else { 'no' }))
    Write-Host ''

    $new = [ordered]@{
        DisableTime      = Read-Value 'Disconnect time (H:mm or HH:mm)' $c.DisableTime $null '23:58' { param($v) ConvertTo-GuardTime $v }
        NotifyTime       = Read-Value 'Reminder time (H:mm or HH:mm)' $c.NotifyTime $null '23:53' { param($v) ConvertTo-GuardTime $v }
        Days             = @(Read-Days $c.Days)
        MatchDescription = Read-Value 'GPU name substring' $c.MatchDescription $null '4070 SUPER'
        MatchVendorId    = Read-Value 'PCI vendor id (no VEN_)' $c.MatchVendorId '^[0-9A-Fa-f]{4}$' '10DE'
        MatchDeviceId    = Read-Value 'PCI device id' $c.MatchDeviceId '^DEV_[0-9A-Fa-f]{4}$' 'DEV_2783'
        NotifySeconds    = Read-Value 'Reminder seconds (1-60)' $c.NotifySeconds '^([1-9]|[1-5][0-9]|60)$' '5' { param($v) [int]$v }
        NotifySound      = Read-Value 'Reminder sound (yes/no)' $c.NotifySound '^(yes|no|y|n)$' 'yes' { param($v) $v -match '^(yes|y)$' }
        MaxLogBytes      = $c.MaxLogBytes
        KeepLogLines     = $c.KeepLogLines
    }

    $problems = @(Test-GuardConfig -Config $new)
    if ($problems.Count -gt 0) {
        Write-Host ''
        Write-Host '  Not saved - please fix these:' -ForegroundColor Red
        foreach ($p in $problems) { Write-Host ("    - {0}" -f $p) -ForegroundColor Red }
        return
    }

    $null = Save-GuardConfig -Config $new -Path $configPath
    Write-Host ''
    Write-Host '  Saved.' -ForegroundColor Green

    $apply = Read-Host '  Re-register the scheduled tasks now so the new times take effect? [Y/n]'
    # $null means stdin closed (piped input ran out). Treat that as "no": the one thing this must
    # never do is raise an admin prompt nobody asked for.
    if ($null -eq $apply -or $apply -match '^(n|no)$') {
        Write-Host '  Not applied. Run install-eGPU-Guard.ps1 when you are ready.' -ForegroundColor Yellow
        return
    }
    Write-Host ''
    Write-Host '  Asking for administrator rights (the tasks run as SYSTEM)...' -ForegroundColor DarkGray
    # Double quotes: Windows strips " but not ', so a single-quoted path would arrive literally.
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $installer
    try {
        $p = Start-Process -FilePath $ps -Verb RunAs -Wait -PassThru -ArgumentList $argLine
        if ($p.ExitCode -eq 0) { Write-Host '  Applied: the tasks are registered with the new times.' -ForegroundColor Green }
        else { Write-Host ("  The installer exited with {0} - see the log." -f $p.ExitCode) -ForegroundColor Red }
    } catch {
        Write-Host '  The admin prompt was refused - the file is saved but the tasks were not changed.' -ForegroundColor Red
    }
}

# Dot-sourcing exposes the pure state helpers to isolated tests without opening the menu.
if ($MyInvocation.InvocationName -eq '.') { return }

while ($true) {
    Clear-Host
    Write-Host ''
    Write-Host '  eGPU Guard - nightly disconnect switch' -ForegroundColor Cyan
    Write-Host '  --------------------------------------' -ForegroundColor DarkGray
    Write-Host ('  Tonight: {0}' -f (Get-TonightState))
    Write-Host ''
    Write-Host '  1  Skip tonight only        (expires at midnight by itself)'
    Write-Host '  2  Cancel the skip'
    Write-Host '  3  Turn the whole schedule OFF'
    Write-Host '  4  Turn the whole schedule ON'
    Write-Host '  5  Show status'
    Write-Host '  7  Settings                 (times, nights, GPU match)'
    Write-Host '  Q  Quit'
    Write-Host ''
    $choice = Read-Host '  Choose'
    # No input at all (stdin closed) must end the loop instead of throwing on $null.Trim().
    if ($null -eq $choice) { return }

    switch ($choice.Trim()) {
        '1' {
            $code = Invoke-Guard 'Pause'
            if ($code -eq 0) { Write-Host '  Tonight: reminder and disconnect paused.' -ForegroundColor Green }
            elseif ($code -eq 3) { Write-Host '  Already paused for tonight.' -ForegroundColor Yellow }
            else { Write-Host "  Pause failed (exit $code). Check the log." -ForegroundColor Red }
        }
        '2' {
            $code = Invoke-Guard 'Unpause'
            if ($code -eq 0) { Write-Host '  Pause cleared. Existing schedule settings still apply.' -ForegroundColor Green }
            else { Write-Host "  Could not clear pause (exit $code). Check the log." -ForegroundColor Red }
        }
        '3' {
            Write-Host ''
            $code = Invoke-Guard 'Off'
            if ($code -eq 0) { Write-Host '  Done: every eGPU-Guard task is disabled.' -ForegroundColor Yellow }
            elseif ($code -eq 6) { Write-Host '  Nothing changed: the admin prompt was refused.' -ForegroundColor Red }
            else { Write-Host "  Failed (exit $code) - see the log." -ForegroundColor Red }
        }
        '4' {
            Write-Host ''
            $code = Invoke-Guard 'On'
            if ($code -eq 0) { Write-Host '  Done: every eGPU-Guard task is enabled again.' -ForegroundColor Green }
            elseif ($code -eq 6) { Write-Host '  Nothing changed: the admin prompt was refused.' -ForegroundColor Red }
            else { Write-Host "  Failed (exit $code) - see the log." -ForegroundColor Red }
        }
        '5' {
            Write-Host ''
            $null = Invoke-Guard 'Status'
        }
        '7' { Invoke-Settings }
        'Q' { return }
        'q' { return }
        default { Write-Host '  Unknown choice.' -ForegroundColor Red }
    }

    Write-Host ''
    $null = Read-Host '  Press Enter to go back'
}
