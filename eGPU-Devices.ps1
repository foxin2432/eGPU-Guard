# Shared by the action script and watcher. Keep discovery read-only. Rank a fresh
# snapshot on every poll because registry entries outlive the actual connections.
function ConvertFrom-GuardPnpText {
    param([string]$Text)
    # Escapes keep this script ASCII for Windows PowerShell 5.1.
    $idLabel = 'Instance ID|\u5b9e\u4f8b\s*ID|\u8bbe\u5907\u5b9e\u4f8b\s*ID'
    $row = $null
    foreach ($line in ($Text -split '\r?\n')) {
        if ($line -match "^\s*(?:$idLabel)\s*[:\uFF1A]\s*(\S.*?)\s*$") {
            if ($row) { $row }
            $row = [pscustomobject]@{
                InstanceId = $Matches[1]; Name = ''; Status = 'Unknown'; ProblemCode = $null
            }
        } elseif (-not $row) {
            continue
        } elseif ($line -match '^\s*(?:Device Description|\u8bbe\u5907\u63cf\u8ff0)\s*[:\uFF1A]\s*(.*?)\s*$') {
            $row.Name = $Matches[1]
        } elseif ($line -match '^\s*(?:Status|\u72b6\u6001)\s*[:\uFF1A]\s*(.*?)\s*$') {
            $row.Status = switch -Regex ($Matches[1]) {
                '^(Started|\u5df2\u542f\u52a8)$' { 'Started' }
                '^(Disabled|\u5df2\u7981\u7528)$' { 'Disabled' }
                '^(Stopped|\u5df2\u505c\u6b62)$' { 'Stopped' }
                '^(Disconnected|\u65ad\u5f00\u8fde\u63a5|\u5df2\u65ad\u5f00(?:\u8fde\u63a5)?)$' { 'Disconnected' }
                '^(Problem|\u95ee\u9898)$' { 'Problem' }
                default { 'Unknown' }
            }
        } elseif ($line -match '\b(\d+)\s*\(0x[0-9A-Fa-f]+\)') {
            $row.ProblemCode = [int]$Matches[1]
        }
    }
    if ($row) { $row }
}

function Get-GuardDisplaySnapshot {
    param([switch]$Connected)
    $arguments = @('/enum-devices', '/class', 'Display')
    if ($Connected) { $arguments += '/connected' }
    $exe = Join-Path $env:SystemRoot 'System32\pnputil.exe'
    try {
        $lines = @(& $exe @arguments 2>&1)
        if ($LASTEXITCODE -ne 0) { return }
        ConvertFrom-GuardPnpText -Text ($lines -join "`n")
    } catch { return }
}

function Get-GuardNodeRank {
    param([string]$Status)
    switch ($Status) {
        'Started'      { return 0 }
        'Disabled'     { return 1 }
        'Stopped'      { return 2 }
        'Problem'      { return 3 }
        'Unknown'      { return 4 }
        default        { return 5 }
    }
}

function Get-GuardNodes {
    param([string]$Prefix, [string]$Description)
    $parents = Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum\PCI' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -like "$Prefix*" }
    $nodes = @(foreach ($parent in $parents) {
        foreach ($inst in (Get-ChildItem -LiteralPath $parent.PSPath -ErrorAction SilentlyContinue)) {
            $vals = Get-ItemProperty -LiteralPath $inst.PSPath -ErrorAction SilentlyContinue
            if (-not $vals) { continue }
            $desc = $vals.DeviceDesc -replace '^@[^;]*;', ''
            if (-not $desc -or $desc.IndexOf($Description, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            [pscustomobject]@{
                InstanceId  = "PCI\$($parent.PSChildName)\$($inst.PSChildName)"
                Desc        = $desc
                ConfigFlags = [int]$vals.ConfigFlags
                HasParams   = Test-Path -LiteralPath "$($inst.PSPath)\Device Parameters"
                ZeroSubsys  = $parent.PSChildName -match 'SUBSYS_00000000(?:&|$)'
                Status      = 'Unknown'
                ProblemCode = $null
                Rank        = 4
            }
        }
    })
    if (-not $nodes.Count) { return }
    $byId = @{}
    foreach ($row in (Get-GuardDisplaySnapshot)) { $byId[$row.InstanceId] = $row }
    foreach ($node in $nodes) {
        $row = $byId[$node.InstanceId]
        if ($row) {
            $node.Status = $row.Status
            $node.ProblemCode = $row.ProblemCode
        }
        # 0x20 means CONFIGFLAG_REINSTALL. It says nothing about a node's identity.
        $node.Rank = Get-GuardNodeRank $node.Status
    }
    $nodes | Sort-Object -Property Rank, ZeroSubsys, InstanceId
}
