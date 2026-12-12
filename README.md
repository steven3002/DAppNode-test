# DAppNode-test

[![validator-key](https://github.com/steven3002/DAppNode-test/actions/workflows/validator-key.yml/badge.svg)](https://github.com/steven3002/DAppNode-test/actions/workflows/validator-key.yml)

A test for the Shuttermint validator key at start-up in the Shutter API Dappnode package
([shutter-network/DAppnodePackage-shutter-api](https://github.com/shutter-network/DAppnodePackage-shutter-api),
issue #40). It runs the package's own start-up scripts with `docker exec` in the pinned keyper image, with
no network, and checks which validator key `keyper.toml` announces and what the start-up log prints.

This repository holds no copy of the package's files. Each run checks the package out (CI) or takes a local copy,
and reads its scripts, its `go_shutter_settings` source, its Dockerfile and its compose files' build
arguments from there. `harness/break.py` names the few lines of the fix that it edits, and the tests match the log lines
the fix prints.

## What it checks

`tests/keycheck.sh`, for one package source and one variant:

1. After the first start of a fresh install, `keyper.toml` announces the validator key on disk.
2. The first start, the second start and the start after a volume removal print the validator public key,
   its address and the key in `keyper.toml`, and they are the values on disk.
3. When the `chain` volume of a keyper that has started before is removed, the next start prints two WARN
   lines: the validator key file is missing, and the announced key changed from the old key to the new one.
4. The first and the second start of a fresh install print no WARN line.

`tests/upgrade.sh`, for point 5: installs made with the base version are updated to the fix (the container is
recreated on the same volumes, as a Dappnode update does) and started once:

- U1, a normal install: nothing changes and nothing is warned.
- U2, an install that started only once on the base, and U3, an install whose `chain` volume was removed and
  that started once on the base: `keyper.toml` switches to the key on disk, as the base's own next start also
  does (each has a control run), and one WARN line names both keys.
- R, an install made with the fix and rolled back to the base: nothing changes.

`run-all.sh` runs all of it and compares each result with the expected one:

| Run | Expected |
|---|---|
| base (`a3b4b18`), gnosis and chiado | points 1, 2 and 3 fail; point 4 passes |
| fix, gnosis and chiado | points 1 to 4 pass |
| break `order`: `configure_keyper` put back before `init_chain` | point 1 fails |
| break `print`: the announced key read from `generated.toml` | point 2 fails |
| break `guard`: the "keyper.toml exists" condition dropped | point 4 fails |
| break `compare`: the key comparison inverted | point 3 or 4 fails |
| upgrade from the base to the fix, gnosis and chiado | point 5 passes |

The breaks are made by `harness/break.py` on a copy of the fixed source, and each must apply exactly once.
The exit code of `run-all.sh` is the number of runs whose result was not the expected one, or 100 when a
set-up step fails (building `go_shutter_settings`, copying the assets, reading the environment, or applying a
break).

## What runs for real, and what is emulated

- Real: the keyper image `ghcr.io/shutter-network/keyper:v1.4.4`, which the package's Dockerfile builds on,
  with its `rolling-shutter` binary (`generate-config`, `chain init`); the package's `configure.sh`,
  `configure_keyper.sh` and `configure_shuttermint.sh`; `go_shutter_settings` built from the package source
  with the image's Go; and the assets of each variant, copied out of its assets image. The images are pinned
  by digest in `images.env`. A start is one `docker exec` of `configure.sh` in that image.
- Emulated (`harness/stubs/`): `pg_isready` and `shutterservicekeyper initdb` (no database), `wscat` (no RPC),
  and `supervisorctl` (the chain and the keyper processes are never started). The container environment is
  the package's Dockerfile `ENV` lines with the build arguments from its compose files
  (`harness/package_env.py`), with `SHUTTER_BIN` pointing at the emulation wrapper. The service's
  `environment:` list is not read: the harness sets those variables itself, with test values for the signing
  key, the keyper name and the RPC address, empty or `false` for the rest, and a test public IP. Because
  `ETHEREUM_WS` is set, the staker-scripts lookup of the RPC address does not run. The Dappnode update and "remove volume" are emulated with
  the same container and volume steps, on the `shutter` container and its two volumes only
  (`harness/lib.sh`).
- Not run: the package image (it is not built), supervisord and `run_configure.sh`, the database, and a
  running Shuttermint chain, so nothing here shows what the chain records.

## Running it locally

Needs Docker, Git, bash and Python 3. It has been run on Linux only.

```sh
git clone https://github.com/shutter-network/DAppnodePackage-shutter-api base
git -C base checkout a3b4b1895c993493e12989b3af3a5767bbd71a15
git clone -b fix/validator-key-restore https://github.com/steven3002/DAppnodePackage-shutter-api fix
bash tools/prepare.sh modules base gomod     # needs a network, like the clones and the image pulls
bash run-all.sh base fix gomod               # WORK=<dir> to choose the scratch directory
```

A full run takes about 3 minutes (2 min 43 s to 3 min 17 s in seven timed runs on a 2-CPU machine) and ends
with a summary table.

## CI

`.github/workflows/validator-key.yml` runs on every push and pull request, and by hand with another fix
repository or ref. It checks out this repository, the package at the base commit and the fixed package,
downloads the Go modules from GitHub, and runs `run-all.sh`. It uses no secrets, and its token is read-only.

## Database backup test (`db-backup/`)

[![db-backup](https://github.com/steven3002/DAppNode-test/actions/workflows/db-backup.yml/badge.svg)](https://github.com/steven3002/DAppNode-test/actions/workflows/db-backup.yml)

A test for the keyper database's backup and restore in the Shutter API Dappnode package
([issue #46](https://github.com/shutter-network/DAppnodePackage-shutter-api/issues/46)). It builds the package's
services that come from its `db/` directory, starts them with the package's own `docker-compose.yml` and no network,
creates the keyper's schema with `shutterservicekeyper initdb` from the pinned keyper image, and puts the database
under write load. It then takes backups and restores them into fresh installs with the Dappnode platform's own
command sequences: the released v0.2.130 flow (copy into the running containers, then restart) and the flow of the
platform's `main` (stop, copy, start). This repository holds no copy of the package's files.

Each restored database is checked:
- `amcheck` of every keyper index;
- two tables written in the same transaction have matching row counts;
- `dkg_result` has no gap in its eons, and every `pure_result` is the one committed;
- `shutterservicekeyper initdb` reports "database already exists";
- two queries that `inject_dkg_result_dappnode.sh` runs on the live database still answer.

| Run | Expected |
|---|---|
| base (`a3b4b18`), heavy load, 5 backups | fail |
| base, light load, 5 backups | pass |
| fix: heavy load (5 backups), the `main` flow (2), the dump service restarted mid-restore, a restore before the first start, a truncated dump (refused, fresh database kept, the dump moved aside, dumping resumed, the next backup loadable), the install's latest backup restored on the same install after a change (both flows; the replaced database kept; then a truncated backup refused with the kept database left as it was, and the next load replacing it), both volumes copied file by file with GNU `cp -a` and `rsync -a` (the live database kept; a backup restored after the copy still loaded; the dump volume alone copied into a new install loaded), the dump volume alone with a load that fails on a full disk or a truncated dump (db does not serve, the dump stays, every start tries again, and it loads once space is freed or a good backup is restored), then both volumes copied file by file while db retries (busybox `cp -a`, GNU `cp -a`, `rsync -a`: each copy still fails closed and loads once a good backup is restored), a restore whose record cannot be written (db does not serve, the database from before is put back, and the load succeeds once the record can be written), the new data directory's mark that cannot be written after initdb (db does not serve and empties the directory; once the mark can be written the next start sets it up again with the network line in `pg_hba.conf`, a connection from a non-loopback address is accepted, and a good dump loads while a truncated one fails closed; a served database, a directory marked for a load, its copy, and a damaged one without `PG_VERSION` are left as they are), a real data directory that lost `PG_VERSION` (db does not serve, take it for new, mark it or add to `pg_hba.conf`, and every file stays as it was; once `PG_VERSION` is put back the same database is served, with a table written after the last dump, nothing loaded and nothing dropped), a new data directory whose initdb fails once (db does not serve and the folder stays empty; once initdb works the dump loads, with the network line), an archive of the old layout (both flows) | pass |
| breaks of the fix (`make-breaks.sh`): dump service disabled; dump truncated; dump service replaces a restored dump; db does not load a restored dump; a refused dump stays in the backup folder; the own dump known by its content only; db's start changes the owner of every dump file; the copy check disabled; the replaced database dropped; db-dump changes the owner of every dump file after db's start; the kept database dropped before the next load; a failed load into a new data directory set aside; db serving after such a failure; a later start forgetting that the data directory is new; a file-by-file copy losing that; a load whose record cannot be written served anyway; the databases not put back after that failure; a data directory whose mark cannot be written not emptied; a folder that initdb did not make emptied; a data directory that lost `PG_VERSION` taken for new; the same with only the check before initdb skipped; a folder where initdb failed marked and set up | fail |

Locally, with `postgres:16.4-alpine3.20` and `ghcr.io/shutter-network/keyper:v1.4.4` pulled by the digests in
`db-backup/lib.sh`:

    bash db-backup/all.sh <base-package-checkout> <fixed-package-checkout> local

The exit code is the number of unexpected results (100 if the breaks cannot be made). One run takes about 85 minutes
on 2 CPUs. Scenario V copies volumes with the host's own `cp` and `rsync`, run inside a container by the host's
loader, so the host needs GNU coreutils and rsync. Scenarios I and D add an address to the loopback device inside `db`'s
own network namespace (a helper container with `NET_ADMIN`), to connect from an address other than loopback. Scenario F puts the new data directory on a 400 MB tmpfs volume
with a 300 MB ballast file, so it needs about 400 MB of free memory.
