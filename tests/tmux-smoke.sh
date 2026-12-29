#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
zig build
scratch=$(mktemp -d /tmp/ztop-smoke.XXXXXX)
session() { tmux -S "$scratch/tmux" "$@"; }
cleanup() {
    session kill-server 2>/dev/null || true
    rm -rf "$scratch"
}
trap cleanup EXIT

screen_has() {
    for _ in $(seq 1 40); do
        if session capture-pane -pt smoke | grep -Fq -- "$1"; then return; fi
        sleep .15
    done
    printf 'Missing screen text: %s\n' "$1" >&2
    session capture-pane -pt smoke >&2
    exit 1
}

session -f /dev/null new-session -d -x 80 -y 24 -s smoke 'exec ./zig-out/bin/ztop'
for title in '┌ CPU' '┌ Memory' '┌ GPU / Neural Engine' '┌ Temperatures' '┌ Disks' '┌ Network' '┌ Processes' 'RX:' '60s'; do
    screen_has "$title"
done
session send-keys -t smoke e
screen_has 'Esc to go back'
session send-keys -t smoke m
screen_has 'Mem%(m)▼'
session send-keys -t smoke Escape
screen_has '┌ Network'
session resize-window -t smoke -x 45 -y 12
screen_has 'Enlarge for graphs'
screen_has 'GPU:'
session resize-window -t smoke -x 120 -y 34
screen_has '┌ Memory'
session send-keys -t smoke C-c
for _ in $(seq 1 20); do
    if ! session has-session -t smoke 2>/dev/null; then
        printf 'Dashboard smoke test passed.\n'
        exit 0
    fi
    sleep .15
done
printf 'Dashboard did not exit on Ctrl-C.\n' >&2
exit 1
