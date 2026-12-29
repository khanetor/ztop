# ztop

A [bottom](https://github.com/ClementTsang/bottom)-inspired system monitor for macOS, written in Zig with libvaxis.

```sh
zig build run
```

The default dashboard puts per-core CPU history across the top, memory, GPU/Neural Engine, temperatures and disks in the middle, and network history beside the process table at the bottom. Graphs show the last 60 seconds. Use a terminal at least 64 columns by 20 rows for the full dashboard.

- `Tab` / `Shift-Tab` or click a panel to focus it. `e` expands it; `Esc` restores the dashboard.
- Use `j` / `k`, the arrow keys, or the mouse wheel in a table. The process table starts focused; `c`, `m`, `n`, and `p` sort by CPU, memory, name, and PID. You can also click a column header to sort.
- `/` searches processes by name, ignoring case. The list filters as you type. `Enter` or `Esc` closes the search and keeps the filter, which stays visible under the list; `Esc` again clears it, and `Ctrl-U` clears it while typing.
- Colors follow the terminal's background: dark for night mode, light for day. They switch live in terminals that report theme changes. Force one with `ztop --theme dark` or `ztop --theme light`.
- `q` or `Ctrl-C` quits. Sends no signals to other processes.

Requires Zig 0.17.1 and the macOS SDK (Xcode Command Line Tools). No `sudo` needed. GPU utilization is the busiest device with an IOKit utilization counter. **ANE BW** is a bandwidth-activity proxy: the share of Apple Neural Engine bandwidth samples above the lowest bucket on the busiest lane. It is not compute utilization. These readings and temperature sensors vary by Mac and macOS version; unavailable values show `N/A`. Network totals exclude loopback and may count tunneled traffic on more than one interface.

```sh
zig build test
sh tests/tmux-smoke.sh   # optional; requires tmux
```
