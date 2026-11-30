# shellcheck shell=bash
# A new login of the test user through the display manager's autologin, for deploy.sh (new_session) and the night
# runners (abnight.sh, energy.sh), which source this file from the bench directory they ship to the machine. Needs root.
#
# The display manager is SDDM, or greetd on Omarchy edge since 2026-11-28 (Omarchy #20404, the boot splash;
# omarchy-iso #599 installs it): display-manager.service names the one in use. greetd's autologin (initial_session, as
# the test user, PAM service omarchy-login) runs only once per boot unless /run/greetd.run is removed, and a plain
# restart races the old uwsm session's teardown (the autologin fails with "wayland-session-bindpid@... Transaction order
# is cyclic" and the greeter's login screen shows, minix 2026-11-30). SDDM's old login session can likewise outlive its
# compositor and still hold tty1 (VirtualTerminalAlreadyTaken, only the greeter runs; turbox). So: stop, wait until the
# old session has gone, start.
#
#   relogin_stop [user]   stop the display manager and wait for the user's old session to leave (up to 90 s)
#   relogin_start         start it again (greetd: with its autologin armed again)
#   relogin [user]        both

display_manager() {
    local dm
    dm=$(readlink -f /etc/systemd/system/display-manager.service 2>/dev/null)
    dm=${dm##*/}
    dm=${dm%.service}
    case $dm in greetd | sddm) echo "$dm" ;; *) echo sddm ;; esac
}

# the user of the newest compositor that is not a greeter's (SDDM's greeter runs as sddm, greetd's as greeter)
relogin_user() {
    ps -o user=,pid= --sort=start_time -C hypoland,Hyprland,Hypoland 2>/dev/null |
        awk '$1 != "sddm" && $1 != "greeter" {u = $1} END {print u}'
}

relogin_stop() { # [user]
    local user=${1:-$(relogin_user)} dm s busy
    dm=$(display_manager)
    user=${user:-a}
    systemctl stop "$dm"
    for _ in $(seq 1 100); do pgrep -u "$user" -x 'hypoland|Hyprland|Hypoland' >/dev/null || break; sleep 0.2; done
    systemctl --user -M "$user@" stop graphical-session.target graphical-session-pre.target 2>/dev/null
    sleep 2
    for _ in $(seq 1 90); do
        busy=
        for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk -v u="$user" '$3 == u {print $1}'); do
            case $(loginctl show-session "$s" -p Service --value 2>/dev/null) in sddm* | greetd* | omarchy-login) busy=$s ;; esac
        done
        [ "$dm" = greetd ] && pgrep -u greeter >/dev/null 2>&1 && busy=${busy:-greeter}
        [ -z "$busy" ] && return 0
        sleep 1
    done
    echo "relogin: session $busy of $user still there 90 s after $dm stopped" >&2
    return 1
}

relogin_start() {
    local dm
    dm=$(display_manager)
    [ "$dm" = greetd ] && rm -f /run/greetd.run
    systemctl start "$dm"
}

relogin() { # [user]
    relogin_stop "$@"
    relogin_start
}
