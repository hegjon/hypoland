# shellcheck shell=bash
# Part of measure.sh: the compositor under test, its session, and the clients started in it.

# the newest one that is not a greeter's: Omarchy's SDDM greeter runs the same compositor as user sddm, and after a
# failed autologin (2026-11-12 on the X200, two SDDM restarts at once) it is the only one, which a check took for the
# session; greetd's greeter (Omarchy edge since 2026-11-28) runs it as user greeter
for name in ${PROCESS:-hypoland Hypoland Hyprland}; do
    P=$(ps -o pid=,user= --sort=start_time -C "$name" 2>/dev/null | awk '$2 != "sddm" && $2 != "greeter" {p = $1} END {print p}')
    [ -n "$P" ] && PROCESS=$name && break
done
if [ -z "${P:-}" ]; then
    if ps -o user= -C hypoland,Hypoland,Hyprland 2>/dev/null | grep -qx -E 'sddm|greeter'; then
        echo "only the greeter runs a compositor: no user session (did the autologin fail? a new login as root:" \
            ". lib/relogin.sh; relogin)"
    else
        echo "no compositor is running (looked for ${PROCESS:-hypoland, Hypoland, Hyprland})"
    fi
    exit 1
fi

TESTUSER=$(stat -c %U /proc/$P)
USERHOME=$(getent passwd "$TESTUSER" | cut -d: -f6)
RUNTIME=/run/user/$(id -u "$TESTUSER")
BINARY=$(readlink -f /proc/$P/exe)
BINDIR=$(dirname "$BINARY")
ROOT=0
[ "$(id -u)" = 0 ] && ROOT=1
if [ $ROOT = 0 ] && [ "$(id -un)" != "$TESTUSER" ]; then
    echo "the compositor runs as $TESTUSER, run this as $TESTUSER or as root"
    exit 1
fi

# every instance writes its pid and its Wayland socket into a lock file
LOCK=$(grep -l -x "$P" "$RUNTIME"/hypr/*/hyprland.lock 2>/dev/null | head -1)
[ -n "$LOCK" ] || { echo "no instance directory of pid $P in $RUNTIME/hypr"; exit 1; }
SIG=$(basename "$(dirname "$LOCK")")
SOCKET=$(sed -n 2p "$LOCK")

# clients get the environment the compositor was started with (locale, PATH, XDG variables), plus what the
# compositor sets for its children
mapfile -d '' SESSIONENV </proc/$P/environ
SESSIONENV+=(HOME="$USERHOME" XDG_RUNTIME_DIR="$RUNTIME" WAYLAND_DISPLAY="${SOCKET:-wayland-1}" HYPRLAND_INSTANCE_SIGNATURE="$SIG")
[ -d /usr/share/omarchy ] && SESSIONENV+=(OMARCHY_PATH=/usr/share/omarchy)
SESSIONENV+=("${CLIENT_ENV[@]}")

# runs a command in the session of the compositor. The script itself may arrive on stdin, nothing may read from it
asuser() {
    if [ $ROOT = 1 ]; then
        runuser -u "$TESTUSER" -- env -i -C "$USERHOME" "${SESSIONENV[@]}" "$@" </dev/null
    else
        env -i -C "$USERHOME" "${SESSIONENV[@]}" "$@" </dev/null
    fi
}
H() { asuser timeout 8 "$BINDIR/hyprctl" "$@"; }

# Omarchy (r7438 on) covers the screen after login with an overlay layer named omarchy-background until its background is
# ready, and fades it out then (the shell's BackgroundIntro): whether that cover is still up
startup_cover() {
    H -j layers 2>/dev/null | python3 -c 'import json, sys
d = json.load(sys.stdin)
sys.exit(0 if any(l.get("namespace") == "omarchy-background" for m in d.values() for l in m.get("levels", {}).get("3", [])) else 1)'
}

# the dispatchers are Lua in this version and plain words before it
dispatch() { # lua, legacy
    [ "$(H dispatch "$1" 2>/dev/null)" = ok ] || H dispatch $2 >/dev/null 2>&1
}

# The cgroups whose CPU time is read besides the compositor's: the user's systemd manager, which holds the whole
# session (the compositor, Xwayland, the shell, the session's services), and a slice of it for the clients, next to
# the compositor's session.slice like the app.slice of programs started from the desktop. Without a user manager the
# clients run where this script does and only the compositor is measured. A dash in a slice's name nests it.
# systemd-run expands $ in a command line like ExecStart= does by default, the client's $$ came out as $
USERCG=$(sed -n 's|^0::\(.*/user@[0-9]*\.service\)/.*|\1|p' /proc/$P/cgroup)
SLICE=hypolandbench.slice
SCOPE=()
if [ -n "$USERCG" ] &&
    asuser systemd-run --user --quiet --scope --collect --expand-environment=no --slice=$SLICE true >/dev/null 2>&1; then
    SCOPE=(systemd-run --user --quiet --scope --collect --expand-environment=no "--slice=$SLICE" --)
fi

# Clients are started as leaders of their own process group and stopped through it, so stopping one takes
# its children along and never hits a window of the user. Each runs in a scope of the clients' slice
CLIENTS=0
client() { # seconds to live, command
    local ttl=$1 pidfile
    shift
    CLIENTS=$((CLIENTS + 1))
    pidfile=$CLIENTDIR/client.$CLIENTS.pid
    rm -f "$pidfile"
    asuser "${SCOPE[@]}" setsid sh -c 'echo $$ >"$0"; exec timeout "$1" sh -c "$2"' "$pidfile" "$ttl" "$*" >/dev/null 2>&1 &
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -s "$pidfile" ] && break
        sleep 0.1
    done
}
# whether the client started last still runs (its process group's leader, timeout, lives as long as the command)
client_running() {
    local pid
    pid=$(cat "$CLIENTDIR/client.$CLIENTS.pid" 2>/dev/null)
    [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

# waits until a client's log has a line matching an extended regex, for at most the seconds given; with "running" it gives
# up as soon as the last client has exited. Returns whether the line came
await_log() { # log, regex, seconds, [running]
    local i
    for ((i = 0; i < $3 * 4; i++)); do
        grep -a -q -E "$2" "$1" 2>/dev/null && return 0
        [ "${4:-}" = running ] && ! client_running && break
        sleep 0.25
    done
    grep -a -q -E "$2" "$1" 2>/dev/null
}
stop_clients() {
    local pidfile
    local pid
    for pidfile in "$CLIENTDIR"/client.*.pid; do
        pid=$(cat "$pidfile" 2>/dev/null)
        rm -f "$pidfile"
        # the clients' directory belongs to the compositor user: only signal a process group of that user
        [[ $pid =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || continue
        [ "$(ps -o uid= -p "$pid" 2>/dev/null | tr -d ' ')" = "$(id -u "$TESTUSER")" ] || continue
        kill -- "-$pid" 2>/dev/null
    done
}
