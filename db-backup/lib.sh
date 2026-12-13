#!/usr/bin/env bash
# Shared helpers for the #46 backup/restore test. Sourced by run.sh.
#
# What runs for real: the package's own db service (and any other service built from db/), built from the package
# directory given on the command line and started with the package's own docker-compose.yml; the keyper's real
# database schema, created by `rolling-shutter shutterservicekeyper initdb` from the pinned keyper image.
# What is emulated: the DAppNode platform's backup and restore, as command sequences that follow DNP_DAPPMANAGER's
# code (released v0.2.130: backupGet.ts/backupRestore.ts/packageRestart.ts; main 566b79b8: restore into a stopped
# package). Every container runs without a network.

set -u

PG_IMAGE_TAG=postgres:16.4-alpine3.20
PG_IMAGE_DIGEST=sha256:5660c2cbfea50c7a9127d17dc4e48543eedd3d7a41a595a2dfa572471e37e64c
KEYPER_IMAGE=ghcr.io/shutter-network/keyper:v1.4.4@sha256:459f90e931aea1711ec4af534578aef4cbc2cce04f1e9362a06433236ebeda39

CACHE=${P46_CACHE:-${TMPDIR:-/tmp}/db-backup}
SEED=3          # DKG results written before the load starts
ROWS_HEAVY=200  # rows per table per transaction under the heavy load
ROWS_LIGHT=5
FAILS=0

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
pass() { echo "CHECK PASS: $*"; }
fail() { echo "CHECK FAIL: $*"; FAILS=$((FAILS + 1)); }
expect_eq() { if [ "$2" = "$3" ]; then pass "$1 ($2)"; else fail "$1 (got '$2', want '$3')"; fi; }

# The local base image must be the pinned one: the package's db/Dockerfile names it by tag only.
check_pg_image() {
    local digests
    digests=$(docker image inspect "$PG_IMAGE_TAG" --format '{{join .RepoDigests " "}}' 2>/dev/null)
    case " $digests " in
        *"postgres@$PG_IMAGE_DIGEST "*) ;;
        *) echo "local $PG_IMAGE_TAG has digests '$digests', want $PG_IMAGE_DIGEST"; exit 90 ;;
    esac
}

# Services of the package built from its db/ directory, read from its own compose file.
db_services() {
    docker compose -f "$1/docker-compose.yml" config --format json 2>/dev/null | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
for name, s in d["services"].items():
    ctx = (s.get("build") or {}).get("context", "")
    if ctx.rstrip("/").endswith("/db"):
        print(name)'
}

# Backup items of the package: one "name path service" line each.
backup_items() {
    python3 -I -c '
import json, sys
for i in json.load(open(sys.argv[1]))["backup"]:
    print(i["name"], i["path"], i.get("service", ""))' "$1/dappnode_package.json"
}

# Compose override for the test: no network, resource limits, a fixed image per package label, and a short dump
# interval for any service that reads DB_DUMP_INTERVAL.
write_override() {
    local pkg=$1 label=$2 out=$3 svc env
    {
        echo "services:"
        for svc in $(db_services "$pkg"); do
            echo "  $svc:"
            echo "    image: p46-$label-$svc:test"
            echo "    network_mode: none"
            echo "    mem_limit: 1g"
            echo "    cpus: 1.0"
            env=()
            grep -q DB_DUMP_INTERVAL "$pkg/docker-compose.yml" && env+=("DB_DUMP_INTERVAL: \"${P46_DUMP_INTERVAL:-5}\"")
            # P46_PGDATA puts db's data directory in a folder of its volume (scenario F).
            [ "$svc" = db ] && [ -n "${P46_PGDATA:-}" ] && env+=("PGDATA: $P46_PGDATA")
            # P46_INITDB_ARGS makes initdb fail with an option it does not know (scenario D).
            [ "$svc" = db ] && [ -n "${P46_INITDB_ARGS:-}" ] && env+=("POSTGRES_INITDB_ARGS: \"$P46_INITDB_ARGS\"")
            if [ "${#env[@]}" -gt 0 ]; then
                echo "    environment:"
                printf '      %s\n' "${env[@]}"
            fi
        done
    } > "$out"
}

compose() { local pkg=$1 proj=$2; shift 2; docker compose -p "$proj" -f "$pkg/docker-compose.yml" -f "$WORK/override-$LABEL.yml" "$@"; }

# Runs a build command, its output in file $1. Docker's builder now and then loses its connection to the daemon in the
# middle of a build ("rpc error: code = Unavailable"), with nothing wrong in what is built: on a CI runner it ended one
# run before any scenario started. Only that failure is tried again, at most BUILD_TRIES times in all; any other
# failure is the package's own and returns at once.
BUILD_TRIES=3
build_with_retry() {
    local out=$1 try; shift
    for try in $(seq 1 "$BUILD_TRIES"); do
        "$@" > "$out" 2>&1 && return 0
        grep -q 'rpc error: code = Unavailable' "$out" || return 1
        log "build try $try of $BUILD_TRIES lost Docker's builder: $(grep -m1 'rpc error: code = Unavailable' "$out")"
    done
    return 1
}

build_package() {
    local pkg=$1
    write_override "$pkg" "$LABEL" "$WORK/override-$LABEL.yml"
    build_with_retry "$WORK/build-$LABEL.log" compose "$pkg" "p46build$LABEL" build $(db_services "$pkg") \
        || { cat "$WORK/build-$LABEL.log"; exit 91; }
    log "built $(db_services "$pkg" | tr '\n' ' ')from $pkg"
}

dbc() { echo "$1-db-1"; }

# Ready means the final server answers on TCP: the image's temporary set-up servers listen on no TCP address.
wait_db() {
    local c; c=$(dbc "$1")
    for _ in $(seq 1 120); do
        docker exec "$c" pg_isready -h 127.0.0.1 -U postgres -q 2>/dev/null \
            && docker exec "$c" psql -h 127.0.0.1 -U postgres -d keyper -tAc 'SELECT 1' > /dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

q() { docker exec "$(dbc "$1")" psql -U postgres -d keyper -tAc "$2" 2>&1 | tr '\n' ' ' | sed 's/ $//'; }

install_up() {
    local pkg=$1 proj=$2
    compose "$pkg" "$proj" up -d --no-build $(db_services "$pkg") > "$WORK/up-$proj.log" 2>&1 \
        || { cat "$WORK/up-$proj.log"; return 1; }
    wait_db "$proj" || { log "db of $proj not ready"; docker logs "$(dbc "$proj")" 2>&1 | tail -20; return 1; }
}

install_down() { compose "$1" "$2" down -v --remove-orphans > /dev/null 2>&1; }

# The keyper's own schema, created the way configure.sh does it (shutterservicekeyper initdb).
keyper_initdb() {
    docker run --rm --network "container:$(dbc "$1")" --memory 256m --cpus 1 --entrypoint sh "$KEYPER_IMAGE" -c '
        /rolling-shutter shutterservicekeyper generate-config --output /tmp/k.toml > /dev/null 2>&1 || exit 1
        sed -i "s|^DatabaseURL = .*|DatabaseURL = '"'"'postgres://postgres@127.0.0.1:5432/keyper'"'"'|" /tmp/k.toml
        /rolling-shutter shutterservicekeyper initdb --config /tmp/k.toml --no-color 2>&1' | grep -o 'database already exists\|database initialized\|ERR.*\|error.*' | head -3
}

# Test data in the keyper database. dkg_result is the keyper's own table; a and b are test tables that the load
# writes in the same transaction as each DKG result, so a torn copy shows as counts that disagree.
EXPECTED_PURE="decode(repeat(md5(eon::text), 64), 'hex')"
seed() {
    local proj=$1 marker=$2
    q "$proj" "CREATE TABLE IF NOT EXISTS install_marker(name text);
        INSERT INTO install_marker VALUES ('$marker');
        CREATE TABLE IF NOT EXISTS a(id bigserial PRIMARY KEY, pad text);
        CREATE TABLE IF NOT EXISTS b(id bigserial PRIMARY KEY, pad text);
        INSERT INTO dkg_result(eon, success, error, pure_result)
            SELECT eon, true, NULL, $EXPECTED_PURE FROM generate_series(1, $SEED) AS eon;
        INSERT INTO tendermint_sync_meta VALUES (1000, 1000, now());" > /dev/null
}

# One transaction: ROWS rows into a and into b, the next DKG result, and the sync height, as a keyper commits
# state; the heavy load also forces a checkpoint every second so data files change during a copy.
writer_start() {
    local proj=$1 rows=$2 heavy=$3 c; c=$(dbc "$proj")
    local tx="BEGIN;
INSERT INTO a(pad) SELECT repeat(md5(random()::text),20) FROM generate_series(1,$rows);
INSERT INTO b(pad) SELECT repeat(md5(random()::text),20) FROM generate_series(1,$rows);
INSERT INTO dkg_result(eon, success, error, pure_result)
  SELECT eon, true, NULL, $EXPECTED_PURE FROM (SELECT max(eon) + 1 AS eon FROM dkg_result) s;
UPDATE tendermint_sync_meta SET current_block = current_block + 1;
COMMIT;"
    if [ "$heavy" = 1 ]; then
        docker exec -d "$c" sh -c "while true; do psql -U postgres -d keyper -qc \"$tx\" >/dev/null 2>&1; done"
        docker exec -d "$c" sh -c 'while true; do psql -U postgres -qc CHECKPOINT >/dev/null 2>&1; sleep 1; done'
    else
        docker exec -d "$c" sh -c "while true; do psql -U postgres -d keyper -qc \"$tx\" >/dev/null 2>&1; sleep 1; done"
    fi
}

writer_stop() { docker exec "$(dbc "$1")" pkill -f 'while true' > /dev/null 2>&1; sleep 1; }

container_of() { echo "$1-$2-1"; }

# DAppNode v0.2.130 backup (backupGet.ts): `docker cp` of every item from its running container, items that fail
# are logged and skipped, then one gzip tar of the items.
platform_backup() {
    local pkg=$1 proj=$2 out=$3 d ok="" name path svc c
    d=$(mktemp -d "$WORK/bk.XXXX")
    while read -r name path svc; do
        c=$(container_of "$proj" "$svc")
        if ! docker inspect "$c" > /dev/null 2>&1; then echo "  [platform backup] $name: no container for service $svc, skipped"; continue; fi
        if docker cp "$c:$path" "$d/$name" 2> "$d/.err"; then ok="$ok $name"
        else echo "  [platform backup] $name: $(head -1 "$d/.err"), skipped"; fi
    done < <(backup_items "$pkg")
    rm -f "$d/.err"
    tar -czf "$out" -C "$d" $ok && rm -rf "$d"
    echo "  [platform backup] items in the archive:$ok"
}

# DAppNode v0.2.130 restore (backupRestore.ts, packageRestart.ts): for each item `docker exec mkdir -p` of the parent
# and `docker cp` into the running container (files arrive owned by root), skip failures, then `docker restart` of
# every container of the package.
platform_restore_released() {
    local pkg=$1 proj=$2 arc=$3 d name path svc c
    d=$(mktemp -d "$WORK/rs.XXXX"); tar -xzf "$arc" -C "$d"
    while read -r name path svc; do
        c=$(container_of "$proj" "$svc")
        [ -e "$d/$name" ] || { echo "  [platform restore] $name: not in the archive, skipped"; continue; }
        docker inspect "$c" > /dev/null 2>&1 || { echo "  [platform restore] $name: no container for $svc, skipped"; continue; }
        docker exec "$c" mkdir -p "$(dirname "$path")" || { echo "  [platform restore] $name: mkdir failed, skipped"; continue; }
        if [ -d "$d/$name" ]; then docker cp "$d/$name/." "$c:$path"; else docker cp "$d/$name" "$c:$path"; fi \
            && echo "  [platform restore] $name restored into running $c"
    done < <(backup_items "$pkg")
    rm -rf "$d"
    [ -n "${P46_BETWEEN_COPY_AND_RESTART:-}" ] && "$P46_BETWEEN_COPY_AND_RESTART" "$proj"
    for c in $(docker ps -q --filter "label=com.docker.compose.project=$proj"); do docker restart -t 10 "$c" > /dev/null & done; wait
    echo "  [platform restore] containers restarted"
}

# DAppNode main 566b79b8 restore (backupRestore.ts, fullBackup/packageStop.ts): stop the package with compose, put
# each item with the docker archive API (owner and mode kept: emulated with `docker cp -a`), then compose start.
platform_restore_main() {
    local pkg=$1 proj=$2 arc=$3 d name path svc c
    d=$(mktemp -d "$WORK/rs.XXXX"); tar -xzf "$arc" -C "$d"
    compose "$pkg" "$proj" stop > /dev/null 2>&1
    while read -r name path svc; do
        c=$(container_of "$proj" "$svc")
        [ -e "$d/$name" ] || { echo "  [platform restore] $name: not in the archive, skipped"; continue; }
        docker inspect "$c" > /dev/null 2>&1 || { echo "  [platform restore] $name: no container for $svc, skipped"; continue; }
        if [ -d "$d/$name" ]; then docker cp -a "$d/$name/." "$c:$path"; else docker cp -a "$d/$name" "$c:$path"; fi \
            && echo "  [platform restore] $name restored into stopped $c"
    done < <(backup_items "$pkg")
    rm -rf "$d"
    compose "$pkg" "$proj" start > /dev/null 2>&1
    echo "  [platform restore] package started"
}

# The checks on a restored database. $2 is what the restored database must be: "source" (the backed-up install)
# or "fresh" (a refused restore keeps the fresh install). $3 is the source's DKG result count at the backup.
check_restored() {
    local proj=$1 want=$2 src_n=$3 rows=$4 tag=$5 marker n a b badpure holes am init
    if ! wait_db "$proj"; then fail "$tag: database ready after the restore"; docker logs "$(dbc "$proj")" 2>&1 | tail -8 | sed 's/^/    db log: /'; return; fi
    pass "$tag: database ready after the restore"
    marker=$(q "$proj" "SELECT string_agg(name, ',') FROM install_marker")
    expect_eq "$tag: database is the $want install's" "$marker" "$want"
    am=$(q "$proj" "CREATE EXTENSION IF NOT EXISTS amcheck;
        SELECT count(bt_index_check(c.oid, true)) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_am m ON m.oid = c.relam WHERE m.amname = 'btree' AND c.relnamespace = 'public'::regnamespace")
    # A database restored from a dump of a checked one already has the extension: psql then prints a NOTICE first.
    am=${am#NOTICE:  extension \"amcheck\" already exists, skipping }
    if [[ "$am" =~ ^CREATE\ EXTENSION\ [0-9]+$ ]]; then pass "$tag: amcheck of every keyper index (${am#CREATE EXTENSION } indexes)"
    else fail "$tag: amcheck of every keyper index: $am"; fi
    n=$(q "$proj" "SELECT count(*) FROM dkg_result")
    a=$(q "$proj" "SELECT count(*) FROM a"); b=$(q "$proj" "SELECT count(*) FROM b")
    expect_eq "$tag: rows in a = rows in b = $rows per DKG result after the seed" "$a/$b" "$(( rows * (${n//[^0-9]/0} - SEED) ))/$(( rows * (${n//[^0-9]/0} - SEED) ))"
    holes=$(q "$proj" "SELECT count(*) - max(eon) FROM dkg_result")
    expect_eq "$tag: dkg_result eons have no gap" "$holes" "0"
    badpure=$(q "$proj" "SELECT count(*) FROM dkg_result WHERE pure_result IS DISTINCT FROM $EXPECTED_PURE OR NOT success")
    expect_eq "$tag: every dkg_result.pure_result is the one committed" "$badpure" "0"
    if [ "$want" = source ]; then
        # More than the seed: every source ran a load, so a database with only the seed rows is not its backup.
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt "$SEED" ] && [ "$n" -le "$src_n" ]; then
            pass "$tag: DKG results restored: $n of the source's $src_n at the backup ($((src_n - n)) newer than the backup's data)"
        else fail "$tag: DKG results restored: '$n', source had $src_n at the backup"; fi
    fi
    # What the keyper and the DKG injection script do with the live database after a restore.
    init=$(keyper_initdb "$proj")
    expect_eq "$tag: keyper initdb on the restored database" "$init" "database already exists"
    expect_eq "$tag: injection script's sync-height query (inject_dkg_result_dappnode.sh:136)" \
        "$(q "$proj" 'SELECT current_block FROM tendermint_sync_meta ORDER BY current_block DESC LIMIT 1' | grep -cE '^[0-9]+$')" "1"
    expect_eq "$tag: injection script's DKG check (inject_dkg_result_dappnode.sh:338) for eon 1" \
        "$(q "$proj" 'SELECT COUNT(*) FROM dkg_result WHERE eon = 1 AND success = true AND pure_result IS NOT NULL')" "1"
}

# The issue's direct check: start a new server on the archive's db-data as it is (the platform's copy).
check_copy_direct() {
    local arc=$1 tag=$2 d id a b n am
    d=$(mktemp -d "$WORK/cp.XXXX"); tar -xzf "$arc" -C "$d"
    if [ ! -f "$d/db-data/PG_VERSION" ]; then echo "  $tag: db-data is not a data directory ($(ls "$d/db-data" | tr '\n' ' ')), direct start not applicable"; rm -rf "$d"; return; fi
    chmod 700 "$d/db-data"
    id=$(docker run -d --network none --memory 1g --cpus 1 --user "$(id -u):$(id -g)" -v "$d/db-data:/var/lib/postgresql/data" "$PG_IMAGE_TAG")
    for _ in $(seq 1 60); do docker exec "$id" pg_isready -q -U postgres 2>/dev/null && break; sleep 1; done
    a=$(docker exec "$id" psql -U postgres -d keyper -tAc 'SELECT count(*) FROM a' 2>&1 | tr '\n' ' ')
    b=$(docker exec "$id" psql -U postgres -d keyper -tAc 'SELECT count(*) FROM b' 2>&1 | tr '\n' ' ')
    n=$(docker exec "$id" psql -U postgres -d keyper -tAc 'SELECT count(*) FROM dkg_result' 2>&1 | tr '\n' ' ')
    am=$(docker exec "$id" psql -U postgres -d keyper -tAc "CREATE EXTENSION IF NOT EXISTS amcheck;
        SELECT count(bt_index_check(c.oid, true)) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_am m ON m.oid = c.relam WHERE m.amname = 'btree' AND c.relnamespace = 'public'::regnamespace" 2>&1 | tr '\n' ' ')
    echo "  $tag direct start: recovery=$(docker logs "$id" 2>&1 | grep -c 'automatic recovery in progress') a=$a b=$b dkg_result=$n amcheck: $am"
    docker rm -f "$id" > /dev/null; rm -rf "$d"
}

# The host's GNU cp and rsync, with the libraries they load, run in a container by the host's own loader: a volume
# is then copied as an operator copies Docker's data on the host, and no container needs a network.
HOSTTOOLS=$CACHE/hosttools
prepare_hosttools() {
    local t l
    mkdir -p "$HOSTTOOLS"
    for t in cp rsync; do
        [ -x "$HOSTTOOLS/$t" ] && continue
        cp -L "$(command -v "$t")" "$HOSTTOOLS/$t" || return 1
        for l in $(ldd "$(command -v "$t")" | grep -o '/[^ ]*'); do cp -L "$l" "$HOSTTOOLS/" || return 1; done
    done
}

# Copies every volume of the stopped project $1 (or only volume $4) into the same volume of project $2, file by file,
# with "cp" (GNU cp -a), "rsync" (rsync -a) or "busybox" (the image's cp -a), as moving Docker's data to another disk
# does.
copy_volumes() {
    local from=$1 to=$2 how=$3 only=${4:-} v name cmd H="/h/ld-linux-x86-64.so.2 --library-path /h"
    case $how in
        cp) cmd="$H /h/cp -a /from/. /to/" ;;
        rsync) cmd="$H /h/rsync -a /from/ /to/" ;;
        busybox) cmd="cp -a /from/. /to/" ;;
    esac
    for v in $(docker volume ls -q --filter "label=com.docker.compose.project=$from"); do
        name=${v#"${from}_"}
        [ -n "$only" ] && [ "$name" != "$only" ] && continue
        docker volume create --label "com.docker.compose.project=$to" --label "com.docker.compose.volume=$name" \
            "${to}_$name" > /dev/null || return 1
        docker run --rm --network none --memory 256m --cpus 1 -v "$v:/from:ro" -v "${to}_$name:/to" \
            -v "$HOSTTOOLS:/h:ro" --entrypoint sh "$PG_IMAGE_TAG" -c "$cmd" || return 1
    done
    echo "  [test] volumes of $from copied into $to with $how: $(docker volume ls -q --filter "label=com.docker.compose.project=$to" | tr '\n' ' ')"
}

# DKG results in the dump now in the backup folder of project $1.
dump_dkg_rows() {
    docker exec "$(dbc "$1")" pg_restore -a -t dkg_result -f - /var/lib/postgresql/dump/backup/keyper.dump 2>/dev/null \
        | awk '/^COPY /{f=1; next} /^\\\.$/{f=0} f' | wc -l
}

# Server ready lines in the log of db of project $1, the temporary set-up servers' included.
readies() { docker logs "$(dbc "$1")" 2>&1 | grep -c 'ready to accept connections'; }
# Lines of pg_hba.conf in db of project $1 that let any address connect: only the set-up of a new directory adds one.
hba() { docker exec "$(dbc "$1")" grep -c '^host all all all' /var/lib/postgresql/data/pg_hba.conf 2>&1; }
# A connection from an address other than loopback, as the keyper's from its own container: the address is added to
# the loopback device of db's own network namespace, which has no other device.
remote() {
    docker run --rm --network "container:$(dbc "$1")" --cap-add NET_ADMIN --memory 128m --cpus 0.5 --entrypoint sh \
        "$PG_IMAGE_TAG" -c 'ip addr add 192.0.2.10/32 dev lo 2>/dev/null; psql -h 192.0.2.10 -U postgres -d keyper -tAc "SELECT inet_client_addr()"' 2>&1 | tr '\n' ' ' | sed 's/ $//'
}
restart_policy_on() { docker update --restart=unless-stopped "$(dbc "$1")" > /dev/null; docker start "$(dbc "$1")" > /dev/null; }

# The keyper databases of project $1, by name.
keyper_dbs() {
    q "$1" "SELECT string_agg(datname, ',' ORDER BY datname) FROM pg_database WHERE datname LIKE 'keyper%'"
}
