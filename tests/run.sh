#!/usr/bin/env bash
# Every test that needs the built engine, several at a time:  tests/run.sh [file …]
# Needs nvim, and a Python with ipykernel (and what .github/workflows/ci.yml installs) on
# PATH. Shows the output of what failed.
cd "$(dirname "$0")/.." || exit 1
logs=$(mktemp -d)
export logs

run() {
  local log="$logs/$(basename "$1")" start=$SECONDS
  case $1 in
    *.py) python tests/engine/run.py "$(basename "$1" .py)." >"$log" 2>&1 & ;;
    # a suite quits Neovim itself; `cq` (exit code 1) is only reached when it crashed
    *) nvim --headless -u NONE -c "luafile $1" -c cq >"$log" 2>&1 & ;;
  esac
  local suite=$!
  while kill -0 $suite 2>/dev/null; do
    if [ $((SECONDS - start)) -gt 300 ]; then
      echo "FAIL it hangs" >>"$log"
      kill -9 $suite
    fi
    sleep 0.2
  done
  wait $suite 2>/dev/null && echo "ok   $1 ($((SECONDS - start))s)" && return
  echo "FAIL $1 ($((SECONDS - start))s)"
  touch "$log.failed"
}
export -f run

# the first Neovim on a machine makes this folder: two at once get in each other's way
nvim --headless -u NONE -c "call mkdir(stdpath('state') . '/swap', 'p')" -c 'qa!' </dev/null

[ $# -gt 0 ] || set -- tests/*.lua tests/engine/test_*.py
printf '%s\n' "$@" | xargs -P "${JOBS:-3}" -I{} bash -c 'run {}'

grep -h "SKIP" "$logs"/* 2>/dev/null
for failed in "$logs"/*.failed; do
  [ -e "$failed" ] || { echo "ALL PASSED"; exit 0; }
  echo && echo "──────── $(basename "$failed" .failed)" && cat "${failed%.failed}"
done
exit 1
