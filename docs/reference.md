# db-backup reference

A container that dumps PostgreSQL, MySQL and SQLite databases on a schedule, keeps daily, weekly and monthly copies, restores the latest dump into a scratch database to prove it works, and pings a Healthchecks-style endpoint on success or failure.

Dumps are plain `pg_dump`, `mariadb-dump` and `sqlite3` output, so they restore with the stock tools and need nothing from this project.

## How it runs

One container serves any number of databases. Each is a target in one YAML file, `/config/config.yaml`, mounted as the directory `/config` (mount the directory, not the file: a file replaced by a `git pull` keeps its old content inside a single-file bind mount).

```yaml
services:
  db-backup:
    image: ghcr.io/roleme/db-backup:0.0.1
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    mem_limit: 128m
    environment:
      APP_DB_PASSWORD: ${APP_DB_PASSWORD}
      APP_PING_URL: ${APP_PING_URL}
      APP_VERIFY_PING_URL: ${APP_VERIFY_PING_URL}
    volumes:
      - ./config:/config:ro
      - /srv/db-backups:/backups
      - /srv/apps/notes/data:/src/notes
```

`/config/config.yaml`:

```yaml
targets:
  app:
    driver: postgres
    host: app-postgres
    user: backup
    password_env: APP_DB_PASSWORD
    databases: [app]
    schedule: "20 1 * * *"
    verify_schedule: "0 5 * * 0"
    ping_url_env: APP_PING_URL
    verify_ping_url_env: APP_VERIFY_PING_URL
  notes:
    driver: sqlite
    paths:
      notes: /src/notes/notes.db
```

## Target fields

The file is parsed, not executed. The only top-level key is `targets`, a mapping of target name to settings; the name is letters, digits, `_` and `-`, starting with a letter or digit. Any unknown field is an error, so a typo cannot be silently ignored. Cron schedules and anything else YAML could read as a different type must be quoted. There is deliberately no plain password field: `password_env` names an environment variable of the container, and its value is passed to the target's process only. Each target runs in a clean environment holding only its own values.

| Field | Meaning |
|---|---|
| `driver` | `postgres`, `mysql` or `sqlite` (required) |
| `host`, `port`, `user` | connection (postgres and mysql) |
| `password_env` / `password_file` | the variable that holds the password, or a file that holds it. Set at most one |
| `tls.ca` | postgres and mysql: a PEM file with the CA that signed the server certificate; the connection then requires TLS and verifies the certificate chain and the host name (`sslmode=verify-full` for PostgreSQL, `--ssl-verify-server-cert` for MySQL) |
| `tls.fingerprint` | mysql only: pin the server certificate by its SHA-256 (or SHA-1) fingerprint, for a server whose certificate carries no matching host name, such as MySQL's auto-generated one; get it with `openssl x509 -in server-cert.pem -noout -fingerprint -sha256`. Set at most one of the two `tls` fields |
| `databases` | list of database names (postgres, mysql) |
| `paths` | sqlite: a map of dump name to database file, for example `notes: /src/notes/notes.db`; a name is letters, digits, `_` and `-`, so two files called `db.sqlite3` get two names |
| `extra_paths` | list of directories archived as `<name>-<stamp>.tar.gz` beside the dumps |
| `extra_opts` | list of extra flags for `pg_dump` / `mariadb-dump`, one flag or value per item; compression is `gzip_level`, so no `-Z` |
| `exclude_table_data` | list of tables whose rows are skipped; their schema is kept |
| `schedule`, `verify_schedule` | cron expressions (a seconds field is accepted); the defaults are `@daily` and no verification |
| `ping_url`, `verify_ping_url` (or `ping_url_env`, `verify_ping_url_env`) | pinged after a successful run; `/fail` is appended on failure or timeout. Each pair takes at most one |
| `keep.last`, `keep.days`, `keep.weeks`, `keep.months` | copies kept per tier, defaults 1, 7, 4, 6 |
| `gzip_level` | 1 to 9, default 6 |
| `gzip_rsyncable` | `true` writes the gzip as independent members cut at content-defined points, like `gzip --rsyncable`, so two dumps of nearly identical data share most of their compressed bytes and deduplicating backup tools store only the difference. The file stays a normal `.gz`; default `false` |
| `timeout` | seconds before a run is killed, default 3600 |

List items must not contain a comma or a line break, and `extra_opts` items must not contain whitespace.

Dump names are shared by all targets in `/backups` and each one is a folder there, so they must be unique across targets. The container refuses to start when two targets would write the same dump name.

The file is read once, when the container starts: it validates every target, builds the crontab and keeps its own copy of the file, so editing it in a running container changes nothing until the container is restarted. A target that fails validation (unknown field, both fields of a pair set, an invalid name or schedule, a schedule the scheduler rejects, an unset environment variable) is skipped: the reason is logged, its ping URL receives `/fail` when it can be read, and the container reports itself unhealthy while the other targets keep running. A file that cannot be read or parsed, two targets that would write the same dump name, and having no valid target at all stop the container. `BACKUP_ON_START=TRUE` runs every target once at start. Every target defaults to `@daily` and the runs start together at midnight, so give targets their own `schedule` to stagger them. Schedules are cron expressions of 5 to 7 fields, or an `@` shortcut. `CONFIG_FILE` overrides the path `/config/config.yaml`.

## Reaching the databases

The container must be able to open a connection to each database server. In Docker the usual way is a network shared with the database container. Prefer one network per database, marked `internal`, with this container attached to all of them: each database then sees only this container, and nothing on those networks has outbound access. Use the database container's name as `host`; service names such as `db` or `postgres` repeat between projects and collide on a shared network.

## Database users

Give the backup its own user per database.

- **PostgreSQL:** `CREATE ROLE backup LOGIN PASSWORD '...' CREATEDB IN ROLE pg_read_all_data;`. `CREATEDB` is for the scratch database that verification restores into, and the role needs `CONNECT` on the `postgres` database. `pg_read_all_data` does not cover large objects: a database that uses them fails the dump with `permission denied for large object`. Dumps are written with `--no-owner --no-privileges`, so they restore under any role; ownership becomes the restoring user's. Only trusted extensions can be restored by a non-superuser (for example `pgcrypto` and `uuid-ossp` are, `pg_stat_statements` is not): check `\dx` on the server before relying on verification.
- **MySQL:** grant the three statements below. Without `TRIGGER` or `SHOW_ROUTINE` the dump silently leaves triggers and routines out, and nothing detects that, because a user without those privileges cannot see them either. With the binary log on (the MySQL 8.4 default), restoring triggers and functions also needs `log_bin_trust_function_creators=1` on the server; verification strips `DEFINER` clauses, and each verification restore is written to the binary log. After rows were excluded, verification also checks the scratch database for child rows whose parent rows are gone.

  ```sql
  GRANT SELECT, SHOW VIEW, TRIGGER ON db.* TO 'backup'@'%';
  GRANT SHOW_ROUTINE ON *.* TO 'backup'@'%';
  GRANT ALL ON `dbb\_verify\_%`.* TO 'backup'@'%';
  ```
- **SQLite:** mount the application's data **directory** read-write. The dump runs `VACUUM INTO` over a read-only connection: it reads one consistent snapshot even while the application writes, produces a compacted copy and never modifies the source database. The mount is read-write only because SQLite needs the `-wal` and `-shm` files next to a WAL database. A read-only mount does work for a rollback-journal database and for a WAL database whose application keeps a connection open (the sidecar files exist), but an idle WAL database — closed cleanly, no `-wal`/`-shm` on disk — cannot be opened read-only at all (`unable to open database file`), so read-write is the safe default. A single-file mount cannot open a WAL database either.

## Excluding table rows

`exclude_table_data: [table1, table2]` keeps each table's schema and skips its rows, for tables such as execution logs or history. A restore brings those tables back empty. PostgreSQL uses `--exclude-table-data`; MySQL uses `--ignore-table-data=<db>.<table>`; for SQLite the rows are deleted in the dump copy with the table's triggers suspended, so no other table is altered. For SQLite and MySQL, verification then fails if the exclusion left child rows whose parent rows are gone.

## Output

```
/backups/<name>/latest.<sql|db|tar>.gz     symlink to the newest dump in last/
/backups/<name>/last/<name>-<yyyymmdd-hhmmss>.<sql|db|tar>.gz
/backups/<name>/daily/<name>-<yyyymmdd>...   weekly/ (ISO week)   monthly/ (yyyymm)
```

Each database, SQLite file or extra path (`<name>`) has its own folder. The four tiers are hardlinks of one file, so keeping all of them costs one copy. Retention is counted from the stamp in each file name, not from file times. `last` keeps the newest `keep.last` dumps (at least 1). `daily`, `weekly` and `monthly` keep the copies of the last `keep.days` days, `keep.weeks` ISO weeks and `keep.months` months, the period in progress included: `keep.days: 7` keeps today and the 6 days before it, and `0` keeps no copy in that tier. A dump is written to a temporary file and moved into place only after it completed, so a failed or killed run never leaves a dump that looks valid; temporary files older than an hour are removed at the start of each backup. A dump that contains no tables is treated as a failure.

## Verification

`verify_schedule` restores the newest dump into a scratch database (`dbb_verify_<name>`, or a temporary file for SQLite) and requires at least one table in the restore (for SQLite also a clean `PRAGMA integrity_check`). A truncated, corrupt or unreplayable dump fails and pings `/fail`. This is a restore test, not just a checksum. If the job is terminated (SIGTERM, or the `timeout` of the runner), the scratch database is still dropped; for PostgreSQL that uses `DROP DATABASE ... WITH (FORCE)`, so servers older than 13 are not supported.

## Alerting

Each target pings its own endpoint, so the absence of a ping is the alert for a hung or stopped container as well as for a failed dump. The container health check only reports that the scheduler is alive; it cannot see a hung job. Pings never fail a dump.

### Heartbeat

Per-target pings need one check per target. A heartbeat needs two for the whole container, however many targets it runs. Add a `heartbeat` section beside `targets`:

```yaml
heartbeat:
  ping_url_env: DUMPS_PING_URL
  schedule: "5 3 * * *"
  verify_ping_url_env: VERIFY_PING_URL
  verify_schedule: "30 6 * * 0"
```

| Field | Meaning |
|---|---|
| `ping_url` / `ping_url_env` | the check for dumps; set at most one, and `schedule` with it |
| `schedule` | when the dumps heartbeat runs; put it after the last backup of the night |
| `verify_ping_url` / `verify_ping_url_env` | the check for restore tests; set at most one, and `verify_schedule` with it |
| `verify_schedule` | when the verify heartbeat runs; put it after the last restore test |
| `max_age_hours` | how old a target's last successful backup may be, default 26, 1 to 87600 |
| `verify_max_age_hours` | the same for restore tests, default 192 (8 days), 1 to 87600 |

Every backup and verify run records its outcome under `/backups/.status/`, so the record survives restarts and redeploys. At its schedule the heartbeat reads the records: it pings the URL when every target's last run succeeded within its limit (only targets with a `verify_schedule` count for verify), and sends `/fail` with one line per problem in the body otherwise, for example `alpha: last successful backup is 31 h old`. A target that failed validation counts as a problem for dumps. A missing ping is the alert for a stopped or hung container, as for the per-target pings. The heartbeat adds no check per target, and the per-target pings keep working beside it.

A heartbeat that fails validation (unknown field, both forms of a URL, an unset variable, a rejected schedule) is skipped with an error in the log, and the container reports itself unhealthy while the targets keep running. `db-backup-heartbeat dumps` and `db-backup-heartbeat verify` run a heartbeat by hand.

Pings use the container's `HTTPS_PROXY` and `NO_PROXY` variables when set, so a container with no direct internet access can reach its monitor through a proxy that allows only that host.

## Restoring

```
gunzip -c app/latest.sql.gz | psql -d newdb           # PostgreSQL, as the user who should own the objects
gunzip -c shop/latest.sql.gz | mariadb newdb          # MySQL (strip DEFINER=`...`@`...` if the user lacks the privilege to set it)
gunzip -c notes/latest.db.gz > notes.db               # SQLite: put it in place with the application stopped
tar -xzf data/latest.tar.gz                           # extra paths
```

## Limits

A run is killed after `timeout` seconds and pings `/fail`. In central mode, runs of the same target (backup and verify) are serialised with a lock and different targets run concurrently. A restart interrupts any dump in progress; the next run of that target removes its own temporary files older than an hour.

## Security

- **It runs as root by default.** It has to read other applications' data files, and the dumps it writes are readable only by root (mode 0600). If every database file belongs to one user, run it as that user (`user: "1000:1000"`) and give that user write access to the backup directory and, for SQLite, to the data directories (a WAL database needs `-wal` and `-shm` files created next to it).
- **Hardening that works** (tested with a SQLite target: backup and verify both pass): a read-only root file system, a temporary `/tmp`, no new privileges, and only the file-access capabilities.

  ```yaml
  read_only: true
  tmpfs:
    - /tmp
  security_opt:
    - no-new-privileges:true
  cap_drop:
    - ALL
  cap_add:
    - DAC_OVERRIDE
    - DAC_READ_SEARCH
    - FOWNER
    - CHOWN
  ```

- **No ports are opened.** The container only makes outbound connections: to the databases, and to the ping URLs.
- **Secrets.** Passwords are given as the name of an environment variable (or a file), never inside the config file, and each target runs in a clean environment holding only its own values. The config file can still name any variable of the container, so treat the config directory as trusted configuration. The dumps contain your data; protect the backup directory accordingly.
- **Server certificates are not verified by default.** MySQL's default certificate is self-signed and carries no host name, and PostgreSQL uses TLS only when the server offers it. Keep database traffic on a private network, or set `tls.ca` (a CA that signed a certificate for the host name you connect to) or, for MySQL, `tls.fingerprint`.
- **The image** is scanned with Trivy in CI, which fails on any HIGH or CRITICAL vulnerability that has a fix, and it is rebuilt from scratch every week so that fixed packages arrive. Operating-system vulnerabilities that Debian has not fixed yet are not mitigated here.

## Image

Debian with PostgreSQL 16 and 18 clients (the driver selects the matching `pg_dump` by server major; `psql` 18 verifies both versions; any other major requires its corresponding client in the `Dockerfile`), `mariadb-dump`, `sqlite3` and `supercronic`, plus the tool itself: one statically linked Go binary, installed as `db-backup`, `db-backup-run` and `entrypoint`. Idle memory about 15 MiB; a 205 MB SQLite database backs up and compresses under a 64 MB limit.

## Development

`go test ./...` runs the unit tests (retention, configuration, schedules, process handling, adapters) without Docker. `tests/run.sh [filter]` builds the image and runs every `test_*` against real PostgreSQL, MySQL and SQLite containers with a mock ping endpoint. It needs Docker with Compose v2. Set `POSTGRES_TEST_IMAGE=postgres:18` to run the same suite against PostgreSQL 18; CI runs both 16 and 18. The scheduler (`supercronic`) is built from source in the `Dockerfile` at a pinned version and verified by the Go checksum database; Renovate bumps that version and the builder image.

## Licence

MIT. Parts of the dump layout and retention logic are adapted from a project distributed under the MIT licence; see `LICENSE.upstream` and `NOTICE`.
