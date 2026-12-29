# ztop

A [bottom](https://github.com/ClementTsang/bottom)-inspired system monitor for the terminal, written in Zig with libvaxis. It runs on macOS, Linux and Windows.

It shows CPU use per core, memory, GPU, temperatures, disks, network, battery and processes, and Apple's Neural Engine on a Mac. Use a terminal of at least 64 columns by 20 rows for all panels.

## Install

Download the file for your system from [Releases](https://github.com/khanetor/ztop/releases), unpack it with `tar -xzf` and run `ztop`. There are programs for Macs with Apple silicon (macOS 13 or later), and for Linux and Windows on x86-64.

macOS blocks downloaded programs that aren't notarized, so run `xattr -d com.apple.quarantine ztop` once.

## Build

Needs Zig 0.17.1, and on a Mac the Xcode Command Line Tools.

```sh
zig build run                         # try it
zig build -Doptimize=ReleaseSafe      # the program is in zig-out/bin
zig build test
sh tests/tmux-smoke.sh                # drives ztop in a real terminal, needs tmux
```

GitHub Actions builds and tests every push on all three systems. To publish a release, set the version in `build.zig.zon`, commit, then push a tag with the same number:

```sh
git tag -m 'ztop 0.1.0' v0.1.0
git push origin main v0.1.0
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

## What each system reports

No system needs `sudo`. Values that aren't available show as `N/A`.

| | macOS | Linux | Windows |
|---|---|---|---|
| GPU | Yes | AMD only | No |
| Neural Engine | Yes | – | – |
| Temperatures | Yes | Yes | No |
| Battery | Yes | Yes | Yes, without health |
| Load average | Yes | Yes | No |
| Threads and disk use of other users' processes | No | Threads only | Yes, with permission |

- **ANE BW** is how often the Neural Engine moves data, not how busy it is. The usual energy counter stays at zero on an M4 Pro.
- Network totals leave out loopback. Traffic through a VPN or a bridge can count twice.
- Linux lists filesystems on a `/dev` device, so not ZFS.
- Windows reports memory that programs reserved. **Swap** is the part of it that doesn't fit in RAM.

## License

Copyright (C) 2026 Kha Nguyen

ztop is free software under the [GNU General Public License, version 3](LICENSE) only (`GPL-3.0-only`). You can use, change and share it. If you distribute it or a changed version, you must offer the source code under the same license. It comes with no warranty.

The programs include other open source software, listed in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt).
