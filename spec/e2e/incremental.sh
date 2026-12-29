#!/usr/bin/env bash
# End-to-end test of python_venv with incremental => true: real puppet, python and pip
# (needs network for PyPI).
#
#   docker run --rm -v "$PWD:/app" -w /app <image with puppet + python3-venv> spec/e2e/incremental.sh
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
VENV="$WORK/venv"
BUILDS="$WORK/.venv.builds"
REQ="$WORK/requirements.txt"
LOG="$WORK/puppet.log"
mkdir -p "$WORK/modules"
ln -s "$MODULE_DIR" "$WORK/modules/puppetvenv"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

# apply [extra attributes]; prints the detailed exit code.
# `wheel` has a console script (bin/wheel), so it shows if a copied venv works at its new path.
apply() {
  local rc=0
  puppet apply --detailed-exitcodes --modulepath "$WORK/modules" -e "
    python_venv { '$VENV':
      ensure             => present,
      requirements_files => ['$REQ'],
      requirements       => ['wheel==0.43.0'],
      atomic             => true,
      incremental        => true,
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
wheel_script() { "$VENV/bin/wheel" version 2>/dev/null || echo broken; }
builds() { ls -A "$BUILDS" 2>/dev/null | wc -l; }
active() { basename "$(readlink "$VENV")"; }
# Paths of other builds in the scripts of the active build (must be none)
foreign_paths() { grep -rlI "$BUILDS/" "$VENV/bin" | xargs -r grep -hoI "$BUILDS/[^/\"' ]*" | grep -vc "$BUILDS/$(active)\$" || true; }

# --- first install is a build from scratch -------------------------------------
echo 'six==1.16.0' > "$REQ"
check 'fresh install changes' "$(apply)" 2
check '  ... from scratch' "$(log_has 'upgrading a copy')" no
check '  ... and the console script works' "$(wheel_script)" 'wheel 0.43.0'
check '  ... next run is a no-op' "$(apply)" 0

# --- a changed requirement is installed in a copy --------------------------------
OLD="$(active)"
touch "$VENV/sentinel"
echo 'six==1.17.0' > "$REQ"
check 'changed requirement changes' "$(apply)" 2
check '  ... in a copy of the active venv' "$(log_has 'upgrading a copy')" yes
check '  ... which kept the files of the old venv' "$([ -f "$VENV/sentinel" ] && echo kept || echo lost)" kept
check '  ... and switched to the copy' "$([ "$(active)" != "$OLD" ] && echo yes)" yes
check '  ... and removed the old build' "$(builds)" 1
check '  ... with the new version' "$(six_version)" 1.17.0
check '  ... the unchanged console script works at the new path' "$(wheel_script)" 'wheel 0.43.0'
check '  ... no script names another build' "$(foreign_paths)" 0
check '  ... activate names the new build' "$(grep -c "$BUILDS/$(active)" "$VENV/bin/activate" | sed 's/[1-9][0-9]*/yes/')" yes
check '  ... no attempt counter is left' "$([ -e "$VENV/.incremental_attempts" ] && echo left || echo none)" none
check '  ... full hash verification passes on the next run' "$(apply 'verify => hash,')" 0

# --- an added requirement is installed in a copy ---------------------------------
printf 'six==1.17.0\nidna==3.7\n' > "$REQ"
check 'added requirement changes' "$(apply)" 2
check '  ... in a copy' "$(log_has 'upgrading a copy')" yes
check '  ... next run is a no-op' "$(apply 'verify => hash,')" 0

# --- a failed pip keeps the old venv and the copy; the next run continues --------
ACTIVE="$(active)"
printf 'six==1.16.0\nidna==3.7\n' > "$REQ"
BAD_INDEX="pip_args => ['--index-url', 'http://127.0.0.1:9/simple', '--retries', '0', '--timeout', '2'],"
check 'failing pip fails the run' "$(apply "$BAD_INDEX")" 4
check '  ... and says that the copy is kept' "$(log_has 'continues at the next run')" yes
check '  ... the active build is the same' "$(active)" "$ACTIVE"
check '  ... with the old version' "$(six_version)" 1.17.0
check '  ... and its console script works' "$(wheel_script)" 'wheel 0.43.0'
check '  ... the copy is kept next to it' "$(builds)" 2
STAGING="$(ls -A "$BUILDS" | grep -v "^$ACTIVE\$")"
check '  ... without a commit marker' "$([ -e "$BUILDS/$STAGING/.requirements_state" ] && echo marker || echo none)" none
touch "$BUILDS/$STAGING/kept-from-failed-run"
check 'it fails again while pip fails' "$(apply "$BAD_INDEX")" 4
check '  ... in the same copy' "$(log_has "in $BUILDS/$STAGING (attempt 2 of 3)")" yes
check 'when pip works again, the next run changes' "$(apply)" 2
check '  ... it continued in the copy' "$(log_has "in $BUILDS/$STAGING (attempt 3 of 3)")" yes
check '  ... and switched to it' "$(active)" "$STAGING"
check '  ... which is the directory of the failed runs' "$([ -f "$VENV/kept-from-failed-run" ] && echo kept || echo lost)" kept
check '  ... and the new version' "$(six_version)" 1.16.0
check '  ... and one build' "$(builds)" 1
check '  ... next run is a no-op' "$(apply 'verify => hash,')" 0

# --- after 3 failed runs the copy is replaced by a build from scratch ------------
printf 'six==1.17.0\nidna==3.7\n' > "$REQ"
for n in 1 2 3; do check "failed run $n" "$(apply "$BAD_INDEX")" 4; done
check 'the next run builds from scratch' "$(apply)" 2
check '  ... and says why' "$(log_has 'failed 3 times; building from scratch')" yes
check '  ... and leaves one build' "$(builds)" 1
check '  ... next run is a no-op' "$(apply)" 0

# --- a removed requirement needs a build from scratch ----------------------------
touch "$VENV/sentinel"
echo 'six==1.17.0' > "$REQ"
check 'removed requirement changes' "$(apply)" 2
check '  ... from scratch' "$(log_has 'no incremental upgrade (requirements were removed: idna)')" yes
check '  ... so the removed package is gone' "$("$VENV/bin/python" -I -c 'import idna' 2>/dev/null && echo present || echo gone)" gone
check '  ... and no file of the old venv is kept' "$([ -f "$VENV/sentinel" ] && echo kept || echo gone)" gone
check '  ... next run is a no-op' "$(apply)" 0

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
