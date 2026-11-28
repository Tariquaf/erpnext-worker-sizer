# erpnext-worker-sizer: scale ERPNext / Frappe background workers to your server

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![ERPNext](https://img.shields.io/badge/ERPNext-v14%20%7C%20v15%20%7C%20v16-0089FF)](https://erpnext.com)
[![Frappe](https://img.shields.io/badge/Frappe-v14%20%7C%20v15%20%7C%20v16-0089FF)](https://frappe.io)
[![Shell: bash](https://img.shields.io/badge/shell-bash-4EAA25)](scale_workers.sh)
[![Tested on Ubuntu 24.04](https://img.shields.io/badge/tested-Ubuntu%2024.04-E95420)](#supported-systems-and-versions)

**Increase (or reduce) the number of ERPNext / Frappe background workers safely,
sized to your CPU cores, RAM and database location: one bash script for any
production bench managed by Supervisor.**

Size the background workers of a [Frappe](https://frappe.io) / [ERPNext](https://erpnext.com)
bench to the server it runs on, in one command. Useful when ERPNext feels slow because
background jobs queue up: slow **stock reposting** (Repost Item Valuation), long
**data imports**, delayed **emails**, **reports** or **scheduled jobs**, or an RQ
queue that never empties.

Frappe runs a fixed number of background workers (`background_workers` in
`common_site_config.json`, **1 by default**). Nothing raises that number when the
server has more cores, so long jobs such as stock reposting (Repost Item Valuation),
data imports, report generation and email queues wait behind each other on one
worker. `scale_workers.sh` looks at the machine and the database, suggests a worker
count, and applies it safely: going up or down, never in the middle of a running job.

```
$ ./scale_workers.sh --check
Bench:      /home/frappe/frappe-bench
Machine:    8 cores, 16.0 GB RAM
Database:
    erp.example.com: localhost:3306 (this server)
    MariaDB here uses 0.7 GB
Rule:       database on this server: half the cores = 4; memory allows 5
Suggested:  4
Current:    1 per queue (short and long)
```

## Requirements

- A bench set up for production with **Supervisor** (`bench setup production`).
  Development benches (`bench start`) and systemd setups are not supported: their
  workers aren't managed by Supervisor.
- Run as the **bench user** (the `frappe_user` in `common_site_config.json`).
- `sudo` rights for `supervisorctl` (you'll be asked for your password when applying).
- `python3`, and `redis-cli` for the check for running jobs (without it the script
  warns and can't check).

## Supported systems and versions

| | Tested | Expected to work | Not supported |
|---|---|---|---|
| **Linux** | Ubuntu 24.04 LTS | Ubuntu 22.04 / 20.04, Debian 11 / 12, other systemd-based distributions with Supervisor (Rocky, AlmaLinux, CentOS Stream) | macOS, Windows/WSL1, Alpine and other musl or BusyBox systems |
| **Frappe / ERPNext** | v16 | v15, v14 | v13 and older (untested); Frappe Cloud and Docker images (workers are managed by the platform, not Supervisor) |
| **bench CLI** | 5.31 | 5.x | versions without `bench setup supervisor --yes` |
| **Database** | MariaDB 10.11 | MariaDB 10.6+, MySQL 8 (database location check only) | — |
| **Process manager** | Supervisor 4.2 | Supervisor 3.3+ | systemd setups (`bench setup systemd`), `bench start` dev mode |

"Expected to work" means the script relies only on what these provide, but it has
not been run there. It needs:

- `bash` 4 or later, GNU `coreutils` (`nproc`), `procps` (`ps -C`), `getent`,
  `hostname -I`, `awk` and `find`: present on standard Ubuntu, Debian and RHEL-family
  installs;
- `/proc/meminfo` (Linux only);
- `python3` (3.6 or later; any bench already has one);
- `redis-cli` for the running-job check (installed with Redis on bench servers);
- a bench whose `config/supervisor.conf` has Frappe's worker programs and honours
  `background_workers` (bench 5.x, Frappe v14 and later).

Results on other systems, working or not, are welcome as an issue.

## Install

Into your bench folder (usually `~/frappe-bench`):

```bash
cd ~/frappe-bench
curl -fsSLO https://raw.githubusercontent.com/Tariquaf/erpnext-worker-sizer/main/scale_workers.sh
chmod +x scale_workers.sh
```

Or clone the repository anywhere and point it at the bench with `--bench`.

## Usage

```bash
./scale_workers.sh --check     # show the machine, database and counts; change nothing
./scale_workers.sh             # apply the suggested count (asks first)
./scale_workers.sh 3           # use exactly 3 workers, more or fewer than now
./scale_workers.sh 2 --yes     # don't ask
./scale_workers.sh --force     # apply even while a job is running (see below)
./scale_workers.sh --bench /opt/bench/frappe-bench --check
./scale_workers.sh --help
```

The bench is found automatically: `--bench PATH`, else the script's own folder, else
the current folder or one of its parents, else `~/frappe-bench`.

When it applies a change it runs:

```bash
bench set-config -g background_workers N
bench setup supervisor --yes
sudo supervisorctl reread
sudo supervisorctl update
```

and lists the worker processes that are now running. `N` is the number of workers
for **each** of Frappe's short and long worker programs.

## How the count is chosen

The suggestion is the smaller of a **CPU rule** and a **memory rule**, kept between
1 and 12.

| Where the database is | CPU rule | Why |
|---|---|---|
| On this server | half the cores | MariaDB competes with the workers for the same CPUs |
| On another server | all cores but 2 | the 2 are kept for the web processes, scheduler and Redis |

Each site's `db_host` (from `site_config.json`, else `common_site_config.json`, else
`localhost`) is checked: `localhost`, `127.*`, `::1`, the machine's host name or any
of its own IP addresses count as this server. If the sites use both, the script
sizes for the local one, the safer choice.

**Memory rule:** the memory of a MariaDB running on this machine is subtracted first;
workers may use half of the rest, at 1.5 GB per worker (what one may need during a
large repost or import). On a 16 GB server with a local MariaDB using 0.7 GB, that
allows 5.

Examples:

| Server | Database | Suggested |
|---|---|---|
| 4 cores, 8 GB | local | 2 |
| 8 cores, 16 GB | local | 4 |
| 8 cores, 16 GB | remote | 5 (memory-bound; CPU rule gives 6) |
| 16 cores, 64 GB | remote | 12 (upper limit; CPU rule gives 14) |

The limits are variables at the top of the script:

```bash
MIN_WORKERS=1
MAX_WORKERS=12
GB_PER_WORKER=1.5          # memory one worker may need during a repost or import
RAM_SHARE=0.5              # share of the free-for-Frappe memory given to workers
CORES_KEPT_REMOTE_DB=2     # cores kept for web, scheduler and Redis when the DB is remote
```

Any number you give on the command line (1 to 32) overrides the suggestion. The
script warns when it is more than memory allows.

## Safety

- **A change restarts every worker**, in both directions, because Supervisor
  rebuilds the whole worker group when its process count changes. Each worker
  finishes its current job first, waiting up to its `stopwaitsecs` (Frappe sets
  1560 seconds, 26 minutes, for long workers); a job still running after that is
  killed.
- So the script **changes nothing while any background job is running**: it asks
  Redis (the `redis_queue` of the bench) for busy workers and stops if it finds one.
  `--force` skips this check.
- It asks before changing anything unless you pass `--yes`.
- `bench setup supervisor --yes` regenerates `config/supervisor.conf` from bench's
  template. If you edited that file by hand, those edits are replaced; that is true
  for every `bench setup supervisor`.

## Which jobs it speeds up

Every job Frappe and ERPNext put on their background queues, not just reposting.
Frappe's short workers take the **short** and **default** queues; its long workers
take **long**, **default** and **short**, so more workers mean more capacity on
every queue:

| Job | Queue |
|---|---|
| Prepared reports (heavy reports such as General Ledger, Stock Ledger and Stock Balance run in the background) | long |
| Data Import | default |
| Sending emails (email queue) | short; bulk sends on long |
| Scheduled jobs (hourly, daily, ERPNext's maintenance tasks) | default; long for "Long" and "Maintenance" jobs |
| Bulk updates, bulk submit or cancel from list views | short |
| Stock reposting (Repost Item Valuation) | long, only with **Enable Parallel Reposting** (see below) |
| Backups, PDF generation, webhooks, custom apps' jobs | various |

What it doesn't change:

- **A single job doesn't get faster.** More workers run more jobs at the same time,
  so fewer wait in the queue; one slow report or one large import takes as long as
  before.
- **Reports opened in the browser** run in the web processes (gunicorn,
  `gunicorn_workers`) unless they are prepared reports; this script doesn't change
  those.
- **Jobs that run one at a time by design** stay that way: ERPNext's hourly
  sequential repost job, and jobs with a fixed job id (a Data Import never runs
  twice at once).
- **The database can become the limit.** With more jobs in parallel, a MariaDB on
  the same server shares the same cores, which is why the script gives workers only
  half the cores in that case.

## More workers and stock reposting

ERPNext's hourly repost job works through the Repost Item Valuation queue one entry
after another, so extra workers alone don't speed up reposting. To spread reposts
over the workers, open **Stock Reposting Settings**, tick **Enable Parallel
Reposting** and set **No of Parallel Reposting (Per Item)** to about the worker
count. ERPNext then starts reposts every 15 minutes across the long workers.

To run the queued reposts at once instead (sequential, in your terminal):

```bash
bench --site your.site execute erpnext.stock.doctype.repost_item_valuation.repost_item_valuation.repost_entries
```

(It does nothing while parallel reposting is enabled, or outside a reposting time
slot if one is set.)

## Watch after a change

```bash
sudo supervisorctl status | grep worker
free -h                                  # no swapping
bench doctor                             # workers and queues per site
```

If the server starts swapping, go back down: `./scale_workers.sh 2`.

## License

[MIT](LICENSE)
