# ztop

A [bottom](https://github.com/ClementTsang/bottom)-inspired system monitor for the terminal, written in Zig with libvaxis. It runs on macOS, Linux and Windows.

It shows CPU use per core, memory, GPU, temperatures, disks, network, battery and processes, and Apple's Neural Engine on a Mac. Use a terminal of at least 64 columns by 20 rows for all panels.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/dashboard-dark.png">
  <img src="screenshots/dashboard-light.png" alt="The ztop dashboard: graphs of CPU, memory, GPU, Neural Engine and network use, and lists of temperatures, disks and processes">
</picture>

Processes as a tree, searched for "zig" while it compiles:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/tree-dark.png">
  <img src="screenshots/tree-light.png" alt="The process panel, showing zig under the programs that started it, with its CPU, memory and disk use">
</picture>

## Install

**macOS** (Apple silicon, macOS 13 or later)

```sh
mkdir -p ~/.local/bin && curl -fsSL https://github.com/khanetor/ztop/releases/latest/download/ztop-macos-arm64.tar.gz | tar -xz -C ~/.local/bin ztop
```

**Linux** (x86-64)

```sh
mkdir -p ~/.local/bin && curl -fsSL https://github.com/khanetor/ztop/releases/latest/download/ztop-linux-x86_64.tar.gz | tar -xz -C ~/.local/bin ztop
```

**Windows** (x86-64, in PowerShell)

```powershell
curl.exe -fsSLo "$env:TEMP\ztop.tar.gz" https://github.com/khanetor/ztop/releases/latest/download/ztop-windows-x86_64.tar.gz
tar -xzf "$env:TEMP\ztop.tar.gz" -C "$env:LOCALAPPDATA\Microsoft\WindowsApps" ztop.exe
Remove-Item "$env:TEMP\ztop.tar.gz"
```

Then run `ztop`. If macOS or Linux can't find it, add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` or `~/.bashrc` and open a new terminal.

You can also download the files from [Releases](https://github.com/khanetor/ztop/releases). macOS blocks programs from a browser that Apple hasn't checked, until you run `xattr -d com.apple.quarantine ztop`. On other systems, [build it](#build).

## Update and uninstall

```sh
ztop update
ztop uninstall
```

ztop keeps no settings or other files, so uninstalling only removes the program. Windows can't delete a program while it runs, so there the old one moves to the temporary folder. The next update deletes it. Version 0.1.0 doesn't have these commands yet: run the install command again to update it.

## For scripts and AI agents

`ztop headless` prints one snapshot of the system as JSON instead of opening the dashboard. Loads and speeds take about two seconds, because it measures them in between. `memory`, `temperatures` and `battery` alone are instant. Use `--filter` to get only what you need:

```sh
ztop headless --filter=cpu,memory
```

```json
{"cpu":{"percent":6.2,"cores_percent":[28.6,24,13.1],"load_average":[3.61,4.16,8.83]},"memory":{"percent":64.5,"used_bytes":33246494720,"total_bytes":51539607552,"swap_used_bytes":0,"swap_total_bytes":0}}
```

The parts are `cpu`, `memory`, `gpu`, `temperatures`, `disks`, `network`, `battery` and `processes`.

- Values that the system doesn't report are `null`.
- `neural_engine_bandwidth_active_percent` is how often the Neural Engine moves data, not how busy it is.
- `processes` has the number of processes, and the ten that use the most CPU and memory. `cpu_percent` is a share of all cores.
- Full commands are left out, because they can contain passwords.
- An unknown name in the filter prints the valid ones and ends with exit code 2.

## Build

Needs Zig 0.17.1, and on a Mac the Xcode Command Line Tools.

```sh
zig build run                         # try it
zig build -Doptimize=ReleaseSafe      # the program is in zig-out/bin
zig build test
sh tests/smoke.sh                     # drives ztop in a real terminal, needs zellij and Python
```

GitHub Actions builds and tests every push to `main`, pull request and release on all three systems. To publish a release, set the version in `build.zig.zon`, commit, then push a tag with the same number:

```sh
git tag -m 'ztop 0.2.4' v0.2.4
git push --follow-tags
```

## Keys

Press `?` in ztop for the full list.

| Keys | |
|---|---|
| `Tab`, `Shift`/`Ctrl` + arrows, `H J K L` | Move between panels |
| `j k`, arrows, `gg G`, `Ctrl-d Ctrl-u` | Move in a list |
| `h l`, left and right | Switch to the graph of Disks or Temperatures and back |
| `e`, `Esc` | Expand a panel, go back |
| `+ - =`, mouse wheel | Zoom a graph from 30 seconds to 10 minutes, reset |
| `f` | Freeze the screen. The graphs keep recording |
| `/` | Search processes by name. `Enter` keeps the filter, `Esc` clears it |
| `c m n p`, `I` | Sort processes, reverse |
| `t`, `a` | Process tree, one row per app name |
| `%`, `P`, `w` | Memory in bytes, full commands, read one command |
| `dd`, `F9` | Stop a process, with a choice of signal |

Expand the process panel to see all its columns: disk use, user, state, uptime, threads, virtual memory and priority.

Colors follow the background of the terminal. Force them with `ztop --theme dark` or `ztop --theme light`.

## Speed

ztop 0.2.3 compared with bottom 0.16.1. Lower is better.

| | ztop | bottom |
|---|---|---|
| Reaction to a key | 0.8 ms | 1.5 ms |
| CPU when idle, share of one core | 9.3% | 15.7% |
| CPU while holding a key, share of one core | 11.0% | 19.2% |
| Start until real numbers show | 0.15 s | 0.52 s |
| Memory footprint | 10.8 MB | 13.6 MB |

Measured in December 2026 on this machine:

| | |
|---|---|
| Model | MacBook Pro (Mac16,7), on mains power |
| Chip | Apple M4 Pro, 14 CPU cores (10 performance, 4 efficiency), 20 GPU cores |
| Memory | 48 GB |
| System | macOS 27.3.1, with about 950 processes running |

The numbers are medians of 8 runs each in random order. Both programs used their default settings in a 160×48 terminal and updated every second. CPU includes the helper programs that each one starts. The two don't do identical work: ztop also reads the Neural Engine, the battery and full commands. macOS checks a new program the first time it runs, so the first start takes longer.

## What each system reports

No system needs `sudo`. Values that aren't available show as `N/A`.

| | macOS | Linux | Windows |
|---|---|---|---|
| GPU | Yes | AMD only | No |
| Neural Engine | Yes | – | – |
| Temperatures | Yes | Yes | No |
| Battery, on the border of the CPU panel | Yes | Yes | Yes, without health |
| Load average | Yes | Yes | No |
| Threads and disk use of other users' processes | No | Threads only | Yes, with permission |

- **ANE BW** is how often the Neural Engine moves data, not how busy it is. The usual energy counter stays at zero on an M4 Pro.
- Network totals leave out loopback. Traffic through a VPN or a bridge can count twice.
- Linux lists filesystems on a `/dev` device, so not ZFS.
- On Windows, **Virt** is the memory that a process reserved, and its disk use includes other data that it reads and writes, such as network traffic.

## License

Copyright (C) 2026 Kha Nguyen

ztop is free software under the [GNU General Public License, version 3](LICENSE) only (`GPL-3.0-only`). You can use, change and share it. If you distribute it or a changed version, you must offer the source code under the same license. It comes with no warranty.

The programs include other open source software, listed in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt).
