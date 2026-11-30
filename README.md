# eGPU-Guard

Scheduled shutdown and automatic startup of a USB4 / Thunderbolt eGPU on Windows.

Windows-only PowerShell. No dependencies, no install footprint, no background CPU cost when
no eGPU is attached.

[中文说明](#中文说明) &nbsp;|&nbsp; [Design notes](docs/DESIGN.md) &nbsp;|&nbsp; [MIT License](LICENSE)

---

## The problem it solves

A dorm or shared flat has scheduled power cuts. A desktop-class GPU in an external dock is
still powered on when that happens, and an abrupt power loss on a live PCIe device is a good
way to end up with a corrupted driver state, a `Code 43`, or a boot that hangs on the GPU.

So the GPU has to be cleanly stopped *before* the power goes away, and brought back up
automatically afterwards — without having to remember to do either.

`eGPU-Guard` registers a small set of Windows scheduled tasks that do exactly that:

* **23:53** — a reminder window appears in the bottom-right corner with a sound, and closes
  itself after a few seconds. It is shown **only if the disconnect would actually do something**:
  no eGPU attached, or one that is not running (dock off, tunnel down, already stopped), and it
  stays quiet.
* **23:58** — the eGPU is disabled cleanly (`pnputil /disable-device`), and the desktop moves
  to the integrated GPU.
* **On every boot** — the eGPU is enabled automatically as early as Windows allows, and the
  watcher **exits as soon as it is running**. There is no permanent background process: once
  the GPU is up there is nothing left to do.

Every part of it can be turned off or retimed. It is a scheduler around `pnputil`, nothing
more.

## Requirements

| | |
|---|---|
| OS | Windows 10 1809+ / Windows 11 |
| PowerShell | 5.1 (in-box) or PowerShell 7+ |
| Privileges | Administrator, for installing, and for the actions themselves |
| Hardware | Any eGPU that Windows exposes as a PCI device |

Verified on a ThinkBook 14+ 2024 (TGX / USB4 port) with a Minisforum DEG1 dock and an RTX 4070
SUPER. It should work with any dock, but the device-matching defaults are NVIDIA-specific —
see [Adapting to other hardware](#adapting-to-other-hardware).

## Install

Clone anywhere — the scripts locate their companions relative to themselves.

```powershell
git clone https://github.com/foxin2432/eGPU-Guard.git
cd eGPU-Guard
```

Open an **elevated** PowerShell and register the tasks:

```powershell
.\install-eGPU-Guard.ps1
```

That is the whole install: the defaults (23:53 reminder, 23:58 disconnect, Sunday-Thursday,
RTX 4070 SUPER) come from `eGPU-Guard.config.psd1`. Elevation is not optional: three tasks run
as `SYSTEM`, and Windows refuses to register a `SYSTEM` principal without administrator rights.

## Settings

Everything tunable lives in one file, `eGPU-Guard.config.psd1`, and the scripts read it at
runtime. There is no second copy of these values in the code, so the installed schedule cannot
disagree with what a script thinks the schedule is.

```powershell
@{
    DisableTime      = '23:58'        # when the eGPU is disconnected
    NotifyTime       = '23:53'        # when the reminder appears (must be earlier)
    Days             = @('Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday')
    MatchDescription = '4070 SUPER'   # part of the name Windows shows
    MatchVendorId    = '10DE'         # PCI vendor id: 10DE NVIDIA, 1002 AMD, 8086 Intel
    MatchDeviceId    = 'DEV_2783'     # the DEV_xxxx part of the hardware id
    NotifySeconds    = 5              # how long the reminder stays on screen
    NotifySound      = $true
    MaxLogBytes      = 1048576        # trim the log past this size; 0 disables
    KeepLogLines     = 500
}
```

Two ways to change it:

* **Edit the file**, then re-run `install-eGPU-Guard.ps1` (elevated) so the tasks pick the new
  times up. Command-line flags still work and win over the file for that one run:
  `.\install-eGPU-Guard.ps1 -DisableTime 22:30 -NotifyTime 22:25`.
* **Use the menu**: double-click `eGPU-Switch.cmd`, choose `7  Settings`. It shows the current
  values, validates what you type, writes the file, and offers to re-register the tasks for you
  (one admin prompt).

Validation is not cosmetic: a time is checked for `HH:mm` format, the reminder must be earlier
than the disconnect, day names must be English, and the device ids must look like hex. Anything
invalid is reported and the previous value is kept — a typo can never silently take the schedule
down. A missing or unreadable file falls back to the built-in defaults.

Task names carry the time they fire (`eGPU-Guard-2358-Disable`), and re-running the installer
removes any `eGPU-Guard-*` task that is no longer part of the schedule. Retiming therefore cannot
leave the old task behind to fire as well.

## Usage

```powershell
# Stop the GPU now (manual: the watcher is allowed to bring it back)
.\eGPU-Guard.ps1 -Action Disable

# Stop it and keep it down until the next boot
.\eGPU-Guard.ps1 -Action Disable -Force -StayDown

# Bring it up now, and cancel any stay-down window
.\eGPU-Guard.ps1 -Action Resume

# Show what Windows currently thinks
.\eGPU-Guard.ps1 -Action Status

# Skip tonight's disconnect only (expires by itself at midnight, no admin needed)
.\eGPU-Guard.ps1 -Action Pause
.\eGPU-Guard.ps1 -Action Unpause

# Stop / restart the whole schedule (asks for admin once; reversible)
.\eGPU-Guard.ps1 -Action Off
.\eGPU-Guard.ps1 -Action On
```

Or double-click `eGPU-Switch.cmd` for a menu with the same choices:

```
  1  Skip tonight only        (expires at midnight by itself)
  2  Cancel the skip
  3  Turn the whole schedule OFF
  4  Turn the whole schedule ON
  5  Show status
  7  Settings                 (times, nights, GPU match)
```

The menu shows the real schedule ("Tonight: will run at 23:58 (...)") read from the config file,
not a hard-coded string.

### Actions

| Action | What it does |
|---|---|
| `Disable` | `pnputil /disable-device` on the matching eGPU |
| `Enable` | Scans the bus and enables the device if present but not started |
| `Resume` | Clears the stay-down window and enables the device — no reboot needed |
| `Restart` | Removes the node and rescans. **Manual use only** — see below |
| `Status` | Prints the device state, whether a monitor is attached, whether tonight would disconnect anything, and why it is not restartable |
| `Check` | Answers "would tonight actually disconnect anything?" through the exit code, with no side effects. This is what the reminder asks |
| `Pause` | Skips **tonight's** scheduled disconnect. Needs no admin; expires at midnight |
| `Unpause` | Cancels a pending skip |
| `Off` | Disables every scheduled task. Needs admin, reversible |
| `On` | Re-enables them |

#### Why the pause expires by itself

`Pause` writes today's date to `state\pause`. The nightly task compares it to *today's* date
and skips only on a match, deleting the marker when it is from another day. A one-night skip
therefore cannot quietly turn into a permanent one — the failure mode that would matter most
here, because the machine would simply stop disconnecting and nothing would say so.

A manual `-Action Disable` is **not** blocked by a pause: it is an explicit request. Only the
scheduled run honours it, and `-StayDown` (passed by the nightly task and by nothing else) is
what tells the two apart. The reminder is skipped as well — announcing a disconnect that
is not going to happen is exactly the contradiction the reminder check exists to prevent.

`Off` disables the tasks instead of unregistering them, so every trigger and argument survives
and `On` restores the schedule exactly as it was.

### Switches

| Switch | Effect |
|---|---|
| `-Force` | Waives the *external display is attached* warning. The *only active display adapter* guard is **never** waivable |
| `-StayDown` | Keeps the device down until the next boot (this is what the nightly task uses) |
| `-Toast` | Shows the result in the bottom-right reminder window |
| `-LogFile <path>` | Overrides the log location |

### Exit codes

| Code | Meaning |
|---|---|
| 0 | OK, or nothing to do |
| 2 | Device not present |
| 3 | Device already in the requested state |
| 4 | Operation failed |
| 5 | Refused by a safety check |
| 6 | Needs administrator rights and the prompt was refused |

For `-Action Check` the same numbers answer a different question — 0 means "the nightly
disconnect would act now", and 2 / 3 / 5 mean "nothing would happen tonight", which is what makes
the reminder stay quiet.

## Uninstall

```powershell
.\uninstall-eGPU-Guard.ps1              # removes the tasks and the state directory
.\uninstall-eGPU-Guard.ps1 -KeepLogs    # keeps C:\ProgramData\eGPU-Guard for inspection
```

The installer never touches the registry or the device state, so removal is complete. Nothing
is left behind except the log directory, and only if you ask for it.

## Logs

Everything is appended to `C:\ProgramData\eGPU-Guard\eGPU-Guard.log`, one line per event, with
the decision and its reason:

```
2026-10-15 09:50:09 [INFO] Enable ----- start (pid=17316, user=DESKTOP-XXXXXXX$)
2026-10-15 09:50:10 [INFO] Watch state -> Disconnected [PCI\VEN_10DE&DEV_2783&...]
2026-10-15 09:50:10 [INFO] Watch tunnel still coming up - waiting, node left intact
```

The log trims itself. At startup — once per process, not once per line — a process checks the
file size and, if it passed `-MaxLogBytes` (1 MB by default), rewrites it as a one-line header
followed by the last `-KeepLogLines` entries (500 by default):

```
# log trimmed: kept the last 500 of 4213 lines (was 1102 KB)
2026-10-23 09:52:46 [WARN] Watch still Unknown after 46s - needs a dock power cycle; node left intact
```

Trimmed by whole lines and never by bytes, because a byte cut would leave a torn entry. The
rewrite is atomic on NTFS, so a reader running at the same moment sees either the whole old file
or the whole new one. If the file cannot be replaced — it is open in another program, for
instance — the trim is skipped with a `WARN` and the action still runs: housekeeping must never
break the job. `-MaxLogBytes 0` disables trimming.

## How it works

Six scripts, one settings file, four tasks.

| Script | Role |
|---|---|
| `eGPU-Guard.ps1` | All actions. Runs and exits. |
| `eGPU-Watch.ps1` | Boot-time helper: enables the device, then exits. |
| `eGPU-Notify.ps1` | The reminder window. |
| `eGPU-Switch.ps1` / `.cmd` | Optional menu: skip / off / on / status, and the settings editor. |
| `eGPU-Config.ps1` | Loads, validates and saves `eGPU-Guard.config.psd1`. |
| `eGPU-Guard.config.psd1` | The settings: times, nights, device match, log limits. |

| Task | Trigger | Principal |
|---|---|---|
| `eGPU-Guard-2353-Notify` | Weekly, Sun–Thu 23:53 | interactive user |
| `eGPU-Guard-2358-Disable` | Weekly, Sun–Thu 23:58 | `SYSTEM` |
| `eGPU-Guard-Boot-Enable` | At boot +2 min, at logon +2 min | `SYSTEM` |
| `eGPU-Guard-Watch` | At boot +3 s, at logon +3 s; exits once the GPU is up | `SYSTEM` |

Task names carry the time they fire, and the installer removes any `eGPU-Guard-*` task that is
no longer part of the schedule — so retiming can never leave the old task behind to fire twice.

`Boot-Enable` sits two minutes back on purpose: the watcher owns the job from boot+3 s, so the
fallback must not compete with it. It only matters if the watcher never started at all.

### Design notes

These are the non-obvious decisions, each one the result of a failure that is documented in
the code. The full reasoning is in [docs/DESIGN.md](docs/DESIGN.md).

**The watcher only ever enables. It never removes a device node.** An earlier version answered
a failed device start with `remove-device` + `scan-devices`. That is actively harmful: if the
USB4 tunnel has not finished training, removing the node makes the GPU disappear for the rest
of the boot. Enabling is safe and reversible; deleting a node is neither. A device that
genuinely failed to start needs a physical dock power cycle, so the watcher waits and leaves
the node alone.

**A deliberate stop is not the same as a fault.** The nightly disable and the watcher have
opposite goals — one stops the GPU, the other exists to start it. Without coordination the
watcher undoes the disconnect within seconds. `-StayDown` writes a marker recording the boot
time it was created in, so it expires by itself on the next boot and a manual disable still
gets recovered automatically.

**Opting out is a date, not a switch you must remember to undo.** `-Action Pause` writes today's
date, and the nightly run skips only on an exact match, deleting the marker when it is from
another day — so one skipped night cannot quietly become a permanent one. A manual `Disable` is
never blocked by it: `-StayDown`, which only the nightly task passes, is what separates "the
schedule" from "an explicit request". `Off` disables the tasks rather than unregistering them,
so `On` restores the schedule exactly.

**Retries escalate: 5, 10, 20, 30, 60 s.** Not one flat 10-minute nap. A single failed attempt
used to cost 600 s of sleeping while the GPU had long since become usable, which is what made
reconnecting after a boot feel slow.

**Single instance via an exclusive file handle.** A PID-in-a-file lock is unsafe because PIDs
are reused: a stale PID then blocks the watcher forever. An exclusive `FileShare.None` handle
is released by the kernel when the process dies, so it can never go stale.

**One settings file, read at runtime.** Times and the device match used to sit in the defaults of
five scripts, so retiming meant flags that the next install silently reverted, or edits that had
to stay in step by hand. Now `eGPU-Guard.config.psd1` is the only copy, every process reads it,
and a bad value falls back alone with a reason instead of taking the schedule down. See
[docs/DESIGN.md](docs/DESIGN.md) §20.

**No child processes.** Every action is one in-process `pnputil` call. Spawning
`powershell.exe` per attempt is what made boot feel heavy.

**Absence costs one registry read.** With no eGPU attached, nothing but a registry lookup runs.
A machine without the dock sees no measurable load.

**`pnputil` output is parsed language-independently.** Only the status *values* are stable
across locales; the labels are not. The parser matches value tokens plus numeric problem codes,
and falls back to a code-point table, so it works on an English or a Chinese Windows alike.

## Adapting to other hardware

Set the three match values in `eGPU-Guard.config.psd1` — `MatchDescription`, `MatchVendorId` and
`MatchDeviceId` — and every script follows, including the watcher, which used to keep its own
hard-coded copy of the PCI prefix. Then re-run the installer once.

```powershell
.\eGPU-Guard.ps1 -Action Status -MatchDescription 'RX 7900' -MatchVendorId 1002 -MatchDeviceId 'DEV_744C'
```

Command-line parameters exist too, for a one-off check; the file is what the scheduled tasks see.

Find your own IDs with:

```powershell
pnputil /enum-devices /class Display
```

`DEV_2783` is the RTX 4070 SUPER. `DEV_xxxx` is the PCI device ID of yours, and the vendor id is
the `VEN_xxxx` part of the same hardware id (`10DE` NVIDIA, `1002` AMD, `8086` Intel). Only the
device *node* is touched, so any GPU that Windows exposes the same way works; the guard does not
assume NVIDIA except for the shipped defaults.

### Tuning the watcher

`eGPU-Watch.ps1` exposes its cadence as parameters:

| Parameter | Default | Meaning |
|---|---|---|
| `-IntervalSeconds` | 4 | Steady-state poll once the device is up |
| `-BurstSeconds` | 120 | Fast-poll window right after the watcher starts |
| `-IdleIntervalSeconds` | 20 | Poll cadence while no eGPU is attached |
| `-AbsentScanSeconds` | 300 | Rescan interval once fully idle |
| `-BackoffSeconds` | 5,10,20,30,60 | Escalating delay after a failed enable |
| `-TransientGraceSeconds` | 45 | How long to wait before logging that a dock power cycle is needed |
| `-StopWhenRunning` | on | Exit as soon as the GPU is up instead of staying resident |
| `-IdleExitMinutes` | 30 | Hard cap on how long it stays resident if the GPU never appears |

The installer passes none of these, so edit the defaults or change the task arguments.

`eGPU-Notify.ps1` (the nightly reminder) takes `-Seconds` (how long the window stays up,
default 5), `-NoSound`, `-Always` (show it even when nothing would be disconnected), and `-Title` /
`-Body` for the text.

## Troubleshooting

**The GPU does not come back after boot.**
Make sure the dock's PSU switch is left **on**. This is a hardware constraint, not a software
one — see the next section. Then check the log for the last `state ->` line.

**The nightly disconnect does not happen.**
Check that the task arguments end with `-Force -StayDown`. Without `-Force` the preflight sees
the monitor attached to the GPU and refuses (exit 5) — silently, from the scheduler's point of
view.

If the log says `device is not started (status=Disconnected) - nothing to disable` while the GPU
is clearly running, look for a `nodes=2 … ignored=1` line next to it: the same card enumerated
twice, and the tool used to pick the leftover node. The duplicate carries a zero subsystem id
(`SUBSYS_00000000`) and `configFlags=0x20`. Current versions rank the nodes and ignore it; if you
are on an older one, update. Nothing needs cleaning up — the leftover is harmless once ignored.

**The GPU disappears from Device Manager entirely.**
A `remove-device` was issued while the tunnel was not up. Power-cycle the dock (PSU off for at
least 10 s) and, if this happened without you running `-Action Restart`, please open an issue:
the watcher is not supposed to be able to do that.

**`Code 43` (`CM_PROB_FAILED_POST_START`).**
Not fixable in software. Neither a rescan nor an enable will clear it; only a dock power cycle
or a full cold boot will. If it recurs, suspect the dock, its power supply, or the cable.

### Why "hot-plug" and "auto-start on boot" do not work

Worth understanding before you file a bug, because it is the single most common expectation:

A USB4 eGPU is reached through a PCIe tunnel that has to be trained. The dock in this setup has
no standby power before its PSU is switched on (`ATX PS_ON`), so the host cannot see it during
POST — there is nothing to enumerate yet. By the time the tunnel is up, firmware has long since
finished, and no software can retroactively make the firmware wait.

The reliable arrangement is therefore:

* keep the dock's PSU switch **on**, so the tunnel trains during POST;
* let `eGPU-Guard` do the enabling when Windows is ready.

The physical press of the power button cannot be removed in software.

## Contributing

Issues and pull requests are welcome. The most useful bug report includes the relevant part of
`C:\ProgramData\eGPU-Guard\eGPU-Guard.log` (it records the decision and its reason) plus your
Windows build.

CI runs a syntax check on every script. The scripts are deliberately **pure ASCII** — localized
strings are built from code points — so please keep it that way; a non-ASCII literal written
into these files has broken parsing before.

## License

[MIT](LICENSE) © 2026 foxin2432

---

# 中文说明

在 Windows 上按计划断开 USB4 / 雷电外接显卡，并在开机后自动恢复。

纯 PowerShell，无第三方依赖，不装驱动、不改注册表；**没接显卡时后台开销为零**。

## 解决什么问题

宿舍或合租房会定时断电。断电时扩展坞里的台式显卡还在通电，而 PCIe 设备被直接断电很容易
导致驱动状态损坏、`Code 43`，甚至开机卡在显卡上。

所以必须在断电**之前**干净地停掉显卡，断电之后再自动恢复——而且这两件事都不能靠人记得。

`eGPU-Guard` 注册几个 Windows 计划任务来完成：

* **23:53** — 右下角弹出提醒窗口并播放提示音，几秒后自动关闭。**只有今晚真的会断开时才弹**：
  没接显卡、或者显卡没在运行（扩展坞没通电、隧道没起来、已经停用），都不弹。
* **23:58** — 用 `pnputil /disable-device` 干净地禁用外接显卡，桌面自动回到核显。
* **每次开机** — 显卡已接上但未启动时，Windows 一允许就自动启用；**显卡起来后看门狗立即
  退出**，不留下常驻进程——显卡正常运行后它已无事可做。

所有时间点、星期和显卡匹配都集中在 `eGPU-Guard.config.psd1` 一个文件里，也可以随时关掉。
它本质上是 `pnputil` 外面套了一层调度。

## 环境要求

| | |
|---|---|
| 系统 | Windows 10 1809+ / Windows 11 |
| PowerShell | 5.1（系统自带）或 PowerShell 7+ |
| 权限 | 安装与执行动作都需要管理员权限 |
| 硬件 | 任何被 Windows 识别为 PCI 设备的外接显卡 |

已在 ThinkBook 14+ 2024（TGX / USB4 口）+ Minisforum DEG1 扩展坞 + RTX 4070 SUPER 上验证。
原则上任何扩展坞都可用，但设备匹配的默认值是 NVIDIA 专用的，见
[适配其他硬件](#适配其他硬件)。

## 安装

clone 到任意位置即可——脚本按自身所在目录定位同目录文件，不依赖绝对路径。

```powershell
git clone https://github.com/foxin2432/eGPU-Guard.git
cd eGPU-Guard
```

用**管理员** PowerShell 注册计划任务：

```powershell
.\install-eGPU-Guard.ps1
```

这就是全部：默认值（23:53 提醒、23:58 断开、周日到周四、RTX 4070 SUPER）来自
`eGPU-Guard.config.psd1`。管理员权限是必需的：其中三个任务以 `SYSTEM` 身份运行，而 Windows
不允许非管理员注册 `SYSTEM` 主体。

## 设置

所有可调项都在 `eGPU-Guard.config.psd1` 一个文件里，各脚本运行时读取它。代码里不再保留第二
份同样的数值，所以"实际注册的计划"和"脚本以为的计划"不可能对不上。

```powershell
@{
    DisableTime      = '23:58'        # 断开显卡的时间
    NotifyTime       = '23:53'        # 弹出提醒的时间（必须早于断开）
    Days             = @('Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday')
    MatchDescription = '4070 SUPER'   # Windows 显示的显卡名的一部分
    MatchVendorId    = '10DE'         # PCI 厂商 ID：10DE 英伟达、1002 AMD、8086 英特尔
    MatchDeviceId    = 'DEV_2783'     # 硬件 ID 里的 DEV_xxxx 部分
    NotifySeconds    = 5              # 提醒窗口停留秒数
    NotifySound      = $true
    MaxLogBytes      = 1048576        # 日志超过这个大小就裁剪；0 表示不裁剪
    KeepLogLines     = 500
}
```

改法有两种：

* **直接改文件**，然后用管理员 PowerShell 重跑一次 `install-eGPU-Guard.ps1`，让任务采用新
  时间。命令行参数仍然可用，并且对那一次运行优先于文件：
  `.\install-eGPU-Guard.ps1 -DisableTime 22:30 -NotifyTime 22:25`。
* **用菜单**：双击 `eGPU-Switch.cmd`，选 `7  设置`。它会显示当前值、检查你输入的内容、写回
  文件，并询问是否顺手重新注册任务（会弹一次管理员授权）。

校验不是装样子：时间必须是 `HH:mm` 格式、提醒必须早于断开、星期必须用英文名、设备 ID 必须
是十六进制形式。不合法的地方会报出来并保留原值——**打错一个字不可能悄悄让计划失效**。文件
缺失或读不出来时回落到内置默认值。

任务名里带的就是触发时间（`eGPU-Guard-2358-Disable`），重跑安装脚本会删掉不再属于当前计划
的 `eGPU-Guard-*` 任务，所以改时间不会把旧任务留下来重复执行。

## 用法

```powershell
# 立即停掉显卡（手动操作：看门狗之后可以把它拉回来）
.\eGPU-Guard.ps1 -Action Disable

# 停掉并保持到下个开机
.\eGPU-Guard.ps1 -Action Disable -Force -StayDown

# 立即恢复，并取消"保持断开"
.\eGPU-Guard.ps1 -Action Resume

# 查看 Windows 当前的状态判断
.\eGPU-Guard.ps1 -Action Status

# 只跳过今晚这次断开（到零点自动失效，无需管理员）
.\eGPU-Guard.ps1 -Action Pause
.\eGPU-Guard.ps1 -Action Unpause

# 关闭 / 恢复整个计划（会请求一次管理员权限，可逆）
.\eGPU-Guard.ps1 -Action Off
.\eGPU-Guard.ps1 -Action On
```

也可以直接双击 `eGPU-Switch.cmd`，用菜单选同样的操作。

### 动作

| 动作 | 作用 |
|---|---|
| `Disable` | 对匹配到的外接显卡执行 `pnputil /disable-device` |
| `Enable` | 扫描总线，若设备存在但未启动则启用 |
| `Resume` | 取消"保持断开"并立即启用显卡，**无需重启** |
| `Restart` | 移除设备节点并重新扫描。**仅供人工使用**，原因见下 |
| `Status` | 打印设备状态、是否接了显示器、今晚会不会真的断开、以及为什么无法重启 |
| `Check` | 用退出码回答"今晚到底会不会断开"，无任何副作用。提醒就是问它 |
| `Pause` | 跳过**今晚**的定时断开，无需管理员，零点自动失效 |
| `Unpause` | 取消尚未生效的跳过 |
| `Off` | 禁用全部计划任务（需要管理员，可逆） |
| `On` | 重新启用 |

#### 为什么"暂停"会自动过期

`Pause` 只是把**今天的日期**写进 `state\pause`。夜间任务拿它和"今天"比对，只有相等才跳过，
日期不符就顺手删掉标记。所以"跳过一晚"不可能悄悄变成"永久不执行"——这恰恰是这里最要命的
失败模式，因为机器会从此不再断开，而且没有任何提示。

手动 `-Action Disable` **不受暂停影响**：那是明确的指令。只有定时任务会尊重暂停，而区分二者
靠的是 `-StayDown`（只有夜间任务会传它）。提醒也会一并跳过——提醒一件不会发生的事，
正是前面专门修掉的那种自相矛盾。

`Off` 是**禁用**任务而不是删除任务，所以所有触发器和参数都还在，`On` 能原样恢复。

### 开关

| 开关 | 作用 |
|---|---|
| `-Force` | 豁免"接着外接显示器"的警告。但"这是唯一的活动显示适配器"这道保护**永远不可豁免** |
| `-StayDown` | 保持断开直到下次开机（夜间任务用的就是这个） |
| `-Toast` | 用右下角提醒窗口显示结果 |
| `-LogFile <路径>` | 自定义日志路径 |

### 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功，或无需操作 |
| 2 | 设备不存在 |
| 3 | 设备已是目标状态 |
| 4 | 操作失败 |
| 5 | 被安全检查拒绝 |
| 6 | 需要管理员权限，但请求被拒绝 |

`-Action Check` 用同样的数字回答另一个问题：`0` = 今晚真的会断开；`2`／`3`／`5` = 今晚什么
都不会发生——提醒正是靠它保持安静。

## 卸载

```powershell
.\uninstall-eGPU-Guard.ps1              # 删除任务与状态目录
.\uninstall-eGPU-Guard.ps1 -KeepLogs    # 保留 C:\ProgramData\eGPU-Guard 以便排查
```

安装脚本从不改动注册表或设备状态，因此卸载是彻底的——只有在你主动要求时才留下日志目录。

## 日志

所有事件都追加到 `C:\ProgramData\eGPU-Guard\eGPU-Guard.log`，每行一条，包含决策及其原因：

```
2026-10-15 09:50:09 [INFO] Enable ----- start (pid=17316, user=DESKTOP-XXXXXXX$)
2026-10-15 09:50:10 [INFO] Watch state -> Disconnected [PCI\VEN_10DE&DEV_2783&...]
2026-10-15 09:50:10 [INFO] Watch tunnel still coming up - waiting, node left intact
```

日志会**自动裁剪**。每个进程启动时检查一次（不是每写一行检查一次），若超过 `-MaxLogBytes`
（默认 1 MB），就重写为一行说明加最后 `-KeepLogLines` 条（默认 500）：

```
# log trimmed: kept the last 500 of 4213 lines (was 1102 KB)
2026-10-23 09:52:46 [WARN] Watch still Unknown after 46s - needs a dock power cycle; node left intact
```

按**整行**裁剪，绝不按字节——按字节切会留下半条记录，读的人无法解析。重写用 NTFS 的原子替换，
所以同时读日志的程序只会看到"完整的旧文件"或"完整的新文件"。如果文件无法替换（比如正被别的
程序独占打开），裁剪会跳过并记一条 `WARN`，动作照常执行——清理绝不能拖累本职工作。
`-MaxLogBytes 0` 可完全关闭裁剪。

## 工作原理

六个脚本、一个设置文件、四个任务。

| 脚本 | 职责 |
|---|---|
| `eGPU-Guard.ps1` | 全部动作，执行完即退出 |
| `eGPU-Watch.ps1` | 开机时的辅助进程：把显卡启用后即退出 |
| `eGPU-Notify.ps1` | 提醒窗口（含提示音） |
| `eGPU-Switch.ps1` / `.cmd` | 可选菜单：跳过 / 关闭 / 恢复 / 状态，以及设置编辑 |
| `eGPU-Config.ps1` | 读取、校验、保存 `eGPU-Guard.config.psd1` |
| `eGPU-Guard.config.psd1` | 设置：时间、星期、显卡匹配、日志上限 |

| 任务 | 触发器 | 身份 |
|---|---|---|
| `eGPU-Guard-2353-Notify` | 每周 周日–周四 23:53 | 当前用户 |
| `eGPU-Guard-2358-Disable` | 每周 周日–周四 23:58 | `SYSTEM` |
| `eGPU-Guard-Boot-Enable` | 开机后 2 分钟、登录后 2 分钟 | `SYSTEM` |
| `eGPU-Guard-Watch` | 开机后 3 秒、登录后 3 秒；显卡起来后即退出 | `SYSTEM` |

任务名里带的就是触发时间，而安装脚本会删掉不再属于当前计划的 `eGPU-Guard-*` 任务——
所以改时间不可能把旧任务留在系统里重复执行。

兜底的 `Boot-Enable` 故意推到 2 分钟：看门狗从开机后 3 秒起就接管了这件事，兜底不能和它抢。
它只在看门狗压根没启动时才有意义。

### 设计取舍

以下每一条都对应一次真实故障，代码里也都有注释说明。完整推导见
[docs/DESIGN.md](docs/DESIGN.md)。

**看门狗只会启用，绝不删除设备节点。** 早期版本在设备启动失败时用
`remove-device` + `scan-devices` 处理。这个做法有害：USB4 隧道还没训练完时删掉节点，
会导致整次开机显卡都消失。启用是安全且可逆的，删节点不是。真正启动失败的设备只能靠
**物理给扩展坞断电重启**，所以看门狗选择等待，不动节点。

**"有意断开"不等于"故障"。** 夜间断开任务和看门狗的目标正好相反——一个要停显卡，一个
的天职就是把它启动起来。不做协调的话，看门狗会在几秒内把断开操作撤销。
`-StayDown` 会写一个记录"创建时的开机时间"的标记，因此它会在下次开机时自动失效，
而手动禁用仍然会被自动恢复。

**"跳过"靠的是日期，不是需要你记得撤销的开关。** `-Action Pause` 只写今天的日期，夜间任务
只在日期**完全相等**时跳过，日期不符就删掉标记——所以跳过一晚不可能悄悄变成永久不执行。
手动 `Disable` 永远不受暂停影响：只有夜间任务会传 `-StayDown`，它正是"计划"和"明确指令"的
分界线。`Off` 是禁用任务而不是删除任务，所以 `On` 能原样恢复。

**重试间隔递进：5、10、20、30、60 秒。** 不是固定睡 10 分钟。以前一次失败就要等 600 秒，
而显卡早就可用了——这正是"开机后连接很慢"的真正原因。

**用独占文件句柄保证单实例。** 把 PID 写进文件的锁不安全，因为 PID 会被复用：一个陈旧的
PID 会让看门狗永久无法启动。独占的 `FileShare.None` 句柄由内核在进程死亡时释放，
不可能变陈旧。

**设置只有一份，运行时读取。** 时间和显卡匹配以前散落在五个脚本的默认值里，改时间要么靠
命令行参数（下次安装又悄悄覆盖回去），要么手工改多处还得保证一致。现在只有
`eGPU-Guard.config.psd1` 一份，所有进程都读它；单个值不合法只回退那一项并说明原因，不会让
整个计划失效。推导见 [docs/DESIGN.md](docs/DESIGN.md) 第 20 节。

**不产生子进程。** 每个动作都是一次进程内的 `pnputil` 调用。每次尝试都启动一个
`powershell.exe` 正是开机变卡的原因。

**没接显卡时只读一次注册表。** 未接扩展坞时除了查一次注册表什么都不做，所以没接显卡的
机器上感受不到任何负载。

**`pnputil` 输出按语言无关方式解析。** 只有状态**值**在各语言下是稳定的，标签不是。
解析器匹配值标记加数字错误码，并有码点兜底表，因此中英文 Windows 都可用。

## 适配其他硬件

在 `eGPU-Guard.config.psd1` 里改三项：`MatchDescription`、`MatchVendorId`、`MatchDeviceId`，
所有脚本都会跟着变（包括以前自己藏了一份 PCI 前缀的看门狗），然后重跑一次安装脚本。

```powershell
.\eGPU-Guard.ps1 -Action Status -MatchDescription 'RX 7900' -MatchVendorId 1002 -MatchDeviceId 'DEV_744C'
```

命令行参数也还在，用于一次性检查；定时任务看到的是文件。

用下面的命令查你自己的 ID：

```powershell
pnputil /enum-devices /class Display
```

`DEV_2783` 是 RTX 4070 SUPER。`DEV_xxxx` 换成你的 PCI 设备 ID，厂商 ID 是同一个硬件 ID 里
`VEN_xxxx` 的部分（英伟达 `10DE`、AMD `1002`、英特尔 `8086`）。程序只操作设备节点，凡是
Windows 以同样方式暴露的显卡都能用——除了默认值以外，代码并不假设你是 NVIDIA。

### 调参

`eGPU-Watch.ps1` 把节奏都做成了参数：

| 参数 | 默认 | 含义 |
|---|---|---|
| `-IntervalSeconds` | 4 | 显卡正常后的常规轮询间隔 |
| `-BurstSeconds` | 120 | 看门狗刚启动后的快速轮询窗口 |
| `-IdleIntervalSeconds` | 20 | 未接显卡时的轮询间隔 |
| `-AbsentScanSeconds` | 300 | 完全空闲后的重扫描间隔 |
| `-BackoffSeconds` | 5,10,20,30,60 | 启用失败后的递进延迟 |
| `-TransientGraceSeconds` | 45 | 等待多久后提示需要物理断电重启扩展坞 |
| `-StopWhenRunning` | on | 显卡启动成功后立即退出，不做常驻进程 |
| `-IdleExitMinutes` | 30 | 硬性上限：等不到显卡时最多驻留多少分钟 |

安装脚本不传这些参数，所以要么改默认值，要么改任务的参数。

`eGPU-Notify.ps1`（夜间提醒）有 `-Seconds`（窗口停留秒数，默认 5）、`-NoSound`、
`-Always`（即使今晚什么都不做也弹），以及 `-Title` / `-Body` 用于自定义文字。提醒里的时间由安装
脚本按 `-DisableTime` 自动写入 `-Body`，不会出现"提示说 23:55、实际 23:58"的错位。

## 排查

**开机后显卡没回来。**
确认扩展坞的电源开关保持**常开**。这是硬件限制，不是软件问题——见下一节。然后看日志里
最后一条 `state ->`。

**夜间没有断开。**
检查任务参数是否以 `-Force -StayDown` 结尾。缺 `-Force` 时，预检查会因为显卡上接着显示器
而拒绝执行（退出码 5），而从计划任务的角度看这是静默失败。

如果日志写着 `device is not started (status=Disconnected) - nothing to disable`，但显卡明
明在运行，就看旁边有没有 `nodes=2 … ignored=1`：同一张卡被枚举成了两个节点，而旧版本挑中
了那个残留节点。残留节点的特征是子系统 ID 全零（`SUBSYS_00000000`）且 `configFlags=0x20`。
当前版本会对节点排序并忽略它；如果你用的是旧版本，更新即可。残留节点不需要清理，忽略之后就
没有影响了。

**显卡从设备管理器里彻底消失了。**
说明隧道没起来时被发了 `remove-device`。给扩展坞断电重启（关电源至少 10 秒）。如果这发生在
你没运行 `-Action Restart` 的情况下，请提 issue：看门狗不应该能做到这件事。

**`Code 43`（`CM_PROB_FAILED_POST_START`）。**
软件无法修复。重新扫描和启用都无效，只有给扩展坞断电或彻底冷启动才行。如果反复出现，
请怀疑扩展坞、它的电源或线材。

### 为什么"热插拔"和"开机自动启动"行不通

提 issue 之前值得先理解这一点，因为它是最常见的预期落差：

USB4 外接显卡是通过一条需要训练的 PCIe 隧道访问的。这套配置里的扩展坞在电源开启
（`ATX PS_ON`）之前**没有待机供电**，所以主机在 POST 阶段根本看不到它——那时还没有东西
可以枚举。等隧道起来时，固件早已结束，没有任何软件能让固件回头再等。

因此可靠的安排是：

* 让扩展坞电源开关保持**常开**，使隧道在 POST 阶段完成训练；
* 剩下的交给 `eGPU-Guard`，等 Windows 就绪后启用。

物理按下电源开关这一步，软件无法消除。

## 贡献

欢迎 issue 和 PR。最有用的 bug 报告请附上 `C:\ProgramData\eGPU-Guard\eGPU-Guard.log` 中
相关片段（日志记录了决策及其原因），以及你的 Windows 版本号。

CI 会对每个脚本做语法检查。脚本刻意保持**纯 ASCII**——本地化字符串由码点构造——请保持
这一点：往这些文件里写非 ASCII 字面量曾经直接破坏过解析。

## 许可证

[MIT](LICENSE) © 2026 foxin2432
