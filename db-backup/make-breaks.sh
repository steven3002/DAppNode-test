#!/usr/bin/env bash
# Makes the deliberate breaks of the fix, each a copy of the fixed package with one part disabled:
#   nodump/   the db-dump service never dumps (its entrypoint is replaced by a sleep)
#   noguard/  db-dump replaces whatever is in the backup folder, also a restored dump the db has not loaded yet
#   noload/   the db service does not load a restored dump
#   keeprejected/  a dump that pg_restore refused stays in the backup folder, so db-dump never dumps again
#   shaonly/  a dump counts as this install's own by its content alone, not by its ctime
#   chownall/ db's start changes the owner of every file in the dump volume, which sets the own dump's ctime
#   nocopycheck/ a file-by-file copy of the dump volume is not told from a restore, so db loads its own copied dump
#   dropold/  the database from before a load is dropped instead of kept as keyper_before_restore
#   dumpchown/ db-dump changes the owner of every file in the dump volume once db's server is up, as a start-up chown
#             that lands after db recorded a restored dump would
#   earlydrop/ the database kept by the previous load is dropped before the next load, not after it succeeded
#   newreject/ a failed load into a new data directory is set aside as for a current database, and db starts empty
#   serveempty/ db's server starts after a failed load into a new data directory
#   nomarker/ a later start forgets that the data directory was made for a load that has not succeeded
#   copymark/ the mark of such a data directory counts only while its inode and ctime match a record in state/, so a
#             file-by-file copy of the volumes loses it
#   silentrecord/ a load whose record cannot be written is served anyway
#   noundo/   when that record cannot be written, the databases are not put back as they were before the load
#   noreset/  a data directory whose mark cannot be written right after initdb is not emptied
#   resetany/ such a directory is emptied even when initdb did not make it: the checks that a data directory without
#             PG_VERSION is empty before initdb and holds a database after it are both skipped
#   nonewguard/ the same two checks skipped: a data directory that lost PG_VERSION is taken for new and marked
#   noprecheck/ only the check before initdb skipped: such a directory is taken for new (and its dump's record removed)
#   noinitcheck/ only the check after initdb skipped: a folder where initdb failed is marked and set up anyway
#
#   make-breaks.sh <fix-package-dir> <out-dir>
# Each edit must match exactly once in the fix, so a changed fix stops here instead of making a break that is not one.

set -eu
FIX=$1; OUT=$2
rm -rf "$OUT"; mkdir -p "$OUT"
for b in nodump noguard noload keeprejected shaonly chownall nocopycheck dropold dumpchown earlydrop newreject serveempty nomarker copymark silentrecord noundo noreset resetany nonewguard noprecheck noinitcheck; do
    mkdir -p "$OUT/$b"; (cd "$FIX" && tar --exclude=.git -cf - .) | tar -xf - -C "$OUT/$b"
done

edit() {  # file old new
    python3 -I -c '
import sys
path, old, new = sys.argv[1:4]
s = open(path).read()
if s.count(old) != 1:
    sys.exit("break edit does not match exactly once in %s: %r" % (path, old))
open(path, "w").write(s.replace(old, new))' "$1" "$2" "$3"
}

edit "$OUT/nodump/docker-compose.yml" '    entrypoint: db-dump.sh' '    entrypoint: ["sleep", "infinity"]'
edit "$OUT/noguard/db/db-dump.sh" '    if restore_pending; then' '    if false; then'
edit "$OUT/noguard/db/db-dump.sh" '    if [ "$(dump_stat)" != "$before" ]; then' '    if false; then'
edit "$OUT/noload/db/db-entrypoint.sh" '    gosu postgres load-dump.sh' '    :'
edit "$OUT/keeprejected/db/load-dump.sh" '    if [ "$rc" = "$REJECTED" ] && set_aside_rejected; then' '    if false; then'
edit "$OUT/shaonly/db/dump-common.sh" '    grep -Fxq "$record" "$OWN_DUMPS" && return 0' '    grep -q "^${record%%|*}|" "$OWN_DUMPS" && return 0'
edit "$OUT/chownall/db/dump-common.sh" '    find "$DUMP_ROOT" \( ! -user postgres -o ! -group postgres \) -exec chown -h postgres:postgres {} +' '    chown -R postgres:postgres "$DUMP_ROOT"'
edit "$OUT/nocopycheck/db/dump-common.sh" '    [ -f "$VOLUME_RECORD" ] || return 1' '    return 1'
edit "$OUT/dropold/db/load-dump.sh" '        KEPT=1' '        psql -U postgres -d postgres -q -c "DROP DATABASE $KEPT_DB"; KEPT=1'
edit "$OUT/dumpchown/db/db-dump.sh" '    exec gosu postgres "$0" "$@"' '    until pg_isready -q -h "$DUMP_ROOT/run" -U postgres; do sleep 1; done
    chown -R postgres:postgres "$DUMP_ROOT"
    exec gosu postgres "$0" "$@"'
edit "$OUT/earlydrop/db/load-dump.sh" '    if ! pg_restore --exit-on-error' '    psql -U postgres -d postgres -q -c "DROP DATABASE IF EXISTS $KEPT_DB"
    if ! pg_restore --exit-on-error'
edit "$OUT/newreject/db/load-dump.sh" '    if [ "$NEW_DATA_DIR" = 1 ]; then
        echo "[ERROR' '    if false; then
        echo "[ERROR'
edit "$OUT/serveempty/db/db-entrypoint.sh" '    gosu postgres load-dump.sh || exit 1' '    gosu postgres load-dump.sh'
edit "$OUT/nomarker/db/load-dump.sh" '    elif data_dir_made_for_load; then' '    elif false; then'
edit "$OUT/copymark/db/load-dump.sh" '    [ -f "$NEW_DATA_DIR_MARK" ]
}' '    [ -f "$NEW_DATA_DIR_MARK" ] && [ "$(stat -c %i%z "$NEW_DATA_DIR_MARK")" = "$(cat "$STATE_DIR/mark-record" 2>/dev/null)" ]
}'
edit "$OUT/copymark/db/load-dump.sh" '    : > "$NEW_DATA_DIR_MARK" && sync' '    : > "$NEW_DATA_DIR_MARK" && stat -c %i%z "$NEW_DATA_DIR_MARK" > "$STATE_DIR/mark-record" && sync'
edit "$OUT/silentrecord/db/load-dump.sh" '    if ! record_own_dump; then' '    if ! record_own_dump && false; then'
edit "$OUT/noundo/db/load-dump.sh" '        if [ "$NEW_DATA_DIR" = 0 ] && ! undo_load; then' '        if false; then'
edit "$OUT/noreset/db/load-dump.sh" '            reset_new_data_dir' '            :'
for b in resetany nonewguard noprecheck; do
    edit "$OUT/$b/db/load-dump.sh" '        if ! data_dir_empty; then' '        if false; then'
done
for b in resetany nonewguard noinitcheck; do
    edit "$OUT/$b/db/load-dump.sh" '        if [ ! -s "$PGDATA/PG_VERSION" ]; then' '        if false; then'
done
echo "breaks made in $OUT: nodump noguard noload keeprejected shaonly chownall nocopycheck dropold dumpchown earlydrop newreject serveempty nomarker copymark silentrecord noundo noreset resetany nonewguard noprecheck noinitcheck"
