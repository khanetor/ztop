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
session send-keys -t smoke /
session send-keys -t smoke -l LAUNCHD
screen_has '> LAUNCHD'
screen_has '│1       launchd '
session send-keys -t smoke -l q
screen_has 'No matching processes'
session send-keys -t smoke BSpace Enter
screen_has '│1       launchd '
session send-keys -t smoke Escape
for _ in $(seq 1 20); do
    session capture-pane -pt smoke | grep -Fq '> LAUNCHD' || break
    sleep .15
done
if session capture-pane -pt smoke | grep -Fq '> LAUNCHD'; then
    printf 'Esc did not clear the search.\n' >&2
    exit 1
fi
session send-keys -t smoke C-c
for _ in $(seq 1 20); do
    session has-session -t smoke 2>/dev/null || break
    sleep .15
done
if session has-session -t smoke 2>/dev/null; then
    printf 'Dashboard did not exit on Ctrl-C.\n' >&2
    exit 1
fi

# The Memory panel is unfocused, so its border has the theme's text color: ANSI 37 when dark, 30 when light.
border_is() {
    for _ in $(seq 1 40); do
        if session capture-pane -pet "$1" | grep -Fq "$(printf '\033[%sm┌' "$2")"; then return; fi
        sleep .15
    done
    printf 'Wrong theme in %s: expected border color %s\n' "$1" "$2" >&2
    exit 1
}
start() {
    name=$1 background=$2
    shift 2
    session -f /dev/null new-session -d -x 120 -y 34 -s "$name" 'exec sleep 60'
    session set-option -t "$name" window-style "bg=$background"
    session respawn-pane -k -t "$name" "exec env -u COLORTERM ./zig-out/bin/ztop $*"
}
start auto-light '#ffffff'
border_is auto-light 30
session set-option -t auto-light window-style 'bg=#1d2021'
border_is auto-light 37
start auto-dark '#1d2021'
border_is auto-dark 37
start forced-light '#1d2021' --theme light
border_is forced-light 30
start forced-dark '#ffffff' --theme=dark
border_is forced-dark 37
printf 'Dashboard smoke test passed.\n'
