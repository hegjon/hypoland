# shellcheck shell=bash
# Part of measure.sh: what is measured around a workload: CPU time, memory, GPU buffers, perf and the meter.

# on-CPU time of all threads of the compositor in ns, the 1% steps of pidstat are too coarse for small changes
cputime() { cat /proc/$P/task/*/schedstat 2>/dev/null | awk '{s += $1} END {printf "%.0f\n", s}'; }

# The CPU time a workload costs in all: work a change moves from the compositor into the clients (or into Xwayland,
# the shell or the driver's kernel threads) is not in the compositor's. In ns: a cgroup's, with every process that
# ran in it, also those that ended (empty when it is not there), and the busy time of all CPUs from /proc/stat, in
# its ticks of 1/CLK_TCK s
cgtime() { awk '$1 == "usage_usec" {printf "%.0f\n", $2 * 1000}' "$1/cpu.stat" 2>/dev/null; } # cgroup path
TICK_NS=$((1000000000 / $(getconf CLK_TCK)))
busytime() { awk -v t=$TICK_NS '$1 == "cpu" {printf "%.0f\n", ($2 + $3 + $4 + $7 + $8 + $9) * t; exit}' /proc/stat; }
cgroot() { [ -n "$USERCG" ] && echo "/sys/fs/cgroup$USERCG"; }

# Chromium and Brave leave the scope they were started in: on its first use of the XDG desktop portal the browser
# process starts a scope of its own next to the clients' slice, app-org.chromium.Chromium[.beta]-<pid>.scope
# (components/dbus/xdg/systemd.cc). Chromium 158 moves only that process (its zygotes, GPU process and renderers
# stay), Brave Origin 1.101 all of them. Until 2026-12-01 their time was left out of clients_percent. These are the
# cgroups the clients' processes are in outside the slice, found by their sessions (client() starts each with
# setsid), to be counted with it; a scope made inside a workload's window is not
escaped() {
    local pidfile sid p cg
    for pidfile in "$CLIENTDIR"/client.*.pid; do
        sid=$(cat "$pidfile" 2>/dev/null)
        [[ $sid =~ ^[0-9]+$ ]] || continue
        for p in $(pgrep -s "$sid"); do
            cg=$(sed -n 's/^0:://p' "/proc/$p/cgroup" 2>/dev/null)
            [ -n "$cg" ] && [[ $cg != *"/$SLICE/"* ]] && [[ $cg != *"/$SLICE" ]] && echo "/sys/fs/cgroup$cg"
        done
    done | sort -u
}
cgsum() { # cgroup paths: their CPU time together, empty when the first is not there
    local c t s
    s=$(cgtime "$1") || return
    [ -n "$s" ] || return
    shift
    for c in "$@"; do
        t=$(cgtime "$c")
        s=$((s + ${t:-0}))
    done
    echo "$s"
}

# The frames the compositor put on the screen: its page flips, counted as the flip events DRM delivers to it (the
# same tracepoint on i915, radeon and msm), with perf as root. A client's own frame rate is fps.<workload>. A sum of
# CPU time says little without them: a compositor that shows more frames makes its clients draw more (resize on the
# X200). FLIPS is 1 when perf can count them, found out on first use
FLIP_EVENT=drm:drm_vblank_event_delivered
FLIPS=""
flips_counted() {
    if [ -z "$FLIPS" ]; then
        FLIPS=0
        [ $ROOT = 1 ] && command -v perf >/dev/null && perf stat -a -x, -e $FLIP_EVENT -- true >/dev/null 2>&1 && FLIPS=1
    fi
    [ $FLIPS = 1 ]
}

# The time the GPU's render engine was busy over the same window, from the i915 PMU (`gpu.<workload>.busy_percent`;
# radeon and msm have no such counter, nothing is reported there). The compositor's blending, the clients' drawing
# and Mesa's copies all count, so read it with the compositor's CPU time: work that moves to the GPU shows here.
GPU_EVENT=i915/rcs0-busy/
GPU_BUSY=""
gpu_busy_counted() {
    if [ -z "$GPU_BUSY" ]; then
        GPU_BUSY=0
        [ $ROOT = 1 ] && command -v perf >/dev/null && perf stat -a -x, -e $GPU_EVENT -- true >/dev/null 2>&1 && GPU_BUSY=1
    fi
    [ $GPU_BUSY = 1 ]
}

# GPU buffers are system memory on integrated graphics and in no process statistic. Prints the total, the shared and the
# purgeable part in KiB: an open DRM file shows up once per file descriptor, a client id is counted once. Purgeable
# buffers are those Mesa keeps in its cache for reuse, counted in the total, but the kernel takes them back when it
# needs memory
gpu_memory() {
    cat /proc/$P/fdinfo/* 2>/dev/null | awk '
        function kib(v, unit) {return unit == "MiB" ? v * 1024 : unit == "KiB" ? v : v / 1024}
        function commit() {
            if (id != "" && !(id in seen)) {
                total += t
                shared += s
                purgeable += u
                seen[id] = 1
            }
            t = s = u = 0
        }
        /^drm-client-id:/ {commit(); id = $2}
        /^drm-total-/ {t += kib($2, $3)}
        /^drm-shared-/ {s += kib($2, $3)}
        /^drm-purgeable-/ {u += kib($2, $3)}
        END {commit(); printf "%d %d %d\n", total, shared, purgeable}'
}

memory() { # name
    local gpu shared purgeable
    awk -v r=$ROUND -v n="$1" '
        /^(Rss|Pss|Pss_Anon|Pss_File|Anonymous|AnonHugePages|Private_Clean|Private_Dirty):/ {sub(":", "", $1); printf "@ %s mem.%s.%s_kB %s\n", r, n, $1, $2}
    ' /proc/$P/smaps_rollup
    value "mem.$1.heap_kB" "$(awk '/\[heap\]/ {h = 1; next} h && /^Rss:/ {print $2; exit}' /proc/$P/smaps)"
    # the compositor's own code: the executable mapping of its binary, resident pages
    value "mem.$1.text_kB" "$(awk -v exe="$(readlink /proc/$P/exe)" '$2 ~ /x/ && $6 == exe {t = 1; next} /^[0-9a-f]+-/ {t = 0} t && /^Rss:/ {print $2; exit}' /proc/$P/smaps)"
    read -r gpu shared purgeable < <(gpu_memory)
    value "mem.$1.gpu_kB" "$gpu"
    value "mem.$1.gpu_private_kB" "$((gpu - shared))"
    value "mem.$1.gpu_purgeable_kB" "$purgeable"
    value "mem.$1.threads" "$(awk '/^Threads:/ {print $2}' /proc/$P/status)"
}

# the instructions and cycles of the compositor over the window, energy mode only
window() { # name
    if [ "$MODE" = energy ] && command -v perf >/dev/null; then
        perf stat -x, -o "$OUT/$1.perf" -e instructions,cycles -p $P -- sleep "$SECONDS_PER_RUN" >/dev/null 2>&1 && return
    fi
    sleep "$SECONDS_PER_RUN"
}

bench() { # name
    local name=$1 t0 t1 c0 c1 m0 m1 u0 u1 k0 k1 b0 b1 sampler="" flipper="" user away
    if command -v pidstat >/dev/null; then
        pidstat -u -p $P 1 "$SECONDS_PER_RUN" >"$OUT/$name.pidstat" &
        sampler=$!
    fi
    if flips_counted; then
        local events="-e $FLIP_EVENT"
        gpu_busy_counted && events="$events -e $GPU_EVENT"
        perf stat -a -x, $events -o "$OUT/$name.flips" -- sleep "$SECONDS_PER_RUN" >/dev/null 2>&1 &
        flipper=$!
    fi
    battery_check
    user=$(cgroot)
    mapfile -t away < <(escaped)
    m0=$(mark) c0=$(cputime) t0=$(date +%s%N) u0=$(cgtime "$user") k0=$(cgsum "$user/$SLICE" "${away[@]}") b0=$(busytime)
    window "$name"
    c1=$(cputime) t1=$(date +%s%N) u1=$(cgtime "$user") k1=$(cgsum "$user/$SLICE" "${away[@]}") b1=$(busytime) m1=$(mark)
    WINDOW_END=$t1 # for a workload that checks its client was still at work then
    [ -n "$sampler" ] && wait "$sampler"
    [ -n "$flipper" ] && wait "$flipper"
    echo "--- $name; clients: $(clients)$(in_the_way)"
    [ ${#away[@]} -gt 0 ] && echo "    clients outside the slice, counted with it: ${away[*]##*/}"
    [ -n "$(in_the_way)" ] && value "invalid.$name" 1
    cpu=$(percent $((c1 - c0)) $((t1 - t0)))
    value "cpu.$name.percent" "$cpu"
    # the clients' slice is there while they run; without clients it reads nothing at both ends
    if [ ${#SCOPE[@]} -gt 0 ] && [ "${k1:-0}" -ge "${k0:-0}" ]; then
        value "cpu.$name.clients_percent" "$(percent $((${k1:-0} - ${k0:-0})) $((t1 - t0)))"
    fi
    [ -n "$u0" ] && [ -n "$u1" ] && value "cpu.$name.total_percent" "$(percent $((u1 - u0)) $((t1 - t0)))"
    value "cpu.$name.machine_percent" "$(percent $((b1 - b0)) $((t1 - t0)))"
    # and per frame on the screen (`cpu.<workload>.ms_per_frame`, `gpu.<workload>.busy_ms_per_frame`): the compositor's
    # CPU time and the GPU's busy time in milliseconds for each frame it showed, so a build that shows more frames is
    # not read as one that costs more (asked for by the user on 2026-10-29: 14.4% at 40 fps against 18.2% at 55 is
    # 3.6 against 3.3 ms a frame)
    [ -n "$flipper" ] && awk -F, -v r=$ROUND -v n="$name" -v s="$SECONDS_PER_RUN" -v e=$FLIP_EVENT -v g=$GPU_EVENT -v cpu="$cpu" '
        $3 == e && $1 ~ /^[0-9]+$/ {fps = $1 / s; printf "@ %s fps.%s.screen %.1f\n", r, n, fps}
        $3 == g && $1 ~ /^[0-9]+$/ {busy = 100 * $1 / (s * 1e9); printf "@ %s gpu.%s.busy_percent %.1f\n", r, n, busy}
        END {
            if (fps >= 1) {
                printf "@ %s cpu.%s.ms_per_frame %.2f\n", r, n, cpu * 10 / fps
                if (busy != "") printf "@ %s gpu.%s.busy_ms_per_frame %.2f\n", r, n, busy * 10 / fps
            }
        }' "$OUT/$name.flips"
    if [ "$MODE" = energy ]; then
        [ -s "$OUT/$name.perf" ] && awk -v r=$ROUND -v n="$name" -F, '
            $1 ~ /^[0-9]+$/ {k = $3; sub(/:.*/, "", k); printf "@ %s perf.%s.M%s %.2f\n", r, n, k, $1 / 1e6}
        ' "$OUT/$name.perf"
        if [ "$METER" != none ]; then
            local w wp=- fps=-
            w=$(watts "$m0" "$m1")
            value "power.$name.W" "$w"
            if [ -n "$PSYS" ]; then
                wp=$(watts "$m0" "$m1" 3)
                value "power.$name.psys_W" "$wp"
            fi
            # the frames on the screen, for the energy per frame
            [ -n "$flipper" ] && fps=$(awk -F, -v s="$SECONDS_PER_RUN" -v e=$FLIP_EVENT '
                $3 == e && $1 ~ /^[0-9]+$/ && $1 >= s {printf "%.3f", $1 / s}' "$OUT/$name.flips")
            # the net power needs the idle baseline after the workload, see baseline()
            PENDING="$name $w $(((m1 - m0) / 1000000)) $wp ${fps:--}"
        fi
    fi
    [ -n "$sampler" ] && awk -v r=$ROUND -v n="$name" -v p="$PROCESS" '
        $1 == "Average:" {printf "@ %s cpu.%s.user %s\n@ %s cpu.%s.kernel %s\n", r, n, $4, r, n, $5; next}
        $NF == p {v = $(NF - 2); s += v; q += v * v; c++}
        END {if (c > 1) printf "@ %s cpu.%s.stddev %.2f\n", r, n, sqrt((q - s * s / c) / (c - 1))}
    ' "$OUT/$name.pidstat"
}

perf_rec() { # name
    local name=$1 c0 c1 t0 t1
    c0=$(cputime) t0=$(date +%s%N)
    perf record -q -F 999 --call-graph fp -p $P -o "$OUT/$name.data" -- sleep "$SECONDS_PER_RUN" >/dev/null 2>&1
    c1=$(cputime) t1=$(date +%s%N)
    WINDOW_END=$t1
    local list
    list=$(clients)
    echo
    echo "################ $name"
    echo "compositor cpu $(awk -v c=$((c1 - c0)) -v t=$((t1 - t0)) 'BEGIN {printf "%.2f", 100 * c / t}')%; clients: ${list:-none}$(in_the_way)"
    [ -s "$OUT/$name.data" ] || { echo "perf recorded nothing (kernel.perf_event_paranoid, or perf is not installed)"; return; }
    echo "--- self time by library"
    perf report -i "$OUT/$name.data" --no-children --sort dso --stdio -g none 2>/dev/null | grep -E "^ +[0-9]" | head -6
    echo "--- self time by function"
    perf report -i "$OUT/$name.data" --no-children --sort symbol --stdio -g none 2>/dev/null | grep -E "^ +[0-9]" | head -10 | sed -E 's/ +- +- +$//' | cut -c1-140
    echo "--- inclusive time of the main stages"
    perf report -i "$OUT/$name.data" --children --sort symbol --stdio -g none 2>/dev/null | grep -E "^ +[0-9]" |
        grep -E "\] ($STAGES)" |
        awk '{k=$0; sub(/^ +[0-9.]+% +[0-9.]+% +\[.\] /,"",k); sub(/\(.*/,"",k); sub(/[ \t-]+$/,"",k); if(!(k in s)){s[k]=1; printf "  %7s  %s\n",$1,k}}' | head -24
}

percent() { awk -v c="$1" -v t="$2" 'BEGIN {printf "%.2f", 100 * c / t}'; } # ns of CPU time, ns of wall time

rec() {
    if [ "$MODE" = perf ]; then perf_rec "$1"; else bench "$1"; fi
}
