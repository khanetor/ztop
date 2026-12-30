#!/bin/sh
# Drives ztop in a real terminal, with zellij. Tests another build with ZTOP=path/to/ztop.
set -eu

cd "$(dirname "$0")/.."
[ -n "${ZTOP:-}" ] || zig build
scratch=$(mktemp -d /tmp/ztop-smoke.XXXXXX)
exe=
case $(uname -s) in
    MINGW* | MSYS*)
        exe=.exe
        scratch=$(cygpath -m "$scratch")
        # Git Bash would turn the search key / into a Windows path.
        export MSYS_NO_PATHCONV=1
        ;;
esac
# No other process has this name, not even another run of this test, so it is safe to stop.
victim=victim$$
cp "${ZTOP:-zig-out/bin/ztop}" "$scratch/ztop$exe"
cp "$scratch/ztop$exe" "$scratch/$victim$exe"

# Keeps the test away from the user's own sessions and settings.
export ZELLIJ_SOCKET_DIR="$scratch/sockets" ZELLIJ_CONFIG_DIR="$scratch"
unset ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID
mkdir "$scratch/layouts" "$scratch/sockets"
printf 'layout {\n    pane\n}\n' > "$scratch/layouts/bare.kdl"
cat > "$scratch/config.kdl" <<'KDL'
default_layout "bare"
pane_frames false
session_serialization false
show_release_notes false
show_startup_tips false
KDL

current=
sessions=
resized=
cleanup() {
    for name in $sessions; do zellij kill-session "$name" >/dev/null 2>&1 || true; done
    if [ -n "$resized" ]; then { kill "$resized"; wait "$resized"; } 2>/dev/null || true; fi
    rm -rf "$scratch" || true
}
trap cleanup EXIT

# Starts a program in a hidden terminal, which always has 50 columns and 50 rows.
hidden() {
    current=$1$$ sessions="$sessions $1$$"
    shift
    zellij attach --create-background "$current" -- "$@"
}
pane() {
    action=$1
    shift
    zellij --session "$current" action "$action" --pane-id terminal_0 "$@"
}
keys() {
    for key in "$@"; do
        pane send-keys -- "$key"
        sleep .1
    done
}
fail() {
    printf '%s\n' "$1" >&2
    pane dump-screen >&2 || true
    zellij --session "$current" action list-panes --all >&2 || true
    exit 1
}
# Runs a command until it works.
wait_for() {
    for _ in $(seq 1 40); do
        if "$@"; then return; fi
        sleep .15
    done
    return 1
}
shows() { pane dump-screen 2>/dev/null | grep -Eq -- "$1"; }
hides() { ! shows "$1"; }
exited() { zellij --session "$1$$" action list-panes --json 2>/dev/null | grep -Eq '"exited": *true'; }
screen_has() { wait_for shows "$1" || fail "Missing screen text: $1"; }
screen_lacks() { wait_for hides "$1" || fail "Unexpected screen text: $1"; }
ended() { wait_for exited "$1" || fail "Still running: $1"; }
pid_of() {
    if [ -n "$exe" ]; then tasklist /FI "IMAGENAME eq $1$exe" /FO CSV /NH | cut -d '"' -f 4; else pgrep -x "$1"; fi
}

hidden victim "$scratch/$victim$exe"
hidden small "$scratch/ztop$exe"
screen_has 'Enlarge for graphs'
screen_has 'CPU: [0-9]+%'
screen_has 'RAM: [0-9]+%'

keys m
screen_has 'Mem%\(m\)▼'
keys '?'
screen_has '┌ Help'
keys Esc
screen_lacks '┌ Help'
keys e
for title in CPU Memory GPU Temperatures Disks; do
    keys Tab
    screen_has "┌ $title"
done
keys l
screen_has 'Write:'
keys Tab
screen_has '┌ Network'
screen_has 'RX: .+b/s'
screen_has '60s'
keys -
screen_has '75s'
keys f
screen_has 'Frozen'
keys f
screen_lacks 'Frozen'
keys Tab
screen_has '┌ Processes'
keys Esc

keys /
pane write-chars -- "VICTIM$$"
screen_has "> VICTIM$$"
victim_pid=$(pid_of "$victim") || fail "Not running: $victim"
screen_has "│$victim_pid +$victim"
pane write-chars -- q
screen_has 'No matching processes'
keys Backspace Enter
screen_has "│$victim_pid +$victim"
keys t
screen_has "─ $victim"
keys a
screen_has 'Count\(p\)'
screen_has "│1 +$victim"
keys a w
screen_has "Command of $victim"
keys Esc d d
screen_has "Stop $victim($exe)? \\($victim_pid\\)\\?"
keys Esc
screen_lacks "Stop $victim"
if exited victim; then fail 'Esc stopped the process.'; fi
keys d d
screen_has "Stop $victim($exe)? \\($victim_pid\\)\\?"
keys Enter
ended victim
screen_has 'No matching processes'
keys Esc
screen_lacks "> VICTIM$$"
keys 'Ctrl c'
ended small

if [ -n "$exe" ]; then
    printf 'Smoke test passed. Skipped the full layout and the themes, which need a Unix terminal.\n'
    exit
fi

# Starts ztop in a window with an exact size and background, by playing the terminal around zellij.
window() {
    current=$1$$ sessions="$sessions $1$$" background=$2
    shift 2
    python3 - "$background" sh -c 'tty > "$1/tty"; stty cols 150 rows 44; shift; exec "$@"' sh "$scratch" \
        zellij attach --create "$current" -- "$scratch/ztop" "$@" > /dev/null 2>&1 <<'PY' &
import os, pty, sys

def answer(terminal):
    data = os.read(terminal, 65536)
    if b"\x1b]11;?" in data:
        os.write(terminal, f"\x1b]11;rgb:{sys.argv[1]}\x1b\\".encode())
    return data

pty.spawn(sys.argv[2:], answer)
PY
    screen_has '┌ Memory'
}
resize() { stty cols "$1" rows "$2" < "$(cat "$scratch/tty")"; }
# The Memory panel isn't selected, so its border has the theme's text color: ANSI 37 when dark, 30 when light.
colored() { pane dump-screen --ansi | LC_ALL=C grep -aEq "$(printf '\033')\\[$1m($(printf '\033')\\[[0-9;]*m)*┌"; }
border_is() { wait_for colored "$1" || fail "Wrong theme: expected border color $1"; }

window full ff/ff/ff
border_is 30
for title in CPU Memory GPU Temperatures Disks Network Processes; do screen_has "┌ $title"; done
keys K l
screen_has 'Write:'
keys e
screen_has 'Esc to go back'
keys Esc
resize 45 12
screen_has 'Enlarge for graphs'
resize 150 44
screen_has '┌ Memory'
window dark 1d/20/21
border_is 37
window forced-light 1d/20/21 --theme light
border_is 30
window forced-dark ff/ff/ff --theme=dark
border_is 37

# A new window can still change its size while ztop waits for the terminal's answers. This one never answers.
python3 -c 'import pty, sys; pty.spawn(sys.argv[1:])' \
    sh -c 'stty cols 1 rows 1; (sleep .4; stty cols 100 rows 30 < /dev/tty) & exec "$1"' sh "$scratch/ztop" \
    < /dev/null > "$scratch/output" 2>&1 &
resized=$!
wait_for grep -q Memory "$scratch/output" || fail 'Missed an early resize.'
printf 'Smoke test passed.\n'
