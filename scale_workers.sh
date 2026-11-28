#!/bin/bash
# Size a Frappe / ERPNext bench's workers to the machine it runs on, or to a number
# you give: the background workers (short + long queues; the default) or, with
# --web, the gunicorn web workers. Everything is read from the bench itself, so the
# same file works on any server: copy it into (or run it against) any bench folder.
#
#   scale_workers.sh              suggest a background worker count, ask, then apply
#   scale_workers.sh 3            use 3 background workers (more or fewer than now)
#   scale_workers.sh --web        suggest a web (gunicorn) worker count, ask, apply
#   scale_workers.sh --web 9      use 9 web workers
#   scale_workers.sh --check      only show the machine, database and both counts
#   options: --yes (don't ask)  --force (apply even while a background job runs)
#            --bench PATH (bench folder; default: this script's folder, the
#            current folder or a parent of it, then ~/frappe-bench)
#
# Background rule: a MariaDB on this server shares its cores and memory with the
# workers, so they get half the cores; a database on another server leaves this
# one to the web and background processes, so they get all cores but 2.
# Web rule: bench's own 2 x cores + 1 (each gunicorn worker serves one request at a
# time). Memory caps both.
# A background change restarts every background worker (each finishes its job
# first, up to the long worker's stopwaitsecs), so it waits while a job runs.
# A web change restarts the website: requests get the graceful timeout to finish,
# and users can see a few seconds of "502 Bad Gateway".
#
# https://github.com/Tariquaf/erpnext-worker-sizer (MIT License)
set -Eeuo pipefail
# Never stop silently: name the line and command that failed.
trap 'echo "scale_workers.sh: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# ---- tunables -------------------------------------------------------------------
MIN_WORKERS=1              # background workers (per queue)
MAX_WORKERS=12
GB_PER_WORKER=1.5          # memory one background worker may need during a repost or import
RAM_SHARE=0.5              # share of the free-for-Frappe memory given to background workers
CORES_KEPT_REMOTE_DB=2     # cores kept for web, scheduler and Redis when the DB is remote
MIN_WEB_WORKERS=2          # web (gunicorn) workers
MAX_WEB_WORKERS=65
GB_PER_WEB_WORKER=0.25     # memory of one gunicorn worker (shared code thanks to --preload)
WEB_RAM_SHARE=0.3          # share of the free-for-Frappe memory given to web workers
# ----------------------------------------------------------------------------------

want="" ; yes=0 ; force=0 ; check=0 ; web=0 ; bench_dir=""
while [ $# -gt 0 ]; do
    case "$1" in
        --yes) yes=1 ;;
        --force) force=1 ;;
        --check) check=1 ;;
        --web) web=1 ;;
        --bench) shift; bench_dir="${1:-}" ;;
        -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        ''|*[!0-9]*) echo "Unknown argument: $1 (see --help)" >&2; exit 2 ;;
        *) want="$1" ;;
    esac
    shift
done

is_bench() { [ -f "$1/sites/common_site_config.json" ] && [ -d "$1/apps/frappe" ]; }
find_bench() {
    local d
    if [ -n "$bench_dir" ]; then
        is_bench "$bench_dir" && { (cd "$bench_dir" && pwd); return; }
        return 1  # a folder was given: don't fall back to another bench
    fi
    d="$(cd "$(dirname "$0")" && pwd)"
    is_bench "$d" && { echo "$d"; return; }
    d="$PWD"
    while [ "$d" != "/" ]; do is_bench "$d" && { echo "$d"; return; }; d="$(dirname "$d")"; done
    is_bench "$HOME/frappe-bench" && { echo "$HOME/frappe-bench"; return; }
    return 1
}
BENCH="$(find_bench)" || { echo "No bench found${bench_dir:+ in $bench_dir}: run it inside a bench folder or pass --bench PATH." >&2; exit 2; }
cd "$BENCH"

# common_site_config.json and site_config.json values, read with Python
read_conf() {
    python3 - "$@" <<'PY'
import json, sys, glob
common = json.load(open("sites/common_site_config.json"))
what = sys.argv[1]
if what == "common":
    print(common.get(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else ""))
elif what == "text_numbers":  # worker counts saved as text, e.g. "4" (bench set-config without -p)
    for key in ("background_workers", "gunicorn_workers"):
        value = common.get(key)
        if isinstance(value, str) and value.strip().isdigit():
            print(key, value.strip())
elif what == "db_hosts":  # one line per site: site host port
    for path in sorted(glob.glob("sites/*/site_config.json")):
        try:
            site = json.load(open(path))
        except Exception:
            continue
        if not site.get("db_name"):
            continue
        host = site.get("db_host") or common.get("db_host") or "localhost"
        port = site.get("db_port") or common.get("db_port") or 3306
        print(path.split("/")[1], host, port)
PY
}

frappe_user="$(read_conf common frappe_user "")"
if [ -n "$frappe_user" ] && [ "$(id -un)" != "$frappe_user" ]; then
    echo "Run this as the bench user '$frappe_user' (now: $(id -un))." >&2; exit 2
fi
BENCH_CMD="$(command -v bench || true)"
[ -z "$BENCH_CMD" ] && [ -x "$HOME/.local/bin/bench" ] && BENCH_CMD="$HOME/.local/bin/bench"
[ -z "$BENCH_CMD" ] && { echo "The bench command was not found." >&2; exit 2; }

# ---- machine ----------------------------------------------------------------------
cores=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || grep -c ^processor /proc/cpuinfo)
mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)

# ---- database: on this server or elsewhere -------------------------------------
# This machine's addresses: hostname -I where it exists, else ip(8)
local_ips=" $( { hostname -I 2>/dev/null || ip -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}' || true; } | tr '\n' ' ') 127.0.0.1 ::1 "
host_short="$(hostname 2>/dev/null || true)"; host_full="$(hostname -f 2>/dev/null || true)"
is_local_host() {
    local host="$1" ip
    case "$host" in localhost|127.*|::1) return 0 ;; esac
    { [ -n "$host_short" ] && [ "$host" = "$host_short" ]; } && return 0
    { [ -n "$host_full" ] && [ "$host" = "$host_full" ]; } && return 0
    for ip in $( { getent ahosts "$host" 2>/dev/null || true; } | awk '{print $1}' | sort -u); do
        case "$ip" in 127.*|::1) return 0 ;; esac
        [[ "$local_ips" == *" $ip "* ]] && return 0
    done
    return 1
}
db_local=0 ; db_remote=0 ; db_lines=""
while read -r site host port; do
    [ -z "$site" ] && continue
    if is_local_host "$host"; then where="this server"; db_local=1; else where="another server"; db_remote=1; fi
    db_lines+="    $site: $host:$port ($where)"$'\n'
done < <(read_conf db_hosts)
# ps exits 1 when no such process runs (a database on another server): not an error
db_rss_kb=$( { ps -o rss= -C mariadbd,mysqld 2>/dev/null || true; } | awk '{s+=$1} END {print s+0}')
db_note=""
[ "$db_local" -eq 1 ] && [ "$db_rss_kb" -eq 0 ] && db_note=" (but no mariadbd process is running here)"
free_for_frappe_kb=$(( mem_kb - db_rss_kb ))   # a MariaDB running here keeps its memory
clamp() { local v=$1 lo=$2 hi=$3; echo $(( v < lo ? lo : (v > hi ? hi : v) )); }
min() { echo $(( $1 < $2 ? $1 : $2 )); }
ram_allows() { awk -v m="$free_for_frappe_kb" -v s="$1" -v g="$2" 'BEGIN {printf "%d", m / 1048576 * s / g}'; }

# ---- suggested counts -------------------------------------------------------------
if [ "$db_local" -eq 1 ]; then
    bg_rule="database on this server: half the cores"
    bg_by_cpu=$(( cores / 2 ))
else
    bg_rule="database on another server: all cores but $CORES_KEPT_REMOTE_DB"
    bg_by_cpu=$(( cores - CORES_KEPT_REMOTE_DB ))
fi
bg_by_ram=$(ram_allows "$RAM_SHARE" "$GB_PER_WORKER")
bg_suggested=$(clamp "$(min "$bg_by_cpu" "$bg_by_ram")" "$MIN_WORKERS" "$MAX_WORKERS")
web_by_cpu=$(( 2 * cores + 1 ))
web_by_ram=$(ram_allows "$WEB_RAM_SHARE" "$GB_PER_WEB_WORKER")
web_suggested=$(clamp "$(min "$web_by_cpu" "$web_by_ram")" "$MIN_WEB_WORKERS" "$MAX_WEB_WORKERS")

# ---- what Supervisor runs now, and what the config says --------------------------
SUP_CONF="$BENCH/config/supervisor.conf"
sup_bg="" ; sup_web="" ; graceful="" ; stopwait=""
if [ -f "$SUP_CONF" ]; then
    sup_bg=$(awk '/short-worker\]/ {f=1} f && /^numprocs/ {split($0, a, "="); print a[2]; exit}' "$SUP_CONF")
    sup_web=$(awk '/-web\]/ {f=1} f && /^command=.*gunicorn/ {for (i = 1; i < NF; i++) if ($i == "-w" || $i == "--workers") {print $(i + 1); exit}}' "$SUP_CONF")
    graceful=$(awk '/-web\]/ {f=1} f && /^command=.*gunicorn/ {for (i = 1; i < NF; i++) if ($i == "--graceful-timeout") {print $(i + 1); exit}}' "$SUP_CONF")
    stopwait=$(awk '/long-worker\]/ {f=1} f && /^stopwaitsecs/ {split($0, a, "="); print a[2]; exit}' "$SUP_CONF")
fi
conf_bg="$(read_conf common background_workers 1)"
conf_web="$(read_conf common gunicorn_workers "")"
current_bg="${sup_bg:-$conf_bg}"
current_web="${sup_web:-${conf_web:-?}}"

gb() { awk -v k="$1" 'BEGIN {printf "%.1f", k / 1048576}'; }
echo "Bench:       $BENCH"
echo "Machine:     $cores cores, $(gb "$mem_kb") GB RAM"
echo "Database:${db_note}"
if [ -n "$db_lines" ]; then printf "%s" "$db_lines"; else echo "    (no sites)"; fi
[ "$db_local" -eq 1 ] && [ "$db_remote" -eq 1 ] && echo "    (sites on both: sized for the local one)"
[ "$db_rss_kb" -gt 0 ] && echo "    MariaDB here uses $(gb "$db_rss_kb") GB"
echo "Background:  $bg_rule = $bg_by_cpu; memory allows $bg_by_ram"
echo "             suggested $bg_suggested, now $current_bg per queue (short and long)"
echo "Web:         2 x cores + 1 = $web_by_cpu; memory allows $web_by_ram"
echo "             suggested $web_suggested, now $current_web gunicorn workers"
# The config and supervisor.conf can differ when one was edited without the other
[ -n "$sup_bg" ] && [ "$sup_bg" != "$conf_bg" ] && \
    echo "Note: background_workers in the config is $conf_bg, but Supervisor runs $sup_bg."
[ -n "$sup_web" ] && [ -n "$conf_web" ] && [ "$sup_web" != "$conf_web" ] && \
    echo "Note: gunicorn_workers in the config is $conf_web, but Supervisor runs $sup_web."

# The command for each count that differs from what runs now
script_cmd="$0"; [ "$script_cmd" = "scale_workers.sh" ] && script_cmd="./scale_workers.sh"
hint() {  # current suggested command what
    local gap=$(( $1 > $2 ? $1 - $2 : $2 - $1 ))
    [ "$gap" -eq 0 ] && return 0
    local note=""
    [ "$gap" -eq 1 ] && note="   # optional: only 1 from now"
    hints+="    $3$note"$'\n'
}
hints=""
[[ "$current_bg" =~ ^[0-9]+$ ]] && hint "$current_bg" "$bg_suggested" "$script_cmd $bg_suggested"
[[ "$current_web" =~ ^[0-9]+$ ]] && hint "$current_web" "$web_suggested" "$script_cmd --web $web_suggested"
if [ -n "$hints" ]; then
    echo "To change to the suggested counts:"
    printf "%s" "$hints"
else
    echo "Both counts match the suggestions: nothing to change."
fi
[ "$check" -eq 1 ] && exit 0

# ---- what to change ---------------------------------------------------------------
if [ "$web" -eq 1 ]; then
    kind="web (gunicorn) workers"; key=gunicorn_workers; current="$current_web"
    target="${want:-$web_suggested}"; by_ram=$web_by_ram; limit=128
else
    kind="background workers"; key=background_workers; current="$current_bg"
    target="${want:-$bg_suggested}"; by_ram=$bg_by_ram; limit=32
fi
if [ "$target" -lt 1 ] || [ "$target" -gt "$limit" ]; then echo "Use a number from 1 to $limit." >&2; exit 2; fi
if [ "$target" = "$current" ]; then echo "Already $current $kind: nothing to change."; exit 0; fi
[ "$target" -gt "$by_ram" ] && echo "Note: $target is more than memory suggests ($by_ram); watch 'free -h'."

# ---- production setup: supervisor ---------------------------------------------
if [ ! -f "$SUP_CONF" ] || ! grep -q -- '-worker\]' "$SUP_CONF" || ! grep -q -- '-web\]' "$SUP_CONF"; then
    echo "No supervisor config with web and worker programs in $SUP_CONF: this bench isn't set up" >&2
    echo "for production (bench setup production), so its processes aren't managed by Supervisor." >&2; exit 2
fi

# bench setup supervisor writes both settings from the config, so a setting whose
# running value differs from the config changes (and restarts) too.
bg_changes=0 ; web_changes=0
if [ "$web" -eq 1 ]; then
    web_changes=1
    [ -n "$sup_bg" ] && [ "$sup_bg" != "$conf_bg" ] && bg_changes=1
else
    bg_changes=1
    [ -n "$sup_web" ] && [ -n "$conf_web" ] && [ "$sup_web" != "$conf_web" ] && web_changes=1
fi
[ "$web" -eq 1 ] && [ "$bg_changes" -eq 1 ] && \
    echo "Also changes: background workers from $sup_bg to $conf_bg (the config's value)."
[ "$web" -eq 0 ] && [ "$web_changes" -eq 1 ] && \
    echo "Also changes: web workers from $sup_web to $conf_web (the config's value)."

# ---- busy check: a restart under a running job delays or kills it --------------
if [ "$bg_changes" -eq 1 ]; then
    redis_url="$(read_conf common redis_queue "redis://127.0.0.1:11000")"
    busy=""
    if command -v redis-cli >/dev/null; then
        for w in $(redis-cli -u "$redis_url" smembers rq:workers 2>/dev/null); do
            [ "$(redis-cli -u "$redis_url" hget "$w" state 2>/dev/null)" = "busy" ] && busy+=" ${w#rq:worker:}"
        done
    else
        echo "Note: redis-cli not found, running jobs can't be checked."
    fi
    if [ -n "$busy" ]; then
        echo "Busy workers:$busy"
        if [ "$force" -eq 0 ]; then
            echo "Not changing anything now; try again when they finish, or use --force"
            echo "(each worker then finishes its job first, up to ${stopwait:-?} s, then the job is killed)."
            exit 1
        fi
        echo "--force: applying anyway."
    fi
fi
[ "$web_changes" -eq 1 ] && echo "The website restarts: requests get ${graceful:-30} s to finish; users can see a few seconds of \"502 Bad Gateway\"."

if [ "$yes" -eq 0 ]; then
    read -r -p "Change $kind from $current to $target? [y/N] " answer || answer=""
    case "$answer" in y|Y|yes|YES) ;; *) echo "Nothing changed."; exit 0 ;; esac
fi

# -p saves a number: without it bench saves the text "N", and bench setup supervisor
# then fails ("'<=' not supported between instances of 'str' and 'int'").
"$BENCH_CMD" set-config -g -p "$key" "$target"
while read -r text_key text_value; do  # repair a count an earlier run saved as text
    [ -z "$text_key" ] && continue
    echo "Saving $text_key ($text_value) as a number instead of text."
    "$BENCH_CMD" set-config -g -p "$text_key" "$text_value"
done < <(read_conf text_numbers)
"$BENCH_CMD" setup supervisor --yes
sudo supervisorctl reread
sudo supervisorctl update   # restarts only the programs whose settings changed
echo
sudo supervisorctl status | grep -E -- '-(web|worker)' || true
echo
if [ "$web" -eq 1 ]; then
    echo "Done: $target web (gunicorn) workers."
else
    echo "Done: $target short and $target long workers."
    echo "Reposts use them in parallel only with Stock Reposting Settings > Enable Parallel Reposting"
    echo "(No of Parallel Reposting about $target)."
fi
