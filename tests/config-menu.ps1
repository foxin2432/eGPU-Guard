# Run with powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\config-menu.ps1
# No scheduler, device, elevation or filesystem writes. All task and device data is synthetic.
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'eGPU-Switch.ps1')
$script:passed = 0
function Assert-MenuTest {
    param([bool]$Condition, [string]$Label)
    if (-not $Condition) { throw "FAIL: $Label" }
    $script:passed++
}
function Read-MockConfig {
    param($Values)
    function Import-PowerShellDataFile { param($LiteralPath, $ErrorAction) return $Values }
    # Use an existing path for Test-Path. Only the mock reads it.
    Get-GuardConfig -Path $PSCommandPath -Quiet
}

$defaults = Get-GuardConfigDefaults
Assert-MenuTest (@(Test-GuardConfig $defaults).Count -eq 0) 'default settings'
foreach ($bad in @('24:00', '9:60', '::', '8:5', ' 8:05', "8:05`n", $null)) {
    Assert-MenuTest ($null -eq (ConvertTo-GuardTime $bad)) "invalid time '$bad'"
}
$c = Read-MockConfig @{ NotifyTime='8:05'; DisableTime='9:00'; Days=@('monday', 'Monday'); NotifySound=$false }
Assert-MenuTest ($c.NotifyTime -eq '08:05' -and $c.DisableTime -eq '09:00') 'H:mm normalizes on load'
Assert-MenuTest ($c.Days.Count -eq 1 -and $c.Days[0] -ceq 'Monday' -and !$c.NotifySound) 'normalize days, preserve bool'
$c.DisableTime = '9:01'
Assert-MenuTest ((ConvertTo-GuardConfigText $c) -match "DisableTime\s+= '09:01'") 'normalize on write'
$c.NotifyTime = '9:01'
Assert-MenuTest (@(Test-GuardConfig $c).Count -gt 0) 'reject equal times'
$rejected = $false
try { $null = ConvertTo-GuardConfigText $c } catch { $rejected = $true }
Assert-MenuTest $rejected 'invalid settings cannot be written'
foreach ($invalid in @(
    @{ NotifyTime='23:59'; DisableTime='23:00' },
    @{ NotifyTime='bad'; DisableTime='7:30' },
    @{ NotifyTime='23:59'; DisableTime='24:00' }
)) {
    $c = Read-MockConfig $invalid
    Assert-MenuTest ($c.NotifyTime -eq $defaults.NotifyTime -and $c.DisableTime -eq $defaults.DisableTime) 'recover valid pair'
}
$c = Read-MockConfig @{ NotifyTime='8:55'; DisableTime='bad'; Days=@('Funday','Monday'); NotifySeconds='999999999999';
    NotifySound='false'; MaxLogBytes='NaN'; KeepLogLines=-1; MatchDescription='OTHER'; MatchDeviceId='2783' }
Assert-MenuTest ($c.NotifyTime -eq '08:55' -and $c.MatchDescription -eq 'OTHER') 'retain valid fields'
foreach ($key in 'Days','DisableTime','NotifySeconds','NotifySound','MaxLogBytes','KeepLogLines','MatchDeviceId') {
    Assert-MenuTest (($c[$key] -join ',') -eq ($defaults[$key] -join ',')) "fallback $key"
}
Assert-MenuTest (@(Test-GuardConfig $c).Count -eq 0) 'fallback is valid'

function New-MockTask {
    param([string]$Kind, [string]$At)
    $stamp = $At.Replace(':', '')
    [pscustomobject]@{
        TaskName = "eGPU-Guard-$stamp-$Kind"
        State = 'Ready'
        Triggers = @([pscustomobject]@{ StartBoundary="2026-01-01T${At}:00"; DaysOfWeek=31; WeeksInterval=1; Enabled=$true })
        Actions = @([pscustomobject]@{ Arguments='-File "notify.ps1" -Body "23:58 will stop the 4070 SUPER. Save your work / close games now."' })
    }
}
$reminder = New-MockTask Notify '23:53'
$stop = New-MockTask Disable '23:58'
$monday = [datetime]'2026-12-14 15:00'
$friday = $monday.AddDays(4)
$lines = @('[INFO] Status pausedTonight=False', '[INFO] Status deviceStatus=Started')
function Assert-MenuSummary {
    param([array]$Tasks, [string]$Pattern, [datetime]$Now = $monday, [string[]]$StatusLines = $lines)
    $value = Get-GuardMenuState $defaults $Tasks $StatusLines $Now
    Assert-MenuTest ($value -match $Pattern) "expected '$Pattern', got '$value'"
}
Assert-MenuSummary @($reminder, $stop) '^Scheduled at 23:58 \| eGPU running now'
Assert-MenuSummary @($reminder) 'inferred from reminder'
Assert-MenuSummary @($reminder) 'No schedule today' $friday
Assert-MenuSummary @($reminder) 'time 23:58 has passed' ([datetime]'2026-12-14 23:59')
Assert-MenuSummary @($reminder) 'PAUSED.*no eGPU detected' $monday @('pausedTonight=True','deviceStatus=Absent')
Assert-MenuSummary @($reminder) 'eGPU disconnected' $monday @('pausedTonight=False','deviceStatus=Disconnected')
Assert-MenuSummary @() 'Schedule unknown'
Assert-MenuSummary @($reminder) 'pause state unknown.*device status unknown' $monday @()
$reminder.State = 'Disabled'
Assert-MenuSummary @($reminder) 'appears OFF'
Assert-MenuSummary @($reminder,$stop) 'inconsistent'
$stop.State = 'Disabled'
Assert-MenuSummary @($reminder,$stop) 'Schedule OFF'
$reminder.State = 'Ready'
$stop.State = 'Ready'
$stop.Triggers[0].DaysOfWeek = 1
Assert-MenuSummary @($reminder,$stop) 'pending application'
$reminder.Triggers[0].DaysOfWeek = 127
Assert-MenuSummary @($reminder) 'pending application'
$reminder.Triggers[0].DaysOfWeek = 31
$reminder.Triggers[0].StartBoundary = '2026-01-01T22:53:00'
Assert-MenuSummary @($reminder) 'pending application'
$reminder = New-MockTask Notify '23:53'
$reminder.Actions[0].Arguments = $reminder.Actions[0].Arguments.Replace('23:58','23:57')
Assert-MenuSummary @($reminder) 'pending application'
$reminder.Actions[0].Arguments = ''
Assert-MenuSummary @($reminder) 'Schedule unknown'
$reminder.Triggers = @()
Assert-MenuSummary @($reminder) 'Schedule unknown'
$reminder = New-MockTask Notify '23:53'
$reminder.Actions = $null
Assert-MenuSummary @($reminder) 'Schedule unknown'
$reminder.Triggers = $null
Assert-MenuSummary @($reminder) 'Schedule unknown'

# Input typos should prompt again without discarding a good subset of the user's settings.
& {
    $answers = New-Object System.Collections.Queue
    foreach ($answer in 'Sunday,Monxyz', 'Tue,tuesday,Thu', '24:00', '8:15', 'no') { $answers.Enqueue($answer) }
    function Read-Host { param($Prompt) $answers.Dequeue() }
    $selected = @(Read-Days $defaults.Days)
    Assert-MenuTest (($selected -join ',') -ceq 'Tuesday,Thursday') 'retry invalid days and deduplicate'
    $time = Read-Value 'Time' '23:58' $null '23:58' { param($v) ConvertTo-GuardTime $v }
    Assert-MenuTest ($time -ceq '08:15') 'retry invalid time and normalize'
    $sound = Read-Value 'Sound' $true '^(yes|no)$' 'yes' { param($v) $v -eq 'yes' }
    Assert-MenuTest ($sound -is [bool] -and !$sound) 'menu accepts false'
}
Write-Host "PASS: $script:passed isolated config/menu checks"
