<#
    install-eGPU-Guard.ps1  -  register the scheduled tasks (needs an elevated shell).

    Tasks created (all prefixed "eGPU-Guard"):

      eGPU-Guard-Watch        at startup (+3s) and at logon (+3s), as SYSTEM, highest privileges
                              -> boot-time helper: enables the eGPU as soon as Windows lets it,
                                 then EXITS. Gives up after 30 min if the dock never appears.
                                 With no dock attached that is one registry read per poll, so a
                                 machine without the GPU sees no measurable load.
      eGPU-Guard-Boot-Enable  at startup (+2 min) and at logon (+2 min), as SYSTEM
                              -> one-shot fallback, only meaningful if Watch never ran
      eGPU-Guard-HHmm-Disable Sun..Thu at DisableTime, as SYSTEM, highest privileges
                              -> pnputil /disable-device on the matched GPU
      eGPU-Guard-HHmm-Notify  Sun..Thu at NotifyTime, as the interactive user
                              -> bottom-right reminder window with a sound

    Times, nights and the device match come from eGPU-Guard.config.psd1 (or the parameters
    below, which win). Retiming keeps the old tasks until all four replacements are verified.
    Re-installing preserves the Off switch. Use -Action On to resume a disabled schedule.

    Usage
      .\install-eGPU-Guard.ps1                    # notify + disable + boot-enable + watcher
      .\install-eGPU-Guard.ps1 -NotifyTime 22:30 -DisableTime 22:35
      .\install-eGPU-Guard.ps1 -NoWatcherProcess  # keep the startup watcher task but idle its loop
      .\install-eGPU-Guard.ps1 -ShowStatus        # show what is registered right now
      .\uninstall-eGPU-Guard.ps1                  # rollback

    (Parameter names deliberately avoid -Watch/-Status: a script-scope parameter variable
     is read-only, so reusing those names for the Path variables below breaks parameter
     binding with a misleading "Cannot convert String to SwitchParameter" error.)
#>
[CmdletBinding()]
param(
    # NOTE: these parameter names must not collide with the variables used further down.
    # A script-scope parameter variable is read-only, so a later "$Watch = Join-Path ..."
    # fails parameter binding with a very misleading "Cannot convert String to
    # SwitchParameter" error. Hence -RegisterWatcher / -ShowStatus.
    [switch]$NoWatcherProcess,
    [switch]$ShowStatus,
    [string]$NotifyTime = '23:53',
    [string]$DisableTime = '23:58',
    # Sunday..Thursday -> the five nights that precede a power cut
    [string[]]$Days = @('Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday')
)

$ErrorActionPreference = 'Stop'
# $PSScriptRoot is empty in a few hosting scenarios; fall back to the invoked path.
$here = if ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { $null }
if (-not $here -or -not (Test-Path (Join-Path $here 'eGPU-Guard.ps1'))) {
    Write-Host 'cannot locate the companion scripts (eGPU-Guard.ps1) next to this installer' -ForegroundColor Red
    exit 1
}
$guardScript = Join-Path $here 'eGPU-Guard.ps1'
$notifyScript = Join-Path $here 'eGPU-Notify.ps1'
$watchScript = Join-Path $here 'eGPU-Watch.ps1'
$prefix = 'eGPU-Guard'

# Times and nights default to eGPU-Guard.config.psd1, which is the file a user is expected to
# edit (or the switch menu edits for them). An explicit parameter still wins, so a one-off test
# install does not have to rewrite shared configuration.
. (Join-Path $here 'eGPU-Config.ps1')
$config = Get-GuardConfig -Path (Join-Path $here 'eGPU-Guard.config.psd1')
if (-not $PSBoundParameters.ContainsKey('NotifyTime')) { $NotifyTime = $config.NotifyTime }
if (-not $PSBoundParameters.ContainsKey('DisableTime')) { $DisableTime = $config.DisableTime }
if (-not $PSBoundParameters.ContainsKey('Days')) { $Days = @($config.Days) }

# Validate the effective schedule, including any command-line overrides, before writing tasks.
$NotifyTime = ConvertTo-GuardTime -Value $NotifyTime
$DisableTime = ConvertTo-GuardTime -Value $DisableTime
if (-not $NotifyTime -or -not $DisableTime -or $NotifyTime -ge $DisableTime) {
    Write-Host 'Use 24-hour HH:mm times with NotifyTime earlier than DisableTime.' -ForegroundColor Red
    exit 1
}
$validDays = [Enum]::GetNames([System.DayOfWeek])
$canonicalDays = @()
foreach ($d in $Days) {
    if ($validDays -notcontains $d) {
        Write-Host ("Invalid day '{0}'. Use full English names such as Monday." -f $d) -ForegroundColor Red
        exit 1
    }
    if ($canonicalDays -notcontains $d) { $canonicalDays += ([System.DayOfWeek]$d).ToString() }
}
if (-not $canonicalDays.Count) {
    Write-Host 'Days must contain at least one day.' -ForegroundColor Red
    exit 1
}
$Days = $canonicalDays
$dayList = $Days -join ','

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Show-Registered {
    $tasks = Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like "$prefix*" }
    if (-not $tasks) { Write-Host 'no eGPU-Guard tasks registered'; return }
    foreach ($t in $tasks) {
        $info = $t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
        $trig = ($t.Triggers | ForEach-Object { $_.CimClass.CimClassName }) -join ','
        Write-Host ("{0,-26} {1,-9} next={2} last={3} result={4} triggers={5}" -f `
            $t.TaskName, $t.State, $info.NextRunTime, $info.LastRunTime, $info.LastTaskResult, $trig)
    }
}

if ($ShowStatus) { Show-Registered; exit 0 }

if (-not (Test-Admin)) {
    Write-Host 'This installer must run in an ELEVATED PowerShell (Run as administrator).' -ForegroundColor Red
    Write-Host 'Right-click Start -> Terminal (Admin) / Windows PowerShell (Admin), then re-run this file.'
    exit 1
}
foreach ($f in @($guardScript, $notifyScript, $watchScript, (Join-Path $here 'eGPU-Devices.ps1'))) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Write-Host "missing script: $f" -ForegroundColor Red; exit 1 }
}

$who = [Security.Principal.WindowsIdentity]::GetCurrent().Name

# ---------------------------------------------------------------- principal ---
$systemPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$userPrincipal = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive -RunLevel Limited

# ------------------------------------------------------------------ triggers ---
$notifyTrigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Days -At $NotifyTime
$disableTrigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Days -At $DisableTime
# Two tasks can bring the GPU up, and they must not race at boot.
#
# The WATCHER owns the job: it starts 3 s after the boot trigger fires, polls, retries with a
# 5/10/20/30/60 s backoff, exits when the device is running and gives up after 30 min.
# The single-shot Boot-Enable task is only a FALLBACK for the case where the watcher never
# started at all, so it is deliberately delayed well past the point where the watcher would
# have acted. Running both at boot meant two PowerShell processes and two pnputil calls for
# the same device at the same moment, and the loser logged a spurious "Enable failed" after
# the winner had already brought the device up (observed 2026-10-20 13:27:59).
#
# On the Delay values, measured on the reference machine: a Delay of PT10S produced an actual
# start 23 s after the boot timestamp, because the Delay is counted from when the boot trigger
# FIRES (about 13 s into boot, once the scheduler is ready), not from the boot itself. That
# first ~13 s is not ours to control; the Delay is, so the watcher's is kept small.
#
# Starting early is safe: the watcher never removes a device node, and Disconnected/Unknown/
# Problem are all treated as "wait", so an early start simply observes the tunnel training and
# enables the device the moment it is usable. PT3S keeps a little slack for the PnP service.
$bootTrigger = New-ScheduledTaskTrigger -AtStartup
$bootTrigger.Delay = 'PT2M'
$watchBootTrigger = New-ScheduledTaskTrigger -AtStartup
$watchBootTrigger.Delay = 'PT3S'
# The watcher gets its OWN logon trigger, kept quick: it is a second chance to catch a device
# that the boot attempt missed, and it costs almost nothing when the eGPU is already running
# (it sees Started and exits in well under a second). The fallback enable gets a late one, so
# it cannot race the watcher. Sharing one trigger object between the two tasks is what made a
# single change here silently slow the watcher down as well.
$watchLogonTrigger = New-ScheduledTaskTrigger -AtLogOn
$watchLogonTrigger.Delay = 'PT3S'
$logonTrigger = New-ScheduledTaskTrigger -AtLogOn
$logonTrigger.Delay = 'PT2M'

# ------------------------------------------------------------------- actions ---
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
function New-GuardAction {
    param([string[]]$ScriptArgs)
    $quoted = ($ScriptArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
    New-ScheduledTaskAction -Execute $psExe `
        -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" {1}' -f $guardScript, $quoted)
}

# No extra argument needed: skipping the reminder when nothing would actually be disconnected is
# the script's default, so the deployed task needs no flag and the behaviour cannot be left
# half-applied by an unregistered task. -Always forces the window regardless.
#
# -Body carries the actual disconnect time. Hard-coding it in the script would let the reminder
# announce one time while the task fires at another - a contradiction that no test would catch,
# because both halves work and only the sentence is wrong.
$notifyBody = '{0} will stop the {1}. Save your work / close games now.' -f $DisableTime, $config.MatchDescription
$notifyAction = New-ScheduledTaskAction -Execute $psExe `
    -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Body "{1}"' -f $notifyScript, $notifyBody)
# -Force is REQUIRED here. Without it the preflight sees the monitor that is attached to the
# 4070S (the normal situation at the disconnect time) and refuses with exit 5, so it
# silently never happens - which is exactly what occurred on 2026-10-12.
# -Force only waives the "external display attached" warning; the separate and far more
# important guard ("refuse if this is the only active display adapter") is NOT waivable, so
# the system can never be left without display output.
# -StayDown is what makes the nightly disconnect stick: it tells the watcher this stop was
# deliberate, so it must not undo it. Without it the watcher re-enables the GPU seconds later
# (observed 2026-10-13 23:55:02, undone in under 3 s, so the screen only flickered).
# The window ends by itself on the next boot, and `-Action Resume` closes it early.
# No -Toast here: this task runs as SYSTEM in session 0, where a toast cannot be shown, so it
# would only add an expected E_ACCESSDENIED line to the log.
$disableAction = New-GuardAction @('-Action', 'Disable', '-Force', '-StayDown',
    '-ScheduledTime', $DisableTime, '-ScheduledDays', $dayList)
$enableAction = New-GuardAction @('-Action', 'Enable', '-Automatic')
# The watcher task is always registered (it is what makes the GPU come up during boot).
#
# -StopWhenRunning makes it a boot-time helper rather than a permanent resident: it exits as
# soon as the GPU is up. Once the device runs there is nothing left for it to do - the nightly
# task performs the scheduled disconnect - and a resident process would only keep spawning
# pnputil (measured ~72 s of CPU per day, plus a process creation per tick) for no benefit.
# -IdleExitMinutes bounds it further, so a dock that never appears cannot leave it resident.
# -NoWatcherProcess replaces all of that with a single evaluation tick (diagnostics only).
$watchArgs = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $watchScript
if ($NoWatcherProcess) { $watchArgs += ' -Once' } else { $watchArgs += ' -StopWhenRunning' }
$watchAction = New-ScheduledTaskAction -Execute $psExe -Argument $watchArgs

# Restrict ownership to this installation's exact root tasks. A matching prefix alone
# does not identify a task, and another installation may use the same task names.
function Get-GuardTaskRole {
    param($Task)
    if ($Task.TaskPath -ne '\' -or @($Task.Actions).Count -ne 1) { return }
    if ($Task.TaskName -notmatch '^eGPU-Guard-(Watch|Boot-Enable|[0-9]{3,4}-(?:Disable|Notify))$') { return }
    $role = $Matches[1] -replace '^[0-9]+-', ''
    $file = switch ($role) {
        'Watch'  { $watchScript }
        'Notify' { $notifyScript }
        default  { $guardScript }
    }
    $action = $Task.Actions[0]
    if ($action.Execute -ne $psExe) { return }
    $pathPattern = [regex]::Escape($file)
    if ($action.Arguments -notmatch "(?:^|\s)-File\s+(?:`"$pathPattern`"|$pathPattern)(?:\s|$)") { return }
    if ($role -eq 'Disable' -and $action.Arguments -notmatch '\s-Action\s+Disable(?:\s|$)') { return }
    if ($role -eq 'Boot-Enable' -and $action.Arguments -notmatch '\s-Action\s+Enable(?:\s|$)') { return }
    return $role
}

# ------------------------------------------------------------------ settings ---
# A missed disconnect must never be replayed on the next morning's boot or resume.
$settDisable = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
$settEnable = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
$settNotify = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
$settWatch = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

# ------------------------------------------------------------------- register ---
$disableName = "$prefix-$($DisableTime.Replace(':', ''))-Disable"
$notifyName = "$prefix-$($NotifyTime.Replace(':', ''))-Notify"
$plan = [ordered]@{
    Watch = @{
        TaskName = "$prefix-Watch"; Action = $watchAction; Settings = $settWatch
        Trigger = @($watchBootTrigger, $watchLogonTrigger); Principal = $systemPrincipal
        Description = 'At startup/logon: watch for the eGPU and enable it unless deliberately stopped'
    }
    'Boot-Enable' = @{
        TaskName = "$prefix-Boot-Enable"; Action = $enableAction; Settings = $settEnable
        Trigger = @($bootTrigger, $logonTrigger); Principal = $systemPrincipal
        Description = 'Startup/logon fallback: enable the eGPU unless deliberately stopped this boot'
    }
    Disable = @{
        TaskName = $disableName; Action = $disableAction; Settings = $settDisable
        Trigger = $disableTrigger; Principal = $systemPrincipal
        Description = "Stop $($config.MatchDescription) at $DisableTime ($dayList). Skip missed runs."
    }
    Notify = @{
        TaskName = $notifyName; Action = $notifyAction; Settings = $settNotify
        Trigger = $notifyTrigger; Principal = $userPrincipal
        Description = "At $NotifyTime ($dayList), remind the user of the $DisableTime eGPU disconnect"
    }
}
$keepNames = @($plan.Values | ForEach-Object { $_.TaskName })
$backup = @{}
$disabledRoles = @()
$touched = @()
try {
    # Export before the first write. Replacing an existing task by name also needs rollback.
    foreach ($task in (Get-ScheduledTask -TaskPath '\' -ErrorAction Stop)) {
        $name = $task.TaskName
        $role = Get-GuardTaskRole $task
        if (-not $role) {
            if ($keepNames -contains $name) { throw "Task name already in use by another installation: $name" }
            continue
        }
        $xml = Export-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($xml)) { throw "Cannot back up $name" }
        $backup[$name] = $xml
        if ($task.State -eq 'Disabled') { $disabledRoles += $role }
    }
    $wasOff = $backup.Count -gt 0 -and $disabledRoles.Count -eq $backup.Count
    foreach ($role in $plan.Keys) {
        $spec = $plan[$role]
        $name = $spec.TaskName
        # Register disabled from the outset, even if the new time changes the task name.
        $enabled = -not ($wasOff -or $disabledRoles -contains $role)
        $spec.Settings.Enabled = $enabled
        $touched += $name
        $null = Register-ScheduledTask @spec -TaskPath '\' -Force -ErrorAction Stop
        $check = Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction Stop
        if (-not $check -or $check.Actions[0].Arguments -ne $spec.Action.Arguments -or
            ($check.State -eq 'Disabled') -eq $enabled) { throw "Could not verify $name" }
        Write-Host ("  OK   {0} ({1})" -f $name, $check.State) -ForegroundColor Green
    }
    # A failure during cleanup also rolls back any old tasks already removed.
    foreach ($name in $backup.Keys) {
        if ($keepNames -contains $name) { continue }
        $touched += $name
        Unregister-ScheduledTask -TaskPath '\' -TaskName $name -Confirm:$false -ErrorAction Stop
        Write-Host "  DEL  $name" -ForegroundColor Yellow
    }
} catch {
    Write-Host "Installation failed: $($_.Exception.Message)" -ForegroundColor Red
    [array]::Reverse($touched)
    foreach ($name in $touched) {
        try {
            if ($backup.ContainsKey($name)) {
                $null = Register-ScheduledTask -TaskPath '\' -TaskName $name -Xml $backup[$name] -Force -ErrorAction Stop
            } elseif (Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction SilentlyContinue) {
                Unregister-ScheduledTask -TaskPath '\' -TaskName $name -Confirm:$false -ErrorAction Stop
            }
        } catch {
            Write-Host "Rollback failed for $name - check Task Scheduler: $($_.Exception.Message)" -ForegroundColor Red
        }
    }
    exit 1
}
if ($wasOff) { Write-Host 'Schedule remains OFF. Use -Action On to resume.' -ForegroundColor Yellow }
Write-Host 'All requested tasks registered.' -ForegroundColor Green
Write-Host ''
Write-Host 'Next steps:'
Write-Host '  1) check device state:  .\eGPU-Guard.ps1 -Action Status'
Write-Host '  2) test the stop path:  .\eGPU-Guard.ps1 -Action Disable -Force -Toast'
Write-Host '  3) reboot: the external screen should now come up during boot, before logon'
Write-Host '  4) rollback:            .\uninstall-eGPU-Guard.ps1'
