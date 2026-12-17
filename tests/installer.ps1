# Run in Windows PowerShell 5.1 or PowerShell 7 on Windows. No elevation or scheduler access.
$ErrorActionPreference = 'Stop'
$fixtureRoot = Split-Path -Parent $PSScriptRoot
$path = Join-Path $fixtureRoot 'install-eGPU-Guard.ps1'
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0] }

# Execute the installer in memory. Replace just the location, privilege check and script exits.
# In particular do not bypass the installer's validation, task filters or rollback logic.
$source = $ast.Extent.Text
$admin = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-Admin' }, $true)
$root = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text -like '$here = *' }
$load = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text -like '$config = Get-GuardConfig *' }
$source = $source.Replace($load.Extent.Text, '$config = $fixtureConfig')
$source = $source.Replace($root.Extent.Text, '$here = $fixtureRoot')
$source = $source.Replace($admin.Extent.Text, 'function Test-Admin { $true }')
$source = $source.Replace('exit 1', "throw 'Installer exited 1'")
$installer = [scriptblock]::Create($source)

function Assert-Installer($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

# Deterministic input even in a user's live checkout with custom config values.
$fixtureConfig = @{ NotifyTime = '23:53'; DisableTime = '23:58'; Days = @('Sunday','Monday'); MatchDescription = 'Mock GPU' }
function New-ScheduledTaskPrincipal {
    param($UserId, $LogonType, $RunLevel)
    return $UserId
}
function New-ScheduledTaskTrigger {
    param([switch]$Weekly, $DaysOfWeek, $At, [switch]$AtStartup, [switch]$AtLogOn)
    [pscustomobject]@{ Delay = ''; At = $At; Days = $DaysOfWeek }
}
function New-ScheduledTaskAction {
    param($Execute, $Argument)
    [pscustomobject]@{ Execute = $Execute; Arguments = $Argument }
}
function New-ScheduledTaskSettingsSet {
    param($MultipleInstances, [switch]$StartWhenAvailable, [switch]$AllowStartIfOnBatteries,
          [switch]$DontStopIfGoingOnBatteries, $ExecutionTimeLimit, $RestartCount, $RestartInterval)
    [pscustomobject]@{ Enabled = $true; StartWhenAvailable = [bool]$StartWhenAvailable }
}
function Get-ScheduledTask {
    param($TaskName, $TaskPath, $ErrorAction)
    if ($TaskPath -ne '\') { throw 'Only root task queries are allowed' }
    if ($TaskName) { return $store[$TaskName] }
    return $store.Values
}
function Get-ScheduledTaskInfo { throw 'Unexpected status query' }
function Export-ScheduledTask {
    param($TaskName, $TaskPath, $ErrorAction)
    if ($TaskName -eq $failExport) { throw 'Simulated backup error' }
    return [System.Management.Automation.PSSerializer]::Serialize($store[$TaskName], 8)
}
function Register-ScheduledTask {
    param($TaskName, $TaskPath, $Action, $Trigger, $Settings, $Principal, $Description, $Xml, [switch]$Force, $ErrorAction)
    if ($TaskPath -ne '\') { throw 'Unexpected task path' }
    $calls.Add("register $TaskName")
    if ($Xml) {
        $store[$TaskName] = [System.Management.Automation.PSSerializer]::Deserialize($Xml)
    } else {
        $store[$TaskName] = [pscustomobject]@{
            TaskName = $TaskName; TaskPath = $TaskPath; Actions = @($Action); Triggers = @($Trigger)
            Settings = $Settings; Description = $Description; User = $Principal
            State = if ($Settings.Enabled) { 'Ready' } else { 'Disabled' }
        }
        if ($TaskName -eq $failWrite) { throw 'Simulated failure after writing' }
        if ($TaskName -eq $failVerify) { $store[$TaskName].State = 'Disabled' }
    }
    return $store[$TaskName]
}
function Unregister-ScheduledTask {
    param($TaskName, $TaskPath, [switch]$Confirm, $ErrorAction)
    if ($TaskPath -ne '\') { throw 'Unexpected task path' }
    $calls.Add("delete $TaskName")
    $store.Remove($TaskName)
    if ($TaskName -eq $failDelete) { throw 'Simulated failure during cleanup' }
}

# Fail before running if a future installer introduces any unmocked scheduler command.
foreach ($cmd in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
    $name = $cmd.GetCommandName()
    if ($name -match 'ScheduledTask|schtasks|Start-Process') {
        $mock = Get-Item -LiteralPath "Function:\$name" -ErrorAction Stop
        Assert-Installer ($mock.ScriptBlock.File -eq $PSCommandPath) "Missing mock for $name"
    }
}
$store = @{}
$calls = New-Object 'System.Collections.Generic.List[string]'
function Invoke-TestInstall {
    param([hashtable]$Options = @{}, [switch]$ExpectFailure)
    $calls.Clear()
    try {
        & $installer @Options 6>$null
    } catch {
        if (-not $ExpectFailure -or $_.Exception.Message -ne 'Installer exited 1') { throw }
        return
    }
    if ($ExpectFailure) { throw 'Expected installation to fail' }
}
function Get-TaskSnapshot {
    $store.Values | Sort-Object TaskName | ConvertTo-Json -Depth 8 -Compress
}

foreach ($invalid in @(
    @{NotifyTime='23:58'}, @{DisableTime='23:49'}, @{DisableTime='24:00'},
    @{NotifyTime='8:5'}, @{Days=@()}, @{Days=@('Monday','Mon')}, @{Days='1'}
)) {
    Invoke-TestInstall -Options $invalid -ExpectFailure
    Assert-Installer ($calls.Count -eq 0) 'Invalid schedule touched the scheduler'
}
$failWrite = 'eGPU-Guard-2358-Disable'
Invoke-TestInstall -ExpectFailure
Assert-Installer ($calls -contains "register $failWrite" -and $store.Count -eq 0) 'First install left partial tasks'
$failWrite = $null
Invoke-TestInstall
$disable = $store['eGPU-Guard-2358-Disable']
$notify = $store['eGPU-Guard-2353-Notify']
$boot = $store['eGPU-Guard-Boot-Enable']
Assert-Installer ($store.Count -eq 4) 'Expected four tasks'
Assert-Installer (-not $disable.Settings.StartWhenAvailable -and $boot.Settings.StartWhenAvailable) 'Wrong replay policy'
Assert-Installer ($disable.Actions[0].Arguments.EndsWith('-Action Disable -Force -StayDown -ScheduledTime 23:58 -ScheduledDays Sunday,Monday')) 'Wrong scheduled guard arguments'
Assert-Installer ($boot.Actions[0].Arguments.EndsWith('-Action Enable -Automatic')) 'Missing automatic mode'
Assert-Installer ($notify.Actions[0].Arguments.EndsWith('-Body "23:58 will stop the Mock GPU. Save your work / close games now."')) 'Reminder body changed'

# Distinguish a real rollback from a task left in place with default settings.
$boot.Description = 'Original task to restore'
$old = Get-TaskSnapshot
$new = @{ NotifyTime='8:05'; DisableTime='8:23'; Days=@('friday','Monday','Friday') }
$failExport = $boot.TaskName
Invoke-TestInstall $new -ExpectFailure
Assert-Installer ($calls.Count -eq 0) 'Incomplete backup permitted writes'
$failExport = $null
$failWrite = 'eGPU-Guard-0805-Notify'
Invoke-TestInstall $new -ExpectFailure
Assert-Installer ($calls -contains "register $failWrite" -and (Get-TaskSnapshot) -eq $old) 'Registration failure lost the old plan'
Assert-Installer ($calls -notcontains 'delete eGPU-Guard-2358-Disable') 'Deleted stale task before verification'
$failWrite = $null
$failVerify = 'eGPU-Guard-0823-Disable'
Invoke-TestInstall $new -ExpectFailure
Assert-Installer ($calls -contains "register $failVerify" -and (Get-TaskSnapshot) -eq $old) 'Post-write verification did not roll back'
$failVerify = $null
$failDelete = $disable.TaskName
Invoke-TestInstall $new -ExpectFailure
Assert-Installer ($calls -contains "delete $failDelete" -and (Get-TaskSnapshot) -eq $old) 'Cleanup failure lost the old plan'
$failDelete = $null

foreach ($task in $store.Values) { $task.State = 'Disabled'; $task.Settings.Enabled = $false }
$other = [pscustomobject]@{TaskPath='\'; TaskName='eGPU-Guard-0700-Disable'; State='Ready'; Actions=@(
    [pscustomobject]@{Execute=$disable.Actions[0].Execute; Arguments='-File "D:\Other\eGPU-Guard.ps1" -Action Disable'}
)}
$store[$other.TaskName] = $other
$diagnostic = [pscustomobject]@{TaskPath='\'; TaskName='eGPU-Guard-0600-Disable'; State='Ready'; Actions=@(
    [pscustomobject]@{Execute=$disable.Actions[0].Execute; Arguments=($disable.Actions[0].Arguments -replace '-Action Disable', '-Action Status')}
)}
$store[$diagnostic.TaskName] = $diagnostic
$store['eGPU-Guard-Custom'] = [pscustomobject]@{TaskName='eGPU-Guard-Custom'; TaskPath='\'; Actions=$disable.Actions}
Invoke-TestInstall @{NotifyTime='06:00';DisableTime='07:00'} -ExpectFailure
Assert-Installer ($calls.Count -eq 0) 'Overwrote an unrelated task with a colliding name'
Invoke-TestInstall $new
Assert-Installer ($store.Count -eq 7 -and $store[$other.TaskName] -and $store[$diagnostic.TaskName] -and $store['eGPU-Guard-Custom']) 'Unrelated task removed'
Assert-Installer (-not $store[$disable.TaskName] -and -not $store[$notify.TaskName]) 'Old times survived retiming'
Assert-Installer (@($store.Values | Where-Object State -eq 'Disabled').Count -eq 4) 'Reinstall undid Off'
$updated = $store['eGPU-Guard-0823-Disable']
Assert-Installer ($updated.Actions[0].Arguments.EndsWith('-ScheduledTime 08:23 -ScheduledDays Friday,Monday')) 'Noncanonical schedule'
Assert-Installer ($updated.Triggers[0].At -eq '08:23' -and ($updated.Triggers[0].Days -join ',') -eq 'Friday,Monday') 'Trigger differs from arguments'
Assert-Installer ($store['eGPU-Guard-0805-Notify'].Description -like '*08:05*Friday,Monday*08:23*') 'Reminder description differs from trigger'
Write-Host 'Installer mock tests passed.'
