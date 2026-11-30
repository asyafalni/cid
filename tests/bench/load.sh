#!/bin/sh
# One server under many people at once (docs/roadmap.md, "stable and fast
# first", step 3): clones, pulls and pushes from many folders and dashboard
# pages from many browsers, all at the same time, against one server. It
# passes when every command and request succeeded, every clone holds what
# was pushed, the server is still up, and its memory stayed under the
# 512 MB budget (CLAUDE.md, performance budgets).
#
# A database of its own (cid_load, beside the test database, which it
# leaves alone) and a port of its own. Needs docker-compose.test.yml up and
# a build: the one that ships is ReleaseSafe. From the repository root:
#   sh tests/bench/load.sh                 # 24 readers, 4 writers, 16 browsers
#   READERS=48 WRITERS=8 sh tests/bench/load.sh
set -eu
CID=${CID:-$(pwd)/zig-out/bin/cid}
PORT=${PORT:-7196}
READERS=${READERS:-24}
WRITERS=${WRITERS:-4}
BROWSERS=${BROWSERS:-16}
PAGES=${PAGES:-400}
TOKEN=load-token
export CID_DB='host=127.0.0.1 port=5433 user=cid password=cid-test dbname=cid_load'
export CID_S3_ENDPOINT=http://127.0.0.1:8333 CID_S3_ACCESS_KEY=cid-test-key CID_S3_SECRET_KEY=cid-test-secret
export CID_TOKEN=$TOKEN CID_SERVER=http://127.0.0.1:$PORT CID_AUTHOR=user:load
WORK=$(mktemp -d)
export CID_BROWSE_DIR=$WORK/browse CID_WORK_DIR=$WORK/work XDG_CACHE_HOME=$WORK/cache
mkdir -p "$WORK/work" "$WORK/logs"
compose() { docker compose -f docker-compose.test.yml "$@"; }
api() { curl -sf -H "Authorization: Bearer $TOKEN" "$@"; }
say() { printf '%s\n' "$*"; }

compose exec -T timescaledb psql -q -U cid -d cid_test -c "DROP DATABASE IF EXISTS cid_load" >/dev/null
compose exec -T timescaledb psql -q -U cid -d cid_test -c "CREATE DATABASE cid_load" >/dev/null
"$CID" admin setup >/dev/null 2>&1 || true
"$CID" admin migrate >/dev/null

"$CID" admin serve --port "$PORT" >"$WORK/serve.log" 2>&1 &
SERVE=$!
SAMPLER=
# KEEP=1 leaves the work folder (the server's log, the memory samples, every
# command's output) and says where.
trap 'kill $SERVE $SAMPLER 2>/dev/null; if [ -n "${KEEP:-}" ]; then echo "kept: $WORK"; else rm -rf "$WORK"; fi' EXIT
for _ in $(seq 100); do curl -sf "$CID_SERVER/v0/ping" >/dev/null && break; sleep 0.1; done

# The server's memory, sampled twice a second for as long as it runs.
( while kill -0 $SERVE 2>/dev/null; do awk '/VmRSS/ {print $2}' /proc/$SERVE/status 2>/dev/null; sleep 0.5; done ) >"$WORK/rss.txt" &
( while kill -0 $SERVE 2>/dev/null; do printf '%s %s\n' "$(date +%H:%M:%S.%N | cut -c1-12)" "$(awk '/VmRSS/ {print int($2/1024)}' /proc/$SERVE/status 2>/dev/null)"; sleep 0.5; done ) >"$WORK/rss-times.txt" &
SAMPLER=$!

# The dataset everyone reads: 400 small files and 8 of 2 MB, in folders,
# released twice.
src=$WORK/source
mkdir -p "$src/text" "$src/blobs" "$src/tables"
i=0
while [ $i -lt 400 ]; do printf 'line %s of the corpus\n' "$i" > "$src/text/$i.txt"; i=$((i + 1)); done
i=0
while [ $i -lt 8 ]; do head -c 2000000 /dev/urandom > "$src/blobs/$i.bin"; i=$((i + 1)); done
printf 'id,value\n1,a\n2,b\n' > "$src/tables/t.csv"
(cd "$src" && "$CID" init "cid@127.0.0.1:load/datasets/shared" --git g@h:load.git >/dev/null &&
  "$CID" add . >/dev/null && "$CID" commit -m "first" >/dev/null && "$CID" push >/dev/null && "$CID" tag v1 >/dev/null &&
  printf '3,c\n' >> tables/t.csv && echo more > text/new.txt &&
  "$CID" add . >/dev/null && "$CID" commit -m "second" >/dev/null && "$CID" push >/dev/null && "$CID" tag v2 >/dev/null)
say "seeded: 410 files, two releases"
head_commit=$(api "$CID_SERVER/v0/datasets/load/datasets/shared/-/overview" | sed -n 's/.*"pinned_commit":"\([^"]*\)".*/\1/p')
v1_commit=$(api "$CID_SERVER/v0/datasets/load/datasets/shared/-/overview?release=v1" | sed -n 's/.*"pinned_commit":"\([^"]*\)".*/\1/p')

fails=0
# The seeding's own peak (a push, two releases, their background preparation)
# is told apart from the load's.
seeded_at=$(wc -l <"$WORK/rss.txt")
start=$(date +%s)

# Readers: each clones into a folder of its own; half with a cache of their
# own, so their files truly download.
i=0
while [ $i -lt "$READERS" ]; do
  (
    mkdir -p "$WORK/r$i" && cd "$WORK/r$i"
    if [ $((i % 2)) -eq 0 ]; then export XDG_CACHE_HOME="$WORK/cache-$i"; fi
    "$CID" clone "cid@127.0.0.1:load/datasets/shared" >"$WORK/logs/clone-$i.log" 2>&1 || echo "clone $i failed" >>"$WORK/failures"
  ) &
  i=$((i + 1))
done

# Writers: each pushes three commits of 50 files to a dataset of its own.
i=0
while [ $i -lt "$WRITERS" ]; do
  (
    w=$WORK/w$i && mkdir -p "$w" && cd "$w"
    "$CID" init "cid@127.0.0.1:load/datasets/writer-$i" --git "g@h:w$i.git" >"$WORK/logs/init-$i.log" 2>&1 || { echo "init $i failed" >>"$WORK/failures"; exit; }
    for round in 1 2 3; do
      mkdir -p "r$round"
      j=0; while [ $j -lt 50 ]; do head -c 4000 /dev/urandom > "r$round/$j.bin"; j=$((j + 1)); done
      { "$CID" add . && "$CID" commit -m "round $round" && "$CID" push; } >>"$WORK/logs/push-$i.log" 2>&1 || echo "push $i round $round failed" >>"$WORK/failures"
    done
  ) &
  i=$((i + 1))
done

# Browsers: the dashboard's requests, many at once.
base="$CID_SERVER/v0/datasets"
d=load/datasets/shared
: >"$WORK/pages"
n=0
while [ $n -lt "$PAGES" ]; do
  case $((n % 8)) in
    0) echo "$base?mosaic=0&words=0" ;;
    1) echo "$base?words=only" ;;
    2) echo "$base/$d/-/overview" ;;
    3) echo "$base/$d/-/browse?commit=$head_commit&limit=60" ;;
    4) echo "$base/$d/-/browse/dir?commit=$head_commit&prefix=text/" ;;
    5) echo "$base/$d/-/browse/compare?a=$v1_commit&b=$head_commit" ;;
    6) echo "$base/$d/-/health?commit=$head_commit" ;;
    7) echo "$base/$d/-/overview?release=v1" ;;
  esac >>"$WORK/pages"
  n=$((n + 1))
done
xargs -P "$BROWSERS" -I{} sh -c 'code=$(curl -s -o /dev/null -w "%{http_code}" --compressed -H "Authorization: Bearer '"$TOKEN"'" "{}"); [ "$code" = 200 ] || echo "page {} answered $code"' \
  <"$WORK/pages" >>"$WORK/failures" 2>&1 &
BROWSING=$!

wait $BROWSING 2>/dev/null || true
# The others are this shell's other children: wait for all of them.
for job in $(jobs -p); do [ "$job" = "$SAMPLER" ] || [ "$job" = "$SERVE" ] || wait "$job" 2>/dev/null || true; done
mid=$(date +%s)

# Then every reader pulls the second release's change and is checked.
i=0
while [ $i -lt "$READERS" ]; do
  (
    cd "$WORK/r$i/shared" 2>/dev/null || { echo "reader $i has no folder" >>"$WORK/failures"; exit; }
    "$CID" pull >"$WORK/logs/pull-$i.log" 2>&1 || echo "pull $i failed" >>"$WORK/failures"
    [ "$(find . -path ./.cid -prune -o -type f -print | grep -v '^./.cidignore$' | wc -l | tr -d ' ')" = 410 ] ||
      echo "reader $i holds $(find . -path ./.cid -prune -o -type f -print | wc -l) files, not 410" >>"$WORK/failures"
    "$CID" status 2>/dev/null | grep -q 'working folder clean' || echo "reader $i is not clean" >>"$WORK/failures"
  ) &
  i=$((i + 1))
done
for job in $(jobs -p); do [ "$job" = "$SAMPLER" ] || [ "$job" = "$SERVE" ] || wait "$job" 2>/dev/null || true; done
end=$(date +%s)

# HOLD=n waits n seconds more, the server's background work counted in.
[ -z "${HOLD:-}" ] || sleep "$HOLD"
alive=yes
curl -sf "$CID_SERVER/v0/ping" >/dev/null || alive=no
seed_peak=$(head -n "$seeded_at" "$WORK/rss.txt" | sort -n | tail -1)
peak=$(tail -n +"$((seeded_at + 1))" "$WORK/rss.txt" | sort -n | tail -1)
first=$(head -1 "$WORK/rss.txt")
last=$(tail -1 "$WORK/rss.txt")
[ -f "$WORK/failures" ] && fails=$(grep -c . "$WORK/failures" || true)

say "readers: $READERS clones then pulls; writers: ${WRITERS} pushing 3 x 50 files; browsers: $BROWSERS at once, $PAGES pages"
say "time: $((mid - start)) s together, then $((end - mid)) s for the pulls"
say "server memory: $((first / 1024)) MB at start, $((seed_peak / 1024)) MB at most while seeding, peak $((peak / 1024)) MB under load, $((last / 1024)) MB at the end"
say "server up at the end: $alive"
say "failures: $fails"
[ "$fails" -eq 0 ] || head -20 "$WORK/failures"
[ "$fails" -eq 0 ] && [ "$alive" = yes ] && [ "$peak" -lt $((512 * 1024)) ]
