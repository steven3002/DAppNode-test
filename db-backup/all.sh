#!/usr/bin/env bash
# The whole #46 check: the base fails under load, the fix passes every scenario, and each break is caught.
#
#   all.sh <base-package-dir> <fix-package-dir> <run-tag>
#
# make-breaks.sh makes copies of the fix with one part disabled: nodump/ (db-dump never dumps), noguard/ (db-dump
# replaces a restored dump), noload/ (db does not load a restored dump), keeprejected/ (a refused dump stays in the
# backup folder), shaonly/ (own dump known by content only), chownall/ (db's start sets the own dump's ctime),
# nocopycheck/ (a copied dump volume taken for a restore), dropold/ (the database from before a load dropped),
# dumpchown/ (db-dump changes owners after db recorded a dump), earlydrop/ (the kept database dropped before the next
# load), newreject/ (a failed load into a new data directory set aside), serveempty/ (db serves after such a failure),
# nomarker/ (a later start forgets the data directory is new), copymark/ (a file-by-file copy loses that), silentrecord/ (a
# load whose record cannot be written is served), noundo/ (the databases are not put back after that failure), noreset/
# (a data directory whose mark cannot be written after initdb is not emptied), resetany/ (one initdb did not make is),
# nonewguard/ (a data directory that lost PG_VERSION is taken for new), noprecheck/ (the same, with only the check
# before initdb skipped), noinitcheck/ (a folder where initdb failed is marked and set up).
# Exit 0 only if every expectation holds; 100 if the breaks cannot be made.

HERE=$(cd "$(dirname "$0")" && pwd)
BASE=$1; FIX=$2; TAG=$3
. "$HERE/lib.sh"
BREAKS=$CACHE/breaks-$TAG
bash "$HERE/make-breaks.sh" "$FIX" "$BREAKS" || exit 100
RESULTS=()
bad=0

run() {  # name expectation(fail|pass) env... -- package label scenarios...
    local name=$1 want=$2; shift 2
    local envs=(); while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
    env "${envs[@]}" bash "$HERE/run.sh" "$@"
    local rc=$? got=pass; [ "$rc" -ne 0 ] && got=fail
    local verdict=OK; [ "$got" != "$want" ] && { verdict=UNEXPECTED; bad=$((bad + 1)); }
    RESULTS+=("$verdict  $name: expected $want, got $got ($rc failed checks)")
}

run "base, heavy load (L)" fail P46_COPIES=5 -- "$BASE" "${TAG}base" L
run "base, light load control (C)" pass P46_COPIES=5 -- "$BASE" "${TAG}basec" C
run "fix, all scenarios (L M R N X S V F G W I D)" pass P46_COPIES=5 P46_LEGACY_PKG="$BASE" -- "$FIX" "${TAG}fix" L M R N X S V F G W I D
run "break: dump service disabled (L)" fail P46_COPIES=1 -- "$BREAKS/nodump" "${TAG}bnodump" L
run "break: dump truncated in the archive (L)" fail P46_COPIES=1 P46_CORRUPT=1 -- "$FIX" "${TAG}bcorrupt" L
run "break: dump service replaces a restored dump (R)" fail -- "$BREAKS/noguard" "${TAG}bnoguard" R
run "break: db does not load a restored dump (L)" fail P46_COPIES=1 -- "$BREAKS/noload" "${TAG}bnoload" L
run "break: a refused dump stays in the backup folder (X)" fail -- "$BREAKS/keeprejected" "${TAG}bkeeprej" X
run "break: own dump known by its content only (S)" fail -- "$BREAKS/shaonly" "${TAG}bshaonly" S
run "break: db's start changes the owner of every dump file (S)" fail -- "$BREAKS/chownall" "${TAG}bchownall" S
run "break: a copy of the dump volume taken for a restore (V)" fail -- "$BREAKS/nocopycheck" "${TAG}bnocopy" V
run "break: the database from before a load is dropped (S)" fail -- "$BREAKS/dropold" "${TAG}bdropold" S
run "break: db-dump changes the owner of every dump file after db's start (S)" fail -- "$BREAKS/dumpchown" "${TAG}bdumpchown" S
run "break: the kept database is dropped before the next load (S)" fail -- "$BREAKS/earlydrop" "${TAG}bearlydrop" S
# These three fail F before its copies; the copies would only add time-outs.
run "break: a failed load into a new data directory is set aside (F)" fail P46_F_COPY_TOOLS= -- "$BREAKS/newreject" "${TAG}bnewrej" F
run "break: db serves after a failed load into a new data directory (F)" fail P46_F_COPY_TOOLS= -- "$BREAKS/serveempty" "${TAG}bserve" F
run "break: a later start forgets that the data directory is new (F)" fail P46_F_COPY_TOOLS= -- "$BREAKS/nomarker" "${TAG}bnomark" F
run "break: a file-by-file copy loses the mark of a new data directory (F)" fail -- "$BREAKS/copymark" "${TAG}bcopymark" F
run "break: a load whose record cannot be written is served (W)" fail -- "$BREAKS/silentrecord" "${TAG}bsilentrec" W
run "break: the databases are not put back when the record cannot be written (W)" fail -- "$BREAKS/noundo" "${TAG}bnoundo" W
run "break: a data directory whose mark cannot be written after initdb is not emptied (I)" fail -- "$BREAKS/noreset" "${TAG}bnoreset" I
run "break: a data directory that initdb did not make is emptied when its mark cannot be written (I)" fail -- "$BREAKS/resetany" "${TAG}bresetany" I
run "break: a data directory that lost PG_VERSION is taken for new (D)" fail -- "$BREAKS/nonewguard" "${TAG}bnonewguard" D
run "break: the same, with only the check before initdb skipped (D)" fail -- "$BREAKS/noprecheck" "${TAG}bnoprecheck" D
run "break: a folder where initdb failed is marked and set up (D)" fail -- "$BREAKS/noinitcheck" "${TAG}bnoinitcheck" D

echo; echo "== summary"
printf '%s\n' "${RESULTS[@]}"
echo "unexpected results: $bad"
exit "$bad"
