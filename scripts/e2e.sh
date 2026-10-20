#!/bin/bash
# End-to-end check with real simulators: a private simq (own SIMQ_HOME, not the launchd one) runs the FaultApp
# fixture through pass / fail / hang / skip-build / concurrent / kill -9 scenarios.
#   scripts/e2e.sh                       FaultApp only
#   E2E_PROJECT=~/src/App scripts/e2e.sh also runs that project's unit tests next to FaultApp
# Its workers are 11 and 12 (simulators simq-11, simq-12, cloned from simq-golden), so it can run next to an
# installed simq (workers 1…N). Simulators are kept for the next run; `simq uninstall --delete-simulators` removes them.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
swift build --product simq >/dev/null || exit 1
simq="$root/.build/debug/simq"
export SIMQ_HOME="${E2E_HOME:-$HOME/Library/Caches/simq-e2e}"
export SIMQ_SOCKET="/private/tmp/simq-e2e-$(id -u).sock"
mkdir -p "$SIMQ_HOME"
[ -f "$SIMQ_HOME/config.json" ] || echo '{"workers": 2, "leaseSeconds": 15}' > "$SIMQ_HOME/config.json"
fault="$root/Fixtures/FaultApp"
pids=()
fails=0
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT
start() { "$simq" "$@" >>"$SIMQ_HOME/e2e-$1${2:-}.log" 2>&1 & last=$!; pids+=($last); }
check() { # name expected-exit actual-exit
  if [ "$2" = "$3" ]; then echo "ok    $1 (exit $3)"; else echo "FAIL  $1: expected exit $2, got $3"; fails=$((fails + 1)); fi
}
t() { local s=$(date +%s); "$@"; local rc=$?; echo "      took $(( $(date +%s) - s ))s" >&2; return $rc; }

start broker
sleep 1
start worker 11; w1=$last
start worker 12; w2=$last

echo "== pass (cold build)"
t "$simq" submit "$fault" --wait --only FaultAppTests/PassingTests; check "pass" 0 $?
echo "== pass again (build skipped)"
out=$(t "$simq" submit "$fault" --wait --only FaultAppTests/PassingTests); rc=$?; echo "$out"
check "pass again" 0 $rc
grep -q "build skipped" <<<"$out" && echo "ok    build skipped" || { echo "FAIL  build was not skipped"; fails=$((fails + 1)); }
echo "== default run: one deliberate failure, slow test, UI test"
out=$(t "$simq" submit "$fault" --wait); rc=$?; echo "$out"
check "failure reported" 1 $rc
grep -q "FailingTests/testDeliberateFailure" <<<"$out" && echo "ok    failing test named" || { echo "FAIL  failing test not named"; fails=$((fails + 1)); }
shot=$(grep -A6 "FailingUITests/testDeliberateUIFailure" <<<"$out" | sed -n 's/^ *attachment: //p' | head -1)
[ -n "$shot" ] && [ -f "$shot" ] && echo "ok    UI failure screenshot exported: $shot" || { echo "FAIL  no UI failure attachment"; fails=$((fails + 1)); }
echo "== hang: wall-clock timeout"
t "$simq" submit "$fault" --wait --only FaultAppHangTests --timeout 45 --test-timeout 600; check "hang times out" 3 $?
echo "== after the hang the simulator is healed and works"
t "$simq" submit "$fault" --wait --only FaultAppTests/PassingTests; check "pass after heal" 0 $?

echo "== concurrent submits"
a=$("$simq" submit "$fault" --only FaultAppTests/PassingTests --quiet --label e2e-a)
if [ -n "${E2E_PROJECT:-}" ]; then
  b=$("$simq" submit "$E2E_PROJECT" --kind unit --quiet --label e2e-b)
else
  b=$("$simq" submit "$fault" --only FaultAppTests/SlowTests --quiet --label e2e-b)
fi
"$simq" wait "$a" --quiet >/dev/null; check "concurrent a" 0 $?
"$simq" wait "$b" --quiet; check "concurrent b" 0 $?

echo "== kill -9 a worker mid-job"
c=$("$simq" submit "$fault" --only FaultAppTests/SlowTests --quiet)
for _ in $(seq 1 120); do
  st=$("$simq" status "$c" --json | /usr/bin/python3 -c 'import json,sys; j=json.load(sys.stdin); print((j.get("lease") or {}).get("phase",""), (j.get("lease") or {}).get("worker",""))')
  [[ "$st" == testing* ]] && break
  sleep 1
done
victim=${st##*/}
if [ "$victim" = 11 ]; then kill -9 "$w1"; start worker 11; w1=$last; else kill -9 "$w2"; start worker 12; w2=$last; fi
echo "      killed worker $victim while: $st"
t "$simq" wait "$c" --quiet; check "re-queued after kill -9" 0 $?
"$simq" status "$c" | grep -E "expired|claimed" | sed 's/^/      /'

echo
"$simq" status
echo
[ $fails = 0 ] && echo "e2e: all good" || echo "e2e: $fails failure(s)"
exit $fails
