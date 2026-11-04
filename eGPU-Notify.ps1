<#
    eGPU-Notify.ps1  -  desktop reminder shown in the interactive user session.

    WHY THIS DOES NOT USE A WINRT TOAST ANY MORE
    --------------------------------------------
    It used to build a ToastNotification and show it through
    ToastNotificationManager.CreateToastNotifier(<AUMID>).Show(). On this machine that logged
    "toast shown" every night at 23:50 and nothing ever appeared on screen - because Show()
    returns success for an AUMID that is not registered as a Start Menu shortcut for the
    current user, and Windows then drops the notification silently. No exception, no error
    code, no way to detect it from the caller.

    So the reminder is now a WPF window that this script draws itself. It needs nothing from
    the notification stack: no AUMID, no registration, no Focus Assist cooperation. If the
    process can show a window in the user's session, the reminder is visible. It is also
    click-through-free, always on top, and positions itself in the bottom-right corner of the
    working area, which is where a reminder is expected to be.

    A sound is played when it appears. The window closes itself after -Seconds, or immediately
    on click or Esc, so it can never be left behind on the desktop.

    Runs under powershell.exe (STA). Reported exit codes: 0 shown, 1 failed.
#>
[CmdletBinding()]
param(
    [string]$Title = 'eGPU Guard',

    # Left empty on purpose: the reminder text is built from the configured disconnect time and
    # device name below, so it can never announce a time that differs from the task's.
    [string]$Body = '',
    [string]$Hint = 'Click anywhere to dismiss - or leave it, it closes by itself.',

    # How long the window stays up before closing itself. Short on purpose: the reminder is
    # meant to be noticed, not to sit on the desktop. Raise it with -Seconds if you would
    # rather it stayed longer.
    [int]$Seconds = 5,

    [switch]$NoSound,

    # By default the reminder is SKIPPED when tonight's disconnect would not do anything: no
    # matching eGPU at all, or one that is present but not running (dock off, tunnel down, already
    # stopped). A node left in the registry is not a connected card.
    #
    # Without this the window appears every night regardless, announcing a disconnect that is
    # not going to happen, so the reminder and the actual behaviour contradict each other.
    #
    # Skipping is the default rather than something the caller opts into, so the scheduled task
    # needs no extra argument. That also means the behaviour cannot be left half-applied by an
    # unregistered task. Pass -Always to force the window regardless.
    #
    # The check is DELEGATED to eGPU-Guard.ps1 -Action Check rather than reimplemented here: it
    # asks whether tonight's disconnect would actually do anything, which keeps the device
    # matching rule (-MatchDescription / -MatchDeviceId / -MatchVendorId) in exactly one place.
    # "Is a node present?" would be the wrong question - see the note at the call site.
    [switch]$Always,

    [string]$LogFile = "$env:ProgramData\eGPU-Guard\eGPU-Guard.log"
)

$ErrorActionPreference = 'Continue'

# Reminder length, sound and wording come from eGPU-Guard.config.psd1, so changing the schedule
# in one place changes what the reminder says. Values passed on the command line still win.
. (Join-Path $PSScriptRoot 'eGPU-Config.ps1')
$config = Get-GuardConfig
if (-not $PSBoundParameters.ContainsKey('Seconds')) { $Seconds = [int]$config.NotifySeconds }
if (-not $PSBoundParameters.ContainsKey('NoSound')) { $NoSound = -not [bool]$config.NotifySound }
if (-not $PSBoundParameters.ContainsKey('Body')) {
    $Body = '{0} will stop the {1}. Save your work / close games now.' -f $config.DisableTime, $config.MatchDescription
}

function Write-Log {
    param([string]$Level = 'INFO', [string]$Message)
    $line = '{0} [{1}] Notify {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    try {
        $dir = Split-Path -Parent $LogFile
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
    } catch { }
}

function Start-ReminderSound {
    # Prefer the system notification wav; fall back to the built-in Exclamation sound. Both are
    # played asynchronously so a slow or missing audio device cannot delay the window.
    # The player is kept in a script-scope variable on purpose: Play() is asynchronous and a
    # collected SoundPlayer cuts the sound off mid-way.
    $script:SoundPlayer = $null
    try {
        $wav = Join-Path $env:SystemRoot 'Media\Windows Notify System Generic.wav'
        if (Test-Path -LiteralPath $wav) {
            $script:SoundPlayer = New-Object System.Media.SoundPlayer $wav
            $script:SoundPlayer.Play()
            return 'wav'
        }
    } catch { }
    try {
        [System.Media.SystemSounds]::Exclamation.Play()
        return 'system'
    } catch { }
    return 'none'
}

if (-not $Always) {
    # Tonight's disconnect may have been skipped with `eGPU-Guard.ps1 -Action Pause`. Reminding
    # about something that is not going to happen is the exact contradiction this check exists
    # to prevent, so the pause marker is honoured here as well.
    #
    # Same file and same one-line date format as eGPU-Guard.ps1 (state\pause). If that format
    # ever changes, both read sites must change together.
    $pausePath = Join-Path (Split-Path -Parent $LogFile) 'state\pause'
    if (Test-Path -LiteralPath $pausePath) {
        $stamp = $null
        try { $stamp = (Get-Content -LiteralPath $pausePath -Raw -ErrorAction Stop).Trim() } catch { }
        if ($stamp -eq (Get-Date).ToString('yyyy-MM-dd')) {
            Write-Log -Message 'tonight is paused (-Action Pause) - reminder skipped'
            exit 0
        }
    }

    $base = $PSScriptRoot
    if (-not $base -and $PSCommandPath) { $base = Split-Path -Parent $PSCommandPath }
    $guard = if ($base) { Join-Path $base 'eGPU-Guard.ps1' } else { $null }

    if (-not $guard -or -not (Test-Path -LiteralPath $guard)) {
        # Fail OPEN: a missing helper must not silently cancel the reminder.
        Write-Log -Level 'WARN' -Message 'cannot check for the eGPU (eGPU-Guard.ps1 not found) - showing the reminder anyway'
    } else {
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        # Double quotes are required: Windows strips " but not ', so a single-quoted path would
        # be taken literally, apostrophes included, and the child would fail to start.
        #
        # -Action Check, not Status: the question is not "is there a device node?" but "would
        # tonight's disconnect actually do anything?". Those differ. The node survives in the
        # registry after the dock is switched off, so Status answers "present" (exit 0) on a
        # night with no GPU attached - which is how the reminder got shown on 2026-11-03 while
        # the 23:58 action correctly found nothing to do.
        $argLine = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action Check' -f $guard
        $rc = $null
        try {
            $proc = Start-Process -FilePath $ps -WindowStyle Hidden -Wait -PassThru -ArgumentList $argLine
            $rc = $proc.ExitCode
        } catch {
            Write-Log -Level 'WARN' -Message "device check failed ($($_.Exception.Message)) - showing the reminder anyway"
        }
        # eGPU-Guard.ps1 -Action Check: 0 = the disconnect would act now, 2 = no device node,
        # 3 = the device is there but not running (or already disabled), 5 = the safety guards
        # would refuse. Everything except 0 means "nothing to warn about".
        # A crash or an unexpected code fails OPEN, so a bug here cannot silently cancel the
        # reminder on a night when it was needed.
        if ($rc -eq 2 -or $rc -eq 3 -or $rc -eq 5) {
            Write-Log -Message "nothing would be disconnected tonight (check exit=$rc) - reminder skipped (pass -Always to show it anyway)"
            exit 0
        }
    }
}

Write-Log -Message 'reminder starting'

# A window can only appear in an interactive session. If this somehow runs in session 0
# (SYSTEM), say so instead of pretending the user was reminded.
if ($null -ne $env:SESSIONNAME -and $env:SESSIONNAME -eq 'Services') {
    Write-Log -Level 'ERROR' -Message 'no interactive desktop (session 0) - a window cannot be shown here'
    exit 1
}

if ($NoSound) {
    Write-Log -Message 'sound disabled by -NoSound'
} else {
    $how = Start-ReminderSound
    if ($how -eq 'none') { Write-Log -Level 'WARN' -Message 'could not play a sound' }
    else { Write-Log -Message "sound played ($how)" }
}

try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop

    $window = New-Object Windows.Window
    $window.Title = $Title
    $window.WindowStyle = 'None'
    $window.ResizeMode = 'NoResize'
    $window.AllowsTransparency = $true
    $window.Background = [Windows.Media.Brushes]::Transparent
    $window.ShowInTaskbar = $false
    $window.Topmost = $true
    $window.Width = 360
    $window.SizeToContent = 'Height'
    $window.WindowStartupLocation = 'Manual'

    $border = New-Object Windows.Controls.Border
    $border.CornerRadius = [Windows.CornerRadius]::new(10)
    $border.BorderThickness = [Windows.Thickness]::new(1)
    $border.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString('#40FFFFFF')
    $border.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#F2202020')
    $border.Padding = [Windows.Thickness]::new(16, 14, 16, 14)
    $border.Margin = [Windows.Thickness]::new(10)

    $stack = New-Object Windows.Controls.StackPanel

    $t = New-Object Windows.Controls.TextBlock
    $t.Text = $Title
    $t.FontSize = 15
    $t.FontWeight = [Windows.FontWeights]::SemiBold
    $t.Foreground = [Windows.Media.Brushes]::White
    $t.TextWrapping = 'Wrap'
    $null = $stack.Children.Add($t)

    $b = New-Object Windows.Controls.TextBlock
    $b.Text = $Body
    $b.FontSize = 12.5
    $b.Margin = [Windows.Thickness]::new(0, 8, 0, 0)
    $b.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFEDEDED')
    $b.TextWrapping = 'Wrap'
    $null = $stack.Children.Add($b)

    $h = New-Object Windows.Controls.TextBlock
    $h.Text = $Hint
    $h.FontSize = 10.5
    $h.Margin = [Windows.Thickness]::new(0, 10, 0, 0)
    $h.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#FF9A9A9A')
    $h.TextWrapping = 'Wrap'
    $null = $stack.Children.Add($h)

    $border.Child = $stack
    $window.Content = $border

    # Closing on click or Esc. Closing directly is enough: ShowDialog returns to this script.
    $window.Add_MouseLeftButtonUp({ $window.Close() })
    $window.Add_KeyDown({ if ($_.Key -eq 'Escape') { $window.Close() } })

    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds([Math]::Max(3, $Seconds))
    $timer.Add_Tick({ $timer.Stop(); $window.Close() })

    # Position once the window has been measured: with SizeToContent the height is only known
    # after layout, and using a guessed height would place it off the bottom edge.
    $window.Add_Loaded({
        $window.UpdateLayout()
        $h_ = $window.ActualHeight
        $w_ = $window.ActualWidth
        $area = [Windows.SystemParameters]::WorkArea
        $left = $area.Right - $w_ - 16
        $top = $area.Bottom - $h_ - 16
        if ($left -lt $area.Left) { $left = $area.Left }
        if ($top -lt $area.Top) { $top = $area.Top }
        $window.Left = $left
        $window.Top = $top
        $timer.Start()
    })

    $null = $window.ShowDialog()
    Write-Log -Message "reminder shown and dismissed: $Body"
    exit 0
} catch {
    Write-Log -Level 'ERROR' -Message "could not show the reminder window: $($_.Exception.Message)"
    exit 1
}
