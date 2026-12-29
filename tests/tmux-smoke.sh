#!/bin/sh
# Drives ztop in a real terminal. Tests another build with ZTOP=path/to/ztop.
set -eu

cd "$(dirname "$0")/.."
[ -n "${ZTOP:-}" ] || zig build
scratch=$(mktemp -d /tmp/ztop-smoke.XXXXXX)
# No other process has this name, not even another run of this test, so it is safe to stop.
victim=victim$$
cp "${ZTOP:-zig-out/bin/ztop}" "$scratch/ztop"
cp "$scratch/ztop" "$scratch/$victim"
session() { tmux -S "$scratch/tmux" -f /dev/null "$@"; }
cleanup() {
    session kill-server 2>/dev/null || true
    rm -rf "$scratch"
}
trap cleanup EXIT

fail() {
    printf '%s\n' "$1" >&2
    session capture-pane -pt smoke >&2 || true
    exit 1
}
screen_has() {
    for _ in $(seq 1 40); do
        if session capture-pane -pt smoke | grep -Eq -- "$1"; then return; fi
        sleep .15
    done
    fail "Missing screen text: $1"
}
screen_lacks() {
    for _ in $(seq 1 40); do
        if ! session capture-pane -pt smoke | grep -Eq -- "$1"; then return; fi
        sleep .15
    done
    fail "Unexpected screen text: $1"
}
ended() {
    for _ in $(seq 1 40); do
        if ! session has-session -t "$1" 2>/dev/null; then return; fi
        sleep .15
    done
    fail "Still running: $1"
}
# A terminal reads Esc and a key right after it as Alt and that key, so each key gets its own moment.
keys() {
    for key in "$@"; do
        session send-keys -t smoke "$key"
        sleep .1
    done
}

session new-session -d -x 80 -y 24 -s victim "exec $scratch/$victim"
victim_pid=$(session display-message -pt victim '#{pane_pid}')
session new-session -d -x 80 -y 24 -s smoke "exec $scratch/ztop"
for title in '┌ CPU' '┌ Memory' '┌ GPU' '┌ Temperatures' '┌ Disks' '┌ Network' '┌ Processes' 'RX:' '60s'; do
    screen_has "$title"
done
keys e
screen_has 'Esc to go back'
keys m
screen_has 'Mem%\(m\)▼'
keys Escape
screen_has '┌ Network'
session resize-window -t smoke -x 45 -y 12
screen_has 'Enlarge for graphs'
screen_has 'GPU:'
session resize-window -t smoke -x 150 -y 44
screen_has '┌ Memory'

keys '?'
screen_has '┌ Help'
keys Escape
screen_lacks '┌ Help'
keys f
screen_has 'Frozen'
keys f
screen_lacks 'Frozen'
keys K l
screen_has 'Write:'
keys -
screen_has '75s'
keys J

keys /
session send-keys -t smoke -l "VICTIM$$"
screen_has "> VICTIM$$"
screen_has "│$victim_pid +$victim "
session send-keys -t smoke -l q
screen_has 'No matching processes'
keys BSpace Enter
screen_has "│$victim_pid +$victim "
keys t
screen_has "─ $victim "
keys a
screen_has 'Count\(p\)'
screen_has "│1 +$victim "
keys a w
screen_has "Command of $victim"
keys Escape d d
screen_has "Stop $victim \\($victim_pid\\)\\?"
keys Escape
screen_lacks "Stop $victim"
session has-session -t victim || fail 'Esc stopped the process.'
keys d d
screen_has "Stop $victim \\($victim_pid\\)\\?"
keys Enter
ended victim
screen_has 'No matching processes'
keys Escape
screen_lacks "> VICTIM$$"
keys C-c
ended smoke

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
    session new-session -d -x 120 -y 34 -s "$name" 'exec sleep 60'
    session set-option -t "$name" window-style "bg=$background"
    session respawn-pane -k -t "$name" "exec env -u COLORTERM $scratch/ztop $*"
}
start auto-light '#ffffff'
border_is auto-light 30
# Older versions of tmux don't tell programs that the theme changed.
case $(tmux -V) in
    'tmux 3.'[0-5]*) printf 'Skipped the live theme change: it needs tmux 3.6.\n' ;;
    *)
        session set-option -t auto-light window-style 'bg=#1d2021'
        border_is auto-light 37
        ;;
esac
start auto-dark '#1d2021'
border_is auto-dark 37
start forced-light '#1d2021' --theme light
border_is forced-light 30
start forced-dark '#ffffff' --theme=dark
border_is forced-dark 37
printf 'Dashboard smoke test passed.\n'
