#!/usr/bin/env bash
# End-to-end test of python_venv with wheel_dir: real puppet, python and pip
# (needs network for PyPI).
#
#   docker run --rm -v "$PWD:/app" -w /app <image with puppet + python3-venv> spec/e2e/wheel_dir.sh
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
VENV="$WORK/venv"
WHLS="$WORK/whls"
REQ="$WORK/requirements.txt"
LOG="$WORK/puppet.log"
mkdir -p "$WORK/modules"
ln -s "$MODULE_DIR" "$WORK/modules/puppetvenv"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
# An index that refuses connections: a run that passes with it used no network
NO_NETWORK="pip_args => ['--index-url', 'http://127.0.0.1:9/simple', '--retries', '0', '--timeout', '2'],"

MODE='atomic => false,'

# apply [extra attributes]; prints the detailed exit code
apply() {
  local rc=0
  puppet apply --detailed-exitcodes --modulepath "$WORK/modules" -e "
    python_venv { '$VENV':
      ensure             => present,
      requirements_files => ['$REQ'],
      requirements       => ['wheel==0.43.0'],
      wheel_dir          => '$WHLS',
      $MODE
      ${1:-}
    }" >"$LOG" 2>&1 || rc=$?
  echo "$rc"
}

check() { # check <description> <actual> <expected>
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "ok   - $1"
  else
    FAIL=$((FAIL + 1)); echo "FAIL - $1 (got '$2', expected '$3')"; sed 's/^/       /' "$LOG"
  fi
}

log_has() { grep -q -- "$1" "$LOG" && echo yes || echo no; }
six_version() { "$VENV/bin/python" -I -c 'import six; print(six.__version__)' 2>/dev/null || echo none; }
stored() { (cd "$WHLS" && ls *.whl 2>/dev/null | grep -v '^pip-' | sort | tr '\n' ' '); } # without pip itself
parts() { ls -A "$WHLS/.incoming" 2>/dev/null | wc -l; }

# --- first install fills the directory ------------------------------------------
echo 'six==1.16.0' > "$REQ"
check 'fresh install changes' "$(apply)" 2
check '  ... and stored the files' "$(stored)" 'six-1.16.0-py2.py3-none-any.whl wheel-0.43.0-py3-none-any.whl '
check '  ... and says so' "$(log_has 'downloaded 2 files')" yes
check '  ... and left no part file' "$(parts)" 0
check '  ... and the venv has a pip that resolves without whole downloads' "$("$VENV/bin/python" -c 'import pip; print(tuple(map(int, pip.__version__.split(".")[:2])) >= (25, 3))')" True
check '  ... and installed from it' "$(six_version)" 1.16.0
check '  ... next run is a no-op' "$(apply)" 0

# --- with all files present, a rebuild uses no network ---------------------------
rm "$VENV/.requirements_state"
check 'rebuild without network changes' "$(apply "$NO_NETWORK")" 2
check '  ... and downloaded nothing' "$(log_has 'downloaded')" no
check '  ... and installed' "$(six_version)" 1.16.0

# --- a missing file is the only one that is downloaded ---------------------------
echo 'six==1.17.0' > "$REQ"
check 'changed requirement without network fails' "$(apply "$NO_NETWORK")" 4
check '  ... and stored nothing new' "$(stored)" 'six-1.16.0-py2.py3-none-any.whl wheel-0.43.0-py3-none-any.whl '
check 'changed requirement with network changes' "$(apply)" 2
check '  ... and downloaded one file' "$(log_has 'downloaded 1 files.*six-1.17.0')" yes
check '  ... and kept the old files' "$(stored)" 'six-1.16.0-py2.py3-none-any.whl six-1.17.0-py2.py3-none-any.whl wheel-0.43.0-py3-none-any.whl '
check '  ... and installed' "$(six_version)" 1.17.0
check '  ... next run is a no-op' "$(apply)" 0

# --- a damaged file in the directory is replaced ---------------------------------
truncate -s 1000 "$WHLS/six-1.17.0-py2.py3-none-any.whl"
rm "$VENV/.requirements_state"
RC1="$(apply)"; cp "$LOG" "$WORK/first.log"
RC2="$([ "$RC1" = 2 ] && echo 2 || apply)"
check 'damaged file: the venv is rebuilt in at most two runs' "$RC2" 2
check '  ... the file is complete again' "$(python3 -c "import zipfile,sys; print(zipfile.ZipFile(sys.argv[1]).testzip())" "$WHLS/six-1.17.0-py2.py3-none-any.whl" 2>&1)" None
check '  ... and installed' "$(six_version)" 1.17.0
echo "       (first run after the damage: exit code $RC1)"

# --- together with atomic and incremental, which are the defaults ------------------
MODE=''
rm -rf "$VENV"
check 'atomic + incremental: fresh install without network' "$(apply "$NO_NETWORK")" 2
printf 'six==1.17.0\nidna==3.7\n' > "$REQ"
check '  ... added requirement is downloaded and installed in a copy' "$(apply)" 2
check '  ... one file was downloaded' "$(log_has 'downloaded 1 files.*idna-3.7')" yes
check '  ... in a copy' "$(log_has 'upgrading a copy')" yes
check '  ... next run is a no-op' "$(apply 'verify => hash,')" 0

# --- a package that has only a source archive ------------------------------------
# Made here, so the test does not depend on a package on PyPI. pip takes `setuptools`
# for the build from PyPI.
rm -rf "$VENV" "$WORK/.venv.builds"
mkdir -p "$WORK/src/srconly" "$WORK/private"
echo 'VALUE = 1' > "$WORK/src/srconly/__init__.py"
cat > "$WORK/src/setup.py" <<EOF
import os
from setuptools import setup
from setuptools.command.build_py import build_py


class Build(build_py):
    def run(self):
        super().run()
        if os.path.exists('$WORK/lose'):  # the disk loses the content of a file
            open(os.path.join(self.build_lib, 'srconly', '__init__.py'), 'w').close()


setup(name='srconly', version='1.0', packages=['srconly'], cmdclass={'build_py': Build})
EOF
printf 'Metadata-Version: 1.0\nName: srconly\nVersion: 1.0\n' > "$WORK/src/PKG-INFO"
tar -C "$WORK" --transform 's,^src,srconly-1.0,' -czf "$WORK/private/srconly-1.0.tar.gz" src
echo 'srconly==1.0' > "$REQ"
check 'source archive: install changes' "$(apply "pip_args => ['--find-links', '$WORK/private'],")" 2
check '  ... a wheel was built in .built/ of the directory' "$(ls "$WHLS/.built" | grep -c '^srconly-1.0-py3-none-any.whl$')" 1
check '  ... no build directory is left' "$(parts)" 0
rm "$VENV/.requirements_state"
check '  ... a rebuild needs no network and no build' "$(apply "$NO_NETWORK")" 2
check '  ... next run is a no-op' "$(apply)" 0

# --- pip never installs its own build of a source archive: nothing would check it ----
# As after a run that stopped before the build: there is the archive, and no wheel.
srconly_value() { "$VENV/bin/python" -I -c 'import srconly; print(srconly.VALUE)' 2>/dev/null || echo none; }
"$VENV/bin/pip" download --quiet --no-deps --dest "$WORK/tools" setuptools
no_wheel() { # also not in the cache of pip
  rm -rf "${WHLS:?}/.built" "${VENV:?}/.requirements_state"
  "$VENV/bin/pip" cache remove srconly >/dev/null 2>&1 || true
}

no_wheel
touch "$WORK/lose"
cp "$WORK"/tools/setuptools-*.whl "$WHLS/"
check 'no wheel, and the build loses a file: the run fails' "$(apply "$NO_NETWORK")" 4
check '  ... with the reason' "$(log_has 'is empty in the wheel, but not in the source archive')" yes
rm "$WORK/lose"
check '  ... the next run needs no network' "$(apply "$NO_NETWORK")" 2
check '  ... and installs the complete package' "$(srconly_value)" 1
check '  ... from a new wheel in .built/' "$(ls "$WHLS/.built" | grep -c '^srconly-1.0-py3-none-any.whl$')" 1
check '  ... next run is a no-op' "$(apply)" 0

# A run was killed after pip put a damaged wheel in its cache, and before the check of the wheel
no_wheel
touch "$WORK/lose"
"$VENV/bin/pip" wheel --quiet --no-deps --wheel-dir "$WORK/dropped" "$WHLS/srconly-1.0.tar.gz"
rm "$WORK/lose"
RC1="$(apply "$NO_NETWORK")"
RC2="$RC1"; [ "$RC1" = 2 ] || RC2="$(apply "$NO_NETWORK")"
check 'a damaged wheel in the cache of pip: correct in at most two runs' "$RC2" 2
check '  ... the package is complete' "$(srconly_value)" 1
check '  ... next run is a no-op' "$(apply)" 0
rm "$WHLS"/setuptools-*.whl

# --- an index that needs a login --------------------------------------------------
# pip removes the login from the URLs in its report, so the download step must find it
rm -rf "$VENV" "$WHLS"
mkdir -p "$WORK/www/srconly" && mv "$WORK/private/srconly-1.0.tar.gz" "$WORK/www/srconly/"
cat > "$WORK/server.py" <<'PYTHON'
import base64, http.server, sys
want = 'Basic ' + base64.b64encode(b'user:p@ss').decode()
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        if self.headers.get('Authorization') == want:
            return super().do_GET()
        self.send_response(401)
        self.send_header('WWW-Authenticate', 'Basic realm="x"')
        self.end_headers()
    do_HEAD = do_GET
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), lambda *a: Handler(*a, directory=sys.argv[1]))
print(server.server_address[1], flush=True)
server.serve_forever()
PYTHON
python3 "$WORK/server.py" "$WORK/www" > "$WORK/port" &
SERVER=$!
trap 'kill "$SERVER"; rm -rf "$WORK"' EXIT
for _ in $(seq 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT="$(cat "$WORK/port")"
check 'index without the login fails' "$(apply "pip_args => ['--extra-index-url', 'http://127.0.0.1:$PORT/', '--no-input'],")" 4
printf '[global]\nextra-index-url = http://user:p%%40ss@127.0.0.1:%s/\n' "$PORT" > "$WORK/pip.conf"
export PIP_CONFIG_FILE="$WORK/pip.conf"
check 'index with the login in the pip configuration changes' "$(apply)" 2
check '  ... and stored the file' "$(ls "$WHLS" | grep -c '^srconly-1.0.tar.gz$')" 1
unset PIP_CONFIG_FILE
check '  ... next run is a no-op' "$(apply)" 0

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
