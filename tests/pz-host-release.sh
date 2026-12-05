#!/usr/bin/env bash
#
# Unit tests for deploy/pz-host-release-ssh and deploy/pz-host-release: input
# validation and the deploy -> confirm | rollback state machine, with the
# system seams (git, nix, systemd, activation) stubbed.
#
#   bash tests/pz-host-release.sh [deploy-dir]
#
# Also built as checks.x86_64-linux.unit.

set -uo pipefail

DEPLOY_DIR="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy" && pwd)}"
FAILS=0
PASSES=0

ok() { PASSES=$((PASSES + 1)); }
fail() { FAILS=$((FAILS + 1)); echo "FAIL: $*" >&2; }

SHA=0123456789abcdef0123456789abcdef01234567
SHA2=89abcdef0123456789abcdef0123456789abcdef
PREV=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-host-a-prev
NEW=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-nixos-system-host-a-new

# --- pz-host-release-ssh -----------------------------------------------------------

# wrapper <line>: prints the validated args, or exits 64.
wrapper() {
    (
        PZ_HOST_RELEASE_SSH_LIB_ONLY=1
        # shellcheck source=/dev/null
        source "$DEPLOY_DIR/pz-host-release-ssh"
        logger() { :; }
        ARGS=()
        validate_line "$1"
        echo "${ARGS[*]}"
    ) 2>/dev/null
}

expect_accept() {
    local out
    if out=$(wrapper "$1") && [[ "$out" == "$2" ]]; then ok; else fail "wrapper should accept '$1' as '$2', got '$out' rc=$?"; fi
}

expect_refuse() {
    wrapper "$1" >/dev/null
    local rc=$?
    if [[ "$rc" -eq 64 ]]; then ok; else fail "wrapper should refuse '$1' (64), got $rc"; fi
}

expect_accept "$SHA" "$SHA"
expect_accept "confirm $SHA" "confirm $SHA"
expect_refuse ""
expect_refuse "${SHA:0:39}"
expect_refuse "${SHA}0"
expect_refuse "${SHA^^}"
expect_refuse "rollback $SHA"
expect_refuse "confirm  $SHA"
expect_refuse "confirm $SHA "
expect_refuse " $SHA"
expect_refuse "confirm"
expect_refuse "confirm $SHA $SHA"
expect_refuse "$SHA;id"
expect_refuse "$SHA
id"
expect_refuse "v1.2.3"
expect_refuse "bash"
expect_refuse "*"

# --- pz-host-release ---------------------------------------------------------------

# The CI session drops (the activation stopped the tunnel): stdout and stderr
# become a pipe with no reader, and a SIGHUP arrives. Runs inside the
# pz-host-release subshell.
cut_session() {
    rm -f "$T/fifo"
    mkfifo "$T/fifo"
    exec 3<> "$T/fifo"
    exec 1> "$T/fifo" 2>&1
    exec 3<&-
    kill -HUP "$BASHPID"
}

# Each case runs in a fresh subshell with its own state dir. Stubs log to
# $T/calls; $T/current is the "running system".
setup() {
    T=$(mktemp -d)
    : > "$T/calls"
    echo "$PREV" > "$T/current"
}

run_release() {
    (
        PZ_HOST_RELEASE_LIB_ONLY=1
        # shellcheck source=/dev/null
        source "$DEPLOY_DIR/pz-host-release"
        STATE_DIR="$T/state"
        PENDING="$STATE_DIR/pending"
        ROLLBACK_SECS=180
        LOCK_FILE="$T/lock"
        REVERT_RETRY_SECS=0
        REPO_DIR="$T/repo"
        mkdir -p "$REPO_DIR/.git"
        require_root() { :; }
        journal() { echo "journal $*" >> "$T/calls"; }
        git_repo() {
            echo "git $*" >> "$T/calls"
            [[ "$*" != *"merge-base"* || ! -e "$T/not-on-main" ]]
        }
        build_system() { echo "build $SHA" >> "$T/calls"; [[ ! -e "$T/build-fails" ]] && echo "$NEW"; }
        current_system() { cat "$T/current"; }
        activate() {
            echo "activate $1 $2" >> "$T/calls"
            if [[ "$1" == "$NEW" && -e "$T/session-cut" ]]; then cut_session; fi
            if [[ "$1" == "$NEW" && "$2" == test && -e "$T/activate-fails" ]]; then return 1; fi
            if [[ "$1" == "$PREV" && "$2" == test && -e "$T/revert-fails" ]]; then return 1; fi
            # The first revert aborts midway (infra-2#27): stc's error exit, 1
            if [[ "$1" == "$PREV" && "$2" == test && -e "$T/revert-fails-once" ]]; then
                rm -f "$T/revert-fails-once"
                return 1
            fi
            [[ "$2" == test ]] && echo "$1" > "$T/current"
            return 0
        }
        activation_running() { [[ -e "$T/activation-running" ]]; }
        arm_rollback() { echo "arm $SHA" >> "$T/calls"; touch "$T/armed"; }
        disarm_rollback() { echo "disarm" >> "$T/calls"; rm -f "$T/armed"; }
        # systemd's view of the units: $T/armed is a waiting timer, else
        # $T/timer-state (default elapsed); $T/rollback-state (default
        # inactive); $T/systemctl-fails makes every query fail.
        unit_prop() {
            [[ ! -e "$T/systemctl-fails" ]] || return 1
            case "$2" in
                "$ROLLBACK_UNIT.timer")
                    if [[ -e "$T/armed" ]]; then echo waiting; else cat "$T/timer-state" 2>/dev/null || echo elapsed; fi ;;
                "$ROLLBACK_UNIT.service") cat "$T/rollback-state" 2>/dev/null || echo inactive ;;
                "$ACTIVATE_UNIT.service")
                    if [[ -e "$T/activation-running" ]]; then echo active; else echo inactive; fi ;;
                *) return 1 ;;
            esac
        }
        set_profile() { echo "profile $1" >> "$T/calls"; }
        main "$@"
    ) > "$T/out" 2>&1
}

expect_rc() {
    local want="$1" name="$2"
    shift 2
    run_release "$@"
    local rc=$?
    if [[ "$rc" -eq "$want" ]]; then ok; else fail "$name: rc $rc, want $want; output: $(cat "$T/out")"; fi
}

called() { grep -qxF -- "$1" "$T/calls"; }
not_called() { ! grep -qF -- "$1" "$T/calls"; }
check() {
    local name="$1"
    shift
    if "$@"; then ok; else fail "$name: $*; calls: $(tr '\n' '|' < "$T/calls")"; fi
}

# Bad args
setup
expect_rc 64 "no args"
expect_rc 64 "bad sha" "${SHA:0:12}"
expect_rc 64 "unknown verb" frobnicate "$SHA"
SUDO_USER=deploy expect_rc 64 "rollback through sudo" rollback "$SHA"

# Deploy: arm before activating, test (not switch), pending written
setup
expect_rc 0 "deploy" "$SHA"
check "deploy arms" called "arm $SHA"
check "deploy activates test" called "activate $NEW test"
check "deploy does not touch the profile" not_called "profile"
check "deploy arms before activating" bash -c "[[ \$(grep -n '^arm' '$T/calls' | cut -d: -f1) -lt \$(grep -n '^activate' '$T/calls' | cut -d: -f1) ]]"
check "pending written" grep -qx "sha=$SHA" "$T/state/pending"
check "pending prev" grep -qx "prev=$PREV" "$T/state/pending"

# Second deploy while one is pending: busy, nothing built
: > "$T/calls"
expect_rc 75 "deploy while pending" "$SHA2"
check "busy deploy builds nothing" not_called "build"

# Confirm the wrong sha: refused, still pending
expect_rc 65 "confirm wrong sha" confirm "$SHA2"
check "still pending" test -f "$T/state/pending"

# Confirm while the activation unit still runs: busy
touch "$T/activation-running"
expect_rc 75 "confirm during activation" confirm "$SHA"
rm "$T/activation-running"

# Confirm: disarm, profile, boot entry, pending cleared
: > "$T/calls"
expect_rc 0 "confirm" confirm "$SHA"
check "confirm disarms" called "disarm"
check "confirm sets profile" called "profile $NEW"
check "confirm boot entry" called "activate $NEW boot"
check "pending cleared" test ! -e "$T/state/pending"
expect_rc 65 "confirm twice" confirm "$SHA"

# Rollback by timer: re-activates prev, clears pending; later confirm refused
setup
expect_rc 0 "deploy" "$SHA"
expect_rc 0 "rollback" rollback "$SHA"
check "rollback activates prev" called "activate $PREV test"
check "rolled back system" grep -qx "$PREV" "$T/current"
check "rollback clears pending" test ! -e "$T/state/pending"
expect_rc 65 "confirm after rollback" confirm "$SHA"

# Rollback by timer fails: says host state unknown, rc 70
setup
expect_rc 0 "deploy" "$SHA"
touch "$T/revert-fails"
expect_rc 70 "failed rollback" rollback "$SHA"
check "failed rollback journal" grep -q "outcome=rollback-failed,host-state-unknown rc=70" "$T/calls"

# Stale timer (pending is another sha): no-op
setup
expect_rc 0 "deploy" "$SHA"
: > "$T/calls"
expect_rc 0 "stale rollback" rollback "$SHA2"
check "stale rollback activates nothing" not_called "activate"
check "stale rollback keeps pending" test -f "$T/state/pending"

# Activation fails: disarm, revert to prev, nothing pending, rc 1
setup
touch "$T/activate-fails"
expect_rc 1 "failed activation" "$SHA"
check "failed activation reverts" called "activate $PREV test"
check "failed activation disarms" called "disarm"
check "failed activation clears pending" test ! -e "$T/state/pending"
check "failed activation disarms only after the revert" \
    bash -c "[[ \$(grep -nxF 'activate $PREV test' '$T/calls' | cut -d: -f1) -lt \$(grep -nx 'disarm' '$T/calls' | tail -1 | cut -d: -f1) ]]"

# Session lost mid-activation, activation succeeds: pz-host-release still
# finishes; the timer stays armed for the confirm that decides
setup
touch "$T/session-cut"
run_release "$SHA"
check "lost session: deploy finishes" grep -q "outcome=testing rc=0" "$T/calls"
check "lost session: pending for confirm" grep -qx "sha=$SHA" "$T/state/pending"

# Session lost mid-activation, activation fails: still reverted, and the
# journal says so (the old script died at its first write and logged
# "outcome=ok rc=0")
setup
touch "$T/session-cut" "$T/activate-fails"
run_release "$SHA"
check "lost session, failed activation: reverted" called "activate $PREV test"
check "lost session, failed activation: pending cleared" test ! -e "$T/state/pending"
check "lost session, failed activation: journal" grep -q "outcome=activation-failed,rolled-back rc=1" "$T/calls"
check "lost session: never journals ok" not_called "outcome=ok"

# Activation and revert both fail: the timer stays armed and pending stays
# for it to retry; the outcome says the host state is unknown, not "rolled back"
setup
touch "$T/activate-fails" "$T/revert-fails"
expect_rc 70 "failed activation, failed revert" "$SHA"
check "failed revert keeps pending for the timer" test -f "$T/state/pending"
check "failed revert leaves the timer armed" bash -c "[[ \$(grep -nx 'disarm' '$T/calls' | tail -1 | cut -d: -f1) -lt \$(grep -nx 'arm $SHA' '$T/calls' | cut -d: -f1) ]]"
check "failed revert journal says host state unknown" grep -q "outcome=activation-failed,revert-failed,host-state-unknown rc=70" "$T/calls"
check "failed revert tells CI host state unknown" grep -q "host state unknown" "$T/out"
check "failed revert tried 3 times" bash -c "[[ \$(grep -cxF 'activate $PREV test' '$T/calls') -eq 3 ]]"
check "failed revert journals each attempt" bash -c "[[ \$(grep -c 'revert-attempt=[1-3]/3 rc=1' '$T/calls') -eq 3 ]]"

# Session lost, activation fails, the first revert aborts midway (infra-2#27):
# pz-host-release re-activates prev again and reports a rollback
setup
touch "$T/session-cut" "$T/activate-fails" "$T/revert-fails-once"
run_release "$SHA"
check "aborted revert: retried" bash -c "[[ \$(grep -cxF 'activate $PREV test' '$T/calls') -eq 2 ]]"
check "aborted revert: on prev" grep -qx "$PREV" "$T/current"
check "aborted revert: pending cleared" test ! -e "$T/state/pending"
check "aborted revert: journal" grep -q "outcome=activation-failed,rolled-back rc=1" "$T/calls"
check "aborted revert: failed attempt journaled" grep -qx "journal mode=deploy sha=$SHA revert-attempt=1/3 rc=1" "$T/calls"

# Rollback by timer, the first revert aborts midway: retried, rolled back
setup
expect_rc 0 "deploy" "$SHA"
touch "$T/revert-fails-once"
expect_rc 0 "rollback after an aborted revert" rollback "$SHA"
check "timer rollback retried" bash -c "[[ \$(grep -cxF 'activate $PREV test' '$T/calls') -eq 2 ]]"
check "timer rollback journal" grep -q "outcome=rolled-back(no-confirm) rc=0" "$T/calls"
check "timer rollback: failed attempt journaled" grep -qx "journal mode=rollback sha=$SHA revert-attempt=1/3 rc=1" "$T/calls"

# Confirm when the running system is not the new build: refused
setup
expect_rc 0 "deploy" "$SHA"
echo "$PREV" > "$T/current"
expect_rc 65 "confirm wrong system" confirm "$SHA"
check "wrong-system confirm keeps pending for the timer" test -f "$T/state/pending"

# Not on main: refused before building
setup
touch "$T/not-on-main"
expect_rc 65 "not on main" "$SHA"
check "not-on-main builds nothing" not_called "build"
check "not-on-main arms nothing" not_called "arm"

# Build fails: nothing armed or activated
setup
touch "$T/build-fails"
expect_rc 1 "build fails" "$SHA"
check "failed build arms nothing" not_called "arm"
check "failed build activates nothing" not_called "activate"

# Stale pending (infra-2#28): the deploy that wrote it died, or the timer's
# rollback failed; no timer is armed and no activation runs. The host moved
# on by hand. The next deploy says what it found, clears it and proceeds.
OTHER=/nix/store/cccccccccccccccccccccccccccccccc-nixos-system-host-a-other
setup
expect_rc 0 "deploy" "$SHA"
rm "$T/armed"
echo "$OTHER" > "$T/current"
: > "$T/calls"
expect_rc 0 "deploy over a stale pending" "$SHA2"
check "stale pending journaled" called "journal stale pending from $SHA; host on $OTHER"
check "stale pending: new deploy built" called "build $SHA2"
check "stale pending: new deploy activated" called "activate $NEW test"
check "stale pending replaced" grep -qx "sha=$SHA2" "$T/state/pending"
check "stale pending: prev is the running system" grep -qx "prev=$OTHER" "$T/state/pending"
check "stale pending: nothing re-activated from it" not_called "activate $PREV"

# Pending with an armed timer: busy, not stale
setup
expect_rc 0 "deploy" "$SHA"
: > "$T/calls"
expect_rc 75 "deploy while the timer is armed" "$SHA2"
check "armed pending is not stale" not_called "stale"
check "armed pending: nothing built" not_called "build"
check "armed pending kept" grep -qx "sha=$SHA" "$T/state/pending"

# Pending, no timer, activation still running (its pz-host-release died):
# busy, not stale
setup
expect_rc 0 "deploy" "$SHA"
rm "$T/armed"
touch "$T/activation-running"
: > "$T/calls"
expect_rc 75 "deploy while an orphaned activation runs" "$SHA2"
check "pending with a live activation is not stale" not_called "stale"
check "live activation: nothing built" not_called "build"
check "live activation: pending kept" grep -qx "sha=$SHA" "$T/state/pending"

# Pending whose liveness systemd does not settle: busy, never cleared as
# stale. <name> <file to create> [<content>]
expect_live_pending() {
    setup
    expect_rc 0 "deploy" "$SHA"
    rm "$T/armed"
    if [[ $# -eq 3 ]]; then echo "$3" > "$T/$2"; else touch "$T/$2"; fi
    : > "$T/calls"
    expect_rc 75 "deploy, pending: $1" "$SHA2"
    check "$1: not stale" not_called "stale"
    check "$1: nothing built" not_called "build"
    check "$1: pending kept" grep -qx "sha=$SHA" "$T/state/pending"
}
# The timer fired; its rollback waits for the lock or runs.
expect_live_pending "timer running" timer-state running
expect_live_pending "rollback service starting" rollback-state activating
# systemd fails or gives an answer outside the known states.
expect_live_pending "systemctl fails" systemctl-fails
expect_live_pending "timer state unknown" timer-state ""

# Timer gone (dead) and its rollback service failed: stale
setup
expect_rc 0 "deploy" "$SHA"
rm "$T/armed"
echo dead > "$T/timer-state"
echo failed > "$T/rollback-state"
: > "$T/calls"
expect_rc 0 "deploy over a pending whose rollback failed" "$SHA2"
check "failed rollback: stale pending journaled" called "journal stale pending from $SHA; host on $NEW"
check "failed rollback: stale pending replaced" grep -qx "sha=$SHA2" "$T/state/pending"

# Malformed pending: refused, never activated
setup
mkdir -p "$T/state"
printf 'sha=%s\nnew=/tmp/evil\nprev=%s\n' "$SHA" "$PREV" > "$T/state/pending"
expect_rc 65 "malformed pending" confirm "$SHA"
check "malformed pending activates nothing" not_called "activate"

echo "pz-host-release tests: $PASSES passed, $FAILS failed"
[[ "$FAILS" -eq 0 ]]
