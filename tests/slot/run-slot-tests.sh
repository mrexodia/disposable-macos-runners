#!/bin/bash
# Control-flow tests for runner-slot against stub tart and a mock GitHub API.
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL  $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; echo "      (condition: $2)"; fi; }
SLOT=$ROOT/bin/runner-slot

printf '#!/bin/sh\ncase "$*" in *runner-slot-github*) echo github_pat_TESTTOKEN;; *runner-slot-proxy*) echo socks5://u:p@127.0.0.1:9;; *) exit 44;; esac\n' > /usr/bin/security; chmod +x /usr/bin/security
printf '#!/bin/sh\nshift 2\nexec "$@"\n' > /usr/bin/sandbox-exec; chmod +x /usr/bin/sandbox-exec
trap 'rm -f /usr/bin/security /usr/bin/sandbox-exec; pkill -f fake-github.py; pkill -f "fake-tart run"; pkill -x vmgate' EXIT

setup() { # $1 = scenario, $2 = api mode, extra config json fragment in $3
  pkill -f fake-github.py; pkill -f "fake-tart run"; pkill -x vmgate; sleep 0.2
  rm -rf base state; mkdir -p state base
  export FAKE_STATE=$PWD/state FAKE_SCENARIO=$1
  FAKE_API=${2:-ok} python3 fake-github.py $PWD/state/api.log & sleep 0.4
  echo upstream > state/vm-runner-golden; mkdir -p base/state; date > base/state/golden.stamp
  cat > config.json <<CONF
{ "scope": "repo", "owner": "acme", "repo": "widgets", "api_url": "http://127.0.0.1:8099",
  "auth": {"type": "pat", "keychain_service": "runner-slot-github"},
  "proxy": {"keychain_service": "runner-slot-proxy"},
  "labels": ["self-hosted", "macOS", "ARM64", "studio-vm"],
  "base_dir": "$PWD/base", "tart": "$PWD/fake-tart", "vmgate": "$ROOT/build/vmgate",
  "upstream_image": "ghcr.io/cirruslabs/macos-runner:tahoe", "min_free_gb": 1,
  "boot_timeout_seconds": 8 ${3:+, $3} }
CONF
}
api() { grep -c "$1" state/api.log 2>/dev/null; }

echo "== 1. happy path: two jobs in a row"
setup job
timeout 60 python3 $SLOT --config config.json --slot 1 > out.log 2>&1 & PID=$!
for i in $(seq 60); do [ "$(grep -c "after its job" out.log)" -ge 2 ] && break; sleep 0.5; done
check "two jobs completed"                         '[ "$(grep -c "after its job" out.log)" -ge 2 ]'
# Linux starts at 212992 and caps the request at net.core.[rw]mem_max, so only check for an increase.
check "VM handed a valid datagram socket, buffers sized" 'grep -qE "run: net fd ok, sndbuf=([4-9][0-9]{5}|[0-9]{7,}) rcvbuf=([4-9][0-9]{5}|[0-9]{7,})" state/tart.log'
check "tart run got the isolation flags"           'grep -q "^run --no-graphics --no-audio --no-clipboard --net-fd=[0-9]* ci-slot-1" state/tart.log'
check "JIT request has name, group, labels, work folder" 'grep "generate-jitconfig" state/api.log | head -1 | python3 -c "import json,sys; b=json.loads(sys.stdin.readline())[\"body\"]; assert b[\"name\"].startswith(\"studio-1-\") and b[\"runner_group_id\"]==1 and b[\"labels\"]==[\"self-hosted\",\"macOS\",\"ARM64\",\"studio-vm\"] and b[\"work_folder\"]==\"_work\""'
check "repo-scope path and API version header"     'grep -q "\"p\": \"/repos/acme/widgets/actions/runners/generate-jitconfig\".*\"ver\": \"2022-11-28\"" state/api.log'
check "token came from the keychain"               'grep -q "Bearer github_pat_TEST" state/api.log'
check "stale registration of this slot swept at start" '[ "$(api "\"m\": \"DELETE\", \"p\": \"/repos/acme/widgets/actions/runners/7\"")" = 1 ]'
check "other slots and foreign runners left alone" '[ "$(api "runners/8\"")" = 0 ] && [ "$(api "runners/9\"")" = 0 ]'
check "no unregister call after a completed job"   '[ "$(api "runners/4242")" = 0 ]'
check "JIT config never written to the slot log"   '! grep -rq "JITCONFIG-FOR-TEST" out.log base/logs'
check "per-runner network log written by vmgate"   'ls base/logs/slot-1/studio-1-*.net.log >/dev/null 2>&1 && grep -q "vmgate.* up: subnet" base/logs/slot-1/studio-1-*.net.log'
for i in $(seq 40); do [ "$(grep -c "registered (id 4242)" out.log)" -ge 3 ] && break; sleep 0.25; done
kill -TERM $PID; wait $PID; rc=$?
check "SIGTERM: clean exit (code $rc)"             '[ $rc = 0 ]'
check "SIGTERM: VM deleted, no vmgate left"        '[ ! -e state/vm-ci-slot-1 ] && ! pgrep -x vmgate >/dev/null && ! pgrep -f "fake-tart run" >/dev/null'
check "SIGTERM: unused registration removed"       '[ "$(api "\"m\": \"DELETE\", \"p\": \"/repos/acme/widgets/actions/runners/4242\"")" = 1 ]'
check "golden image untouched"                     '[ -e state/vm-runner-golden ]'

echo "== 1b. token from a file"
setup job; echo github_pat_FROMFILE > state/token
sed -i 's#{"type": "pat", "keychain_service": "runner-slot-github"}#{"type": "pat", "token_path": "'"$PWD"'/state/token"}#' config.json
timeout 30 python3 $SLOT --config config.json --slot 1 > out.log 2>&1 & PID=$!
for i in $(seq 40); do grep -q "registered (id 4242)" out.log && break; sleep 0.5; done; kill -TERM $PID; wait $PID
check "token came from the file"                   'grep "generate-jitconfig" state/api.log | grep -q "Bearer github_pat_FROM"'

echo "== 2. runner exits before taking a job"
setup norun
timeout 12 python3 $SLOT --config config.json --slot 1 > out.log 2>&1
check "reported as an error"                       'grep -q "ERROR: runner exited with code 1 before taking a job" out.log'
check "registration removed"                       '[ "$(api "\"m\": \"DELETE\", \"p\": \"/repos/acme/widgets/actions/runners/4242\"")" -ge 1 ]'
check "backs off instead of spinning"              'grep -q "backing off 15 s after 1 consecutive failure" out.log'

echo "== 3. idle recycle"
setup idle ok '"idle_recycle_minutes": 0.05'
timeout 14 python3 $SLOT --config config.json --slot 1 > out.log 2>&1
check "idle VM recycled"                           'grep -q "no job for .* min, recycling the VM" out.log'
check "its registration removed"                   '[ "$(api "\"m\": \"DELETE\", \"p\": \"/repos/acme/widgets/actions/runners/4242\"")" -ge 1 ]'
check "a fresh VM follows without backoff"         '[ "$(grep -c "registered (id 4242)" out.log)" -ge 2 ] && ! grep -q "backing off" out.log'

echo "== 4. job time limit"
setup longjob ok '"max_job_minutes": 0.05'
timeout 12 python3 $SLOT --config config.json --slot 1 > out.log 2>&1
check "over-long job destroyed"                    'grep -q "job exceeded .* min, destroying the VM" out.log'

echo "== 5. GitHub API failing"
setup job fail
timeout 12 python3 $SLOT --config config.json --slot 1 > out.log 2>&1
check "error names the HTTP status"                'grep -q "ERROR: GitHub POST .*generate-jitconfig -> HTTP 500" out.log'
check "VM destroyed after the failure"             '[ ! -e state/vm-ci-slot-1 ] && grep -q "backing off" out.log'

echo "== 6. guest agent never answers"
setup noboot
timeout 14 python3 $SLOT --config config.json --slot 1 > out.log 2>&1
check "boot timeout reported"                      'grep -q "ERROR: guest agent did not answer within the boot timeout" out.log'
check "no runner was registered"                   '[ "$(api generate-jitconfig)" = 0 ]'

echo "== 7. stale golden image is refreshed inside the slot"
setup job; rm base/state/golden.stamp
timeout 30 python3 $SLOT --config config.json --slot 1 > out.log 2>&1 & PID=$!
for i in $(seq 40); do grep -q "after its job" out.log && break; sleep 0.5; done; kill -TERM $PID; wait $PID
check "build ran from the existing golden image"   'grep -q "building golden image from runner-golden" out.log && grep -q "runner version in golden image: 2.399.0" out.log'
check "build VM used the ordinary network"         'grep -q "^run --no-graphics --no-audio --no-clipboard runner-golden-next" state/tart.log'
check "swap: old renamed away, new renamed in"     'grep -q "^rename runner-golden runner-golden-old" state/tart.log && grep -q "^rename runner-golden-next runner-golden" state/tart.log'
check "stamp written, leftovers removed"           '[ -e base/state/golden.stamp ] && [ ! -e state/vm-runner-golden-old ] && [ ! -e state/vm-runner-golden-next ]'
check "job still ran afterwards"                   'grep -q "after its job" out.log'

echo "== 7b. refresh fails but an older golden image exists"
setup badbuild; rm base/state/golden.stamp
timeout 25 python3 $SLOT --config config.json --slot 1 > out.log 2>&1 & PID=$!
for i in $(seq 40); do grep -q "registered (id 4242)" out.log && break; sleep 0.5; done; kill -TERM $PID; wait $PID
check "failure logged, current image kept"         'grep -q "golden refresh failed, keeping the current image and retrying in 6 h" out.log && [ -e state/vm-runner-golden ]'
check "slot carries on serving jobs"               'grep -q "registered (id 4242)" out.log'
check "retry deferred, not attempted every cycle"  '[ "$(grep -c "building golden image" out.log)" = 1 ]'

echo "== 7b2. new image is shut down from inside, never cut off"
setup job
timeout 30 python3 $SLOT --config config.json --build-golden > out.log 2>&1
check "guest shutdown comes before the swap"       '[ "$(grep -nE "shutdown -h now|^stop runner-golden-next|^rename runner-golden-next" state/tart.log | tail -3 | cut -d: -f2 | cut -d" " -f1 | tr "\n" " ")" = "exec stop rename " ]'

echo "== 7c. host not ready"
setup job; sed -i 's#"vmgate": "[^"]*"#"vmgate": "/nonexistent/vmgate"#' config.json
timeout 10 python3 $SLOT --config config.json --slot 1 > out.log 2>&1; rc=$?
check "missing vmgate is a clear fatal error"      '[ $rc = 1 ] && grep -q "vmgate not found at /nonexistent/vmgate" out.log'

echo "== 8. first build from upstream, sized"
setup job ok '"vm_cpu": 6, "vm_memory_mb": 16384'; rm state/vm-runner-golden base/state/golden.stamp
timeout 30 python3 $SLOT --config config.json --build-golden --from-upstream > out.log 2>&1
check "cloned from the upstream image"             'grep -q "^clone ghcr.io/cirruslabs/macos-runner:tahoe runner-golden-next" state/tart.log'
check "CPU and memory applied"                     'grep -q "^set runner-golden-next --cpu 6 --memory 16384" state/tart.log'
check "golden image exists afterwards"             '[ -e state/vm-runner-golden ] && grep -q "golden image ready" out.log'

echo "== 8b. manual rebuild of a fresh image is not skipped"
setup job
timeout 30 python3 $SLOT --config config.json --build-golden > out.log 2>&1
check "rebuilt from the current golden image"       'grep -q "building golden image from runner-golden" out.log && grep -q "golden image ready" out.log'

echo "== 9. organisation scope with GitHub App auth"
openssl genrsa -out app.pem 2048 2>/dev/null
setup job ok '"scope": "org", "runner_group_id": 3'
python3 - <<PY
import json; c = json.load(open("config.json")); c["scope"]="org"; c["runner_group_id"]=3
c["auth"] = {"type": "app", "app_id": 12345, "installation_id": 678, "private_key_path": "$PWD/app.pem"}
json.dump(c, open("config.json", "w"))
PY
timeout 30 python3 $SLOT --config config.json --slot 2 > out.log 2>&1 & PID=$!
for i in $(seq 40); do grep -q "after its job" out.log && break; sleep 0.5; done; kill -TERM $PID; wait $PID
check "installation token requested with a JWT"    'grep -q "\"p\": \"/app/installations/678/access_tokens\", \"auth\": \"Bearer eyJ" state/api.log'
check "org path and group id used"                 'grep "\"/orgs/acme/actions/runners/generate-jitconfig\"" state/api.log | grep -q "\"runner_group_id\": 3"'
check "runner calls use the installation token"    'grep "generate-jitconfig" state/api.log | grep -q "Bearer ghs_installatio"'
check "token cached, requested once"               '[ "$(api access_tokens)" = 1 ]'
python3 - <<'PY' && ok "JWT verifies with the app's public key (RS256)" || bad "JWT verifies with the app's public key (RS256)"
import base64, json, subprocess, sys
sys.path.insert(0, "."); import importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("rs", "../../bin/runner-slot"); spec = importlib.util.spec_from_loader("rs", loader); rs = importlib.util.module_from_spec(spec); loader.exec_module(rs)
captured = {}
s = rs.Slot(json.load(open("config.json")), "9")
s.api = lambda m, p, body=None, bearer=None, ok=(): captured.setdefault("jwt", bearer) and (201, {"token": "t", "expires_at": "2099-01-01T00:00:00Z"})
s.token(); h, p, sig = captured["jwt"].split(".")
pad = lambda x: x + "=" * (-len(x) % 4)
open("sig.bin", "wb").write(base64.urlsafe_b64decode(pad(sig))); open("msg.bin", "w").write(h + "." + p)
subprocess.check_call("openssl rsa -in app.pem -pubout -out pub.pem 2>/dev/null && openssl dgst -sha256 -verify pub.pem -signature sig.bin msg.bin >/dev/null", shell=True)
claims = json.loads(base64.urlsafe_b64decode(pad(p))); assert claims["iss"] == "12345" and 0 < claims["exp"] - claims["iat"] <= 600
PY

setup_registered() { # $1 = scenario, $2 = extra config json fragment, $3 = "new" to skip registration
  setup "$1" ok "$2"
  sed -i 's#"auth": {[^}]*}#"auth": {"type": "registered"}#' config.json
  mkdir -p state/dist/bin base/bin; cp fake-listener state/dist/bin/Runner.Listener; echo real > state/dist/bin/Runner.Worker
  cp "$ROOT/bin/worker-shim" base/bin/; echo REGTOKEN > state/regtoken
  [ "$3" = new ] || timeout 30 python3 $SLOT --config config.json --slot 1 --register state/regtoken > register.log 2>&1
}
serve() { # $1 = seconds, $2 = condition that ends the run early
  timeout "$1" python3 $SLOT --config config.json --slot 1 > out.log 2>&1 & PID=$!
  for i in $(seq $(($1 * 2 - 6))); do eval "$2" && break; sleep 0.5; done; kill -TERM $PID; wait $PID; rc=$?
}
LISTENER=base/listener/slot-1

echo "== 10. registered once: listener on the host, worker in the VM"
setup_registered job
check "registered with name, labels, url and no updates" 'grep -q "^configure --unattended --replace --disableupdate --url https://github.com/acme/widgets --labels self-hosted,macOS,ARM64,studio-vm --work _work --name studio-1$" state/listener.log'
check "registration VM removed, token not logged"  '[ ! -e state/vm-ci-slot-1 ] && ! grep -rq REGTOKEN register.log base/logs base/state'
echo "shim of an older installation" > $LISTENER/bin/Runner.Worker
serve 40 '[ "$(grep -c "^exit 100" state/listener.log)" -ge 2 ]'
check "two jobs succeeded"                         '[ "$(grep -c "^exit 100" state/listener.log)" -ge 2 ]'
check "200 KB job message reached the VM intact"   '[ "$(grep "^sent" state/listener.log | head -1 | cut -d" " -f2)" = "$(grep "worker got" state/tart.log | head -1 | cut -d" " -f3)" ]'
# one clone each for the registration, the check at the start, and two jobs
check "a new VM for every job"                     '[ "$(grep -c "^clone runner-golden ci-slot-1" state/tart.log)" -ge 4 ]'
check "one registration serves all jobs"           '[ "$(grep -c "^configure" state/listener.log)" = 1 ]'
check "VM got the settings but no credentials"     'grep -q agentName state/guest.runner && ! grep -q SECRET-CREDENTIALS state/tart.log state/guest.runner'
check "current shim sits where the real worker was" 'cmp -s $LISTENER/bin/Runner.Worker "$ROOT/bin/worker-shim"'
check "GitHub API never called"                    '[ ! -s state/api.log ]'
check "stop: clean, VM and listener gone, registration kept" '[ $rc = 0 ] && [ ! -e state/vm-ci-slot-1 ] && ! pgrep -f "Runner.Listener run" >/dev/null && [ -e $LISTENER/.credentials ]'

echo "== 10b. cancellation"
setup_registered cancel; serve 25 'grep -q "^exit" state/listener.log'
check "cancel message and its exit code pass through" 'grep -q "worker got message type 2" state/tart.log && grep -q "^exit 103" state/listener.log'

echo "== 10c. GitHub retires the installed version"
setup_registered retired; touch -d "2 days ago" base/state/golden.stamp; serve 60 'grep -q "^exit 100" state/listener.log'
check "image refreshed, new listener serves jobs"  'grep -q "no longer accepts this runner version" out.log && grep -q "listener 2.399.0 installed" out.log && grep -q "^exit 100" state/listener.log'
check "registration survived the update"           '[ "$(grep -c "^configure" state/listener.log)" = 1 ]'

echo "== 10d. GitHub pushes an update"
setup_registered pushed; touch -d "2 days ago" base/state/golden.stamp; serve 60 'grep -q "^run 2.399.0" state/listener.log'
check "refreshed between jobs, no job lost"        'grep -q "^run 2.399.0" state/listener.log && ! grep "^exit" state/listener.log | grep -qv "exit 100"'

echo "== 10e. new version whose worker does not take jobs from the shim"
setup_registered newpipe; rm base/state/golden.stamp; serve 30 'grep -q "waiting for a job" out.log'
check "new image rejected, current one kept"       'grep -q "golden refresh failed, keeping the current image.*does not accept jobs from worker-shim" out.log && [ -e state/vm-runner-golden ] && grep -q "waiting for a job" out.log'

setup_registered noonce; rm base/state/golden.stamp; serve 30 'grep -q "waiting for a job" out.log'
check "same for a listener without --once"         'grep -q "golden refresh failed, keeping the current image.*has no --once option" out.log && grep -q "waiting for a job" out.log'

echo "== 10f. listener that no longer starts the shim"
setup_registered bypass; serve 20 'grep -q "backing off" out.log'
check "taken offline instead of failing every job" 'grep -q "without starting worker-shim" out.log && [ "$(grep -c "Running job" out.log)" = 1 ]'

echo "== 10g. pinned version, missing registration"
setup_registered job '"runner_version": "2.397.0"' new; rm base/state/golden.stamp
timeout 10 python3 $SLOT --config config.json --slot 1 > out.log 2>&1; rc=$?
check "unregistered slot is a clear fatal error"   '[ $rc = 1 ] && grep -q "not registered, run --register first" out.log'
timeout 30 python3 $SLOT --config config.json --build-golden > out.log 2>&1
check "pinned version passed to the image build"   'grep -q "chars) 2.397.0$" state/tart.log'

echo "== 10h. no VM without a job"
setup_registered idle
serve 30 'grep -q "^run" state/listener.log && sleep 3 && pgrep -f "Runner.Listener run" >/dev/null && [ ! -e state/vm-ci-slot-1 ] && ! pgrep -f "fake-tart run" >/dev/null && ! pgrep -x vmgate >/dev/null && touch state/idle-ok'
check "listener online, no VM and no gateway"      '[ -e state/idle-ok ]'

setup_registered idle; (sleep 8; touch -d "9 days ago" base/state/golden.stamp) & serve 50 'grep -q "^run 2.399.0" state/listener.log'
check "image refreshed on time while idle"         'grep -q "^run 2.398.0" state/listener.log && grep -q "^run 2.399.0" state/listener.log'

setup_registered idle; (sleep 8; echo 2.399.0 > state/runner-version; echo other > base/state/golden.stamp) & serve 50 'grep -q "^run 2.399.0" state/listener.log'
check "follows an image the other slot replaced"   'grep -q "^run 2.399.0" state/listener.log && ! grep -q "building golden image" out.log'

echo "== 10i. VM trouble once a job has arrived"
setup_registered killed; serve 30 'grep -q "ended before its VM was ready" out.log'
check "job that ended during the boot is no error" 'grep -q "ended before its VM was ready" out.log && ! grep -q ERROR out.log'

setup_registered job '"boot_timeout_seconds": 4'
serve 60 'grep -q "waiting for a job" out.log && touch state/noboot; [ "$(grep -c ERROR out.log)" -ge 2 ]'
check "VM does not boot: one job fails, no more are taken" '[ "$(grep -c "^run" state/listener.log)" = 1 ] && grep -q "^exit 1" state/listener.log && ! grep -q "^exit 100" state/listener.log'

echo; echo "RESULT runner-slot: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
