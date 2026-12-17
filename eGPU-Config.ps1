<#
    eGPU-Config.ps1  -  load, validate and save the one settings file.

    WHY A SEPARATE FILE
    -------------------
    Times, nights and the device match used to live in the defaults of five different scripts
    plus the installer's parameter list. Changing "23:58" meant either passing flags (which only
    affects tasks registered by that one command) or editing several files and hoping they
    stayed in step. A single file that every process reads is the only version where the
    installed schedule cannot disagree with itself.

    Precedence, highest first:
      1. an explicit command-line parameter  (e.g. install-eGPU-Guard.ps1 -DisableTime 22:30)
      2. a value in eGPU-Guard.config.psd1
      3. the built-in default in this file

    A missing or unreadable config is not an error: the built-in defaults are used, so the kit
    still works when the file is absent. A file with a bad value is treated the same way for
    that one key, and the reason is reported - a typo must never take the schedule down.
#>

function Get-GuardConfigPath {
    param([string]$Root)
    if (-not $Root) { $Root = $PSScriptRoot }
    if (-not $Root -and $PSCommandPath) { $Root = Split-Path -Parent $PSCommandPath }
    return (Join-Path $Root 'eGPU-Guard.config.psd1')
}

function Get-GuardConfigDefaults {
    # The defaults are duplicated in the shipped .psd1 on purpose: the file is a convenience for
    # the user, this table is what the code falls back to when the file is missing or damaged.
    [ordered]@{
        DisableTime      = '23:58'
        NotifyTime       = '23:53'
        Days             = @('Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday')
        MatchDescription = '4070 SUPER'
        MatchVendorId    = '10DE'
        MatchDeviceId    = 'DEV_2783'
        NotifySeconds    = 5
        NotifySound      = $true
        MaxLogBytes      = 1048576
        KeepLogLines     = 500
    }
}

function ConvertTo-GuardTime {
    param($Value)
    if ($Value -is [string] -and $Value -match '\A(?:[01]?[0-9]|2[0-3]):[0-5][0-9]\z') {
        return $Value.PadLeft(5, '0')
    }
    return $null
}

function Resolve-GuardConfig {
    # Validation, loading and saving share one set of rules. Never mutate the caller's values.
    param([Parameter(Mandatory)]$Config)
    $defaults = Get-GuardConfigDefaults
    $fixed = [ordered]@{}
    $problems = @()
    foreach ($key in $defaults.Keys) {
        $value = $Config[$key]
        $errorText = $null
        switch ($key) {
            { $_ -in 'DisableTime', 'NotifyTime' } {
                $value = ConvertTo-GuardTime $value
                if (-not $value) { $errorText = 'must be H:mm or HH:mm (24-hour)' }
            }
            'Days' {
                $days = @()
                foreach ($day in @($value)) {
                    if ($day -isnot [string] -or [Enum]::GetNames([DayOfWeek]) -notcontains $day) {
                        $errorText = "contains '$day' (use full English day names)"
                        break
                    }
                    $name = ([DayOfWeek]$day).ToString()
                    if ($days -notcontains $name) { $days += $name }
                }
                if (-not $errorText -and -not $days.Count) { $errorText = 'must list at least one night' }
                $value = $days
            }
            'MatchDescription' {
                if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value) -or $value -match '["\x00-\x1F]') {
                    $errorText = 'must be nonempty text without double quotes or control characters'
                }
            }
            'MatchVendorId' {
                if ($value -isnot [string] -or $value -notmatch '\A[0-9A-F]{4}\z') { $errorText = 'must be four hex digits, e.g. 10DE' }
            }
            'MatchDeviceId' {
                if ($value -isnot [string] -or $value -notmatch '\ADEV_[0-9A-F]{4}\z') { $errorText = 'must look like DEV_2783' }
            }
            'NotifySound' {
                if ($value -isnot [bool]) { $errorText = 'must be $true or $false' }
            }
            { $_ -in 'NotifySeconds', 'MaxLogBytes', 'KeepLogLines' } {
                $min = if ($key -eq 'MaxLogBytes') { 0 } else { 1 }
                $max = if ($key -eq 'NotifySeconds') { 60 } else { [int]::MaxValue }
                $n = 0
                if ($value -is [array] -or [string]$value -notmatch '\A[0-9]+\z' -or
                    -not [int]::TryParse([string]$value, [ref]$n) -or $n -lt $min -or $n -gt $max) {
                    $errorText = "must be an integer between $min and $max"
                }
                $value = $n
            }
        }
        if ($errorText) {
            $problems += "$key $errorText"
            $value = $defaults[$key]
        }
        $fixed[$key] = $value
    }
    # Recheck the pair AFTER per-field fallback. A default reminder can be too late
    # for a custom disconnect. In that case restore both times as a valid pair.
    if ([string]::CompareOrdinal($fixed.NotifyTime, $fixed.DisableTime) -ge 0) {
        $problems += "NotifyTime ($($fixed.NotifyTime)) must be earlier than DisableTime ($($fixed.DisableTime))"
        $fixed.NotifyTime = $defaults.NotifyTime
        $fixed.DisableTime = $defaults.DisableTime
    }
    return [pscustomobject]@{ Config = $fixed; Problems = $problems }
}

function Test-GuardConfig {
    param([Parameter(Mandatory)]$Config)
    (Resolve-GuardConfig -Config $Config).Problems
}

function Get-GuardConfig {
    # Always returns a complete, validated table. Never throws: a broken config must not stop the
    # nightly disconnect, so every failure falls back to the built-in value and is reported.
    param([string]$Path, [switch]$Quiet)

    $defaults = Get-GuardConfigDefaults
    $config = [ordered]@{}
    foreach ($k in $defaults.Keys) { $config[$k] = $defaults[$k] }

    if (-not $Path) { $Path = Get-GuardConfigPath }
    if (-not (Test-Path -LiteralPath $Path)) { return $config }

    $loaded = $null
    try {
        $loaded = Import-PowerShellDataFile -LiteralPath $Path -ErrorAction Stop
    } catch {
        if (-not $Quiet) { Write-Warning "could not read $Path ($($_.Exception.Message)) - using built-in defaults" }
        return $config
    }
    if ($null -eq $loaded) { return $config }

    foreach ($k in @($loaded.Keys)) {
        if ($defaults.Keys -notcontains $k) {
            if (-not $Quiet) { Write-Warning "unknown setting '$k' in $Path - ignored" }
            continue
        }
        $config[$k] = $loaded[$k]
    }

    $result = Resolve-GuardConfig -Config $config
    if (-not $Quiet) {
        foreach ($p in $result.Problems) { Write-Warning "$Path : $p - using built-in defaults for affected settings" }
    }
    return $result.Config
}

function ConvertTo-GuardConfigText {
    # Writes the file by hand instead of with ConvertTo-Json: this file is meant to be opened and
    # edited by a human, so it keeps its comments, its alignment and its layout on every save.
    param([Parameter(Mandatory)]$Config)

    $result = Resolve-GuardConfig -Config $Config
    if ($result.Problems.Count) { throw ($result.Problems -join '; ') }
    $Config = $result.Config
    $q = { param($s) "'" + ([string]$s -replace "'", "''") + "'" }
    $days = (@($Config.Days) | ForEach-Object { & $q $_ }) -join ', '
    $sound = if ([bool]$Config.NotifySound) { '$true' } else { '$false' }

    $lines = @(
        '<#',
        '    eGPU-Guard settings.',
        '',
        '    Edit this file, then re-run install-eGPU-Guard.ps1 so the scheduled tasks pick the new',
        '    times up. Anything left out falls back to the built-in default.',
        '',
        '    Or just double-click eGPU-Switch.cmd and choose "7  Settings" - it edits this file for you.',
        '',
        '    DisableTime      when the eGPU is disconnected (24-hour HH:mm)',
        '    NotifyTime       when the reminder window appears; must be earlier than DisableTime',
        '    Days             the nights to act on (English day names)',
        '    MatchDescription part of the GPU name shown by Windows, e.g. 4070 SUPER or RX 7900',
        '    MatchVendorId    the PCI vendor id without VEN_, e.g. 10DE (NVIDIA) or 1002 (AMD)',
        '    MatchDeviceId    the PCI device id, the DEV_xxxx part of the hardware id',
        '    NotifySeconds    how long the reminder stays on screen',
        '    NotifySound      play a sound with the reminder',
        '    MaxLogBytes      trim the log once it passes this size; 0 disables trimming',
        '    KeepLogLines     how many lines to keep when trimming',
        '#>',
        '@{',
        ('    DisableTime      = {0}' -f (& $q $Config.DisableTime)),
        ('    NotifyTime       = {0}' -f (& $q $Config.NotifyTime)),
        ('    Days             = @({0})' -f $days),
        ('    MatchDescription = {0}' -f (& $q $Config.MatchDescription)),
        ('    MatchVendorId    = {0}' -f (& $q $Config.MatchVendorId)),
        ('    MatchDeviceId    = {0}' -f (& $q $Config.MatchDeviceId)),
        ('    NotifySeconds    = {0}' -f [int]$Config.NotifySeconds),
        ('    NotifySound      = {0}' -f $sound),
        ('    MaxLogBytes      = {0}' -f [int]$Config.MaxLogBytes),
        ('    KeepLogLines     = {0}' -f [int]$Config.KeepLogLines),
        '}'
    )
    return ($lines -join "`r`n") + "`r`n"
}

function Save-GuardConfig {
    # Atomic: a crash mid-write leaves the previous config intact, never half a file that would
    # make every subsequent run fall back to defaults without saying so.
    param([Parameter(Mandatory)]$Config, [string]$Path)

    if (-not $Path) { $Path = Get-GuardConfigPath }
    $text = ConvertTo-GuardConfigText -Config $Config
    $tmp = "$Path.tmp"
    # WriteAllText, not Set-Content: Set-Content appends its own newline to the single value, so
    # every save would grow the file by a blank line. The BOM is kept on purpose - Windows
    # PowerShell 5.1 reads a BOM-less file as ANSI, which mangles any non-ASCII the user typed.
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($tmp, $text, $enc)
    try {
        if (Test-Path -LiteralPath $Path) {
            [System.IO.File]::Replace($tmp, $Path, $null)
        } else {
            Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
        }
    } catch {
        Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
    }
    return $Path
}
