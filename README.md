# ztop

A [bottom](https://github.com/ClementTsang/bottom)-inspired terminal system monitor written in Zig. The first version targets macOS and uses libvaxis for the TUI.

```sh
zig build run           # launch in a terminal
zig build test          # run unit tests
```

Requires Zig 0.17.1 and the macOS SDK (Xcode Command Line Tools). No `sudo` needed.

- CPU, estimated memory use, and GPU utilization with roughly one minute of history on wider terminals.
- Space used on the macOS Data volume and aggregate network RX/TX rates. Network totals exclude loopback and can count tunneled traffic on more than one interface.
- A process table with `%CPU` as reported by macOS `ps`, resident memory, PID, and command. Use `j`/`k` or the arrow keys to scroll, `c`/`m`/`p` to sort, and `q` or `Ctrl-C` to quit.

The GPU row shows the busiest device reporting `Device Utilization %` through IOKit. Unsupported drivers show `--`, not zero. GPU reading was verified on an Apple M4 Pro. Apple Neural Engine monitoring, other operating systems, and full bottom feature parity are not implemented.
