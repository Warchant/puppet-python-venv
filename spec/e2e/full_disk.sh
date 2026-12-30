#!/usr/bin/env bash
# End-to-end test of python_venv on a disk that becomes full: real puppet, python and pip on a
# small filesystem. For each amount of free space, one run meets the full disk, and the next
# run has space again (needs network for pip from PyPI).
#
#   docker run --rm --tmpfs /small:size=400m,exec -v "$PWD:/app" -w /app \
#     <image with puppet + python3-venv> spec/e2e/full_disk.sh [<first MB> <step MB> <last MB>]
set -euo pipefail

SMALL="${SMALL:-/small}"
MODULE_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
VENV="$SMALL/app/venv"
WHLS="$SMALL/whls"
REQ="$WORK/requirements.txt"
LOG="$WORK/puppet.log"
export PIP_CACHE_DIR="$SMALL/cache"
PASS=0
FAIL=0
SERVER=''
trap '[ -z "$SERVER" ] || kill "$SERVER"; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/modules" "$WORK/www/simple/pip" "$WORK/www/simple/big"
ln -s "$MODULE_DIR" "$WORK/modules/puppetvenv"

# --- an index with pip and two versions of a package of 4 MB -----------------------
python3 -m venv "$WORK/tools"
"$WORK/tools/bin/pip" --quiet download --no-cache-dir --no-deps --dest "$WORK/www/simple/pip" pip
python3 - "$WORK/www/simple" <<'PYTHON'
import hashlib, os, sys, zipfile
root = sys.argv[1]
for version in '1', '2':
    info = 'big-%s.dist-info/' % version
    with zipfile.ZipFile(os.path.join(root, 'big', 'big-%s-py3-none-any.whl' % version), 'w') as z:
        z.writestr('big/__init__.py', 'VERSION = %s\n' % version)
        for n in range(8):
            z.writestr('big/data%d.bin' % n, os.urandom(1 << 19))
        z.writestr(info + 'METADATA', 'Metadata-Version: 2.1\nName: big\nVersion: %s\n' % version)
        z.writestr(info + 'WHEEL', 'Wheel-Version: 1.0\nGenerator: x\nRoot-Is-Purelib: true\nTag: py3-none-any\n')
        z.writestr(info + 'RECORD', ''.join('%s,,\n' % n for n in z.namelist() + [info + 'RECORD']))
for name in 'pip', 'big':
    folder = os.path.join(root, name)
    links = ['<a href="%s#sha256=%s">%s</a>' % (f, hashlib.sha256(open(os.path.join(folder, f), 'rb').read()).hexdigest(), f)
             for f in sorted(os.listdir(folder))]
    with open(os.path.join(folder, 'index.html'), 'w') as page:
        page.write('\n'.join(links))
PYTHON
(cd "$WORK/www" && exec python3 -u -c '
import functools, http.server
handler = type("Quiet", (http.server.SimpleHTTPRequestHandler,), {"log_message": lambda *a: None})
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
print(server.server_address[1])
server.serve_forever()') > "$WORK/port" &
SERVER=$!
for _ in $(seq 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
INDEX="http://127.0.0.1:$(cat "$WORK/port")/simple"

apply() { # prints the detailed exit code
  local rc=0
  puppet apply --detailed-exitcodes --modulepath "$WORK/modules" -e "
    python_venv { '$VENV':
      ensure             => present,
      requirements_files => ['$REQ'],
      wheel_dir          => '$WHLS',
      pip_args           => ['--index-url', '$INDEX'],
    }" >"$LOG" 2>&1 || rc=$?
  echo "$rc"
}

check() { # check <description> <actual> <expected>
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "ok   - $1"
  else
    FAIL=$((FAIL + 1)); echo "FAIL - $1 (got '$2', expected '$3')"; sed 's/^/       /' "$LOG" | cut -c1-600
  fi
}

big() { "$VENV/bin/python" -I -c 'import big; print(big.VERSION)' 2>/dev/null || echo none; }
free_kb() { df --output=avail -k "$SMALL" | tail -1 | tr -d ' '; }
wheels_kb() { { du -ck "$WHLS"/*.whl 2>/dev/null || true; } | tail -1 | cut -f1; }
unfinished() { # the number of files and builds that a failed run left
  { { ls "$SMALL/app/.venv.builds" | grep -vxF "$(basename "$(readlink "$VENV")")"; ls "$WHLS/.incoming"; } 2>/dev/null || true; } | wc -l
}

# walk <description> <version before> [<tar with the files before>] : one run with little space,
# then one with space
walk() {
  local name="$1" before="$2" files="${3:-}" mb free rc now
  for mb in $(seq "$FIRST" "$STEP" "$LAST"); do
    rm -rf "${SMALL:?}"/*
    mkdir -p "$SMALL/app"
    if [ -n "$files" ]; then tar -C "$SMALL" -xf "$files"; fi
    echo 'big==2' > "$REQ"
    fallocate -l "$(($(free_kb) - mb * 1024))K" "$SMALL/ballast"
    free=$(($(free_kb) + $(wheels_kb)))
    rc="$(apply)"
    if [ "$rc" = 2 ]; then
      check "$name, $mb MB free: is installed" "$(big)" 2
      ENOUGH=$((ENOUGH + 1))
    else
      FULL=$((FULL + 1))
      check "$name, $mb MB free: fails" "$rc" 4
      check '  ... the log gives the reason' "$(grep -q 'No space left\|not enough disk space' "$LOG" && echo yes || echo no)" yes
      check '  ... the log has no error of the index' "$(grep -c 'urlopen error' "$LOG")" 0
      check '  ... the old venv works' "$(big)" "$before"
      check '  ... no unfinished file or build is left' "$(unfinished)" 0
      now=$(($(free_kb) + $(wheels_kb)))
      check '  ... the space is given back' "$([ "$now" -ge $((free - 1024)) ] && echo yes || echo "no: $free kB before, $now kB after")" yes
      rm "$SMALL/ballast"
      check '  ... with space again, the next run installs' "$(apply) $(big)" '2 2'
    fi
    check '  ... and the next run changes nothing' "$(apply)" 0
  done
}

FIRST="${1:-0}" STEP="${2:-2}" LAST="${3:-44}" FULL=0 ENOUGH=0
walk 'first install' none
rm -rf "${SMALL:?}"/*
mkdir -p "$SMALL/app"
echo 'big==1' > "$REQ"
check 'the venv for the upgrades' "$(apply) $(big)" '2 1'
tar -C "$SMALL" -cf "$WORK/base.tar" .
walk 'upgrade' 1 "$WORK/base.tar"

# With all files in wheel_dir, a full disk must not send the run to the index
rm -rf "${SMALL:?}"/*
mkdir -p "$SMALL/app"
tar -C "$SMALL" -xf "$WORK/base.tar"
echo 'big==2' > "$REQ"
check 'wheel_dir gets all files' "$(apply) $(big)" '2 2'
tar -C "$SMALL" -cf "$WORK/whls.tar" whls
INDEX='http://127.0.0.1:9/simple' # nothing answers there
walk 'first install without the index' none "$WORK/whls.tar"

echo
echo "$FULL runs met a full disk, $ENOUGH runs had enough space"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] && [ "$FULL" -gt 0 ] && [ "$ENOUGH" -gt 0 ]
