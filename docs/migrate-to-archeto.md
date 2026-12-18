# Moving a Wardmast install to the Archeto install footprint

Release D of the rename (R5, `docs/rename/archeto.md`, phase 4) moves what is on
disk: a Wardmast install keeps `~/.wardmast`, `wardmast.service` and
`wardmast.env`; an Archeto install has `~/.archeto`, `archeto.service` and
`archeto.env`. `scripts/migrate-to-archeto.sh` moves one host across in a single
idempotent step, and `--rollback` moves it back.

The R5 release works on both footprints, so the order is: deploy the release,
then move the host in a quiet window. Until the script has run, the CLI and the
server keep using the Wardmast names they find (see "Which names a host uses").
A fresh install uses the Archeto names from the start.

## Before you start

1. **Deploy the R5 release** the usual way (`archeto server deploy`). The deploy
   takes its own database snapshot (`<data-home>/snapshots/wardmast-pre-<tag>-<utc>.sqlite3`,
   `docs/self-update.md`).
2. **Wait for a quiet window**: no worker running, no session you need. The
   provider-login move is skipped while a worker scope (`arb-run-*`) is active,
   and you would have to run the script again.
3. **Stop the server.** The script refuses while it runs:

   ```sh
   systemctl --user stop wardmast.service                      # Linux
   launchctl bootout gui/$(id -u)/com.wardmast.server          # macOS (LaunchAgent)
   ```

4. **Snapshot the database** with the server stopped. The move is a
   same-filesystem rename and never rewrites the database, but take the copy
   anyway:

   ```sh
   mkdir -p ~/wardmast-before-archeto
   cp -p ~/.wardmast/arbiter.sqlite3* ~/wardmast-before-archeto/
   ```

## Run it

```sh
scripts/migrate-to-archeto.sh --dry-run     # optional: print what would change
scripts/migrate-to-archeto.sh
systemctl --user start archeto.service      # macOS: the launchctl bootstrap line it prints
archeto doctor                              # data home, unit and server must agree
archeto install mcp --migrate               # MCP configs and .claude allowlists -> archeto
```

Then dispatch a ticket per provider (their logins moved, see below), and check
that a remote node still joins. The script prints these steps when it finishes.
It also asks you to update shell profiles and scripts that export `WARDMAST_*` /
`ARB_DATA_HOME` or name `~/.wardmast`. They keep working, but only through the
fallbacks.

Each step checks its own precondition. A re-run, or a run that stopped half way,
finishes the job, and a finished migration is a no-op ("already migrated").
Exit codes: `0` migrated / rolled back / nothing to do, `1` refused or failed,
`2` bad usage.

## What moves

| Before | After |
| --- | --- |
| `~/.wardmast/` (database, releases, snapshots, logs, cookie, `run/`) | `~/.archeto/`, one rename on the same filesystem; `~/.wardmast` is left as a symlink to it |
| absolute links inside it (`current -> /home/x/.wardmast/releases/vN`) | repointed at `~/.archeto/...` |
| `log/wardmast.log*`, `log/logrotate.conf` | `log/archeto.log*`, config updated |
| `wardmast.env` | `archeto.env`, mode 0600; the original is kept as `archeto.env.pre-migrate` |
| operator keys in the env file, units and plist (`WARDMAST_DATA_HOME`, `WARDMAST_PORT`, `ARB_RELEASE_REPO`, ... the script's `REWRITE_KEYS`) | `ARCHETO_*`: the spelling that wins today is renamed and shadowed spellings are dropped. `<home>/.wardmast` inside values becomes `<home>/.archeto` |
| `~/.config/systemd/user/wardmast.service` + `wardmast.service.d/` + `wardmast-logrotate.{service,timer}` | `archeto.service` + drop-ins + `archeto-logrotate.*`, transformed from your files so local tuning survives, with `ExecStart=…/current/bin/archeto start`. The old files are disabled and parked as `*.pre-archeto`, outside systemd's search path. The new unit is enabled if the old one was, but not started |
| `~/Library/LaunchAgents/com.wardmast.server.plist`, `launchd-run.sh` | `com.archeto.server.plist`, transformed the same way, and the wrapper rewritten; the old job is booted out and its plist parked as `*.pre-archeto`. Start the new one with the `launchctl bootstrap gui/<uid> …/com.archeto.server.plist` line the script prints |
| `~/.config/wardmast/` (the recorded checkout) | `~/.config/archeto/`, with a symlink at the old path |
| the checkout's `.wardmast.env`, `.run-server.sh` | `.archeto.env`; `.run-server.sh` sources it (backup `.run-server.sh.pre-archeto`; both are git-ignored) |
| provider logins `~/.cache/arbiter/worker-{claude,codex,agy,grok,qwen}` | `~/.cache/archeto/worker-*`, with a relative symlink at each old path |
| a running session's heartbeat (`$XDG_RUNTIME_DIR/arbiter/heartbeat-<hash of the data-home path>`) | hard-linked under the hash of the new path, so the restarted server keeps feeding a session that outlives the restart |

The env-file key rewrite never touches a line that names a `*_CLOAK_KEY*`
variable (name and value, byte for byte: `WARDMAST_CLOAK_KEY`,
`WARDMAST_CLOAK_KEY_OLD`, `WARDMAST_CLOAK_KEY_REF`, ...). The server keeps
reading the cloak key under its Wardmast name until R8. A cloak line that names
`~/.wardmast/...` keeps naming it and resolves through the symlink, and the
script says so. It also leaves alone:

- the worker contract (`ARB_TOKEN`, `ARB_HOST`, `ARB_WORKSPACE`, `ARB_NODE_*`,
  `ARBITER_MCP_TOKEN`, ...);
- keys that something still reads under one spelling only (`DB_*`,
  `UPDATE_FEED`, `FIPS`, ...);
- a key whose rename could change what some reader sees. It keeps every
  spelling it has, in every file, and the script lists it in a note:
  - a key in a multi-assignment `Environment=` line, or one whose winning value
    is empty;
  - a key that the service's files (the env file, the unit, the plist) and the
    checkout's `.wardmast.env` set under different spellings. The script plans
    the two apart. A release unit never reads the checkout's file, but a
    dev-checkout unit's `.run-server.sh` sources it on top of the service's
    environment, so no single rename keeps every reader's value. When both
    files use the same spelling, both are renamed. A `~/.wardmast/wardmast.env`
    that the unit does not load (its data home is pinned elsewhere) is planned
    on its own in the same way;
  - a key also set in a file the service loads but the script does not rewrite:
    an `EnvironmentFile=` outside `~/.wardmast` (see "A data home outside
    `~/.wardmast`"), or a `.run-server.sh` it leaves alone. Renamed copies in
    the files it does rewrite would outrank that file.

  Resolve these by hand before R8 retires the `WARDMAST_` / `ARB_` spellings:
  decide which value each reader should see, then spell the key
  `ARCHETO_<NAME>` everywhere it is set.

## What stays, on purpose

- `arbiter.sqlite3`: the database keeps its file name (now inside `~/.archeto`).
- `wardmast.pid` (the single-instance lock) and `release.cookie`.
- `$XDG_RUNTIME_DIR/arbiter` (the session tmux sockets and heartbeats) and the
  `wardmast-session-*` / `arb-session-*` scope prefixes: live sessions are found
  by them. The operator socket stays in `/run/user/<uid>/arbiter` where the
  host has a per-user runtime dir; elsewhere (macOS) it is under
  `<data-home>/run` and moves with the home. Either way the server recreates it
  when it starts and the CLI derives the same path (#1515).
- `~/.cache/arbiter/scratch` (run sandboxes), `jail-*` caches, and the dev roots
  (`~/dev/arbiter-worktrees`, `~/dev/arbiter-sessions`, ...): live git worktrees
  and running workers name these paths.
- The remote node agent (`~/.arbiter-node`, `arbiter-node.service`) on other
  machines. A node that joins with the R5 agent gets a unit that runs
  `current/bin/archeto`; an existing node keeps its join-time unit, which runs
  `current/bin/wardmast` (still shipped). Cluster installs are R6.
- The `current/bin/wardmast` shim and the other Wardmast-era fallbacks: they go
  in R8.

## What it refuses (exit 1, nothing changed)

- `wardmast.service`, `archeto.service` or `arbiter.service` is active; the
  `com.wardmast.server` / `com.archeto.server` launchd job is running; or a pid
  file in the data home names a live BEAM.
- Both `~/.wardmast` and `~/.archeto` are real directories: decide which one is
  live and merge by hand.
- `~/.arbiter` is still a real directory: run `scripts/migrate-from-arbiter.sh`
  first (`docs/migrate-from-arbiter.md`).
- Both `wardmast.env` and `archeto.env` exist (in the data home or the
  checkout): merge them by hand.

It also stops after writing the new unit if an `EnvironmentFile=` in it (or in
one of its drop-ins) names a file that does not exist: systemd would skip the
file silently and start the server with no environment. It checks this before
it disables or moves the old unit, so `wardmast.service` stays in place and
enabled. Create the missing file, or fix the line in `archeto.service` (or its
drop-in), then re-run; the script picks up where it stopped.

It reports, but does not touch, system-wide units (`/etc/systemd/{system,user}/wardmast.service`)
and a LaunchDaemon (`/Library/LaunchDaemons/com.wardmast.server.plist`), because
it never uses sudo. Stop and disable them, then reinstall with
`sudo archeto install service --system`. A LaunchDaemon keeps its `_wardmast`
service account when that account's home exists; a fresh one runs as `_archeto`.

## A data home outside `~/.wardmast`

The script moves `~/.wardmast` only. A data home pinned elsewhere (the unit sets
`WARDMAST_DATA_HOME=/srv/wardmast`) stays where it is, and so do the names of
its files: `wardmast.env`, `log/wardmast.log*`, `launchd-run.sh`. The new unit
keeps pointing at them (`EnvironmentFile=-/srv/wardmast/wardmast.env`,
`StandardOutput=append:/srv/wardmast/log/wardmast.log`). Its pin becomes
`ARCHETO_DATA_HOME` and `ExecStart=` runs `current/bin/archeto`. The R5 CLI and
server resolve the same files in that home (`Archeto.Footprint` falls back to
`wardmast.env` and `wardmast.log` when no Archeto-named file exists), so unit,
server and CLI agree on it. A key set in that env file keeps its names in the
unit as well (see "What moves"). `--rollback` puts the old unit back. The CLI
finds such a home only through a pin in your shell, before the move as after it.

To give that home the Archeto names, stop the server and do by hand what the
script does for `~/.wardmast`: rename `wardmast.env` to `archeto.env` (mode
0600) and `log/wardmast.log*` to `log/archeto.log*`, and rename the operator
keys to `ARCHETO_*` in the env file and the unit together, keeping the value the
server sees today (leave every `*_CLOAK_KEY*` line as it is). Point the unit's
`EnvironmentFile=`, `StandardOutput=` and `StandardError=` at the new names,
then `systemctl --user daemon-reload` and start it. Do this before R8 retires
the Wardmast-era fallbacks (`docs/rename/archeto.md`, phase 5).

## Which names a host uses

The R5 CLI and server pick the footprint per host, so the same release runs on
a host before and after the move:

- **Unit and plist names** (`archeto.service` / `com.archeto.server`, or
  `wardmast.service` / `com.wardmast.server`): the generation whose unit file
  or plist is installed. With neither installed, the Archeto names are used.
  `archeto install service`, `restart`, `server deploy`, `doctor` hints and the
  dashboard's update path all follow this choice (`ArchetoCli.Cmd.InstallService.Unit.generation/0`,
  `ArchetoCli.Supervisor.Launchd.generation/0`, `Archeto.Release.InstallKind`).
- **Data home** (`Archeto.Env.data_home/0`, and `rel/env.sh.eex` for the
  release): `ARCHETO_DATA_HOME`, else `WARDMAST_DATA_HOME`, else the legacy
  `ARB_`/`ARBITER_DATA_HOME` (an empty value counts as unset); else the first
  existing of `~/.archeto`, `~/.wardmast`, `~/.arbiter`; else `~/.archeto`.
- **Env file, server log, checkout env file, recorded checkout and provider
  login dirs**: the new name when it exists, else the old one when that exists,
  else the new one (`Archeto.Footprint`).
- **Units written by R5** pin `ARCHETO_DATA_HOME` and `WARDMAST_DATA_HOME`. A
  re-install on a host not yet moved still writes `wardmast.service` with
  `WARDMAST_DATA_HOME` and `ARB_DATA_HOME`.

`archeto doctor`'s data-home check compares the CLI's data home, the installed
unit's pin and the running server's home. It reads the pin in the server's own
order, applies drop-ins and resolves `%h`. Any disagreement fails and names both
paths: this is the #1640 split brain, where the wrong home means the wrong,
empty database. Two paths that are the same directory through the `~/.wardmast`
symlink only warn: point them at `~/.archeto` before the symlink is retired.

The R5 release also stops pinning the Erlang node name. `RELEASE_NODE` now
defaults to `archeto@127.0.0.1` (it was `wardmast@127.0.0.1`), so
`bin/archeto remote` / `rpc` attach to the new name after the restart.
`archeto doctor` looks for either name in epmd.

## Rollback

With the server stopped:

```sh
systemctl --user stop archeto.service       # or: launchctl bootout gui/$(id -u)/com.archeto.server
scripts/migrate-to-archeto.sh --rollback --dry-run
scripts/migrate-to-archeto.sh --rollback
systemctl --user start wardmast.service
archeto doctor
```

The rollback runs the migration backwards. It puts the data home's own files
back first, so that the restored unit's `EnvironmentFile=` exists when it is
checked:

1. Restores `launchd-run.sh` and `log/logrotate.conf` from their `*.pre-archeto`
   copies and renames `log/archeto.log*` back to `wardmast.log*`.
2. Restores `wardmast.env` from `archeto.env.pre-migrate`. The current
   `archeto.env` (which may hold edits made since the move) is set aside as
   `archeto.env.rolled-back`. If there is no `.pre-migrate`, `archeto.env` is
   renamed back.
3. Moves the provider logins back to `~/.cache/arbiter/worker-*`, replacing
   the symlinks.
4. Restores the checkout's `.wardmast.env` and `.run-server.sh`, and moves
   `~/.config/archeto` back to `~/.config/wardmast`.
5. Puts back the LaunchAgent and the units: the Archeto files are set aside as
   `*.rolled-back`, the `*.pre-archeto` ones are restored, and the units are
   re-enabled.
6. Removes the `~/.wardmast` symlink, moves `~/.archeto` back to `~/.wardmast`
   and repoints `current`.

It refuses when both homes are real directories, or when `~/.wardmast` is a
symlink to somewhere other than `~/.archeto`. Delete the `*.rolled-back` files
once you are done.

By hand, if the script itself is not available (the same steps, Linux):

```sh
rm ~/.wardmast                                            # the compat symlink
mv ~/.archeto ~/.wardmast
ln -sfn releases/<vN> ~/.wardmast/current                 # `current` was repointed at ~/.archeto/...
mv ~/.wardmast/archeto.env ~/.wardmast/archeto.env.rolled-back
mv ~/.wardmast/archeto.env.pre-migrate ~/.wardmast/wardmast.env
for f in ~/.wardmast/log/archeto.log*; do mv "$f" "${f/archeto.log/wardmast.log}"; done
mv ~/.wardmast/log/logrotate.conf.pre-archeto ~/.wardmast/log/logrotate.conf
cd ~/.config/systemd/user
systemctl --user disable archeto.service archeto-logrotate.timer
for f in archeto.service archeto.service.d archeto-logrotate.service archeto-logrotate.timer; do
  [ -e "$f" ] && mv "$f" "$f.rolled-back"
done
for f in wardmast.service wardmast.service.d wardmast-logrotate.service wardmast-logrotate.timer; do
  [ -e "$f.pre-archeto" ] && mv "$f.pre-archeto" "$f"
done
systemctl --user daemon-reload && systemctl --user enable wardmast.service wardmast-logrotate.timer
rm ~/.config/wardmast && mv ~/.config/archeto ~/.config/wardmast
for d in ~/.cache/arbiter/worker-*; do
  [ -L "$d" ] && rm "$d" && mv ~/.cache/archeto/"${d##*/}" "$d"
done
# in the checkout: mv .archeto.env .wardmast.env; mv .run-server.sh.pre-archeto .run-server.sh
```

After a rollback the R5 release keeps running on the Wardmast footprint, as it
did before the move. To go back to an older release as well, roll back the
release afterwards (`docs/self-update.md`, "Rollback, and restoring the backup").
Older releases only know `~/.wardmast`, `wardmast.service` and
`~/.cache/arbiter/worker-*`, which is why the files go back first.

## Retiring the leftovers

Once the server has been healthy for a while, delete
`~/.archeto/archeto.env.pre-migrate` and the `*.pre-archeto` files. Keep the
`~/.wardmast`, `~/.config/wardmast` and `~/.cache/arbiter/worker-*` symlinks
while anything still names them: shell profiles, scripts, `archeto doctor`'s
symlink warning. R8 removes the remaining Wardmast-era fallbacks.
