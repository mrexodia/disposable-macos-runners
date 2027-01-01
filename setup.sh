#!/bin/bash
# Install disposable macOS GitHub Actions runners on this Mac.
# Run from an administrator account that owns Homebrew: sudo ./setup.sh --help
# Safe to run again: an existing account, token, config and golden image are kept.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: sudo ./setup.sh (--repo OWNER/NAME | --org OWNER [--runner-group NAME]) [options]

  --repo OWNER/NAME     register runners on one repository
  --org OWNER           register runners on an organization
  --runner-group NAME   organization runner group (with --api-token: its numeric ID)
  --name PREFIX         runners are called PREFIX-1 and PREFIX-2 (default studio);
                        choose another one for every further Mac
  --user NAME           non-admin account that runs everything (default ci)
  --image REF           upstream VM image (default: the macos-runner tag for this macOS)
  --slots N             jobs to run at the same time, 1 or 2 (default 2; macOS allows
                        no more than two VMs)
  --cpu N, --memory MB  size of each VM (default: an even share of this Mac)
  --dns IP:PORT         resolver reached through the proxy (default 1.1.1.1:53)
  --api-token           use a fine-grained token and register every VM as its own
                        single-use runner, instead of registering this Mac once
  --register-again      ask for a new registration token even if already registered
  --prepare-only        stop before the image download and the services

The GitHub token and the SOCKS5 proxy URL are asked for, never taken as arguments.
All settings except --slots only apply when config.json does not exist yet.
EOF
}

die()  { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

SCOPE='' OWNER='' REPO='' GROUP='' NAME=studio CI_USER=ci IMAGE='' SLOTS=2 CPU='' MEMORY='' DNS=1.1.1.1:53
PREPARE_ONLY='' API_TOKEN='' AGAIN=''
while [ $# -gt 0 ]; do
  case "$1" in
    --prepare-only) PREPARE_ONLY=1; shift; continue ;;
    --api-token) API_TOKEN=1; shift; continue ;;
    --register-again) AGAIN=1; shift; continue ;;
    -h|--help) usage; exit 0 ;;
    --*) [ $# -ge 2 ] || die "$1 needs a value" ;;
  esac
  case "$1" in
    --repo) SCOPE=repo; OWNER=${2%%/*}; REPO=${2#*/}
            case "$2" in */*/*|/*|*/) die "--repo takes OWNER/NAME" ;; */*) ;; *) die "--repo takes OWNER/NAME" ;; esac ;;
    --org) SCOPE=org; OWNER=$2 ;;
    --runner-group) GROUP=$2 ;;
    --name) NAME=$2 ;;
    --user) CI_USER=$2 ;;
    --image) IMAGE=$2 ;;
    --slots) SLOTS=$2 ;;
    --cpu) CPU=$2 ;;
    --memory) MEMORY=$2 ;;
    --dns) DNS=$2 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift 2
done

SRC=$(cd "$(dirname "$0")" && pwd)
cd /

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "this needs a Mac with Apple silicon"
[ "$(id -u)" = 0 ] || die "run with sudo"
ADMIN=${SUDO_USER:-}
[ -n "$ADMIN" ] && [ "$ADMIN" != root ] || die "run with sudo from the administrator account that owns Homebrew"
case "$SLOTS" in 1|2) ;; *) die "--slots must be 1 or 2" ;; esac
case "$CI_USER" in ''|*[!a-z0-9_-]*) die "--user must be a short account name" ;; esac
case "$NAME" in ''|*[!A-Za-z0-9_-]*) die "--name may only contain letters, digits, - and _" ;; esac
if [ -n "$API_TOKEN" ]; then case "$GROUP" in *[!0-9]*) die "with --api-token, --runner-group takes the numeric ID" ;; esac; fi
MACOS=$(sw_vers -productVersion | cut -d. -f1)
[ "$MACOS" -ge 15 ] || die "macOS 15 or later is required"
BREW=/opt/homebrew/bin/brew
[ -x $BREW ] || die "Homebrew is required: https://brew.sh"

step "Installing Tart and Go"
as_admin() { sudo -u "$ADMIN" -H env HOMEBREW_NO_ASK=1 "$@"; }
as_admin $BREW tap openai/tools
if as_admin $BREW help trust >/dev/null 2>&1; then
  as_admin $BREW trust --formula openai/tools/softnet openai/tools/tart
fi
[ -x /opt/homebrew/bin/tart ] || as_admin $BREW install openai/tools/tart
[ -x /opt/homebrew/bin/go ] || as_admin $BREW install go
# grep without -q: with pipefail, tart dying of SIGPIPE would look like a missing option.
/opt/homebrew/bin/tart run --help | grep -- --net-fd >/dev/null || die "Tart 2.41.0 or later is required: brew upgrade tart"

step "Preparing the account $CI_USER"
if ! id "$CI_USER" >/dev/null 2>&1; then
  echo "Choose a password for the new non-admin account $CI_USER."
  sysadminctl -addUser "$CI_USER" -fullName "CI runner ($CI_USER)" -password -
  id "$CI_USER" >/dev/null 2>&1 || die "the account was not created"
fi
if dsmemberutil checkmembership -U "$CI_USER" -G admin | grep "is a member" >/dev/null; then
  die "$CI_USER is an administrator; use a separate standard account"
fi
HOME_DIR=$(dscl . -read "/Users/$CI_USER" NFSHomeDirectory | awk '{print $2}')
[ -d "$HOME_DIR" ] || createhomedir -c -u "$CI_USER" >/dev/null
BASE=$HOME_DIR/studio-ci
TOOL_PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
as_ci() { sudo -u "$CI_USER" -H env PATH=$TOOL_PATH "$@"; }

ADMIN_HOME=$(dscl . -read "/Users/$ADMIN" NFSHomeDirectory | awk '{print $2}')
if as_ci test -r "$ADMIN_HOME"; then
  echo "warning: $CI_USER can read $ADMIN_HOME. Someone who escapes a VM could too. To close it: chmod 700 $ADMIN_HOME"
fi

step "Keeping the Mac awake"
pmset -a sleep 0 disksleep 0 autorestart 1

step "Installing programs in $BASE"
as_ci mkdir -p "$BASE/bin" "$BASE/src" "$BASE/logs" "$BASE/state"
rm -rf "$BASE/src/vmgate"
cp -R "$SRC/vmgate" "$BASE/src/vmgate"
chown -R "$CI_USER" "$BASE/src/vmgate"
install -o "$CI_USER" -m 755 "$SRC/bin/runner-slot" "$SRC/bin/worker-shim" "$SRC/bin/run-headless" "$BASE/bin/"
as_ci go build -C "$BASE/src/vmgate" -o "$BASE/bin/vmgate" .

sed -e "s#__HOME__#$HOME_DIR#g" -e "s#__USER__#$CI_USER#g" "$SRC/launchd/local.studio-ci.slot.plist.template" \
  > "$BASE/src/slot.plist.template"

LABEL=local.studio-ci
stop_service() {
  launchctl print "system/$1" >/dev/null 2>&1 || return 0
  launchctl bootout "system/$1" 2>/dev/null || true
  while launchctl print "system/$1" >/dev/null 2>&1; do sleep 1; done
}

# Run a command once the way the slots run: as a system service, through run-headless.
run_once() {
  local job=$LABEL.setup plist log tailpid code
  plist=$(mktemp -d)/$job.plist
  log=$BASE/logs/setup.log
  stop_service $job
  /usr/bin/python3 - "$BASE/src/slot.plist.template" "$plist" "$job" "$log" "$@" <<'EOF'
import plistlib, sys
template, out, label, log, *command = sys.argv[1:]
with open(template, "rb") as f:
    p = plistlib.load(f)
p["Label"], p["KeepAlive"] = label, False
p["ProgramArguments"] = p["ProgramArguments"][:1] + command
p["StandardOutPath"] = p["StandardErrorPath"] = log
with open(out, "wb") as f:
    plistlib.dump(p, f)
EOF
  as_ci cp /dev/null "$log"
  tail -n +1 -f "$log" & tailpid=$!
  launchctl bootstrap system "$plist"
  while :; do
    code=$(launchctl print "system/$job" | awk -F'= ' '/last exit code/ {print $2; exit}')
    case "$code" in [0-9]*) break ;; esac
    sleep 2
  done
  sleep 1; kill $tailpid; wait $tailpid 2>/dev/null || true
  stop_service $job
  rm -rf "$(dirname "$plist")"
  [ "${code%%[!0-9]*}" = 0 ]
}

step "Checking the login keychain"
run_once /usr/bin/true ||
  die "$CI_USER has a login keychain that an empty password does not unlock. Use an account that has never logged in."

if [ ! -e "$BASE/config.json" ]; then
  step "Writing $BASE/config.json"
  [ -n "$SCOPE" ] || die "give --repo OWNER/NAME or --org OWNER"
  if [ -z "$IMAGE" ]; then
    case "$MACOS" in
      15) IMAGE=sequoia ;; 26) IMAGE=tahoe ;; 27) IMAGE=golden-gate ;;
      *) die "no known image for macOS $MACOS; choose one with --image" ;;
    esac
    IMAGE=ghcr.io/cirruslabs/macos-runner:$IMAGE
  fi
  [ -n "$CPU" ] || CPU=$(( ($(sysctl -n hw.ncpu) - 2) / 2 ))
  [ -n "$MEMORY" ] || MEMORY=$(( ($(sysctl -n hw.memsize) / 1048576 - 8192) / 2 ))
  read -r -s -p "SOCKS5 proxy URL (socks5://[user:pass@]host:port): " PROXY; echo
  case "$PROXY" in socks5://*) ;; *) die "the proxy URL must start with socks5://" ;; esac
  (umask 077
   PROXY=$PROXY SCOPE=$SCOPE OWNER=$OWNER REPO=$REPO GROUP=$GROUP IMAGE=$IMAGE CPU=$CPU MEMORY=$MEMORY DNS=$DNS \
   NAME=$NAME API_TOKEN=$API_TOKEN \
     /usr/bin/python3 - "$SRC/config.example.json" "$BASE/config.json" <<'EOF'
import json, os, sys
e = os.environ
with open(sys.argv[1]) as f:
    c = json.load(f)
c.update(scope=e["SCOPE"], owner=e["OWNER"], repo=e["REPO"], name_prefix=e["NAME"],
         proxy={"url": e["PROXY"]}, dns_upstream=e["DNS"], upstream_image=e["IMAGE"],
         vm_cpu=int(e["CPU"]), vm_memory_mb=int(e["MEMORY"]))
if e["API_TOKEN"]:
    c["auth"] = {"type": "pat", "token_path": "~/studio-ci/github-token"}
    c["runner_group_id"] = int(e["GROUP"] or 1)
elif e["GROUP"]:
    c["runner_group"] = e["GROUP"]
with open(sys.argv[2], "w") as f:
    json.dump(c, f, indent=2)
    f.write("\n")
EOF
  )
  unset PROXY
  chown "$CI_USER" "$BASE/config.json"
fi

if grep '"token_path"' "$BASE/config.json" >/dev/null && [ ! -e "$BASE/github-token" ]; then
  read -r -s -p "GitHub fine-grained token: " TOKEN; echo
  [ -n "$TOKEN" ] || die "no token given"
  (umask 077; printf '%s\n' "$TOKEN" > "$BASE/github-token")
  unset TOKEN
  chown "$CI_USER" "$BASE/github-token"
fi

setting() { /usr/bin/python3 -c 'import json, sys; print(eval(sys.argv[2], {"c": json.load(open(sys.argv[1]))}))' "$BASE/config.json" "$1"; }
AUTH=$(setting 'c["auth"]["type"]')

if [ -n "$PREPARE_ONLY" ]; then
  echo; echo "Prepared. Run this again without --prepare-only to build the image and start the runners."
  exit 0
fi

# -- the rest needs the proxy, disk space and the right to start VMs --------------

RUNNER_SLOT="/usr/bin/python3 $BASE/bin/runner-slot --config $BASE/config.json"

step "Stopping slots that are already running"
stop_service $LABEL.slot1
stop_service $LABEL.slot2

if ! as_ci tart get runner-golden >/dev/null 2>&1; then
  step "Building the golden image (first run downloads 140 GB or more)"
  FREE=$(df -g "$HOME_DIR" | awk 'NR == 2 {print $4}')
  [ "$FREE" -ge 250 ] || die "only $FREE GB free; about 250 GB is needed"
  # shellcheck disable=SC2086
  run_once $RUNNER_SLOT --build-golden --from-upstream || die "the build failed; see $BASE/logs/setup.log"
fi

step "Testing a VM behind the gateway"
# shellcheck disable=SC2086
run_once $RUNNER_SLOT --selftest || die "the self-test failed; see $BASE/logs and the README's troubleshooting table"

# Asked for last: a registration token expires after an hour, the image download can take longer.
if [ "$AUTH" = registered ]; then
  TOKEN_FILE=$BASE/state/registration-token
  trap 'rm -f "$TOKEN_FILE"' EXIT
  for n in $(seq "$SLOTS"); do
    [ -n "$AGAIN" ] || [ ! -e "$BASE/listener/slot-$n/.runner" ] || continue
    step "Registering slot $n with GitHub"
    if [ ! -e "$TOKEN_FILE" ]; then
      echo "Open $(setting '"https://github.com/" + ("organizations/" + c["owner"] if c["scope"] == "org" else c["owner"] + "/" + c["repo"]) + "/settings/actions/runners/new"')"
      echo "and copy the token at the end of the ./config.sh line. Do not run the commands on that page."
      read -r -s -p "Registration token: " TOKEN; echo
      TOKEN=${TOKEN##*--token }; TOKEN=${TOKEN%% *}
      [ -n "$TOKEN" ] || die "no token given"
      (umask 077; printf '%s\n' "$TOKEN" > "$TOKEN_FILE")
      unset TOKEN
      chown "$CI_USER" "$TOKEN_FILE"
    fi
    # shellcheck disable=SC2086
    run_once $RUNNER_SLOT --slot "$n" --register "$TOKEN_FILE" ||
      die "registration failed; the token may have expired. Run this again with a new one."
  done
  rm -f "$TOKEN_FILE"
fi

step "Starting $SLOTS slot(s)"
rm -f /Library/LaunchDaemons/$LABEL.slot[12].plist
for n in $(seq "$SLOTS"); do
  plist=/Library/LaunchDaemons/$LABEL.slot$n.plist
  sed "s#__SLOT__#$n#g" "$BASE/src/slot.plist.template" > "$plist"
  chown root:wheel "$plist"; chmod 644 "$plist"
  launchctl bootstrap system "$plist"
done
echo "Runners appear on GitHub within a minute or two. Logs: $BASE/logs/slot-<n>.log"
