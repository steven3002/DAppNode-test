#!/usr/bin/env bash
# Backup and restore of the keyper database, under write load, through the DAppNode platform's own sequences.
#
#   run.sh <package-dir> <label> <scenario>...      exit code = number of failed checks
#
# Scenarios:
#   L  heavy write load; P46_COPIES backups (default 5); each restored into a fresh install (released platform flow);
#      each archive's db-data is also started on its own, as the issue did
#   C  light write load (one small transaction a second), otherwise as L: the control
#   M  heavy write load; 2 backups restored with the platform's unreleased main flow (package stopped, owner kept)
#   R  heavy write load; the package's dump service runs between the platform's copy and its restart
#   N  restore into an install that never started (the main branch's full-backup restore installs stopped)
#   X  a backup whose dump is truncated: the restore must be refused, the fresh database kept, the refused files moved
#      out of the backup folder, dumping resumed, and the next backup a loadable dump of the kept database
#   S  this install's latest backup restored on the same install after the database changed (dump interval 3600 s,
#      so no newer dump exists), released and main flows: the restore must be loaded and not overwritten, and the
#      install's own dump must not be loaded again when db restarts; the database from before the load is kept as
#      keyper_before_restore and the load is logged as a WARN; then (released flow) a truncated backup is refused and
#      the kept database stays, and the next load that succeeds replaces it
#   V  the stopped package's volumes copied file by file (GNU cp -a, rsync -a), as moving Docker's data to another
#      disk does, after the database changed since the last dump: the copy must keep the live database and not load
#      the dump; a backup restored after the copy (released flow, and main flow before the copy's first start) must
#      still be loaded; the dump volume alone copied into an install with a new database must be loaded
#   F  the data directory is new and only the dump volume is there, and the load fails: on a full disk (its volume is
#      a small tmpfs with a ballast file), and with a truncated dump. db must not serve a database, the dump must stay
#      in the backup folder with nothing set aside or dumped over it, and every start must try the load again: it
#      loads once the ballast is removed, or once a good backup is restored (main flow). After the truncated dump, the
#      stopped package's volumes are also copied file by file (busybox cp -a, GNU cp -a, rsync -a), as moving Docker's
#      data does: each copy must still take its data directory for new and fail closed the same way
#   W  the record of a loaded dump cannot be written (released flow, a current database): db must not serve, the
#      database from before the restore must be put back, and once the record can be written the load is tried again,
#      the restored database served, the database it replaced kept, and nothing loaded again at the next restart
#   G  an archive made by the package at <P46_LEGACY_PKG> (the old layout) restored, released and main flows
#   I  the mark of a new data directory cannot be written right after initdb (a copy of the package whose mark write
#      fails while the dump volume holds fail-mark-write), with a good and with a truncated dump: the start must not
#      serve and must empty the directory; the next start must set it up again, with the network line in pg_hba.conf
#      (a connection from a non-loopback address accepted), and load the good dump or fail closed on the truncated one.
#      A database served, a directory marked for a load, its copy, and a damaged directory without PG_VERSION must
#      never be emptied while the write fails
#   D  a real data directory that lost PG_VERSION (the rest of the cluster kept), with the install's own dump: db must
#      not take it for new; it must not serve, load, mark it or add to pg_hba.conf, and must leave every file as it
#      was, at every start. Once PG_VERSION is put back, the same database must be served with the table written
#      after the dump, nothing loaded over it and nothing dropped. Beside it, a new data directory whose initdb fails
#      once: db must not serve and must leave the folder empty; once initdb works, the dump loads into a directory set
#      up as new, with the network line in pg_hba.conf
# Environment: P46_COPIES, P46_DUMP_INTERVAL (seconds, default 5), P46_CORRUPT=1 (truncate every dump before restore),
#   P46_LEGACY_PKG (package directory that makes the archive for G), P46_F_COPY_TOOLS (the copy tools of F, default
#   "busybox cp rsync"; empty skips the copies).

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"

PKG=$(cd "$1" && pwd); LABEL=$2; shift 2
WORK=$CACHE/work/$LABEL; rm -rf "$WORK"; mkdir -p "$WORK"
COPIES=${P46_COPIES:-5}
trap 'docker ps -aq --filter "name=^p46$LABEL" --filter "label=p46.hold" | xargs -r docker rm -fv > /dev/null 2>&1
    for p in $(docker ps -a --format "{{.Label \"com.docker.compose.project\"}}" | grep "^p46$LABEL" | sort -u); do docker compose -p "$p" down -v --remove-orphans > /dev/null 2>&1; done
    docker volume ls -q | grep "^p46$LABEL" | xargs -r docker volume rm > /dev/null 2>&1' EXIT

check_pg_image
log "package $PKG, label $LABEL, scenarios $*"
log "backup items: $(backup_items "$PKG" | tr '\n' ';')"
build_package "$PKG"
has_dump=$(db_services "$PKG" | grep -vx db | head -1)

# Truncate the dump in an archive (P46_CORRUPT=1), to show the checks catch a bad dump.
maybe_corrupt() {
    [ "${P46_CORRUPT:-}" = 1 ] || return 0
    local d; d=$(mktemp -d "$WORK/x.XXXX"); tar -xzf "$1" -C "$d"
    if [ -f "$d/db-data/keyper.dump" ]; then
        truncate -s $(( $(stat -c %s "$d/db-data/keyper.dump") / 2 )) "$d/db-data/keyper.dump"
        echo "  [test] keyper.dump in the archive truncated to half"
    fi
    tar -czf "$1" -C "$d" $(ls "$d") && rm -rf "$d"
}

# The dump service, if any, has written at least one dump of this install.
wait_first_dump() {
    [ -n "$has_dump" ] || return 0
    for _ in $(seq 1 60); do
        docker logs "$1-$has_dump-1" 2>&1 | grep -q 'dump written' && return 0; sleep 1
    done
    log "no dump from $1 within 60 s"
}

dump_count() { docker logs "$1-$has_dump-1" 2>&1 | grep -c 'dump written'; }

# Waits until the dump service has written more than $2 dumps in total.
wait_dump_after() {
    for _ in $(seq 1 60); do [ "$(dump_count "$1")" -gt "$2" ] && return 0; sleep 1; done
    log "no new dump from $1 within 60 s"; return 1
}

# The guide's way to get a fresh dump: restart the dump service and wait for its next dump.
fresh_dump() { local n; n=$(dump_count "$1"); docker restart -t 10 "$1-$has_dump-1" > /dev/null; wait_dump_after "$1" "$n"; }

# Runs a shell command in a helper container with volume $1 at /v; its output on one line.
vol_sh() { docker run --rm --network none --memory 256m --cpus 1 -v "$1:/v" --entrypoint sh "$PG_IMAGE_TAG" -c "$2" | tr '\n' ' ' | sed 's/ $//'; }

# The final server of project $1 answers on TCP within $2 seconds: db serves a database.
serves_within() {
    local c; c=$(dbc "$1")
    for _ in $(seq 1 "$2"); do
        docker exec "$c" pg_isready -h 127.0.0.1 -U postgres -q 2>/dev/null && return 0
        sleep 1
    done
    return 1
}

# Waits until db of project $1 has logged at least $2 failed loads, at most $3 seconds.
load_errors() { docker logs "$(dbc "$1")" 2>&1 | grep -c '^\[ERROR | db\] .*could not be loaded'; }
wait_load_errors() {
    for _ in $(seq 1 "$3"); do [ "$(load_errors "$1")" -ge "$2" ] && return 0; sleep 1; done
    return 1
}

dump_sha() { docker exec "$(dbc "$1")" sha256sum "/var/lib/postgresql/dump/$2" 2>/dev/null | cut -d' ' -f1; }

source_with_load() {  # proj rows heavy seconds
    install_up "$PKG" "$1" || { fail "source install up"; return 1; }
    log "source initdb: $(keyper_initdb "$1")"; seed "$1" source; wait_first_dump "$1"
    writer_start "$1" "$2" "$3"; sleep "$4"
}

fresh_install() {  # proj
    install_up "$PKG" "$1" || { fail "fresh install up"; return 1; }
    keyper_initdb "$1" > /dev/null; seed "$1" fresh; wait_first_dump "$1"
}

take_backups() {  # proj count -> arrays ARC, NSRC
    ARC=(); NSRC=()
    for i in $(seq 1 "$2"); do
        platform_backup "$PKG" "$1" "$WORK/arc$i.tar.gz"
        NSRC[$i]=$(q "$1" "SELECT count(*) FROM dkg_result"); ARC[$i]=$WORK/arc$i.tar.gz
        log "backup $i taken; source dkg_result rows right after it: ${NSRC[$i]}"
        maybe_corrupt "${ARC[$i]}"; sleep 3
    done
}

round_trip() {  # arc nsrc rows tag flow [want]
    local p=p46${LABEL}f$RANDOM
    fresh_install "$p" || return
    log "$4: restore into fresh install $p ($5 flow)"
    "platform_restore_$5" "$PKG" "$p" "$1"
    check_restored "$p" "${6:-source}" "$2" "$3" "$4"
    docker logs "$(dbc "$p")" 2>&1 | grep -E '\| db\]|PANIC|FATAL|automatic recovery' | grep -v 'not yet accepting\|is starting up\|shutting down' | head -8 | sed 's/^/    db log: /'
    install_down "$PKG" "$p"
}

load_scenario() {  # tag rows heavy seconds copies flow
    local src=p46${LABEL}s${1,,}
    log "== $1: source under $([ "$3" = 1 ] && echo heavy || echo light) write load"
    source_with_load "$src" "$2" "$3" "$4" || return
    take_backups "$src" "$5"
    writer_stop "$src"
    for i in $(seq 1 "$5"); do
        check_copy_direct "${ARC[$i]}" "$1 copy $i"
        round_trip "${ARC[$i]}" "${NSRC[$i]}" "$2" "$1 copy $i" "$6"
    done
    install_down "$PKG" "$src"
}

for s in "$@"; do case $s in
L) load_scenario L "$ROWS_HEAVY" 1 20 "$COPIES" released ;;
C) load_scenario C "$ROWS_LIGHT" 0 30 "$COPIES" released ;;
M) load_scenario M "$ROWS_HEAVY" 1 20 2 main ;;
R)
    restart_dump_service() {
        [ -n "$has_dump" ] || return 0
        docker restart -t 5 "$1-$has_dump-1" > /dev/null; sleep 8
        echo "  [test] dump service restarted between the copy and the package restart:"
        docker logs --since 9s "$1-$has_dump-1" 2>&1 | tail -2 | sed 's/^/    dump log: /'
    }
    P46_BETWEEN_COPY_AND_RESTART=restart_dump_service load_scenario R "$ROWS_HEAVY" 1 15 1 released ;;
N)
    log "== N: restore into an install that never started (main flow)"
    src=p46${LABEL}sn; source_with_load "$src" "$ROWS_HEAVY" 1 15 || continue
    take_backups "$src" 1; writer_stop "$src"
    p=p46${LABEL}n1
    compose "$PKG" "$p" create --no-build $(db_services "$PKG") > /dev/null 2>&1
    platform_restore_main "$PKG" "$p" "${ARC[1]}"
    check_restored "$p" source "${NSRC[1]}" "$ROWS_HEAVY" "N"
    docker logs "$(dbc "$p")" 2>&1 | grep -E '\| db\]|PANIC|FATAL' | head -6 | sed 's/^/    db log: /'
    install_down "$PKG" "$p"; install_down "$PKG" "$src" ;;
X)
    log "== X: truncated dump"
    src=p46${LABEL}sx; source_with_load "$src" "$ROWS_LIGHT" 0 10 || continue
    take_backups "$src" 1; writer_stop "$src"; install_down "$PKG" "$src"
    P46_CORRUPT=1 maybe_corrupt "${ARC[1]}"
    bad=$(tar -xzOf "${ARC[1]}" db-data/keyper.dump | sha256sum | cut -d' ' -f1)
    p=p46${LABEL}x1; fresh_install "$p" || continue
    log "X: restore into fresh install $p (released flow)"
    platform_restore_released "$PKG" "$p" "${ARC[1]}"
    check_restored "$p" fresh "${NSRC[1]}" "$ROWS_LIGHT" "X"
    docker logs "$(dbc "$p")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    expect_eq "X: ERROR logged once" "$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[ERROR | db\] The restored database dump could not be loaded')" "1"
    expect_eq "X: the refused dump is in state/rejected" "$(dump_sha "$p" state/rejected/keyper.dump)" "$bad"
    q "$p" "UPDATE install_marker SET name = 'kept'" > /dev/null
    n=$(dump_count "$p")
    if wait_dump_after "$p" "$n"; then pass "X: db-dump writes dumps again after the refused restore"
    else fail "X: db-dump writes dumps again after the refused restore"; fi
    docker logs "$p-$has_dump-1" 2>&1 | tail -1 | sed 's/^/    dump log: /'
    platform_backup "$PKG" "$p" "$WORK/next.tar.gz"
    next=$(tar -xzOf "$WORK/next.tar.gz" db-data/keyper.dump 2>/dev/null | sha256sum | cut -d' ' -f1)
    if [ "$next" != "$bad" ]; then pass "X: the next backup holds a new dump (${next:0:16}, refused ${bad:0:16})"
    else fail "X: the next backup holds the refused dump again"; fi
    n=$(q "$p" "SELECT count(*) FROM dkg_result"); install_down "$PKG" "$p"
    round_trip "$WORK/next.tar.gz" "$n" "$ROWS_LIGHT" "X next backup" released kept ;;
S)
    # A roll back: back up, change the database (as the DKG injection script does), restore that backup.
    P46_DUMP_INTERVAL=3600 write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml"
    for flow in released main; do
        log "== S $flow: this install's latest backup restored on the same install"
        p=p46${LABEL}s$flow; install_up "$PKG" "$p" || { fail "S $flow: install up"; continue; }
        keyper_initdb "$p" > /dev/null; seed "$p" source; wait_first_dump "$p"
        writer_start "$p" "$ROWS_LIGHT" 0; sleep 6; writer_stop "$p"
        # The guide's way to get a fresh dump before a backup.
        n=$(dump_count "$p"); docker restart -t 10 "$p-$has_dump-1" > /dev/null; wait_dump_after "$p" "$n"
        platform_backup "$PKG" "$p" "$WORK/same-$flow.tar.gz"; nsrc=$(q "$p" "SELECT count(*) FROM dkg_result")
        own=$(tar -xzOf "$WORK/same-$flow.tar.gz" db-data/keyper.dump | sha256sum | cut -d' ' -f1)
        expect_eq "S $flow: the backup's dump is the install's latest own dump" \
            "$(docker exec "$(dbc "$p")" cat /var/lib/postgresql/dump/state/own-dumps 2>/dev/null | tail -1 | cut -d'|' -f1)" "$own"
        q "$p" "UPDATE install_marker SET name = 'damaged'; DELETE FROM dkg_result WHERE eon > 1" > /dev/null
        log "S $flow: after the backup: marker $(q "$p" 'SELECT name FROM install_marker'), $(q "$p" 'SELECT count(*) FROM dkg_result') DKG results; backup's dump ${own:0:16}"
        n=$(dump_count "$p")
        "platform_restore_$flow" "$PKG" "$p" "$WORK/same-$flow.tar.gz"
        check_restored "$p" source "$nsrc" "$ROWS_LIGHT" "S $flow"
        docker logs "$(dbc "$p")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
        expect_eq "S $flow: db loaded the restored dump and logged a WARN naming the kept database" \
            "$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[WARN | db\] Restored database loaded.*kept as keyper_before_restore')" "1"
        expect_eq "S $flow: the database from before the load is kept as keyper_before_restore" \
            "$(docker exec "$(dbc "$p")" psql -U postgres -d keyper_before_restore -tAc 'SELECT name FROM install_marker' 2>&1)" "damaged"
        wait_dump_after "$p" "$n"
        docker logs "$p-$has_dump-1" 2>&1 | tail -1 | sed 's/^/    dump log: /'
        expect_eq "S $flow: the next dump holds the restored database" \
            "$(docker exec "$(dbc "$p")" pg_restore -a -t install_marker -f - /var/lib/postgresql/dump/backup/keyper.dump 2>&1 | grep -cx 'source')" "1"
        q "$p" "CREATE TABLE after_restore(x int); INSERT INTO after_restore VALUES (1)" > /dev/null
        docker restart -t 10 "$(dbc "$p")" > /dev/null; wait_db "$p"
        expect_eq "S $flow: db restarted: its own dump is not loaded again" \
            "$(q "$p" 'SELECT count(*) FROM after_restore')/$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[WARN | db\] Restored database .* found')" "1/1"
        if [ "$flow" = released ]; then
            # A refused restore keeps the database that the load before it kept; only the next load that succeeds
            # replaces it.
            cp "$WORK/same-$flow.tar.gz" "$WORK/same-bad.tar.gz"; P46_CORRUPT=1 maybe_corrupt "$WORK/same-bad.tar.gz"
            platform_restore_released "$PKG" "$p" "$WORK/same-bad.tar.gz"; wait_db "$p"
            docker logs "$(dbc "$p")" 2>&1 | grep '^\[ERROR | db\]' | sed 's/^/    db log: /'
            expect_eq "S chain: a truncated backup is refused; the live database and the database kept by the load before stay" \
                "$(load_errors "$p")/$(q "$p" 'SELECT name FROM install_marker')/$(docker exec "$(dbc "$p")" psql -U postgres -d keyper_before_restore -tAc 'SELECT name FROM install_marker' 2>&1)" "1/source/damaged"
            q "$p" "UPDATE install_marker SET name = 'before-reload'" > /dev/null
            platform_restore_released "$PKG" "$p" "$WORK/same-$flow.tar.gz"; wait_db "$p"
            expect_eq "S chain: the next load that succeeds replaces the kept database with the one it replaced" \
                "$(q "$p" 'SELECT name FROM install_marker')/$(docker exec "$(dbc "$p")" psql -U postgres -d keyper_before_restore -tAc 'SELECT name FROM install_marker' 2>&1)/$(keyper_dbs "$p")" \
                "source/before-reload/keyper,keyper_before_restore"
        fi
        install_down "$PKG" "$p"
    done
    write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml" ;;
V)
    # No restore happens here: the database must stay as it was when the package stopped, not go back to the dump.
    prepare_hosttools || { fail "V: host cp and rsync for the copy"; continue; }
    P46_DUMP_INTERVAL=3600 write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml"
    log "== V: the stopped package's volumes copied file by file, the database newer than the last dump"
    p=p46${LABEL}v; install_up "$PKG" "$p" || { fail "V: install up"; continue; }
    keyper_initdb "$p" > /dev/null; seed "$p" source; wait_first_dump "$p"
    writer_start "$p" "$ROWS_LIGHT" 0; sleep 4; writer_stop "$p"; nold=$(q "$p" "SELECT count(*) FROM dkg_result")
    fresh_dump "$p"; platform_backup "$PKG" "$p" "$WORK/older.tar.gz"
    writer_start "$p" "$ROWS_LIGHT" 0; sleep 4; writer_stop "$p"; ndump=$(q "$p" "SELECT count(*) FROM dkg_result")
    fresh_dump "$p"
    writer_start "$p" "$ROWS_LIGHT" 0; sleep 4; writer_stop "$p"; nlive=$(q "$p" "SELECT count(*) FROM dkg_result")
    log "V: DKG results: $nold in an older backup, $ndump in the last dump, $nlive committed when the package stopped"
    compose "$PKG" "$p" stop > /dev/null 2>&1

    v_kept() {  # proj tag: the live database is kept and nothing was loaded
        expect_eq "$2: the live database is kept ($nlive DKG results committed before the stop, $ndump in the dump)" \
            "$(q "$1" "SELECT count(*) FROM dkg_result")/$(q "$1" "SELECT string_agg(name, ',') FROM install_marker")" "$nlive/source"
        expect_eq "$2: no restore loaded, no other keyper database" \
            "$(docker logs "$(dbc "$1")" 2>&1 | grep -c 'Restored database')/$(keyper_dbs "$1")" "0/keyper"
    }

    # GNU cp -a. db starts alone first and is restarted, so the second start checks what the first one recorded.
    p2=p46${LABEL}vcp; copy_volumes "$p" "$p2" cp || fail "V cp: copy"
    compose "$PKG" "$p2" up -d --no-build db > /dev/null 2>&1; wait_db "$p2"
    docker logs "$(dbc "$p2")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    v_kept "$p2" "V cp"
    docker restart -t 10 "$(dbc "$p2")" > /dev/null; wait_db "$p2"
    v_kept "$p2" "V cp, db restarted"
    expect_eq "V cp: the copy is reported once, at the first start" \
        "$(docker logs "$(dbc "$p2")" 2>&1 | grep -c '^\[INFO | db\] The dump volume was copied')" "1"
    compose "$PKG" "$p2" up -d --no-build "$has_dump" > /dev/null 2>&1; wait_first_dump "$p2"
    expect_eq "V cp: the first dump after the copy holds the live database" "$(dump_dkg_rows "$p2")" "$nlive"
    install_down "$PKG" "$p2"

    # rsync -a, the whole package started; then a backup restored after the copy (released flow) is loaded.
    p2=p46${LABEL}vrs; copy_volumes "$p" "$p2" rsync || fail "V rsync: copy"
    if install_up "$PKG" "$p2"; then
        v_kept "$p2" "V rsync"
        wait_first_dump "$p2"
        platform_restore_released "$PKG" "$p2" "$WORK/older.tar.gz"; wait_db "$p2"
        docker logs "$(dbc "$p2")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
        expect_eq "V rsync, then the older backup restored: it is loaded" "$(q "$p2" "SELECT count(*) FROM dkg_result")" "$nold"
        expect_eq "V rsync, then the older backup restored: the live database is kept as keyper_before_restore" \
            "$(docker exec "$(dbc "$p2")" psql -U postgres -d keyper_before_restore -tAc 'SELECT count(*) FROM dkg_result' 2>&1)" "$nlive"
    else fail "V rsync: install up"; fi
    install_down "$PKG" "$p2"

    # GNU cp -a, then the main flow restores the older backup before the copy ever starts: it is loaded.
    p2=p46${LABEL}vcr; copy_volumes "$p" "$p2" cp || fail "V cp + restore: copy"
    compose "$PKG" "$p2" create --no-build $(db_services "$PKG") > /dev/null 2>&1
    platform_restore_main "$PKG" "$p2" "$WORK/older.tar.gz"; wait_db "$p2"
    docker logs "$(dbc "$p2")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    expect_eq "V cp, the older backup restored before the first start: it is loaded" "$(q "$p2" "SELECT count(*) FROM dkg_result")" "$nold"
    install_down "$PKG" "$p2"

    # Only the dump volume copied, so the database is new: the dump is all there is of it, and it is loaded.
    p2=p46${LABEL}vdo; copy_volumes "$p" "$p2" cp db_dump || fail "V dump volume only: copy"
    if install_up "$PKG" "$p2"; then
        docker logs "$(dbc "$p2")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
        expect_eq "V cp of the dump volume only, new database: the dump is loaded" "$(q "$p2" "SELECT count(*) FROM dkg_result")/$(q "$p2" "SELECT string_agg(name, ',') FROM install_marker")" "$ndump/source"
    else fail "V dump volume only: install up"; fi
    install_down "$PKG" "$p2"; install_down "$PKG" "$p"
    write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml" ;;
F)
    P46_DUMP_INTERVAL=3600 write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml"
    log "== F: the data directory is new, only the dump volume is there, and the load fails"
    s=p46${LABEL}fs; install_up "$PKG" "$s" || { fail "F: source install up"; continue; }
    keyper_initdb "$s" > /dev/null; seed "$s" source; wait_first_dump "$s"
    writer_start "$s" "$ROWS_LIGHT" 0; sleep 4; writer_stop "$s"
    # About 60 MB of rows, so the load needs more room than the data directory made by initdb.
    q "$s" "INSERT INTO a(pad) SELECT repeat(md5(random()::text), 20) FROM generate_series(1, 70000);
        INSERT INTO b(pad) SELECT repeat(md5(random()::text), 20) FROM generate_series(1, 70000)" > /dev/null
    fresh_dump "$s"; nsrc=$(q "$s" "SELECT count(*) FROM dkg_result"); good=$(dump_sha "$s" backup/keyper.dump)
    platform_backup "$PKG" "$s" "$WORK/f-good.tar.gz"
    log "F: source: $nsrc DKG results, database $(q "$s" "SELECT pg_size_pretty(pg_database_size('keyper'))"), dump ${good:0:16}"
    compose "$PKG" "$s" stop > /dev/null 2>&1
    # The data directory in a folder of its volume, so that a ballast file beside it can fill the same filesystem.
    P46_PGDATA=/var/lib/postgresql/data/pgdata P46_DUMP_INTERVAL=3600 write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml"

    f_failed() {  # proj tag want-dump-sha: checks after a load into the new data directory failed
        local p=$1 tag=$2 want=$3
        if serves_within "$p" 15; then fail "$tag: db does not serve a database after the failed load"
        else pass "$tag: db does not serve a database after the failed load"; fi
        docker logs "$(dbc "$p")" 2>&1 | grep '| db\]' | sort | uniq -c | sed 's/^/    db log: /'
        expect_eq "$tag: the dump stays in the backup folder, nothing set aside, no record of it as own" \
            "$(vol_sh "${p}_db_dump" 'sha256sum /v/backup/keyper.dump | cut -c1-64; ls /v/state/rejected /v/state/own-dumps 2>/dev/null | wc -l')" "$want 0"
        expect_eq "$tag: db-dump wrote no dump" "$(dump_count "$p")" "0"
        if wait_load_errors "$p" 2 120; then pass "$tag: the next start tries the load again"
        else fail "$tag: the next start tries the load again ($(load_errors "$p") failed loads logged)"; fi
        expect_eq "$tag: after the second try: the dump still in the backup folder, nothing set aside" \
            "$(vol_sh "${p}_db_dump" 'sha256sum /v/backup/keyper.dump | cut -c1-64; ls /v/state/rejected 2>/dev/null | wc -l')" "$want 0"
        expect_eq "$tag: every try took the data directory for new (no load line for a current database)" \
            "$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[WARN | db\] Restored database .* it replaces the current database')" "0"
    }
    f_loaded() {  # proj tag: checks once the load succeeded
        local p=$1 tag=$2
        if wait_db "$p"; then pass "$tag: db serves the loaded database"; else fail "$tag: db serves the loaded database"; return; fi
        docker logs "$(dbc "$p")" 2>&1 | grep '| db\] Restored database loaded' | sed 's/^/    db log: /'
        expect_eq "$tag: the dump is loaded" "$(q "$p" "SELECT count(*) FROM dkg_result")/$(q "$p" "SELECT string_agg(name, ',') FROM install_marker")" "$nsrc/source"
        expect_eq "$tag: the load says the data directory was new; no database kept beside it" \
            "$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[WARN | db\] Restored database loaded: .* the data directory was new')/$(keyper_dbs "$p")" "1/keyper"
        wait_first_dump "$p"
        expect_eq "$tag: the next dump holds the loaded database" "$(dump_dkg_rows "$p")" "$nsrc"
        q "$p" "CREATE TABLE after_load(x int); INSERT INTO after_load VALUES (1)" > /dev/null
        docker restart -t 10 "$(dbc "$p")" > /dev/null; wait_db "$p"
        expect_eq "$tag: db restarted: the dump is not loaded again" "$(q "$p" 'SELECT count(*) FROM after_load')" "1"
    }

    # A full disk: the new data directory's volume is a 400 MB tmpfs, 300 MB of it a ballast file. Docker mounts a
    # new tmpfs each time no container holds the volume, so a holder container keeps it, its ballast and the data
    # directory across db's restarts.
    p=p46${LABEL}fd; copy_volumes "$s" "$p" cp db_dump || fail "F disk: copy of the dump volume"
    docker volume create --driver local --opt type=tmpfs --opt device=tmpfs --opt o=size=400m \
        --label "com.docker.compose.project=$p" --label "com.docker.compose.volume=db_data" "${p}_db_data" > /dev/null
    # The tmpfs pages of the ballast count against the memory limit of the container that writes them.
    hold=$(docker run -d --name "${p}hold" --label p46.hold --network none --memory 400m --cpus 0.2 \
        -v "${p}_db_data:/v" --entrypoint sleep "$PG_IMAGE_TAG" infinity)
    docker exec "$hold" sh -c 'dd if=/dev/zero of=/v/ballast bs=1M count=300 2>/dev/null; df -m /v | tail -1' | sed 's/^/  [test] db_data volume: /'
    compose "$PKG" "$p" up -d --no-build $(db_services "$PKG") > /dev/null 2>&1
    if wait_load_errors "$p" 1 180; then pass "F disk: the load fails and is reported"; else fail "F disk: the load fails and is reported"; fi
    docker logs "$(dbc "$p")" 2>&1 | grep -m2 -iE 'no space left|could not extend' | cut -c1-160 | sed 's/^/    db log (cause): /'
    f_failed "$p" "F disk" "$good"
    docker exec "$hold" sh -c 'ls -A /v | tr "\n" " "; rm /v/ballast && echo "- ballast removed"' | sed 's/^/  [test] db_data volume: /'
    f_loaded "$p" "F disk"
    # -v: the image declares a volume, so the holder has an anonymous one too.
    docker rm -fv "$hold" > /dev/null; install_down "$PKG" "$p"

    # A truncated dump: the load fails for good until a good backup is restored.
    p=p46${LABEL}fc; copy_volumes "$s" "$p" cp db_dump || fail "F truncated: copy of the dump volume"
    bad=$(vol_sh "${p}_db_dump" 'f=/v/backup/keyper.dump; truncate -s $(( $(stat -c %s $f) / 2 )) $f; sha256sum $f | cut -c1-64')
    compose "$PKG" "$p" up -d --no-build $(db_services "$PKG") > /dev/null 2>&1
    if wait_load_errors "$p" 1 180; then pass "F truncated: the load fails and is reported"; else fail "F truncated: the load fails and is reported"; fi
    f_failed "$p" "F truncated" "$bad"
    # Moving Docker's data while db retries: every file of both volumes is written anew. The copy must still know its
    # data directory as made for the load, and not take the dump for one to load over a current database.
    compose "$PKG" "$p" stop > /dev/null 2>&1
    tools=${P46_F_COPY_TOOLS-busybox cp rsync}
    [ -n "$tools" ] && { prepare_hosttools || fail "F truncated: host cp and rsync for the copy"; }
    for how in $tools; do
        p2=p46${LABEL}fc$how; copy_volumes "$p" "$p2" "$how" || fail "F truncated, copied with $how: copy"
        compose "$PKG" "$p2" up -d --no-build $(db_services "$PKG") > /dev/null 2>&1
        if wait_load_errors "$p2" 1 180; then pass "F truncated, copied with $how: the load fails and is reported"
        else fail "F truncated, copied with $how: the load fails and is reported"; fi
        f_failed "$p2" "F truncated, copied with $how" "$bad"
        platform_restore_main "$PKG" "$p2" "$WORK/f-good.tar.gz"
        f_loaded "$p2" "F truncated, copied with $how, then a good backup restored"
        install_down "$PKG" "$p2"
    done
    platform_restore_main "$PKG" "$p" "$WORK/f-good.tar.gz"
    f_loaded "$p" "F truncated, then a good backup restored"
    install_down "$PKG" "$p"; install_down "$PKG" "$s"
    write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml" ;;
W)
    # A stand-in for a write that fails, such as on a full disk: the record's temporary file is a directory.
    P46_DUMP_INTERVAL=3600 write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml"
    log "== W: the record of a loaded dump cannot be written"
    s=p46${LABEL}ws; install_up "$PKG" "$s" || { fail "W: source install up"; continue; }
    keyper_initdb "$s" > /dev/null; seed "$s" source; wait_first_dump "$s"
    writer_start "$s" "$ROWS_LIGHT" 0; sleep 4; writer_stop "$s"
    fresh_dump "$s"; nsrc=$(q "$s" "SELECT count(*) FROM dkg_result"); good=$(dump_sha "$s" backup/keyper.dump)
    platform_backup "$PKG" "$s" "$WORK/w.tar.gz"; install_down "$PKG" "$s"
    p=p46${LABEL}w; fresh_install "$p" || continue
    n=$(dump_count "$p")
    record_blocked() { vol_sh "${1}_db_dump" 'mkdir /v/state/own-dumps.tmp' > /dev/null; echo "  [test] state/own-dumps.tmp made a directory"; }
    P46_BETWEEN_COPY_AND_RESTART=record_blocked platform_restore_released "$PKG" "$p" "$WORK/w.tar.gz"
    rec_errors() { docker logs "$(dbc "$1")" 2>&1 | grep -c '^\[ERROR | db\] .*its record .* could not be written'; }
    for _ in $(seq 1 120); do [ "$(rec_errors "$p")" -ge 1 ] && break; sleep 1; done
    if serves_within "$p" 15; then fail "W: db does not serve after the record failed"
    else pass "W: db does not serve after the record failed"; fi
    docker logs "$(dbc "$p")" 2>&1 | grep '| db\]' | sort | uniq -c | sed 's/^/    db log: /'
    for _ in $(seq 1 120); do [ "$(rec_errors "$p")" -ge 2 ] && break; sleep 1; done
    expect_eq "W: the failure is an ERROR that names the reload, and the next start tries again" \
        "$([ "$(rec_errors "$p")" -ge 2 ] && echo yes)/$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[ERROR | db\] .*the next start would load the dump again')" "yes/$(rec_errors "$p")"
    expect_eq "W: the restored dump stays in the backup folder, nothing set aside, db-dump wrote nothing" \
        "$(vol_sh "${p}_db_dump" 'sha256sum /v/backup/keyper.dump | cut -c1-64; ls /v/state/rejected 2>/dev/null | wc -l')/$(dump_count "$p")" "$good 0/$n"
    vol_sh "${p}_db_dump" 'rmdir /v/state/own-dumps.tmp' > /dev/null; echo "  [test] state/own-dumps.tmp removed"
    if wait_db "$p"; then pass "W: db serves once the record can be written"; else fail "W: db serves once the record can be written"; fi
    docker logs "$(dbc "$p")" 2>&1 | grep '| db\] Restored database loaded' | sed 's/^/    db log: /'
    expect_eq "W: the restored database is served, and the one from before the restore is kept beside it" \
        "$(q "$p" "SELECT count(*) FROM dkg_result")/$(q "$p" "SELECT string_agg(name, ',') FROM install_marker")/$(docker exec "$(dbc "$p")" psql -U postgres -d keyper_before_restore -tAc 'SELECT name FROM install_marker' 2>&1)/$(keyper_dbs "$p")" \
        "$nsrc/source/fresh/keyper,keyper_before_restore"
    wait_dump_after "$p" "$n"
    expect_eq "W: the next dump holds the restored database" "$(dump_dkg_rows "$p")" "$nsrc"
    q "$p" "CREATE TABLE after_load(x int); INSERT INTO after_load VALUES (1)" > /dev/null
    loads=$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[WARN | db\] Restored database .* found')
    docker restart -t 10 "$(dbc "$p")" > /dev/null; wait_db "$p"
    expect_eq "W: db restarted: the dump is not loaded again" \
        "$(q "$p" 'SELECT count(*) FROM after_load')/$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[WARN | db\] Restored database .* found')" "1/$loads"
    install_down "$PKG" "$p"
    write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml" ;;
I)
    P46_DUMP_INTERVAL=3600 write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml"
    log "== I: the mark of a new data directory cannot be written right after initdb"
    # A stand-in for a write that fails, such as on a full disk: a copy of the package whose mark write fails while
    # the dump volume holds the file fail-mark-write.
    IPKG=$WORK/pkg-markfail; rm -rf "$IPKG"; mkdir -p "$IPKG"; (cd "$PKG" && tar --exclude=.git -cf - .) | tar -xf - -C "$IPKG"
    if ! python3 -I -c '
import sys
path = sys.argv[1]; old = ": > \"$NEW_DATA_DIR_MARK\""
s = open(path).read()
if s.count(old) != 1:
    sys.exit("the mark write does not match exactly once")
open(path, "w").write(s.replace(old, "[ ! -e /var/lib/postgresql/dump/fail-mark-write ] && " + old))' "$IPKG/db/load-dump.sh"; then
        fail "I: a copy of the package whose mark write can fail"; continue
    fi
    P46_DUMP_INTERVAL=3600 write_override "$IPKG" "${LABEL}mf" "$WORK/override-${LABEL}mf.yml"
    icompose() { local p=$1; shift; docker compose -p "$p" -f "$IPKG/docker-compose.yml" -f "$WORK/override-${LABEL}mf.yml" "$@"; }
    build_with_retry "$WORK/build-${LABEL}mf.log" icompose "p46build${LABEL}mf" build $(db_services "$IPKG") \
        || { cat "$WORK/build-${LABEL}mf.log"; fail "I: build"; continue; }
    s=p46${LABEL}is; install_up "$PKG" "$s" || { fail "I: source install up"; continue; }
    keyper_initdb "$s" > /dev/null; seed "$s" source; wait_first_dump "$s"
    writer_start "$s" "$ROWS_LIGHT" 0; sleep 4; writer_stop "$s"
    fresh_dump "$s"; nsrc=$(q "$s" "SELECT count(*) FROM dkg_result"); good=$(dump_sha "$s" backup/keyper.dump)
    platform_backup "$PKG" "$s" "$WORK/i.tar.gz"
    compose "$PKG" "$s" stop > /dev/null 2>&1

    resets() { docker logs "$(dbc "$1")" 2>&1 | grep -c '^\[ERROR | db\] .*could not be written into the data directory that initdb has just made'; }
    left() { docker logs "$(dbc "$1")" 2>&1 | grep -c '^\[ERROR | db\] .*The data directory is left as it is'; }
    # One start of db without a restart policy, so the state it leaves can be read; prints db's exit code.
    start_once() {
        icompose "$1" up --no-start $(db_services "$IPKG") > /dev/null 2>&1
        docker update --restart=no "$(dbc "$1")" > /dev/null
        icompose "$1" start > /dev/null 2>&1
        timeout 180 docker wait "$(dbc "$1")"
    }
    i_down() { icompose "$1" down -v --remove-orphans > /dev/null 2>&1; }

    # A good dump, and only the dump volume: the data directory is new.
    p=p46${LABEL}ig; copy_volumes "$s" "$p" busybox db_dump || fail "I good: copy of the dump volume"
    vol_sh "${p}_db_dump" 'touch /v/fail-mark-write' > /dev/null
    rc=$(start_once "$p")
    docker logs "$(dbc "$p")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    expect_eq "I good: the start fails closed (exit code / reset ERRORs / server ready lines)" "$rc/$(resets "$p")/$(readies "$p")" "1/1/0"
    expect_eq "I good: the data directory is emptied" "$(vol_sh "${p}_db_data" 'ls -A /v | wc -l')" "0"
    expect_eq "I good: the dump stays, nothing set aside, db-dump wrote no dump" \
        "$(vol_sh "${p}_db_dump" 'sha256sum /v/backup/keyper.dump | cut -c1-64; ls /v/state/rejected 2>/dev/null | wc -l')/$(dump_count "$p")" "$good 0/0"
    restart_policy_on "$p"
    for _ in $(seq 1 120); do [ "$(resets "$p")" -ge 3 ] && break; sleep 1; done
    expect_eq "I good: Docker's restarts try again, and each try fails closed the same way" \
        "$([ "$(resets "$p")" -ge 3 ] && echo yes)/$(readies "$p")" "yes/0"
    vol_sh "${p}_db_dump" 'rm /v/fail-mark-write' > /dev/null; echo "  [test] fail-mark-write removed"
    if wait_db "$p"; then pass "I good: db serves once the mark can be written"; else fail "I good: db serves once the mark can be written"; fi
    docker logs "$(dbc "$p")" 2>&1 | grep '| db\] Restored database loaded' | sed 's/^/    db log: /'
    expect_eq "I good: the dump is loaded into the directory set up again; no database beside it" \
        "$(q "$p" "SELECT count(*) FROM dkg_result")/$(q "$p" "SELECT string_agg(name, ',') FROM install_marker")/$(keyper_dbs "$p")" "$nsrc/source/keyper"
    expect_eq "I good: pg_hba.conf holds the network line once" "$(hba "$p")" "1"
    expect_eq "I good: a connection from a non-loopback address is accepted" "$(remote "$p")" "192.0.2.10"
    expect_eq "I good: the mark is removed" "$(docker exec "$(dbc "$p")" ls -A /var/lib/postgresql/data | grep -c restore-load-pending)" "0"
    wait_first_dump "$p"
    expect_eq "I good: the next dump holds the loaded database" "$(dump_dkg_rows "$p")" "$nsrc"
    # The write fails again from here on: a database that a server has served is never emptied.
    vol_sh "${p}_db_dump" 'touch /v/fail-mark-write' > /dev/null
    q "$p" "CREATE TABLE after_load(x int); INSERT INTO after_load VALUES (1)" > /dev/null
    r0=$(resets "$p"); ino=$(docker exec "$(dbc "$p")" stat -c %i /var/lib/postgresql/data/PG_VERSION)
    docker restart -t 10 "$(dbc "$p")" > /dev/null; wait_db "$p"
    expect_eq "I good, restarted while the write fails: the served database is kept (rows / reset ERRORs / PG_VERSION inode)" \
        "$(q "$p" 'SELECT count(*) FROM after_load')/$(resets "$p")/$(docker exec "$(dbc "$p")" stat -c %i /var/lib/postgresql/data/PG_VERSION)" "1/$r0/$ino"
    platform_restore_released "$PKG" "$p" "$WORK/i.tar.gz"
    wait_db "$p"
    expect_eq "I good, a backup restored while the write fails: loaded over the current database, which is kept" \
        "$(q "$p" "SELECT count(*) FROM dkg_result")/$(keyper_dbs "$p")/$(docker exec "$(dbc "$p")" psql -U postgres -d keyper_before_restore -tAc 'SELECT count(*) FROM after_load' 2>&1)/$(resets "$p")" \
        "$nsrc/keyper,keyper_before_restore/1/$r0"
    i_down "$p"

    # A truncated dump: once the directory is set up again, the load fails closed with the dump kept.
    p=p46${LABEL}ib; copy_volumes "$s" "$p" busybox db_dump || fail "I truncated: copy of the dump volume"
    bad=$(vol_sh "${p}_db_dump" 'f=/v/backup/keyper.dump; truncate -s $(( $(stat -c %s $f) / 2 )) $f; touch /v/fail-mark-write; sha256sum $f | cut -c1-64')
    rc=$(start_once "$p")
    docker logs "$(dbc "$p")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    expect_eq "I truncated: the start fails closed (exit code / reset ERRORs / server ready lines)" "$rc/$(resets "$p")/$(readies "$p")" "1/1/0"
    expect_eq "I truncated: the data directory is emptied" "$(vol_sh "${p}_db_data" 'ls -A /v | wc -l')" "0"
    vol_sh "${p}_db_dump" 'rm /v/fail-mark-write' > /dev/null; echo "  [test] fail-mark-write removed"
    restart_policy_on "$p"
    if wait_load_errors "$p" 3 180; then pass "I truncated: the next starts try the load again"
    else fail "I truncated: the next starts try the load again ($(load_errors "$p") failed loads logged)"; fi
    if serves_within "$p" 10; then fail "I truncated: db does not serve"; else pass "I truncated: db does not serve"; fi
    expect_eq "I truncated: the directory is set up again (PG_VERSION and the mark there / network lines in pg_hba.conf)" \
        "$(vol_sh "${p}_db_data" 'ls /v/PG_VERSION /v/restore-load-pending 2>/dev/null | wc -l; grep -c "^host all all all" /v/pg_hba.conf')" "2 1"
    expect_eq "I truncated: the dump stays, nothing set aside, no dump written, every try took the directory for new" \
        "$(vol_sh "${p}_db_dump" 'sha256sum /v/backup/keyper.dump | cut -c1-64; ls /v/state/rejected 2>/dev/null | wc -l')/$(dump_count "$p")/$(docker logs "$(dbc "$p")" 2>&1 | grep -c '^\[WARN | db\] Restored database .* it replaces the current database')" \
        "$bad 0/0/0"
    # The write fails again: a directory marked for a load is never emptied.
    vol_sh "${p}_db_dump" 'touch /v/fail-mark-write' > /dev/null
    n0=$(load_errors "$p"); r0=$(resets "$p"); ino=$(vol_sh "${p}_db_data" 'stat -c %i /v/PG_VERSION')
    wait_load_errors "$p" $((n0 + 2)) 180
    expect_eq "I truncated, retried while the write fails: the directory is kept (PG_VERSION inode, mark / reset ERRORs)" \
        "$(vol_sh "${p}_db_data" 'stat -c %i /v/PG_VERSION; ls /v/restore-load-pending | wc -l')/$(resets "$p")" "$ino 1/$r0"
    # Its copy, made while the write fails, is not emptied either; a good backup then loads into it.
    icompose "$p" stop > /dev/null 2>&1
    p2=p46${LABEL}ibc; copy_volumes "$p" "$p2" busybox || fail "I truncated, copied: copy"
    icompose "$p2" up -d --no-build $(db_services "$IPKG") > /dev/null 2>&1
    if wait_load_errors "$p2" 2 180; then pass "I truncated, copied: the load fails and is tried again"
    else fail "I truncated, copied: the load fails and is tried again"; fi
    expect_eq "I truncated, copied while the write fails: not emptied (reset ERRORs / PG_VERSION and mark / network lines)" \
        "$(resets "$p2")/$(vol_sh "${p2}_db_data" 'ls /v/PG_VERSION /v/restore-load-pending 2>/dev/null | wc -l; grep -c "^host all all all" /v/pg_hba.conf')" "0/2 1"
    platform_restore_main "$PKG" "$p2" "$WORK/i.tar.gz"
    if wait_db "$p2"; then pass "I truncated, copied, then a good backup restored: db serves"; else fail "I truncated, copied, then a good backup restored: db serves"; fi
    expect_eq "I truncated, copied, then a good backup restored: loaded, network line once, non-loopback connection accepted" \
        "$(q "$p2" "SELECT count(*) FROM dkg_result")/$(keyper_dbs "$p2")/$(hba "$p2")/$(remote "$p2")/$(resets "$p2")" "$nsrc/keyper/1/192.0.2.10/0"
    i_down "$p2"; i_down "$p"

    # A damaged database whose PG_VERSION is gone takes the new-directory path, and initdb refuses its folder: it must
    # be left as it is.
    p=p46${LABEL}id; copy_volumes "$s" "$p" busybox || fail "I damaged: copy"
    files=$(vol_sh "${p}_db_data" 'rm /v/PG_VERSION; find /v | wc -l'); vol_sh "${p}_db_dump" 'touch /v/fail-mark-write' > /dev/null
    rc=$(start_once "$p")
    docker logs "$(dbc "$p")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    expect_eq "I damaged, no PG_VERSION: the start fails, and the directory is left as it is (exit code / left ERRORs / reset ERRORs / files)" \
        "$rc/$(left "$p")/$(resets "$p")/$(vol_sh "${p}_db_data" 'find /v | wc -l')" "1/1/0/$files"
    i_down "$p"; install_down "$PKG" "$s"
    write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml" ;;
D)
    P46_DUMP_INTERVAL=3600 write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml"
    log "== D: a data directory that lost PG_VERSION, and a new one whose initdb fails"
    notnew() { docker logs "$(dbc "$1")" 2>&1 | grep -c '^\[ERROR | db\] .* has no PG_VERSION but is not empty'; }
    initfails() { docker logs "$(dbc "$1")" 2>&1 | grep -c '^\[ERROR | db\] initdb did not make a database'; }
    loads() { docker logs "$(dbc "$1")" 2>&1 | grep -c '^\[WARN | db\] Restored database .* found'; }
    # One start of db and db-dump with the given override, db without a restart policy; prints db's exit code.
    d_once() {
        docker compose -p "$1" -f "$PKG/docker-compose.yml" -f "$2" up --no-start --no-build $(db_services "$PKG") > /dev/null 2>&1
        docker update --restart=no "$(dbc "$1")" > /dev/null
        docker compose -p "$1" -f "$PKG/docker-compose.yml" -f "$2" start > /dev/null 2>&1
        timeout 180 docker wait "$(dbc "$1")"
    }
    # Entries of the data directory and a hash of every file in it.
    dtree() { vol_sh "${1}_db_data" 'find /v | wc -l; find /v -type f -exec md5sum {} + | sort | md5sum | cut -c1-12'; }
    dstate() { vol_sh "${1}_db_data" 'ls /v/restore-load-pending 2>/dev/null | wc -l; grep -c "^host all all all" /v/pg_hba.conf'; }

    p=p46${LABEL}d; install_up "$PKG" "$p" || { fail "D: install up"; continue; }
    keyper_initdb "$p" > /dev/null; seed "$p" source; wait_first_dump "$p"; fresh_dump "$p"
    nsrc=$(q "$p" "SELECT count(*) FROM dkg_result"); good=$(dump_sha "$p" backup/keyper.dump); n0=$(dump_count "$p")
    q "$p" "CREATE TABLE after_dump(x int); INSERT INTO after_dump VALUES (1)" > /dev/null
    echo "  [test] a table written after the last dump: after_dump"
    compose "$PKG" "$p" stop > /dev/null 2>&1
    # The damage: the cluster stays, PG_VERSION is gone. db then finds no database and must not take the folder for new.
    vol_sh "${p}_db_data" 'rm /v/PG_VERSION' > /dev/null; before=$(dtree "$p"); rd0=$(readies "$p")
    echo "  [test] PG_VERSION removed from the stopped data directory (entries, hash: $before)"
    rc=$(d_once "$p" "$WORK/override-$LABEL.yml")
    docker logs "$(dbc "$p")" 2>&1 | grep -E '\| db\]|initdb: error' | sed 's/^/    db log: /'
    expect_eq "D damaged: the start fails closed with the ERROR and loads nothing (exit code / not-new ERRORs / load WARNs / server ready lines)" \
        "$rc/$(notnew "$p")/$(loads "$p")/$(readies "$p")" "1/1/0/$rd0"
    expect_eq "D damaged: the data directory is left as it is (entries and hash / mark / network lines in pg_hba.conf)" \
        "$(dtree "$p")/$(dstate "$p")" "$before/0 1"
    expect_eq "D damaged: the dump and its record are kept, db-dump wrote no dump" \
        "$(vol_sh "${p}_db_dump" 'sha256sum /v/backup/keyper.dump | cut -c1-64; [ -s /v/state/own-dumps ] && echo recorded')/$(dump_count "$p")" "$good recorded/$n0"
    restart_policy_on "$p"
    for _ in $(seq 1 120); do [ "$(notnew "$p")" -ge 3 ] && break; sleep 1; done
    expect_eq "D damaged: Docker's restarts fail the same way (3 tries / server ready lines / load WARNs / mark / network lines)" \
        "$([ "$(notnew "$p")" -ge 3 ] && echo yes)/$(readies "$p")/$(loads "$p")/$(dstate "$p")" "yes/$rd0/0/0 1"
    compose "$PKG" "$p" stop > /dev/null 2>&1
    expect_eq "D damaged: after the tries, the data directory is still as it was" "$(dtree "$p")" "$before"

    # A new data directory beside it, with the same dump, whose initdb fails once.
    p2=p46${LABEL}di; copy_volumes "$p" "$p2" busybox db_dump || fail "D initdb fails: copy of the dump volume"
    P46_DUMP_INTERVAL=3600 P46_INITDB_ARGS=--no-such-option write_override "$PKG" "$LABEL" "$WORK/override-${LABEL}di.yml"
    rc=$(d_once "$p2" "$WORK/override-${LABEL}di.yml")
    docker logs "$(dbc "$p2")" 2>&1 | grep -E '\| db\]|initdb: (error|unrecognized|invalid)' | sed 's/^/    db log: /'
    expect_eq "D initdb fails: the start fails closed (exit code / initdb ERRORs / server ready lines)" \
        "$rc/$(initfails "$p2")/$(readies "$p2")" "1/1/0"
    expect_eq "D initdb fails: the data directory stays empty, with no mark and no pg_hba.conf" "$(vol_sh "${p2}_db_data" 'ls -A /v | wc -l')" "0"
    expect_eq "D initdb fails: the dump stays, nothing set aside" \
        "$(vol_sh "${p2}_db_dump" 'sha256sum /v/backup/keyper.dump | cut -c1-64; ls /v/state/rejected 2>/dev/null | wc -l')" "$good 0"
    compose "$PKG" "$p2" up -d --no-build $(db_services "$PKG") > /dev/null 2>&1
    echo "  [test] initdb's option removed; db created again"
    if wait_db "$p2"; then pass "D initdb fails, then works: db serves"; else fail "D initdb fails, then works: db serves"; fi
    docker logs "$(dbc "$p2")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    expect_eq "D initdb fails, then works: the dump is loaded into a new directory set up as new (DKG results / marker / databases / network lines / non-loopback connection / mark)" \
        "$(q "$p2" "SELECT count(*) FROM dkg_result")/$(q "$p2" "SELECT string_agg(name, ',') FROM install_marker")/$(keyper_dbs "$p2")/$(hba "$p2")/$(remote "$p2")/$(docker exec "$(dbc "$p2")" ls -A /var/lib/postgresql/data | grep -c restore-load-pending)" \
        "$nsrc/source/keyper/1/192.0.2.10/0"
    install_down "$PKG" "$p2"

    # PG_VERSION put back by hand: the database it lost is served as it was, with nothing loaded over it or dropped.
    vol_sh "${p}_db_data" 'echo 16 > /v/PG_VERSION; chown 70:70 /v/PG_VERSION; chmod 600 /v/PG_VERSION' > /dev/null
    echo "  [test] PG_VERSION put back"
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ); compose "$PKG" "$p" start > /dev/null 2>&1
    if wait_db "$p"; then pass "D, PG_VERSION put back: db serves"; else fail "D, PG_VERSION put back: db serves"; fi
    docker logs --since "$since" "$(dbc "$p")" 2>&1 | grep '| db\]' | sed 's/^/    db log: /'
    expect_eq "D, PG_VERSION put back: the real database is served, nothing loaded or dropped (table after the dump / DKG results / databases / load WARNs)" \
        "$(q "$p" 'SELECT count(*) FROM after_dump')/$(q "$p" "SELECT count(*) FROM dkg_result")/$(keyper_dbs "$p")/$(loads "$p")" "1/$nsrc/keyper/0"
    expect_eq "D, PG_VERSION put back: network line once, a non-loopback connection accepted, no mark" \
        "$(hba "$p")/$(remote "$p")/$(docker exec "$(dbc "$p")" ls -A /var/lib/postgresql/data | grep -c restore-load-pending)" "1/192.0.2.10/0"
    docker restart -t 10 "$(dbc "$p")" > /dev/null; wait_db "$p"
    expect_eq "D, PG_VERSION put back, restarted: still the same database (table after the dump / databases / load WARNs)" \
        "$(q "$p" 'SELECT count(*) FROM after_dump')/$(keyper_dbs "$p")/$(loads "$p")" "1/keyper/0"
    install_down "$PKG" "$p"
    write_override "$PKG" "$LABEL" "$WORK/override-$LABEL.yml" ;;
G)
    log "== G: archive of the old layout from ${P46_LEGACY_PKG:?}"
    MAIN_LABEL=$LABEL; MAIN_PKG=$PKG; LABEL=${MAIN_LABEL}legacy; PKG=$(cd "$P46_LEGACY_PKG" && pwd); build_package "$PKG"
    src=p46${MAIN_LABEL}sg; install_up "$PKG" "$src"; keyper_initdb "$src" > /dev/null; seed "$src" source
    writer_start "$src" "$ROWS_LIGHT" 0; sleep 10; writer_stop "$src"; q "$src" CHECKPOINT > /dev/null
    platform_backup "$PKG" "$src" "$WORK/legacy.tar.gz"; n=$(q "$src" "SELECT count(*) FROM dkg_result")
    install_down "$PKG" "$src"; LABEL=$MAIN_LABEL; PKG=$MAIN_PKG
    round_trip "$WORK/legacy.tar.gz" "$n" "$ROWS_LIGHT" "G released" released
    round_trip "$WORK/legacy.tar.gz" "$n" "$ROWS_LIGHT" "G main" main ;;
*) echo "unknown scenario $s"; exit 92 ;;
esac; done

log "failed checks: $FAILS"
left=$(docker ps -a --format '{{.Names}}' | grep -c "^p46$LABEL"); log "containers left from this run: $left"
exit "$FAILS"
