#!/bin/bash
# Size Frappe's background workers (short + long queues) to the machine it runs on,
# or to a number you give. Everything is read from the bench itself, so the same
# file works on any server: copy it into (or run it against) any bench folder.
#
#   scale_workers.sh            suggest a count, ask, then apply
#   scale_workers.sh 3          use 3 workers (more or fewer than now)
#   scale_workers.sh --check    only show the machine, database and counts
#   options: --yes (don't ask)  --force (apply even while a job is running)
#            --bench PATH (bench folder; default: this script's folder, the
#            current folder or a parent of it, then ~/frappe-bench)
#
# Rule: a MariaDB on this server shares its cores and memory with the workers, so
# workers get half the cores; a database on another server leaves this one to the
# web and background processes, so workers get all cores but 2. Memory caps both.
# A change restarts every worker (each finishes its job first, up to the long
# worker's stopwaitsecs), so nothing changes while a background job is running.
#
# https://github.com/Tariquaf/erpnext-worker-sizer (MIT License)
set -Eeuo pipefail
# Never stop silently: name the line and command that failed.
trap 'echo "scale_workers.sh: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# ---- tunables -------------------------------------------------------------------
MIN_WORKERS=1
MAX_WORKERS=12
GB_PER_WORKER=1.5          # memory one worker may need during a repost or import
RAM_SHARE=0.5              # share of the free-for-Frappe memory given to workers
CORES_KEPT_REMOTE_DB=2     # cores kept for web, scheduler and Redis when the DB is remote
# ----------------------------------------------------------------------------------

want="" ; yes=0 ; force=0 ; check=0 ; bench_dir=""
while [ $# -gt 0 ]; do
    case "$1" in
        --yes) yes=1 ;;
        --force) force=1 ;;
        --check) check=1 ;;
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

# ---- suggested count --------------------------------------------------------------
if [ "$db_local" -eq 1 ]; then
    rule="database on this server: half the cores"
    by_cpu=$(( cores / 2 ))
else
    rule="database on another server: all cores but $CORES_KEPT_REMOTE_DB"
    by_cpu=$(( cores - CORES_KEPT_REMOTE_DB ))
fi
free_for_frappe_kb=$(( mem_kb - db_rss_kb ))   # a MariaDB running here keeps its memory
by_ram=$(awk -v m="$free_for_frappe_kb" -v s="$RAM_SHARE" -v g="$GB_PER_WORKER" \
    'BEGIN {printf "%d", m / 1048576 * s / g}')
suggested=$(( by_cpu < by_ram ? by_cpu : by_ram ))
suggested=$(( suggested < MIN_WORKERS ? MIN_WORKERS : (suggested > MAX_WORKERS ? MAX_WORKERS : suggested) ))
current="$(read_conf common background_workers 1)"

gb() { awk -v k="$1" 'BEGIN {printf "%.1f", k / 1048576}'; }
echo "Bench:      $BENCH"
echo "Machine:    $cores cores, $(gb "$mem_kb") GB RAM"
echo "Database:${db_note}"
if [ -n "$db_lines" ]; then printf "%s" "$db_lines"; else echo "    (no sites)"; fi
[ "$db_local" -eq 1 ] && [ "$db_remote" -eq 1 ] && echo "    (sites on both: sized for the local one)"
[ "$db_rss_kb" -gt 0 ] && echo "    MariaDB here uses $(gb "$db_rss_kb") GB"
echo "Rule:       $rule = $by_cpu; memory allows $by_ram"
echo "Suggested:  $suggested"
echo "Current:    $current per queue (short and long)"
[ "$check" -eq 1 ] && exit 0

target="${want:-$suggested}"
if [ "$target" -lt 1 ] || [ "$target" -gt 32 ]; then echo "Use a number from 1 to 32." >&2; exit 2; fi
if [ "$target" -eq "$current" ]; then echo "Already $current: nothing to change."; exit 0; fi
[ "$target" -gt "$by_ram" ] && echo "Note: $target is more than memory suggests ($by_ram); watch 'free -h'."

# ---- production setup: supervisor ---------------------------------------------
SUP_CONF="$BENCH/config/supervisor.conf"
if [ ! -f "$SUP_CONF" ] || ! grep -q -- '-worker\]' "$SUP_CONF"; then
    echo "No supervisor config with workers in $SUP_CONF: this bench isn't set up for production" >&2
    echo "(bench setup production), so its workers aren't managed by Supervisor." >&2; exit 2
fi
stopwait=$(awk '/long-worker\]/ {f=1} f && /^stopwaitsecs/ {split($0, a, "="); print a[2]; exit}' "$SUP_CONF")

# ---- busy check: a restart under a running job delays or kills it --------------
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

if [ "$yes" -eq 0 ]; then
    read -r -p "Change background workers from $current to $target? [y/N] " answer || answer=""
    case "$answer" in y|Y|yes|YES) ;; *) echo "Nothing changed."; exit 0 ;; esac
fi

"$BENCH_CMD" set-config -g background_workers "$target"
"$BENCH_CMD" setup supervisor --yes
sudo supervisorctl reread
sudo supervisorctl update
echo
sudo supervisorctl status | grep -- '-worker' || true
echo
echo "Done: $target short and $target long workers."
echo "Reposts use them in parallel only with Stock Reposting Settings > Enable Parallel Reposting"
echo "(No of Parallel Reposting about $target)."
