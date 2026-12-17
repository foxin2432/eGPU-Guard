# Load only definitions. No dispatcher, real scheduled tasks, registry or device operations.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'eGPU-Devices.ps1')
foreach ($filename in 'eGPU-Guard.ps1','eGPU-Watch.ps1') {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $filename), [ref]$null, [ref]$null)
    foreach ($fn in $ast.EndBlock.Statements) {
        if ($fn -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in @(
            'Invoke-Pause','Invoke-Unpause','Test-ScheduledWindow','Test-ScheduledRun','Invoke-Disable','Invoke-Enable','Get-EGpuNode',
            'Invoke-EnableLocked','Test-PnpOutputFailure',
            'Invoke-Recovery','Get-EGpuInstanceId','Get-DeviceState','Get-DisableDecision','Invoke-Check',
            'Test-Preflight','Get-DisplayAdapters')) { . ([scriptblock]::Create($fn.Extent.Text)) }
    }
}
function Assert-Equal($Actual,$Expected,$Label) {
    if ($null -eq $Actual -or $Actual -ne $Expected) { throw "$Label expected $Expected, got $Actual" }
    Write-Host "PASS $Label"
}
function Write-Log {}
function Enter-ActionLock { $true }
function Exit-ActionLock {}
function Get-AttachedMonitorOnEGpu { @{Attached=$true;Source='mock'} }
function Test-Pause { $paused }
function Test-StayDown { $stay }
function Clear-StayDown { $script:cleared = $true }
$lockedEnable = ${function:Invoke-EnableLocked}
function Invoke-EnableLocked { 17 }
function Invoke-Pnp { throw 'unexpected watcher mutation' }
function Invoke-Pnputil { throw 'unexpected device mutation' }
function Get-Date { $now }
function Get-ChildItem {
    param($Path,$LiteralPath,$ErrorAction)
    if ($LiteralPath) { return [pscustomobject]@{ PSChildName='1';PSPath=$LiteralPath } }
    foreach ($key in $keys) { [pscustomobject]@{PSChildName=$key;PSPath=$key} }
}
function Get-ItemProperty {
    param($LiteralPath,$ErrorAction)
    @{DeviceDesc='Test GPU'; ConfigFlags=$flags[$LiteralPath]}
}
function Test-Path { $true }
function Get-GuardDisplaySnapshot {
    param([switch]$Connected)
    if ($Connected) { ConvertFrom-GuardPnpText $display } else { ConvertFrom-GuardPnpText $snapshot }
}
$script:DeviceIdPrefix = $DeviceKeyPrefix = 'VEN_0001&DEV_1234&'
$MatchDescription = 'Test GPU'
$config = @{MatchDescription=$MatchDescription;Days=@('Wednesday');DisableTime='23:58'}
$keys = @("${DeviceKeyPrefix}SUBSYS_00000000", "${DeviceKeyPrefix}SUBSYS_12345678")
$flags = @{}; $flags[$keys[0]]=0; $flags[$keys[1]]=32
$a = "PCI\$($keys[0])\1"; $b = "PCI\$($keys[1])\1"
$snapshot = "Instance ID: $a`nStatus: Disconnected`n`nInstance ID: $b`nStatus: Started"
$display = "Instance ID: $b`nStatus: Started"
Assert-Equal (Get-EGpuNode).InstanceId $b 'watcher picks online node even with reinstall flag'
Assert-Equal (Get-DisableDecision).Gpu.InstanceId $b 'guard and watcher agree'
Assert-Equal (Invoke-Check) 5 'one active adapter'
$display = ''
Assert-Equal (Invoke-Check) 5 'empty enumeration'
$display = "Instance ID: $b`nStatus: Started`nInstance ID: $b`nStatus: Started"
Assert-Equal (Invoke-Check) 5 'same adapter repeated'
$display = "Instance ID: C`nStatus: Started`nInstance ID: D`nStatus: Started"
Assert-Equal (Invoke-Check) 5 'target no longer connected'
$label = [regex]::Unescape('\u5b9e\u4f8b ID\uff1a')
$status = [regex]::Unescape('\u72b6\u6001: \u5df2\u542f\u52a8')
$display = "$label $b`n$status"
Assert-Equal (Invoke-Check) 5 'Chinese single display'
$display += "`r`n`r`n$label C`r`n$status"
Assert-Equal (Invoke-Check) 0 'Chinese dual display'
Assert-Equal (Test-Preflight -InstanceId $b) $false 'external monitor without Force'
$snapshot = "Instance ID: $a`nStatus: Disabled`nInstance ID: $b`nStatus: Disconnected"
$flags[$keys[0]]=1
Assert-Equal (Get-EGpuNode).InstanceId $a 'changed node beats stale cache'
Assert-Equal (Invoke-Check) 3 'disabled GPU stays quiet'
$stay=$true
Assert-Equal (Invoke-Recovery -PlanAction Enable -InstanceId $a).Skipped $true 'watcher rechecks marker under lock'
$Action='Enable'; $Automatic=$true; $script:IsSystemTask=$false; $script:cleared=$false
Assert-Equal (Invoke-Enable) 0 'same-boot logon ignored'
Assert-Equal $script:cleared $false 'marker survives logon'
$Automatic=$false; $script:IsSystemTask=$true
Assert-Equal (Invoke-Enable) 0 'legacy SYSTEM enable respects marker'
$stay=$false
Assert-Equal (Invoke-Enable) 17 'next boot can enable'
$script:IsSystemTask=$false; $stay=$true
Assert-Equal (Invoke-Enable) 17 'manual enable overrides stay-down'
Assert-Equal $script:cleared $true 'manual enable clears marker'
$ScheduledTime='23:58'; $ScheduledDays='Sunday,Wednesday'; $StayDown=$true; $paused=$false
$now=[datetime]'2026-12-16 23:57:59'
Assert-Equal (Test-ScheduledRun) $false 'early trigger'
$now=[datetime]'2026-12-16 23:58:00'
Assert-Equal (Test-ScheduledRun) $true 'scheduled minute'
$paused=$true
Assert-Equal (Test-ScheduledRun) $false 'tonight paused'
$paused=$false; $now=$now.AddSeconds(89)
Assert-Equal (Test-ScheduledRun) $true '89 seconds late'
$now=$now.AddSeconds(1)
Assert-Equal (Test-ScheduledRun) $false '90 second cutoff'
$now=[datetime]'2026-12-18 23:58:00'
Assert-Equal (Test-ScheduledRun) $false 'unscheduled weekday'
$now=[datetime]'2026-12-16 10:02:40'
Assert-Equal (Invoke-Disable) 0 'skip catch-up in daytime'
$ScheduledTime=''; $ScheduledDays=''; $script:IsSystemTask=$true
Assert-Equal (Invoke-Disable) 0 'skip legacy SYSTEM catch-up'
$script:IsSystemTask=$false
Assert-Equal (Invoke-Disable) 3 'manual action still checks device outside window'
function New-Pause { throw 'write denied' }
function Clear-Pause { throw 'delete denied' }
Assert-Equal (Invoke-Pause) 4 'failed marker write reported'
Assert-Equal (Invoke-Unpause) 4 'failed marker removal reported'
$paused=$true
Assert-Equal (Invoke-Pause) 3 'already paused is distinct from failure'

# Exercise both real action paths, intercepting every device command and marker write.
${function:Invoke-EnableLocked} = $lockedEnable
function Start-Sleep { param($Milliseconds) }
function New-StayDown { $script:stay=$true }
function Invoke-Pnputil {
    param($Arguments)
    if ($Arguments[1] -ne $b) { throw 'wrong device selected' }
    $script:commands += $Arguments[0]
    $statusText = switch ($Arguments[0]) {
        '/disable-device' { 'Disabled' }
        '/enable-device' { 'Started' }
        default { throw 'unexpected operation' }
    }
    $script:snapshot = "Instance ID: $a`nStatus: Disconnected`nInstance ID: $b`nStatus: $statusText"
    @{ExitCode=0; Output=''}
}
$commands=@(); $paused=$false; $stay=$false; $Force=$true; $Action='Disable'
$ScheduledTime='23:58'; $ScheduledDays='Sunday,Monday,Tuesday,Wednesday,Thursday'
$now=[datetime]'2026-12-16 23:58:01'
$snapshot="Instance ID: $a`nStatus: Disconnected`nInstance ID: $b`nStatus: Started"
Assert-Equal (Invoke-Disable) 0 'scheduled stop and verification'
Assert-Equal $stay $true 'scheduled stop opens hold'
$Automatic=$true; $Action='Enable'
Assert-Equal (Invoke-Enable) 0 'later login leaves GPU down'
Assert-Equal ($commands -join ',') '/disable-device' 'no second command on login'
$stay=$false
Assert-Equal (Invoke-Enable) 0 'fresh boot restores the live disabled node'
Assert-Equal ($commands -join ',') '/disable-device,/enable-device' 'one stop and one restore'
