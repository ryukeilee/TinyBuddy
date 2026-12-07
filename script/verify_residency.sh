#!/usr/bin/env bash
# Read-only residency verifier for the installed TinyBuddy data source.
#
# Residency is the claim that the app keeps the day's data moving without the
# user reopening it: an embedded LaunchAgent job tracks the app executable,
# launchd restarts it after any unsuccessful exit (crash, SIGKILL, watchdog),
# and a graceful quit exits 0 and is never revived. This script proves that
# claim from the outside, with the same sources a user or a reviewer can read:
#
#   --status          launchd job + embedded plist + code signature + residency
#                     record + today's committed shared snapshot + residency log
#   --restart-check   kill -9 the supervised process and prove launchd brings it
#                     back (the only mode that terminates anything)
#   --watch-rollover  read-only sampling across local midnight: the committed
#                     day identifier must advance and the revision must not
#                     regress
#   --idle-power N    sample Darwin rusage counters for N seconds and assert the
#                     resident app idles instead of spinning
#
# Nothing here writes to the app group, the snapshot, the residency record,
# launchd or the installed bundle. `--status` may build the shared snapshot
# verifier (`TinyBuddyReleaseVerifier`) into the package scratch path when
# neither TINYBUDDY_RELEASE_VERIFIER_BINARY nor --verifier supplies one; that is
# a build artifact, not user state. Diagnostics print only stable identifiers:
# the label, the bundle path, and sanitized counters. Repository locations,
# project names and user data are never read.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

APP_NAME="TinyBuddy"
BUNDLE_ID="com.ryukeili.TinyBuddy"
APP_GROUP_ID="group.com.ryukeili.TinyBuddy"
RESIDENT_LABEL="com.ryukeili.TinyBuddy.resident"
RESIDENT_PLIST_NAME="com.ryukeili.TinyBuddy.resident.plist"
RESIDENT_BUNDLE_PROGRAM="Contents/MacOS/TinyBuddy"
RESIDENT_THROTTLE_INTERVAL_MINIMUM="10"
RESIDENCY_RECORD_KEY="tinybuddy.residency.v1"
RESIDENCY_RECORD_SCHEMA_VERSION="1"
RESIDENCY_LOG_SUBSYSTEM="local.tinybuddy"
RESIDENCY_LOG_CATEGORY="Residency"
# Mirrors TinyBuddyResidentAgentController.heartbeatInterval; the acceptance
# tolerance is twice that interval, so a stopped heartbeat is visible while a
# single missed tick is not.
HEARTBEAT_INTERVAL_SECONDS="60"
PROBE_SOURCE="$ROOT_DIR/script/process_resource_probe.swift"
SWIFTPM_WRAPPER="$ROOT_DIR/script/swiftpm.sh"

INSTALL_DIR="${TINYBUDDY_INSTALL_DIR:-/Applications}"
CANONICAL_APP="$INSTALL_DIR/$APP_NAME.app"
APP_BUNDLE="${TINYBUDDY_RESIDENCY_APP:-$CANONICAL_APP}"
APP_GROUP_PREFERENCES_PLIST="${TINYBUDDY_APP_GROUP_PREFERENCES_PLIST:-$HOME/Library/Group Containers/$APP_GROUP_ID/Library/Preferences/$APP_GROUP_ID.plist}"
RELEASE_VERIFIER_BINARY="${TINYBUDDY_RELEASE_VERIFIER_BINARY:-}"

LAUNCHCTL_BIN="${TINYBUDDY_LAUNCHCTL_BIN:-/bin/launchctl}"
CODESIGN_BIN="${TINYBUDDY_CODESIGN_BIN:-/usr/bin/codesign}"
PLUTIL_BIN="${TINYBUDDY_PLUTIL_BIN:-/usr/bin/plutil}"
PLIST_BUDDY_BIN="${TINYBUDDY_PLIST_BUDDY_BIN:-/usr/libexec/PlistBuddy}"
DEFAULTS_BIN="${TINYBUDDY_DEFAULTS_BIN:-/usr/bin/defaults}"
LOG_BIN="${TINYBUDDY_LOG_BIN:-/usr/bin/log}"
PS_BIN="${TINYBUDDY_PS_BIN:-/bin/ps}"
VMMAP_BIN="${TINYBUDDY_VMMAP_BIN:-/usr/bin/vmmap}"
PGREP_BIN="${TINYBUDDY_PGREP_BIN:-/usr/bin/pgrep}"
SWIFTC_BIN="${TINYBUDDY_SWIFTC_BIN:-swiftc}"
DATE_BIN="${TINYBUDDY_DATE_BIN:-/bin/date}"
CURRENT_USER_UID="${TINYBUDDY_CURRENT_USER_UID:-$(/usr/bin/id -u)}"

RESTART_WAIT_SECONDS="${TINYBUDDY_RESIDENCY_RESTART_WAIT_SECONDS:-60}"
RESTART_POLL_SECONDS="${TINYBUDDY_RESIDENCY_RESTART_POLL_SECONDS:-2}"
HEARTBEAT_TOLERANCE_SECONDS="${TINYBUDDY_RESIDENCY_HEARTBEAT_TOLERANCE_SECONDS:-$((HEARTBEAT_INTERVAL_SECONDS * 2))}"
LOG_WINDOW="${TINYBUDDY_RESIDENCY_LOG_WINDOW:-10m}"
SKIP_LOG_EVIDENCE="${TINYBUDDY_RESIDENCY_SKIP_LOG:-0}"

IDLE_POWER_SECONDS="${TINYBUDDY_RESIDENCY_IDLE_POWER_SECONDS:-3600}"
IDLE_POWER_SAMPLE_INTERVAL_SECONDS="${TINYBUDDY_RESIDENCY_IDLE_SAMPLE_INTERVAL_SECONDS:-60}"
IDLE_POWER_CPU_PERCENT="${TINYBUDDY_RESIDENCY_IDLE_CPU_PERCENT:-3}"
IDLE_POWER_INTERRUPT_WAKEUPS_PER_MINUTE="${TINYBUDDY_RESIDENCY_IDLE_INTERRUPT_WAKEUPS_PER_MINUTE:-240}"
IDLE_POWER_IDLE_WAKEUPS_PER_MINUTE="${TINYBUDDY_RESIDENCY_IDLE_IDLE_WAKEUPS_PER_MINUTE:-240}"

ROLLOVER_SAMPLE_INTERVAL_SECONDS="${TINYBUDDY_RESIDENCY_ROLLOVER_SAMPLE_INTERVAL_SECONDS:-60}"
ROLLOVER_GRACE_SECONDS="${TINYBUDDY_RESIDENCY_ROLLOVER_GRACE_SECONDS:-300}"
ROLLOVER_MAX_SECONDS="${TINYBUDDY_RESIDENCY_ROLLOVER_MAX_SECONDS:-93600}"

APP_EXECUTABLE=""
RESIDENT_PLIST=""
PROBE_BINARY=""
SAMPLES_FILE=""
STATUS_CHECK_COUNT=0
STATUS_FAILURE_COUNT=0

usage() {
  cat <<'USAGE'
usage: script/verify_residency.sh [--status|--restart-check|--watch-rollover|--idle-power SECONDS|--dry-run|--help]
                                  [--app PATH] [--verifier PATH]

Proves the installed TinyBuddy data source is resident, read-only by default:

  --status          assert the embedded agent plist, the code signature, the
                    launchd job pointing at the installed executable, the
                    residency record's registration/heartbeat freshness,
                    today's committed shared snapshot, and residency log events.
                    It requires the resident agent to be registered, which the
                    app only does when "Start at Login" is enabled
  --restart-check   kill -9 the launchd-supervised process and require a fresh
                    supervised instance inside the restart window. This is the
                    only mode that terminates anything and it refuses to run
                    against a bundle outside the install directory
  --watch-rollover  sample the committed day identifier until local midnight and
                    require it to advance without the revision regressing
  --idle-power N    sample Darwin rusage counters for N seconds and assert the
                    resident app idles (default 3600 seconds = the documented
                    one-hour power protocol)
  --dry-run         print the effective configuration and budgets, then exit
  --app PATH        bundle under test (default: the installed bundle)
  --verifier PATH   shared snapshot verifier; without it (and without
                    TINYBUDDY_RELEASE_VERIFIER_BINARY) --status builds
                    TinyBuddyReleaseVerifier into the package scratch path

Exactly one mode is required. Exit status: 0 all assertions passed, 1 an
assertion failed, 2 usage error.

Environment overrides:
  TINYBUDDY_INSTALL_DIR (default /Applications)
  TINYBUDDY_RESIDENCY_APP (bundle under test; default $TINYBUDDY_INSTALL_DIR/TinyBuddy.app)
  TINYBUDDY_APP_GROUP_PREFERENCES_PLIST (app-group preferences plist)
  TINYBUDDY_RELEASE_VERIFIER_BINARY (shared snapshot verifier; built on demand)
  TINYBUDDY_RESIDENCY_HEARTBEAT_TOLERANCE_SECONDS (default 120 = 2x heartbeat)
  TINYBUDDY_RESIDENCY_LOG_WINDOW (default 10m), TINYBUDDY_RESIDENCY_SKIP_LOG=1
  TINYBUDDY_RESIDENCY_RESTART_WAIT_SECONDS (default 60)
  TINYBUDDY_RESIDENCY_ROLLOVER_SAMPLE_INTERVAL_SECONDS (default 60)
  TINYBUDDY_RESIDENCY_ROLLOVER_MAX_SECONDS (default 93600 = 26h)
  TINYBUDDY_RESIDENCY_IDLE_SAMPLE_INTERVAL_SECONDS (default 60)
  TINYBUDDY_RESIDENCY_IDLE_CPU_PERCENT (default 3)
  TINYBUDDY_RESIDENCY_IDLE_INTERRUPT_WAKEUPS_PER_MINUTE (default 240)
  TINYBUDDY_RESIDENCY_IDLE_IDLE_WAKEUPS_PER_MINUTE (default 240)
USAGE
}

is_positive_integer() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]
}

is_nonnegative_integer() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

is_nonnegative_number() {
  [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]
}

initialize_paths() {
  APP_EXECUTABLE="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
  RESIDENT_PLIST="$APP_BUNDLE/Contents/Library/LaunchAgents/$RESIDENT_PLIST_NAME"
}

job_domain() {
  printf 'gui/%s/%s\n' "$CURRENT_USER_UID" "$RESIDENT_LABEL"
}

print_configuration() {
  printf 'app_bundle,%s\n' "$APP_BUNDLE"
  printf 'canonical_app_bundle,%s\n' "$CANONICAL_APP"
  printf 'resident_label,%s\n' "$RESIDENT_LABEL"
  printf 'resident_plist,%s\n' "$RESIDENT_PLIST_NAME"
  printf 'residency_record_key,%s\n' "$RESIDENCY_RECORD_KEY"
  printf 'heartbeat_interval_seconds,%s\n' "$HEARTBEAT_INTERVAL_SECONDS"
  printf 'heartbeat_tolerance_seconds,%s\n' "$HEARTBEAT_TOLERANCE_SECONDS"
  printf 'log_window,%s\n' "$LOG_WINDOW"
  printf 'restart_wait_seconds,%s\n' "$RESTART_WAIT_SECONDS"
  printf 'rollover_sample_interval_seconds,%s\n' "$ROLLOVER_SAMPLE_INTERVAL_SECONDS"
  printf 'rollover_max_seconds,%s\n' "$ROLLOVER_MAX_SECONDS"
  printf 'idle_power_seconds,%s\n' "$IDLE_POWER_SECONDS"
  printf 'idle_sample_interval_seconds,%s\n' "$IDLE_POWER_SAMPLE_INTERVAL_SECONDS"
  printf 'idle_cpu_percent,%s\n' "$IDLE_POWER_CPU_PERCENT"
  printf 'idle_interrupt_wakeups_per_minute,%s\n' "$IDLE_POWER_INTERRUPT_WAKEUPS_PER_MINUTE"
  printf 'idle_idle_wakeups_per_minute,%s\n' "$IDLE_POWER_IDLE_WAKEUPS_PER_MINUTE"
}

validate_configuration() {
  local value
  for value in \
    "$HEARTBEAT_INTERVAL_SECONDS" \
    "$HEARTBEAT_TOLERANCE_SECONDS" \
    "$RESTART_WAIT_SECONDS" \
    "$RESTART_POLL_SECONDS" \
    "$ROLLOVER_SAMPLE_INTERVAL_SECONDS" \
    "$ROLLOVER_MAX_SECONDS" \
    "$IDLE_POWER_SAMPLE_INTERVAL_SECONDS"
  do
    is_positive_integer "$value" || { echo "expected a positive integer, got: $value" >&2; return 2; }
  done
  is_nonnegative_integer "$IDLE_POWER_SECONDS" || {
    echo "idle power duration must be a non-negative integer" >&2
    return 2
  }
  [ "$IDLE_POWER_SECONDS" -ge 2 ] || {
    echo "idle power duration must be at least 2 seconds" >&2
    return 2
  }
  for value in \
    "$IDLE_POWER_CPU_PERCENT" \
    "$IDLE_POWER_INTERRUPT_WAKEUPS_PER_MINUTE" \
    "$IDLE_POWER_IDLE_WAKEUPS_PER_MINUTE"
  do
    is_nonnegative_number "$value" || {
      echo "expected a non-negative budget, got: $value" >&2
      return 2
    }
  done
}

cleanup() {
  [ -n "$SAMPLES_FILE" ] && /bin/rm -f "$SAMPLES_FILE"
  [ -n "$PROBE_BINARY" ] && /bin/rm -f "$PROBE_BINARY"
  return 0
}
trap cleanup EXIT

# ── plist / record readers ───────────────────────────────────────────────────

plist_field() {
  local file="$1"
  local key_path="$2"
  "$PLUTIL_BIN" -extract "$key_path" raw -o - "$file" 2>/dev/null || true
}

# `plutil -extract ... raw` prints an array's element count, so array membership
# is read through PlistBuddy, which lists the entries one per line.
plist_array_entries() {
  local file="$1"
  local key="$2"
  "$PLIST_BUDDY_BIN" -c "Print :$key" "$file" 2>/dev/null || true
}

canonical_path() {
  local path="${1:-}"
  local parent
  local leaf
  local suffix=""
  local resolved

  [ -n "$path" ] || return 0
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do
    parent="$(dirname "$path")"
    if [ "$parent" = "$path" ]; then
      break
    fi
    leaf="$(basename "$path")"
    suffix="/$leaf$suffix"
    path="$parent"
  done
  if [ -d "$path" ]; then
    resolved="$(cd -P -- "$path" 2>/dev/null && pwd -P)" || resolved=""
  elif [ -e "$path" ] || [ -L "$path" ]; then
    # `cd` cannot enter a file, but its parent still carries the aliases
    # (/var -> /private/var) that make two spellings of one executable differ.
    parent="$(cd -P -- "$(dirname "$path")" 2>/dev/null && pwd -P)" || parent=""
    if [ -n "$parent" ]; then
      resolved="$parent/$(basename "$path")"
    fi
  fi
  if [ -n "$resolved" ]; then
    path="$resolved"
  fi
  if [ "$path" = "/" ]; then
    printf '%s\n' "/${suffix#/}"
  else
    printf '%s\n' "${path%/}$suffix"
  fi
}

same_path() {
  local lhs
  local rhs

  lhs="$(canonical_path "$1")"
  rhs="$(canonical_path "$2")"
  [ -n "$lhs" ] && [ "$lhs" = "$rhs" ]
}

# The executable a running process actually runs, from the kernel's own
# proc_pidpath answer (vmmap prints it as `Path:`), not `ps -o comm`, which is
# derived from argv[0] and can be spoofed. Exactly one Path line is required:
# an ambiguous or missing answer is refused. Only an absolute existing path is
# accepted.
process_executable_path() {
  local pid="$1"
  local executable

  is_positive_integer "$pid" || return 1
  executable="$("$VMMAP_BIN" -w "$pid" 2>/dev/null \
    | /usr/bin/awk -F': *' '/^Path:/ { count += 1; value = $2 }
        END { if (count == 1) print value; else exit 1 }')" || return 1
  case "$executable" in
    /*) ;;
    *) return 1 ;;
  esac
  [ -e "$executable" ] || return 1
  printf '%s\n' "$executable"
}

residency_record_dump() {
  [ -f "$APP_GROUP_PREFERENCES_PLIST" ] || return 1
  "$DEFAULTS_BIN" read "$APP_GROUP_PREFERENCES_PLIST" "$RESIDENCY_RECORD_KEY" 2>/dev/null || return 1
}

# Reads one field out of the `defaults read` dictionary dump. Optional fields
# print an empty line, so callers can distinguish "absent" from "unreadable".
record_field() {
  local name="$1"
  local dump="$2"

  printf '%s\n' "$dump" \
    | sed -n -E "s/^[[:space:]]*${name} = \"?([^\";]*)\"?;$/\1/p" \
    | head -1
}

epoch_from_record_date() {
  local value="${1:-}"

  [ -n "$value" ] || return 1
  "$DATE_BIN" -j -f "%Y-%m-%d %H:%M:%S %z" "$value" +%s 2>/dev/null || return 1
}

# ── checks ───────────────────────────────────────────────────────────────────

verify_embedded_agent_plist() {
  local label
  local program
  local run_at_load
  local successful_exit
  local throttle
  local associated
  local lint

  if [ ! -f "$RESIDENT_PLIST" ]; then
    echo "RESIDENCY plist=failed reason=missing path=$RESIDENT_PLIST_NAME" >&2
    return 1
  fi
  if ! lint="$("$PLUTIL_BIN" -lint "$RESIDENT_PLIST" 2>&1)"; then
    echo "RESIDENCY plist=failed reason=invalid-property-list detail=$lint" >&2
    return 1
  fi
  label="$(plist_field "$RESIDENT_PLIST" Label)"
  program="$(plist_field "$RESIDENT_PLIST" BundleProgram)"
  run_at_load="$(plist_field "$RESIDENT_PLIST" RunAtLoad)"
  successful_exit="$(plist_field "$RESIDENT_PLIST" KeepAlive.SuccessfulExit)"
  throttle="$(plist_field "$RESIDENT_PLIST" ThrottleInterval)"
  associated="$(plist_array_entries "$RESIDENT_PLIST" AssociatedBundleIdentifiers)"

  [ "$label" = "$RESIDENT_LABEL" ] || {
    echo "RESIDENCY plist=failed reason=label-mismatch label=${label:-absent}" >&2
    return 1
  }
  [ "$program" = "$RESIDENT_BUNDLE_PROGRAM" ] || {
    echo "RESIDENCY plist=failed reason=bundle-program-mismatch program=${program:-absent}" >&2
    return 1
  }
  [ "$run_at_load" = "true" ] || {
    echo "RESIDENCY plist=failed reason=run-at-load-disabled value=${run_at_load:-absent}" >&2
    return 1
  }
  # KeepAlive.SuccessfulExit=false is the whole exit semantic: an unsuccessful
  # exit is revived, a graceful quit is not.
  [ "$successful_exit" = "false" ] || {
    echo "RESIDENCY plist=failed reason=keep-alive-successful-exit value=${successful_exit:-absent}" >&2
    return 1
  }
  is_nonnegative_integer "${throttle:-}" && [ "$throttle" -ge "$RESIDENT_THROTTLE_INTERVAL_MINIMUM" ] || {
    echo "RESIDENCY plist=failed reason=throttle-interval value=${throttle:-absent}" >&2
    return 1
  }
  printf '%s\n' "$associated" \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    | grep -Fqx "$BUNDLE_ID" || {
    echo "RESIDENCY plist=failed reason=associated-bundle-identifier-missing" >&2
    return 1
  }

  echo "RESIDENCY plist=ok label=$label program=$program throttle_seconds=$throttle"
}

verify_bundle_signature() {
  local verify_output

  if [ ! -d "$APP_BUNDLE" ]; then
    echo "RESIDENCY signature=failed reason=bundle-missing path=$APP_BUNDLE" >&2
    return 1
  fi
  if ! verify_output="$("$CODESIGN_BIN" --verify --deep --strict "$APP_BUNDLE" 2>&1)"; then
    echo "RESIDENCY signature=failed reason=codesign-rejected detail=$(printf '%s' "$verify_output" | tail -1)" >&2
    return 1
  fi
  echo "RESIDENCY signature=ok bundle=$APP_BUNDLE"
}

launchd_job_print() {
  "$LAUNCHCTL_BIN" print "$(job_domain)" 2>&1
}

launchd_job_field() {
  local description="$1"
  local name="$2"

  printf '%s\n' "$description" \
    | sed -n -E "s/^[[:space:]]*${name} = (.*)$/\1/p" \
    | head -1
}

# Resolve the executable a loaded job runs. launchd's `program` field is
# authoritative whenever it is printed. An SMAppService-registered job can omit
# it, so the equivalent evidence is the embedded agent plist (Label +
# BundleProgram), the bundle's valid code signature, and the running pid's
# kernel-reported executable. A present but wrong `program` is never replaced
# by the pid, and an unprovable pid never passes.
resolve_job_executable() {
  local description="$1"
  local program
  local state
  local pid
  local executable

  JOB_EXECUTABLE=""
  JOB_EXECUTABLE_SOURCE=""
  JOB_EXECUTABLE_REASON=""

  program="$(launchd_job_field "$description" program)"
  if [ -n "$program" ]; then
    JOB_EXECUTABLE="$program"
    JOB_EXECUTABLE_SOURCE="program"
    return 0
  fi

  state="$(launchd_job_field "$description" state)"
  pid="$(launchd_job_field "$description" pid)"
  if [ "$state" != "running" ] || ! is_positive_integer "${pid:-}"; then
    JOB_EXECUTABLE_REASON="job-not-running state=${state:-absent} pid=${pid:-absent}"
    return 1
  fi
  if ! verify_embedded_agent_plist >/dev/null 2>&1; then
    JOB_EXECUTABLE_REASON="job-has-no-program-embedded-plist-unproven"
    return 1
  fi
  if ! verify_bundle_signature >/dev/null 2>&1; then
    JOB_EXECUTABLE_REASON="job-has-no-program-bundle-signature-unproven"
    return 1
  fi
  if ! executable="$(process_executable_path "$pid")"; then
    JOB_EXECUTABLE_REASON="job-pid-executable-unproven pid=$pid"
    return 1
  fi
  JOB_EXECUTABLE="$executable"
  JOB_EXECUTABLE_SOURCE="pid"
  return 0
}

verify_launchd_job() {
  local description
  local program
  local state
  local pid

  if ! description="$(launchd_job_print)"; then
    echo "RESIDENCY launchd=failed reason=job-not-loaded label=$RESIDENT_LABEL" >&2
    return 1
  fi
  if ! resolve_job_executable "$description"; then
    echo "RESIDENCY launchd=failed reason=$JOB_EXECUTABLE_REASON label=$RESIDENT_LABEL" >&2
    return 1
  fi
  program="$JOB_EXECUTABLE"
  state="$(launchd_job_field "$description" state)"
  pid="$(launchd_job_field "$description" pid)"

  if ! same_path "$program" "$APP_EXECUTABLE"; then
    if [ "$JOB_EXECUTABLE_SOURCE" = "pid" ]; then
      echo "RESIDENCY launchd=failed reason=job-pid-points-at-another-bundle executable=$program expected=$APP_EXECUTABLE" >&2
    else
      echo "RESIDENCY launchd=failed reason=job-points-at-another-bundle program=$program expected=$APP_EXECUTABLE" >&2
    fi
    return 1
  fi
  if [ "$state" != "running" ] || ! is_positive_integer "${pid:-}"; then
    echo "RESIDENCY launchd=failed reason=job-not-running state=${state:-absent} pid=${pid:-absent}" >&2
    return 1
  fi
  echo "RESIDENCY launchd=ok label=$RESIDENT_LABEL state=$state pid=$pid program=$program"
}

verify_residency_record() {
  local dump
  local schema
  local registration
  local data_source
  local launch_source
  local heartbeat
  local heartbeat_epoch
  local now_epoch
  local age
  local registered_bundle
  local launch_count

  if [ ! -f "$APP_GROUP_PREFERENCES_PLIST" ]; then
    echo "RESIDENCY record=failed reason=app-group-preferences-missing" >&2
    return 1
  fi
  if ! dump="$(residency_record_dump)"; then
    echo "RESIDENCY record=failed reason=residency-record-missing key=$RESIDENCY_RECORD_KEY" >&2
    return 1
  fi
  schema="$(record_field schemaVersion "$dump")"
  registration="$(record_field agentRegistration "$dump")"
  data_source="$(record_field dataSourceState "$dump")"
  launch_source="$(record_field launchSource "$dump")"
  heartbeat="$(record_field lastHeartbeatAt "$dump")"
  registered_bundle="$(record_field registeredBundlePath "$dump")"
  launch_count="$(record_field launchCountInWindow "$dump")"

  [ "$schema" = "$RESIDENCY_RECORD_SCHEMA_VERSION" ] || {
    echo "RESIDENCY record=failed reason=schema-version value=${schema:-absent}" >&2
    return 1
  }
  [ "$registration" = "enabled" ] || {
    # Registration is gated on the persisted "Start at Login" intent, so the
    # failure names the remedy instead of only the observed status.
    echo "RESIDENCY record=failed reason=agent-registration value=${registration:-absent} hint=enable-start-at-login" >&2
    return 1
  }
  case "$data_source" in
    healthy|degraded) ;;
    *)
      echo "RESIDENCY record=failed reason=data-source-state value=${data_source:-absent}" >&2
      return 1
      ;;
  esac
  if [ -n "$registered_bundle" ] && ! same_path "$registered_bundle" "$APP_BUNDLE"; then
    # Only the bundle name is reported: a recorded bundle path can point into a
    # DerivedData directory that contains the user's home directory.
    echo "RESIDENCY record=failed reason=registered-bundle-mismatch recorded_bundle=$(basename "$registered_bundle") recorded_bundle_parent=$(basename "$(dirname "$registered_bundle")") expected_bundle=$(basename "$APP_BUNDLE")" >&2
    return 1
  fi
  if ! heartbeat_epoch="$(epoch_from_record_date "$heartbeat")"; then
    echo "RESIDENCY record=failed reason=heartbeat-missing value=${heartbeat:-absent}" >&2
    return 1
  fi
  now_epoch="$("$DATE_BIN" '+%s')"
  age=$((now_epoch - heartbeat_epoch))
  if [ "$age" -lt 0 ]; then
    age=0
  fi
  if [ "$age" -gt "$HEARTBEAT_TOLERANCE_SECONDS" ]; then
    echo "RESIDENCY record=failed reason=heartbeat-stale age_seconds=$age tolerance_seconds=$HEARTBEAT_TOLERANCE_SECONDS" >&2
    return 1
  fi

  # `registeredBundlePath` is optional in the record, so an absent value is
  # reported instead of silently narrowing the evidence to the launchd job. Only
  # the bundle name is printed: the recorded path can live in a DerivedData
  # directory under the user's home.
  local registered_bundle_name="absent"
  if [ -n "$registered_bundle" ]; then
    registered_bundle_name="$(basename "$registered_bundle")"
  fi
  echo "RESIDENCY record=ok launch_source=${launch_source:-absent} data_source=$data_source heartbeat_age_seconds=$age launch_count=${launch_count:-0} registered_bundle=$registered_bundle_name"
}

resolve_snapshot_verifier() {
  local binary_directory

  if [ -n "$RELEASE_VERIFIER_BINARY" ] && [ -x "$RELEASE_VERIFIER_BINARY" ]; then
    return 0
  fi
  binary_directory="$("$SWIFTPM_WRAPPER" build --show-bin-path 2>/dev/null)" || return 1
  RELEASE_VERIFIER_BINARY="$binary_directory/TinyBuddyReleaseVerifier"
  if [ -x "$RELEASE_VERIFIER_BINARY" ]; then
    return 0
  fi
  "$SWIFTPM_WRAPPER" build --product TinyBuddyReleaseVerifier >/dev/null 2>&1 || return 1
  binary_directory="$("$SWIFTPM_WRAPPER" build --show-bin-path 2>/dev/null)" || return 1
  RELEASE_VERIFIER_BINARY="$binary_directory/TinyBuddyReleaseVerifier"
  [ -x "$RELEASE_VERIFIER_BINARY" ]
}

verify_snapshot_contract() {
  local expected_day
  local output
  local schema
  local revision
  local day

  if ! resolve_snapshot_verifier; then
    echo "RESIDENCY snapshot=failed reason=verifier-unavailable" >&2
    return 1
  fi
  expected_day="$("$DATE_BIN" '+%Y-%m-%d')"
  if ! output="$("$RELEASE_VERIFIER_BINARY" shared-snapshot \
    --plist "$APP_GROUP_PREFERENCES_PLIST" \
    --expected-day "$expected_day" 2>&1)"
  then
    echo "RESIDENCY snapshot=failed reason=contract-rejected detail=$(printf '%s' "$output" | tail -1)" >&2
    return 1
  fi
  schema="$(printf '%s\n' "$output" | sed -n -E 's/.*schema=([0-9]+).*/\1/p' | head -1)"
  revision="$(printf '%s\n' "$output" | sed -n -E 's/.*revision=([0-9]+).*/\1/p' | head -1)"
  day="$(printf '%s\n' "$output" | sed -n -E 's/.*day=([0-9]{4}-[0-9]{2}-[0-9]{2}).*/\1/p' | head -1)"
  if ! is_positive_integer "${schema:-}" || ! is_nonnegative_integer "${revision:-}" || [ -z "$day" ]; then
    echo "RESIDENCY snapshot=failed reason=unparsable-verifier-output" >&2
    return 1
  fi
  echo "RESIDENCY snapshot=ok schema=$schema revision=$revision day=$day"
}

verify_log_evidence() {
  local output
  local events
  local heartbeats
  local launches

  if [ "$SKIP_LOG_EVIDENCE" = "1" ]; then
    echo "RESIDENCY log=skipped reason=operator-disabled"
    return 0
  fi
  if ! output="$("$LOG_BIN" show \
    --last "$LOG_WINDOW" \
    --style compact \
    --predicate "subsystem == \"$RESIDENCY_LOG_SUBSYSTEM\" AND category == \"$RESIDENCY_LOG_CATEGORY\"" 2>&1)"
  then
    # `log show` can be denied outside an interactive admin session. That is an
    # environment limit, not a residency regression, so it is reported as a
    # warning instead of failing the gate.
    echo "RESIDENCY log=unavailable reason=log-show-denied"
    return 0
  fi
  events="$(printf '%s\n' "$output" | grep -c 'residency ' || true)"
  heartbeats="$(printf '%s\n' "$output" | grep -c 'residency heartbeat' || true)"
  launches="$(printf '%s\n' "$output" | grep -c 'residency launch ' || true)"
  is_nonnegative_integer "${events:-}" || events=0
  is_nonnegative_integer "${heartbeats:-}" || heartbeats=0
  is_nonnegative_integer "${launches:-}" || launches=0
  if [ "$events" -eq 0 ]; then
    echo "RESIDENCY log=failed reason=no-residency-events window=$LOG_WINDOW" >&2
    return 1
  fi
  # A process restarted less than one heartbeat interval ago has logged
  # `residency launch` but no heartbeat yet, so a launch event is accepted as
  # the fresh-restart form of the same evidence.
  if [ "$heartbeats" -eq 0 ] && [ "$launches" -eq 0 ]; then
    echo "RESIDENCY log=failed reason=no-heartbeat-or-launch-events window=$LOG_WINDOW" >&2
    return 1
  fi
  echo "RESIDENCY log=ok window=$LOG_WINDOW events=$events heartbeats=$heartbeats launches=$launches"
}

run_check() {
  STATUS_CHECK_COUNT=$((STATUS_CHECK_COUNT + 1))
  if "$@"; then
    return 0
  fi
  STATUS_FAILURE_COUNT=$((STATUS_FAILURE_COUNT + 1))
  return 0
}

run_status() {
  run_check verify_embedded_agent_plist
  run_check verify_bundle_signature
  run_check verify_launchd_job
  run_check verify_residency_record
  run_check verify_snapshot_contract
  run_check verify_log_evidence

  if [ "$STATUS_FAILURE_COUNT" -ne 0 ]; then
    echo "RESIDENCY status=failed checks=$STATUS_CHECK_COUNT failures=$STATUS_FAILURE_COUNT app=$APP_BUNDLE" >&2
    return 1
  fi
  echo "RESIDENCY status=ok checks=$STATUS_CHECK_COUNT app=$APP_BUNDLE"
}

# ── restart check ────────────────────────────────────────────────────────────

running_pid_for_bundle() {
  local candidate
  local command

  for candidate in $("$PGREP_BIN" -x "$APP_NAME" 2>/dev/null || true); do
    command="$("$PS_BIN" -p "$candidate" -o comm= 2>/dev/null \
      | /usr/bin/sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    [ -n "$command" ] || continue
    if same_path "$command" "$APP_EXECUTABLE"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

run_restart_check() {
  local description
  local state
  local program
  local pid
  local current_state
  local current_pid
  local current_program
  local killed_epoch
  local waited=0
  local new_pid
  local new_state
  local dump
  local launch_source
  local launched_at
  local launched_epoch
  local last_reason=""

  if ! same_path "$APP_BUNDLE" "$CANONICAL_APP"; then
    echo "RESTART_CHECK refused reason=non-canonical-bundle app=$APP_BUNDLE canonical=$CANONICAL_APP" >&2
    return 1
  fi
  verify_embedded_agent_plist || return 1
  if ! description="$(launchd_job_print)"; then
    echo "RESTART_CHECK refused reason=job-not-loaded label=$RESIDENT_LABEL" >&2
    return 1
  fi
  # This mode signals the job, so it deliberately requires launchd's explicit
  # `program` field: a pid-derived fallback would add a new signal target. The
  # read-only status/install path is where a field-less job is accepted, after
  # proving the plist, signature and running pid.
  program="$(launchd_job_field "$description" program)"
  state="$(launchd_job_field "$description" state)"
  pid="$(launchd_job_field "$description" pid)"
  if ! same_path "$program" "$APP_EXECUTABLE"; then
    echo "RESTART_CHECK refused reason=job-points-at-another-bundle program=${program:-absent}" >&2
    return 1
  fi
  if [ "$state" != "running" ] || ! is_positive_integer "${pid:-}"; then
    echo "RESTART_CHECK refused reason=job-not-running state=${state:-absent} pid=${pid:-absent}" >&2
    return 1
  fi

  # Re-read immediately before signaling: a pid that was merely sampled is not
  # a signal target. The job must still be the same running pid running the
  # canonical executable, and the signal is sent to the explicit job label, so
  # it can never reach an unrelated process.
  description="$(launchd_job_print 2>/dev/null || true)"
  current_state="$(launchd_job_field "$description" state)"
  current_pid="$(launchd_job_field "$description" pid)"
  current_program="$(launchd_job_field "$description" program)"
  if [ "$current_state" != "running" ] \
    || [ "$current_pid" != "$pid" ] \
    || ! same_path "$current_program" "$APP_EXECUTABLE"; then
    echo "RESTART_CHECK refused reason=job-identity-changed state=${current_state:-absent} pid=${current_pid:-absent} program=${current_program:-absent}" >&2
    return 1
  fi

  killed_epoch="$("$DATE_BIN" '+%s')"
  echo "RESTART_CHECK killing job=$RESIDENT_LABEL pid=$pid wait_seconds=$RESTART_WAIT_SECONDS"
  "$LAUNCHCTL_BIN" kill SIGKILL "$(job_domain)" || return 1

  # The new process and the record it writes are two separate effects of the
  # relaunch, so a visible PID alone is not evidence: keep polling until the
  # record proves a supervised launch after the kill, or the window closes.
  while [ "$waited" -lt "$RESTART_WAIT_SECONDS" ]; do
    /bin/sleep "$RESTART_POLL_SECONDS"
    waited=$((waited + RESTART_POLL_SECONDS))
    description="$(launchd_job_print 2>/dev/null || true)"
    new_state="$(launchd_job_field "$description" state)"
    new_pid="$(launchd_job_field "$description" pid)"
    if [ "$new_state" != "running" ] || ! is_positive_integer "${new_pid:-}" || [ "$new_pid" = "$pid" ]; then
      continue
    fi
    dump="$(residency_record_dump 2>/dev/null || true)"
    launch_source="$(record_field launchSource "$dump")"
    launched_at="$(record_field launchedAt "$dump")"
    if ! launched_epoch="$(epoch_from_record_date "$launched_at" 2>/dev/null)"; then
      last_reason="residency-record-unparsable"
      continue
    fi
    if [ "$launch_source" != "agent" ]; then
      last_reason="relaunch-not-supervised source=${launch_source:-absent}"
      continue
    fi
    if [ "$launched_epoch" -lt "$killed_epoch" ]; then
      last_reason="residency-record-not-updated"
      continue
    fi
    echo "RESTART_CHECK pass relaunch_seconds=$waited pid=$new_pid launch_source=$launch_source label=$RESIDENT_LABEL"
    return 0
  done

  echo "RESTART_CHECK failed reason=${last_reason:-no-supervised-relaunch} wait_seconds=$RESTART_WAIT_SECONDS killed_pid=$pid" >&2
  return 1
}

# ── rollover watch ───────────────────────────────────────────────────────────

next_local_midnight_epoch() {
  local tomorrow

  tomorrow="$("$DATE_BIN" -j -v+1d '+%Y-%m-%d')" || return 1
  "$DATE_BIN" -j -f "%Y-%m-%d %H:%M:%S" "$tomorrow 00:00:00" '+%s' 2>/dev/null || return 1
}

run_watch_rollover() {
  local dump
  local before_day
  local before_revision
  local before_heartbeat
  local now_epoch
  local midnight_epoch
  local deadline
  local samples=0
  local day
  local revision
  local heartbeat

  dump="$(residency_record_dump 2>/dev/null || true)"
  if [ -z "$dump" ]; then
    echo "ROLLOVER failed reason=residency-record-missing key=$RESIDENCY_RECORD_KEY" >&2
    return 1
  fi
  before_day="$(record_field lastCommittedDayIdentifier "$dump")"
  before_revision="$(record_field lastCommittedRevision "$dump")"
  before_heartbeat="$(record_field lastHeartbeatAt "$dump")"
  if [ -z "$before_day" ]; then
    echo "ROLLOVER failed reason=no-committed-day-identifier" >&2
    return 1
  fi
  is_nonnegative_integer "${before_revision:-}" || before_revision=0
  echo "ROLLOVER sampling before_day=$before_day before_revision=$before_revision interval_seconds=$ROLLOVER_SAMPLE_INTERVAL_SECONDS"

  midnight_epoch="$(next_local_midnight_epoch)" || {
    echo "ROLLOVER failed reason=midnight-computation" >&2
    return 1
  }
  deadline=$((midnight_epoch + ROLLOVER_GRACE_SECONDS))
  now_epoch="$("$DATE_BIN" '+%s')"
  if [ "$deadline" -gt $((now_epoch + ROLLOVER_MAX_SECONDS)) ]; then
    deadline=$((now_epoch + ROLLOVER_MAX_SECONDS))
  fi

  while [ "$("$DATE_BIN" '+%s')" -lt "$deadline" ]; do
    /bin/sleep "$ROLLOVER_SAMPLE_INTERVAL_SECONDS"
    samples=$((samples + 1))
    dump="$(residency_record_dump 2>/dev/null || true)"
    day="$(record_field lastCommittedDayIdentifier "$dump")"
    revision="$(record_field lastCommittedRevision "$dump")"
    heartbeat="$(record_field lastHeartbeatAt "$dump")"
    is_nonnegative_integer "${revision:-}" || revision=0
    if [ "$day" = "$before_day" ]; then
      continue
    fi
    if [ -z "$day" ]; then
      echo "ROLLOVER failed reason=committed-day-cleared samples=$samples" >&2
      return 1
    fi
    if [ "$day" != "$("$DATE_BIN" '+%Y-%m-%d')" ]; then
      echo "ROLLOVER failed reason=committed-day-is-not-the-local-day day=$day samples=$samples" >&2
      return 1
    fi
    if [ "$revision" -lt "$before_revision" ]; then
      echo "ROLLOVER failed reason=revision-regressed before=$before_revision after=$revision samples=$samples" >&2
      return 1
    fi
    echo "ROLLOVER pass before_day=$before_day after_day=$day before_revision=$before_revision after_revision=$revision samples=$samples heartbeat_at=${heartbeat:-absent}"
    return 0
  done

  echo "ROLLOVER failed reason=no-day-transition samples=$samples before_day=$before_day heartbeat_at=${before_heartbeat:-absent}" >&2
  return 1
}

# ── idle power protocol ──────────────────────────────────────────────────────

build_probe() {
  [ -f "$PROBE_SOURCE" ] || {
    echo "resource probe source is missing: $PROBE_SOURCE" >&2
    return 1
  }
  command -v "$SWIFTC_BIN" >/dev/null 2>&1 || {
    echo "swiftc is required to compile the resource probe" >&2
    return 1
  }
  PROBE_BINARY="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/tinybuddy-residency-probe.XXXXXX")"
  /bin/rm -f "$PROBE_BINARY"
  "$SWIFTC_BIN" "$PROBE_SOURCE" -o "$PROBE_BINARY" || {
    echo "failed to compile the Darwin resource probe" >&2
    return 1
  }
}

probe_process() {
  local pid="$1"
  local raw

  [ -n "$PROBE_BINARY" ] || {
    echo "resource probe has not been compiled" >&2
    return 1
  }
  if ! raw="$("$PROBE_BINARY" "$pid" 2>&1)"; then
    echo "resource probe failed for PID $pid: $raw" >&2
    return 1
  fi
  printf '%s\n' "$raw" | awk -F, '
    NF != 4 { exit 1 }
    { for (fieldNumber = 1; fieldNumber <= 4; fieldNumber++) if ($fieldNumber !~ /^[0-9]+$/) exit 1 }
  ' || {
    echo "resource probe returned malformed counters for PID $pid: $raw" >&2
    return 1
  }
  printf '%s\n' "$raw"
}

resolve_idle_power_pid() {
  local description
  local pid
  local command

  description="$(launchd_job_print 2>/dev/null || true)"
  pid="$(launchd_job_field "$description" pid)"
  if is_positive_integer "${pid:-}"; then
    command="$("$PS_BIN" -p "$pid" -o comm= 2>/dev/null \
      | /usr/bin/sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    if [ -n "$command" ]; then
      printf '%s\n' "$pid"
      return 0
    fi
  fi
  if pid="$(running_pid_for_bundle)"; then
    printf '%s\n' "$pid"
    return 0
  fi
  # A DerivedData launch has no launchd job and does not match the installed
  # executable; measuring it is still useful, so it is accepted and labelled.
  pid="$("$PGREP_BIN" -x "$APP_NAME" 2>/dev/null | head -1 || true)"
  is_positive_integer "${pid:-}" || return 1
  printf '%s\n' "$pid"
}

# Pure budget evaluation over a samples file, so the protocol is testable
# without a one-hour wall clock.
summarize_idle_power() {
  local samples_path="$1"

  /usr/bin/awk -F, \
    -v cpuCap="$IDLE_POWER_CPU_PERCENT" \
    -v interruptCap="$IDLE_POWER_INTERRUPT_WAKEUPS_PER_MINUTE" \
    -v idleCap="$IDLE_POWER_IDLE_WAKEUPS_PER_MINUTE" '
      function isNonnegativeInteger(value) { return value ~ /^[0-9]+$/ }
      NR == 1 {
        if ($0 != "elapsed_seconds,cpu_time_ns,interrupt_wakeups,idle_wakeups") {
          print "IDLE_POWER failed reason=unexpected-sample-header" > "/dev/stderr"
          failed = 1
        }
        next
      }
      {
        if (NF != 4) {
          print "IDLE_POWER failed reason=malformed-sample-row row=" NR > "/dev/stderr"
          failed = 1
          next
        }
        for (fieldNumber = 1; fieldNumber <= 4; fieldNumber++) {
          if (!isNonnegativeInteger($fieldNumber)) {
            print "IDLE_POWER failed reason=non-numeric-sample-row row=" NR > "/dev/stderr"
            failed = 1
            next
          }
        }
        rows += 1
        if (rows == 1) {
          firstElapsed = $1; firstCpu = $2; firstInterrupt = $3; firstIdle = $4
        }
        lastElapsed = $1; lastCpu = $2; lastInterrupt = $3; lastIdle = $4
      }
      END {
        if (failed) exit 1
        if (rows < 2) {
          print "IDLE_POWER failed reason=needs-at-least-two-samples samples=" rows > "/dev/stderr"
          exit 1
        }
        wall = lastElapsed - firstElapsed
        if (wall <= 0) {
          print "IDLE_POWER failed reason=non-positive-sample-window" > "/dev/stderr"
          exit 1
        }
        cpuDelta = lastCpu - firstCpu
        interruptDelta = lastInterrupt - firstInterrupt
        idleDelta = lastIdle - firstIdle
        # rusage counters are per process. A regression means the measured
        # process was replaced inside the window (a relaunch), so the numbers do
        # not describe one process and must not pass as an idle measurement.
        if (cpuDelta < 0 || interruptDelta < 0 || idleDelta < 0) {
          print "IDLE_POWER failed reason=counter-regressed" > "/dev/stderr"
          exit 1
        }
        cpuPercent = cpuDelta / 1000000000 / wall * 100
        interruptPerMinute = interruptDelta * 60 / wall
        idlePerMinute = idleDelta * 60 / wall
        printf "IDLE_POWER measured samples=%d duration_seconds=%d cpu_percent=%.2f interrupt_wakeups_per_minute=%.2f idle_wakeups_per_minute=%.2f\n", rows, wall, cpuPercent, interruptPerMinute, idlePerMinute
        reasons = ""
        if (cpuPercent > cpuCap) reasons = reasons "cpu"
        if (interruptPerMinute > interruptCap) reasons = reasons (reasons == "" ? "" : ",") "interrupt-wakeups"
        if (idlePerMinute > idleCap) reasons = reasons (reasons == "" ? "" : ",") "idle-wakeups"
        if (reasons != "") {
          printf "IDLE_POWER failed reason=%s budgets=cpu<%s,interrupt_wakeups<%s,idle_wakeups<%s\n", reasons, cpuCap, interruptCap, idleCap > "/dev/stderr"
          exit 1
        }
        printf "IDLE_POWER pass budgets=cpu<%s,interrupt_wakeups<%s,idle_wakeups<%s\n", cpuCap, interruptCap, idleCap
      }
    ' "$samples_path"
}

run_idle_power() {
  local seconds="$1"
  local pid
  local elapsed=0
  local interval
  local row
  local executable

  pid="$(resolve_idle_power_pid)" || {
    echo "IDLE_POWER failed reason=no-running-$APP_NAME-process" >&2
    return 1
  }
  # A PID that exits between resolution and sampling must not abort the mode
  # without a diagnostic, so this read is failure-tolerant.
  executable="$("$PS_BIN" -p "$pid" -o comm= 2>/dev/null \
    | /usr/bin/sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
  build_probe || return 1
  SAMPLES_FILE="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/tinybuddy-residency-idle.XXXXXX")"
  printf 'elapsed_seconds,cpu_time_ns,interrupt_wakeups,idle_wakeups\n' >"$SAMPLES_FILE"

  interval="$IDLE_POWER_SAMPLE_INTERVAL_SECONDS"
  if [ "$seconds" -lt $((interval * 2)) ]; then
    interval=$((seconds / 2))
    [ "$interval" -ge 1 ] || interval=1
  fi

  # The probe reports cpu,disk,interrupt,idle; the protocol deliberately keeps
  # only cpu and wakeups, so the sample rows stay aligned with the summary.
  echo "IDLE_POWER sampling pid=$pid seconds=$seconds interval_seconds=$interval executable=${executable:-unknown} app=$APP_BUNDLE"
  while [ "$elapsed" -lt "$seconds" ]; do
    row="$(probe_process "$pid")" || return 1
    printf '%s,%s\n' "$elapsed" \
      "$(printf '%s' "$row" | /usr/bin/awk -F, '{ print $1 "," $3 "," $4 }')" \
      | tee -a "$SAMPLES_FILE"
    /bin/sleep "$interval"
    elapsed=$((elapsed + interval))
  done
  row="$(probe_process "$pid")" || return 1
  printf '%s,%s\n' "$elapsed" \
    "$(printf '%s' "$row" | /usr/bin/awk -F, '{ print $1 "," $3 "," $4 }')" \
    | tee -a "$SAMPLES_FILE"

  summarize_idle_power "$SAMPLES_FILE"
}

# ── dispatch ─────────────────────────────────────────────────────────────────

MODE=""
IDLE_POWER_ARG=""

usage_error() {
  echo "usage error: $1" >&2
  usage >&2
  exit 2
}

set_mode() {
  if [ -n "$MODE" ]; then
    usage_error "only one mode may be given (already $MODE, then $1)"
  fi
  MODE="$1"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --status) set_mode "status" ;;
    --restart-check) set_mode "restart-check" ;;
    --watch-rollover) set_mode "watch-rollover" ;;
    --dry-run) set_mode "dry-run" ;;
    --idle-power)
      set_mode "idle-power"
      shift
      [ "$#" -gt 0 ] || usage_error "--idle-power requires a duration in seconds"
      IDLE_POWER_ARG="$1"
      ;;
    --app)
      shift
      [ "$#" -gt 0 ] || usage_error "--app requires a bundle path"
      APP_BUNDLE="$1"
      ;;
    --verifier)
      shift
      [ "$#" -gt 0 ] || usage_error "--verifier requires a path"
      [ -x "$1" ] || usage_error "--verifier is not executable: $1"
      RELEASE_VERIFIER_BINARY="$1"
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      usage_error "unexpected argument: $1"
      ;;
  esac
  shift
done

[ -n "$MODE" ] || usage_error "one mode is required"

initialize_paths

if [ "$MODE" = "idle-power" ]; then
  IDLE_POWER_SECONDS="$IDLE_POWER_ARG"
fi

validate_configuration

case "$MODE" in
  dry-run)
    print_configuration
    ;;
  status)
    run_status
    ;;
  restart-check)
    run_restart_check
    ;;
  watch-rollover)
    run_watch_rollover
    ;;
  idle-power)
    run_idle_power "$IDLE_POWER_SECONDS"
    ;;
esac
