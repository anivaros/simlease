#!/usr/bin/env bash
# Runs simlease against a fake `xcrun simctl` in a throwaway state directory.
# Usage: test/run.sh [bash binary]   the default is the bash on PATH
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASH_BIN="${1:-bash}"
SE=com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation
PRO=com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro
PRO_MAX=com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max
LATEST=com.apple.CoreSimulator.SimRuntime.iOS-27-1
OLDER=com.apple.CoreSimulator.SimRuntime.iOS-27-0

passed=0
failed=0

setup() {
  WORK="$(mktemp -d "$RUN_DIR/test.XXXXXX")"
  export STUB_DIR="$WORK/stub"
  export SIMLEASE_STATE_DIR="$WORK/state"
  export SIMLEASE_CONFIG="$WORK/config.json"
  export SIMLEASE_BOOTSTATUS_TIMEOUT=2
  export PREP_LOG="$WORK/prep.log"
  export SIMLEASE_RESTART_PAUSE_SECONDS=0
  export SIMLEASE_SIM_DEVICES_DIR="$WORK/devices"
  export SIMLEASE_SIM_LOGS_DIR="$WORK/simlogs"
  mkdir -p "$STUB_DIR" "$WORK/bin"
  : > "$STUB_DIR/calls.log"
  cp "$ROOT/test/stub/xcrun" "$WORK/bin/xcrun"
  printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/open"
  chmod +x "$WORK/bin/xcrun" "$WORK/bin/open"
  export PATH="$WORK/bin:$ORIGINAL_PATH"
  unset STUB_BOOTSTATUS_HANG STUB_PROBE_FAIL STUB_ERASE_FAIL STUB_SHUTDOWN_FAIL STUB_SHUTDOWN_FAIL_AFTER_STATE STUB_SHUTDOWN_HANG STUB_SHUTDOWN_HANG_AFTER_STATE STUB_LIST_FAIL SIMLEASE_PREPARE_TIMEOUT
  jq '.pools.test.auto_create = false | .pools.test.max_devices = 3' "$ROOT/config.example.json" > "$SIMLEASE_CONFIG"
  printf '%s\n' \
    "SE-1	iPhone SE 1	$SE	$LATEST	Shutdown" \
    "SE-2	iPhone SE 2	$SE	$LATEST	Shutdown" \
    "SE-OLD	iPhone SE 9	$SE	$OLDER	Shutdown" \
    "PROMAX-1	iPhone 17 Pro Max	$PRO_MAX	$LATEST	Shutdown" \
    "PRO-1	iPhone 17 Pro 1	$PRO	$LATEST	Shutdown" \
    "SE-XCODE	iPhone SE (3rd generation)	$SE	$LATEST	Shutdown" \
    "SE-COPY	iPhone SE 1 copy	$SE	$LATEST	Shutdown" \
    > "$STUB_DIR/devices.tsv"
}

teardown() {
  rm -rf "$WORK"
}

sl() { SIMLEASE_SESSION="${OWNER:-me}" "$BASH_BIN" "$ROOT/bin/simlease" "$@"; }

state_of() { awk -F'\t' -v udid="$1" '$1 == udid { print $5 }' "$STUB_DIR/devices.tsv"; }

set_state() {
  awk -F'\t' -v OFS='\t' -v udid="$1" -v state="$2" '$1 == udid { $5 = state } { print }' "$STUB_DIR/devices.tsv" > "$STUB_DIR/t"
  mv "$STUB_DIR/t" "$STUB_DIR/devices.tsv"
}

lease() { printf '%s/leases/%s.json' "$SIMLEASE_STATE_DIR" "$1"; }

age_lease() {
  jq '.heartbeat_at = 1' "$(lease "$1")" > "$WORK/t" && mv "$WORK/t" "$(lease "$1")"
}

heartbeat_of() { jq .heartbeat_at "$(lease "$1")"; }

edit_config() { jq "$@" "$SIMLEASE_CONFIG" > "$WORK/t" && mv "$WORK/t" "$SIMLEASE_CONFIG"; }

sticky_pool() { edit_config '.pools.test.sticky = true'; }

erase_pool() { edit_config '.pools.test.on_owner_change = "erase"'; }

set_prepare() { edit_config --arg cmd "$1" '.pools.test.prepare = $cmd'; }

# Logs "<event> <udid> <purpose>" and prints noise that must not reach acquire's stdout.
PREP_RECORDER='echo "$SIMLEASE_POOL_EVENT $SIMLEASE_UDID $SIMLEASE_PURPOSE" >> "$PREP_LOG"; echo noise'

calls_of() { grep -cx "simctl $1" "$STUB_DIR/calls.log" || true; }

last_line_of() { grep -nx "simctl $1" "$STUB_DIR/calls.log" | tail -1 | cut -d: -f1; }

last_owner_of() { cat "$SIMLEASE_STATE_DIR/last/$1"; }

expect() {
  local description="$1"
  shift
  if "$@"; then
    return 0
  fi
  echo "    expected: $description" >&2
  return 1
}

# Each test has its own WORK folder, stub and state, so tests run in parallel.
# The result goes to $RESULTS/<name>: "ok" or "FAIL" and the indented log.
run_test() {
  local name="$1"
  local rc=0
  setup
  # Not under `||`: bash ignores set -e in a subshell on the left of a list.
  ( set -e; "$name" ) > "$WORK/out.log" 2>&1
  rc=$?
  if (( rc == 0 )); then
    echo "ok   $name" > "$RESULTS/$name"
  else
    { echo "FAIL $name"; sed 's/^/    /' "$WORK/out.log"; } > "$RESULTS/$name"
  fi
  teardown
}

test_version_and_help() {
  sl version | grep -q '^simlease [0-9]'
  sl help 2>&1 | grep -q 'simlease acquire'
  local rc=0
  sl bogus >/dev/null 2>&1 || rc=$?
  expect "unknown command exits 2" [ "$rc" = 2 ]
}

test_missing_config_is_a_config_error() {
  local rc=0
  SIMLEASE_CONFIG="$WORK/nope.json" sl status >/dev/null 2>&1 || rc=$?
  expect "exit 2" [ "$rc" = 2 ]
}

test_acquire_boots_and_leases_on_latest_runtime() {
  local udid
  udid="$(sl acquire --purpose test)"
  expect "first SE on latest runtime" [ "$udid" = SE-1 ]
  expect "device booted" [ "$(state_of SE-1)" = Booted ]
  expect "lease owner recorded" [ "$(jq -r .owner "$(lease SE-1)")" = me ]
  expect "older runtime untouched" [ "$(state_of SE-OLD)" = Shutdown ]
}

test_acquire_prefers_already_booted_device() {
  set_state SE-2 Booted
  expect "booted device first" [ "$(sl acquire --purpose test)" = SE-2 ]
}

test_visual_pool_matches_exact_model() {
  expect "17 Pro, never Pro Max" [ "$(sl acquire --purpose visual)" = PRO-1 ]
}

test_pool_takes_only_prefix_and_number_names() {
  set_state SE-XCODE Booted
  set_state SE-COPY Booted
  sl acquire --purpose test --count 2 >/dev/null
  expect "Xcode default device not leased" [ ! -f "$(lease SE-XCODE)" ]
  expect "copied device not leased" [ ! -f "$(lease SE-COPY)" ]
  expect "SE 1 leased" [ -f "$(lease SE-1)" ]
  expect "SE 2 leased" [ -f "$(lease SE-2)" ]
}

test_reclaim_unleased_refuses_device_outside_pool() {
  set_state SE-XCODE Booted
  mkdir -p "$SIMLEASE_STATE_DIR/booted"
  echo 1 > "$SIMLEASE_STATE_DIR/booted/SE-XCODE"
  local rc=0
  sl reclaim-unleased --purpose test SE-XCODE >/dev/null 2>&1 || rc=$?
  expect "exit 2" [ "$rc" = 2 ]
  expect "Xcode default device still booted" [ "$(state_of SE-XCODE)" = Booted ]
}

test_count_and_destination_output() {
  local out
  out="$(sl acquire --purpose test --count 2 --print destination)"
  expect "two destinations" [ "$out" = "platform=iOS Simulator,id=SE-1
platform=iOS Simulator,id=SE-2" ]
}

test_exhausted_pool_exits_3_without_leftover_leases() {
  OWNER=other sl acquire --purpose test >/dev/null
  local rc=0
  sl acquire --purpose test --count 2 >/dev/null 2>&1 || rc=$?
  expect "exit 3" [ "$rc" = 3 ]
  expect "partial lease released" [ ! -f "$(lease SE-2)" ]
  expect "other session keeps its lease" [ -f "$(lease SE-1)" ]
}

test_live_lease_is_never_handed_out_twice() {
  OWNER=a sl acquire --purpose test >/dev/null
  expect "second session gets the next device" [ "$(OWNER=b sl acquire --purpose test)" = SE-2 ]
}

test_release_shuts_down_test_device() {
  sl acquire --purpose test >/dev/null
  sl release SE-1
  expect "lease removed" [ ! -f "$(lease SE-1)" ]
  expect "device shut down" [ "$(state_of SE-1)" = Shutdown ]
}

fill_device_folders() {
  local data="$SIMLEASE_SIM_DEVICES_DIR/$1/data" path
  for path in tmp/a.log Library/Logs/b.log var/db/diagnostics/c var/db/uuidtext/d \
    Containers/Data/Application/APP/tmp/e Containers/Data/Application/APP/Documents/keep \
    Library/Preferences/keep.plist; do
    mkdir -p "$data/$(dirname "$path")"
    echo x > "$data/$path"
  done
  mkdir -p "$SIMLEASE_SIM_LOGS_DIR/$1"
  echo x > "$SIMLEASE_SIM_LOGS_DIR/$1/system.log"
}

scratch_files_of() {
  find "$SIMLEASE_SIM_DEVICES_DIR/$1/data/tmp" "$SIMLEASE_SIM_DEVICES_DIR/$1/data/Library/Logs" \
    "$SIMLEASE_SIM_DEVICES_DIR/$1/data/var/db" "$SIMLEASE_SIM_DEVICES_DIR/$1/data/Containers/Data/Application/APP/tmp" \
    "$SIMLEASE_SIM_LOGS_DIR/$1" -type f 2>/dev/null
}

test_release_cleans_logs_and_tmp_but_keeps_app_data() {
  fill_device_folders SE-1
  sl acquire --purpose test >/dev/null
  sl release SE-1
  expect "no logs or temp files left" [ -z "$(scratch_files_of SE-1)" ]
  expect "app documents kept" [ -f "$SIMLEASE_SIM_DEVICES_DIR/SE-1/data/Containers/Data/Application/APP/Documents/keep" ]
  expect "settings kept" [ -f "$SIMLEASE_SIM_DEVICES_DIR/SE-1/data/Library/Preferences/keep.plist" ]
}

test_failed_shutdown_is_cleaned_by_a_later_gc() {
  local rc=0
  set_state SE-1 Booted
  fill_device_folders SE-1
  sl acquire --purpose test >/dev/null
  export STUB_SHUTDOWN_FAIL=1
  sl release SE-1 2>/dev/null || rc=$?
  expect "release stays successful after shutdown failure" [ "$rc" = 0 ]
  expect "logs of the still booted device kept" [ -n "$(scratch_files_of SE-1)" ]
  expect "boot marker set for a later sweep" [ -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  rc=0
  sl gc >/dev/null 2>&1 || rc=$?
  expect "gc tolerates failed shutdown" [ "$rc" = 0 ]
  expect "gc keeps the boot marker" [ -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "gc keeps logs of the still booted device" [ -n "$(scratch_files_of SE-1)" ]
  unset STUB_SHUTDOWN_FAIL
  set_state SE-1 Shutdown
  sl gc >/dev/null 2>&1
  expect "gc cleans the device once it is off" [ -z "$(scratch_files_of SE-1)" ]
  expect "boot marker cleared" [ ! -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
}

test_release_and_gc_keep_best_effort_after_shutdown_error() {
  local rc=0
  sl acquire --purpose test >/dev/null
  fill_device_folders SE-1
  export STUB_SHUTDOWN_FAIL_AFTER_STATE=1
  sl release SE-1 >/dev/null 2>&1 || rc=$?
  expect "release stays successful after shutdown error" [ "$rc" = 0 ]
  expect "release cleans device that is off" [ "$(state_of SE-1)" = Shutdown ]
  expect "release clears boot marker" [ ! -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "release cleans logs and temp files" [ -z "$(scratch_files_of SE-1)" ]

  sl acquire --purpose test >/dev/null
  rm "$(lease SE-1)"
  fill_device_folders SE-1
  rc=0
  sl gc >/dev/null 2>&1 || rc=$?
  expect "gc stays successful after shutdown error" [ "$rc" = 0 ]
  expect "gc cleans device that is off" [ "$(state_of SE-1)" = Shutdown ]
  expect "gc clears boot marker" [ ! -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "gc cleans logs and temp files" [ -z "$(scratch_files_of SE-1)" ]
}

test_release_does_not_mark_hand_made_device_for_deletion() {
  sl acquire --purpose test >/dev/null
  sl release SE-1
  expect "no created marker" [ ! -e "$SIMLEASE_STATE_DIR/created/SE-1" ]
}

test_release_refuses_foreign_lease() {
  OWNER=other sl acquire --purpose test >/dev/null
  local rc=0
  sl release SE-1 >/dev/null 2>&1 || rc=$?
  expect "exit 4" [ "$rc" = 4 ]
  expect "lease kept" [ -f "$(lease SE-1)" ]
  sl release --force SE-1
  expect "--force releases" [ ! -f "$(lease SE-1)" ]
}

test_release_all_mine_only_touches_my_leases() {
  sl acquire --purpose test >/dev/null
  OWNER=other sl acquire --purpose test >/dev/null
  sl release --all-mine
  expect "mine released" [ ! -f "$(lease SE-1)" ]
  expect "other kept" [ -f "$(lease SE-2)" ]
}

keep_visual_booted() {
  jq '.pools.visual.release = "keep-booted"' "$SIMLEASE_CONFIG" > "$WORK/t" && mv "$WORK/t" "$SIMLEASE_CONFIG"
}

test_visual_release_shuts_down_device_by_default() {
  sl acquire --purpose visual >/dev/null
  sl release PRO-1
  expect "visual device shut down" [ "$(state_of PRO-1)" = Shutdown ]
}

test_keep_booted_release_keeps_device_booted() {
  keep_visual_booted
  sl acquire --purpose visual >/dev/null
  sl release PRO-1
  expect "visual device stays booted" [ "$(state_of PRO-1)" = Booted ]
}

test_heartbeat_extends_only_own_lease() {
  sl acquire --purpose test >/dev/null
  age_lease SE-1
  sl heartbeat SE-1
  expect "heartbeat refreshed" [ "$(jq .heartbeat_at "$(lease SE-1)")" -gt 1 ]
  local rc=0
  OWNER=other sl heartbeat SE-1 >/dev/null 2>&1 || rc=$?
  expect "foreign heartbeat refused" [ "$rc" = 4 ]
}

test_gc_reclaims_stale_test_lease() {
  OWNER=dead sl acquire --purpose test >/dev/null
  age_lease SE-1
  sl gc >/dev/null 2>&1
  expect "stale lease removed" [ ! -f "$(lease SE-1)" ]
  expect "device shut down" [ "$(state_of SE-1)" = Shutdown ]
}

test_gc_keeps_live_lease() {
  OWNER=alive sl acquire --purpose test >/dev/null
  sl gc >/dev/null 2>&1
  expect "live lease kept" [ -f "$(lease SE-1)" ]
  expect "device still booted" [ "$(state_of SE-1)" = Booted ]
}

test_gc_keeps_stale_keep_booted_lease_unless_aggressive() {
  keep_visual_booted
  OWNER=dead sl acquire --purpose visual >/dev/null
  age_lease PRO-1
  sl gc >/dev/null 2>&1
  expect "visual lease kept" [ -f "$(lease PRO-1)" ]
  sl gc --aggressive >/dev/null 2>&1
  expect "--aggressive reclaims it" [ ! -f "$(lease PRO-1)" ]
}

fake_ps() {
  printf '%s\n' "$@" > "$WORK/ps.txt"
  printf '#!/bin/sh\ncat "%s"\n' "$WORK/ps.txt" > "$WORK/bin/ps"
  chmod +x "$WORK/bin/ps"
}

test_gc_reclaims_abandoned_device_with_running_app() {
  OWNER=dead sl acquire --purpose test >/dev/null
  sl acquire --purpose test >/dev/null
  rm "$(lease SE-2)"
  age_lease SE-1
  fill_device_folders SE-1
  fill_device_folders SE-2
  fake_ps "/Users/x/Library/Developer/CoreSimulator/Devices/SE-1/data/Containers/Bundle/Application/A/App.app/App" \
    "/Users/x/Library/Developer/CoreSimulator/Devices/SE-2/data/Containers/Bundle/Application/B/App.app/App"
  sl gc >/dev/null 2>&1
  expect "stale lease reclaimed" [ "$(state_of SE-1)" = Shutdown ]
  expect "reclaimed device cleaned" [ -z "$(scratch_files_of SE-1)" ]
  expect "unleased device swept" [ "$(state_of SE-2)" = Shutdown ]
  expect "swept device cleaned" [ -z "$(scratch_files_of SE-2)" ]
}

test_reclaim_unleased_cleans_device() {
  sl acquire --purpose test >/dev/null
  rm "$(lease SE-1)"
  fill_device_folders SE-1
  sl reclaim-unleased --purpose test SE-1 >/dev/null 2>&1
  expect "device shut down" [ "$(state_of SE-1)" = Shutdown ]
  expect "device cleaned" [ -z "$(scratch_files_of SE-1)" ]
}

test_reclaim_unleased_reports_shutdown_error() {
  sl acquire --purpose test >/dev/null
  rm "$(lease SE-1)"
  fill_device_folders SE-1
  export STUB_SHUTDOWN_FAIL=1
  local rc=0
  sl reclaim-unleased --purpose test SE-1 >"$WORK/out" 2>"$WORK/err" || rc=$?
  expect "shutdown failure exit code preserved" [ "$rc" = 1 ]
  expect "device remains booted" [ "$(state_of SE-1)" = Booted ]
  expect "boot marker retained" [ -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "reclaim lock released" [ ! -d "$SIMLEASE_STATE_DIR/locks/SE-1" ]
  expect "device data kept" [ -n "$(scratch_files_of SE-1)" ]
  expect "failure reported" grep -q 'could not shut down SE-1' "$WORK/err"
  expect "success not reported" test -z "$(grep 'reclaimed unleased' "$WORK/err")"
}

test_reclaim_unleased_reports_shutdown_timeout() {
  sl acquire --purpose test >/dev/null
  rm "$(lease SE-1)"
  fill_device_folders SE-1
  export STUB_SHUTDOWN_HANG=1
  local rc=0
  SIMLEASE_SIMCTL_TIMEOUT=1 sl reclaim-unleased --purpose test SE-1 >"$WORK/out" 2>"$WORK/err" || rc=$?
  expect "shutdown timeout exit code preserved" [ "$rc" = 124 ]
  expect "device remains booted" [ "$(state_of SE-1)" = Booted ]
  expect "boot marker retained" [ -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "reclaim lock released" [ ! -d "$SIMLEASE_STATE_DIR/locks/SE-1" ]
  expect "device data kept" [ -n "$(scratch_files_of SE-1)" ]
  expect "failure reported" grep -q 'could not shut down SE-1' "$WORK/err"
  expect "success not reported" test -z "$(grep 'reclaimed unleased' "$WORK/err")"
}

test_reclaim_unleased_reports_shutdown_error_after_state_change() {
  sl acquire --purpose test >/dev/null
  rm "$(lease SE-1)"
  fill_device_folders SE-1
  export STUB_SHUTDOWN_FAIL_AFTER_STATE=1
  local rc=0
  sl reclaim-unleased --purpose test SE-1 >"$WORK/out" 2>"$WORK/err" || rc=$?
  expect "shutdown error exit code preserved after state change" [ "$rc" = 1 ]
  expect "device reports Shutdown" [ "$(state_of SE-1)" = Shutdown ]
  expect "device state checked after shutdown" [ "$(last_line_of 'list devices available -j')" -gt "$(last_line_of 'shutdown SE-1')" ]
  expect "boot marker retained" [ -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "reclaim lock released" [ ! -d "$SIMLEASE_STATE_DIR/locks/SE-1" ]
  expect "device data kept" [ -n "$(scratch_files_of SE-1)" ]
  expect "failure reported" grep -q 'could not shut down SE-1' "$WORK/err"
  expect "success not reported" test -z "$(grep 'reclaimed unleased' "$WORK/err")"
}

test_reclaim_unleased_reports_shutdown_timeout_after_state_change() {
  sl acquire --purpose test >/dev/null
  rm "$(lease SE-1)"
  fill_device_folders SE-1
  export STUB_SHUTDOWN_HANG_AFTER_STATE=1
  local rc=0
  SIMLEASE_SIMCTL_TIMEOUT=1 sl reclaim-unleased --purpose test SE-1 >"$WORK/out" 2>"$WORK/err" || rc=$?
  expect "shutdown timeout exit code preserved after state change" [ "$rc" = 124 ]
  expect "device reports Shutdown" [ "$(state_of SE-1)" = Shutdown ]
  expect "device state checked after shutdown" [ "$(last_line_of 'list devices available -j')" -gt "$(last_line_of 'shutdown SE-1')" ]
  expect "boot marker retained" [ -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "reclaim lock released" [ ! -d "$SIMLEASE_STATE_DIR/locks/SE-1" ]
  expect "device data kept" [ -n "$(scratch_files_of SE-1)" ]
  expect "failure reported" grep -q 'could not shut down SE-1' "$WORK/err"
  expect "success not reported" test -z "$(grep 'reclaimed unleased' "$WORK/err")"
}

test_acquire_skips_device_that_runs_an_app() {
  fake_ps "/Users/x/Library/Developer/CoreSimulator/Devices/SE-1/data/Containers/Bundle/Application/A/App.app/App"
  expect "next device without an app" [ "$(sl acquire --purpose test)" = SE-2 ]
  expect "device with an app not leased" [ ! -f "$(lease SE-1)" ]
}

test_gc_keeps_device_in_active_build() {
  OWNER=dead sl acquire --purpose test >/dev/null
  sl acquire --purpose test >/dev/null
  age_lease SE-1
  rm "$(lease SE-2)"
  old_created_marker SE-OLD
  fake_ps "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild test -destination id=SE-1" \
    "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild test -destination id=SE-2" \
    "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild test -destination id=SE-OLD"
  sl gc >/dev/null 2>&1
  expect "stale lease kept" [ -f "$(lease SE-1)" ]
  expect "leased device still booted" [ "$(state_of SE-1)" = Booted ]
  expect "unleased device not swept" [ "$(state_of SE-2)" = Booted ]
  expect "idle auto-created device not deleted" device_exists SE-OLD
}

test_gc_leaves_devices_booted_outside_simlease() {
  set_state SE-2 Booted
  sl gc >/dev/null 2>&1
  expect "Xcode-booted device untouched" [ "$(state_of SE-2)" = Booted ]
}

test_gc_sweeps_unleased_device_simlease_booted() {
  sl acquire --purpose test >/dev/null
  rm "$(lease SE-1)"
  sl gc >/dev/null 2>&1
  expect "device shut down" [ "$(state_of SE-1)" = Shutdown ]
  expect "boot marker cleared" [ ! -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
}

test_gc_dry_run_changes_nothing() {
  OWNER=dead sl acquire --purpose test >/dev/null
  age_lease SE-1
  sl gc --dry-run | grep -q 'would reclaim'
  expect "lease kept" [ -f "$(lease SE-1)" ]
  expect "device still booted" [ "$(state_of SE-1)" = Booted ]
}

test_corrupt_lease_is_dropped_not_fatal() {
  mkdir -p "$SIMLEASE_STATE_DIR/leases"
  echo '{broken' > "$(lease SE-1)"
  sl status >/dev/null 2>&1
  expect "corrupt lease removed" [ ! -f "$(lease SE-1)" ]
  expect "device leasable again" [ "$(sl acquire --purpose test)" = SE-1 ]
}

test_stale_lock_is_reclaimed() {
  mkdir -p "$SIMLEASE_STATE_DIR/locks/SE-1"
  printf '999999\n1\ndead\n' > "$SIMLEASE_STATE_DIR/locks/SE-1/meta"
  expect "locked device acquired" [ "$(sl acquire --purpose test)" = SE-1 ]
  expect "lock dropped" [ ! -d "$SIMLEASE_STATE_DIR/locks/SE-1" ]
}

test_auto_create_adds_device_on_latest_runtime() {
  jq '.pools.test.auto_create = true | .pools.test.max_devices = 4' "$SIMLEASE_CONFIG" > "$WORK/t" && mv "$WORK/t" "$SIMLEASE_CONFIG"
  printf '%s\n' "SE-X3	iPhone SEx3	$SE	$LATEST	Shutdown" >> "$STUB_DIR/devices.tsv"
  sl acquire --purpose test --count 3 >/dev/null
  local created
  created="$(awk -F'\t' '$2 == "iPhone SE 3" { print $4 }' "$STUB_DIR/devices.tsv")"
  expect "iPhone SE 3 created on latest runtime" [ "$created" = "$LATEST" ]
  expect "marked as auto-created" [ "$(ls "$SIMLEASE_STATE_DIR/created" | wc -l | tr -d ' ')" = 1 ]
}

old_created_marker() {
  mkdir -p "$SIMLEASE_STATE_DIR/created"
  echo "iPhone SE 1" > "$SIMLEASE_STATE_DIR/created/$1"
  touch -t 200001010000 "$SIMLEASE_STATE_DIR/created/$1"
}

device_exists() { awk -F'\t' -v udid="$1" '$1 == udid { found = 1 } END { exit !found }' "$STUB_DIR/devices.tsv"; }

test_gc_deletes_idle_auto_created_device() {
  old_created_marker SE-1
  sl gc >/dev/null 2>&1
  expect "idle auto-created device deleted" [ -z "$(state_of SE-1)" ]
}

test_gc_does_not_delete_device_locked_by_a_live_acquire() {
  old_created_marker SE-1
  mkdir -p "$SIMLEASE_STATE_DIR/locks/SE-1"
  # An old stamp: a slow acquire can hold its lock longer than SIMLEASE_LOCK_STALE_SECONDS.
  printf '%s\n1\nother\n\n' "$$" > "$SIMLEASE_STATE_DIR/locks/SE-1/meta"
  sl gc >/dev/null 2>&1
  expect "locked device kept" device_exists SE-1
  expect "lock of the live owner kept" [ -d "$SIMLEASE_STATE_DIR/locks/SE-1" ]
}

test_gc_does_not_delete_booted_auto_created_device() {
  old_created_marker SE-1
  set_state SE-1 Booted
  sl gc >/dev/null 2>&1
  expect "device booted outside simlease kept" device_exists SE-1
}

test_gc_keeps_recently_released_auto_created_device() {
  old_created_marker SE-1
  sl acquire --purpose test >/dev/null
  sl release SE-1
  sl gc >/dev/null 2>&1
  expect "device released just now kept" device_exists SE-1
}

test_gc_keeps_auto_created_device_it_just_reclaimed() {
  old_created_marker SE-1
  OWNER=dead sl acquire --purpose test >/dev/null
  age_lease SE-1
  sl gc >/dev/null 2>&1
  expect "stale lease reclaimed" [ ! -f "$(lease SE-1)" ]
  expect "device kept for the TTL after reclaim" device_exists SE-1
}

test_max_booted_guard_stops_booting() {
  jq '.guards.max_booted_devices = 1' "$SIMLEASE_CONFIG" > "$WORK/t" && mv "$WORK/t" "$SIMLEASE_CONFIG"
  set_state PROMAX-1 Booted
  local rc=0
  sl acquire --purpose test >/dev/null 2>&1 || rc=$?
  expect "exit 3" [ "$rc" = 3 ]
  expect "nothing booted" [ "$(state_of SE-1)" = Shutdown ]
}

test_owned_lifecycle_cli() {
  local udid=11111111-1111-1111-1111-111111111111 out
  awk -F'\t' -v OFS='\t' -v id="$udid" '$1 == "SE-1" { $1 = id } { print }' "$STUB_DIR/devices.tsv" > "$STUB_DIR/t"
  mv "$STUB_DIR/t" "$STUB_DIR/devices.tsv"
  mkdir -p "$SIMLEASE_STATE_DIR/leases"
  jq -n --arg udid "$udid" --argjson now "$(date +%s)" '{udid:$udid,owner:"me",purpose:"test",heartbeat_at:$now,acquired_at:$now}' > "$(lease "$udid")"
  out="$(sl resume "$udid")" || return 1
  expect "resume returns the leased UUID" [ "$out" = "$udid" ] || return 1
  expect "resume boots the device" [ "$(state_of "$udid")" = Booted ] || return 1
  out="$(sl reboot "$udid")" || return 1
  expect "reboot returns the leased UUID" [ "$out" = "$udid" ] || return 1
  expect "reboot retains the lease" [ -f "$(lease "$udid")" ] || return 1
  expect "reboot leaves the device booted" [ "$(state_of "$udid")" = Booted ]
}

test_unhealthy_device_is_skipped() {
  export STUB_PROBE_FAIL=SE-1
  expect "next healthy device" [ "$(sl acquire --purpose test)" = SE-2 ]
  expect "no lease on unhealthy one" [ ! -f "$(lease SE-1)" ]
}

test_hanging_bootstatus_times_out() {
  export STUB_BOOTSTATUS_HANG=1
  local rc=0
  sl acquire --purpose test --count 1 >/dev/null 2>&1 || rc=$?
  expect "exit 3 instead of hanging" [ "$rc" = 3 ]
  expect "no locks left behind" [ -z "$(ls "$SIMLEASE_STATE_DIR/locks")" ]
}

test_bad_arguments_fail_before_leasing() {
  local rc=0
  sl acquire --purpose test --count 0 >/dev/null 2>&1 || rc=$?
  expect "exit 2" [ "$rc" = 2 ]
  rc=0
  sl acquire --purpose nope >/dev/null 2>&1 || rc=$?
  expect "unknown pool exits 2" [ "$rc" = 2 ]
  expect "nothing booted" [ "$(state_of SE-1)" = Shutdown ]
}

test_sticky_prefers_last_owner() {
  sticky_pool
  expect "a gets SE 1" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  OWNER=a sl release SE-1
  expect "last owner recorded" [ "$(last_owner_of SE-1)" = a ]
  expect "b gets a device nobody used" [ "$(OWNER=b sl acquire --purpose test)" = SE-2 ]
  expect "a gets its device back" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
}

test_sticky_handover_notes_previous_owner() {
  sticky_pool
  edit_config '.pools.test.max_devices = 1'
  OWNER=a sl acquire --purpose test >/dev/null 2>"$WORK/first.err"
  expect "no note for a never-used device" [ "$(grep -c 'used it before' "$WORK/first.err")" = 0 ]
  OWNER=a sl release SE-1
  OWNER=a sl acquire --purpose test >/dev/null 2>"$WORK/own.err"
  expect "no note for the same owner" [ "$(grep -c 'used it before' "$WORK/own.err")" = 0 ]
  OWNER=a sl release SE-1
  expect "b gets a's device" [ "$(OWNER=b sl acquire --purpose test 2>"$WORK/other.err")" = SE-1 ]
  expect "b is told who used it" grep -q 'SE-1) is yours now. a used it before and no longer holds it' "$WORK/other.err"
  expect "nothing was erased" [ "$(calls_of 'erase SE-1')" = 0 ]
}

test_sticky_takes_the_least_recently_used_device_of_other_owners() {
  sticky_pool
  edit_config '.pools.test.max_devices = 2'
  expect "a gets SE 1" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "b gets SE 2" [ "$(OWNER=b sl acquire --purpose test)" = SE-2 ]
  OWNER=a sl release SE-1
  OWNER=b sl release SE-2
  touch -t 202601010000 "$SIMLEASE_STATE_DIR/last/SE-2"
  expect "c gets the device that was used longest ago" [ "$(OWNER=c sl acquire --purpose test 2>/dev/null)" = SE-2 ]
  OWNER=c sl release SE-2
  touch -t 202601010000 "$SIMLEASE_STATE_DIR/last/SE-1"
  expect "d gets the other one once it is the older" [ "$(OWNER=d sl acquire --purpose test 2>/dev/null)" = SE-1 ]
}

test_heartbeat_counts_as_use() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  touch -t 202601010000 "$SIMLEASE_STATE_DIR/last/SE-1"
  OWNER=a sl heartbeat SE-1
  expect "last use is refreshed" [ "$(stat -f %m "$SIMLEASE_STATE_DIR/last/SE-1")" -gt "$(date -j -f %Y%m%d%H%M 202601020000 +%s)" ]
}

test_sticky_same_owner_reacquire_returns_same_device() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  expect "same device again" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "exactly one lease" [ "$(ls "$SIMLEASE_STATE_DIR/leases" | wc -l | tr -d ' ')" = 1 ]
  set_state SE-1 Shutdown
  expect "shut-down held device comes back" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "and is booted again" [ "$(state_of SE-1)" = Booted ]
  expect "still one lease" [ "$(ls "$SIMLEASE_STATE_DIR/leases" | wc -l | tr -d ' ')" = 1 ]
}

test_sticky_reacquire_refreshes_heartbeat() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  age_lease SE-1
  expect "expired own lease: same device" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "heartbeat refreshed" [ "$(heartbeat_of SE-1)" -gt 1 ]
}

test_sticky_expired_lease_returns_same_device_without_erase() {
  sticky_pool
  erase_pool
  OWNER=a sl acquire --purpose test >/dev/null
  age_lease SE-1
  expect "same device after expiry" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  OWNER=a sl release SE-1
  expect "same device after release" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "erased only on first use" [ "$(calls_of 'erase SE-1')" = 1 ]
}

test_non_sticky_pool_unchanged() {
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  expect "b gets SE 1 as before" [ "$(OWNER=b sl acquire --purpose test)" = SE-1 ]
  expect "a second acquire leases another device" [ "$(OWNER=b sl acquire --purpose test)" = SE-2 ]
  expect "nothing erased" [ "$(grep -c ' erase ' "$STUB_DIR/calls.log" || true)" = 0 ]
}

test_owner_change_erases() {
  erase_pool
  edit_config '.pools.test.max_devices = 1'
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  expect "b gets the only device" [ "$(OWNER=b sl acquire --purpose test)" = SE-1 ]
  expect "erased for a and again for b" [ "$(calls_of 'erase SE-1')" = 2 ]
  expect "erase before the last boot" [ "$(last_line_of 'erase SE-1')" -lt "$(last_line_of 'boot SE-1')" ]
  OWNER=b sl release SE-1
  OWNER=b sl acquire --purpose test >/dev/null
  expect "no erase when the owner is the same" [ "$(calls_of 'erase SE-1')" = 2 ]
}

test_owner_change_first_use_erases() {
  erase_pool
  set_state SE-1 Booted
  expect "first device" [ "$(sl acquire --purpose test)" = SE-1 ]
  expect "erased on first use" [ "$(calls_of 'erase SE-1')" = 1 ]
  expect "booted after the erase" [ "$(state_of SE-1)" = Booted ]
  expect "lease records a fresh boot" [ "$(jq -r .was_booted "$(lease SE-1)")" = false ]
}

test_busy_device_not_erased() {
  erase_pool
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  fake_ps "/Users/x/Library/Developer/CoreSimulator/Devices/SE-1/data/Containers/Bundle/Application/A/App.app/App"
  expect "b skips the device with a running app" [ "$(OWNER=b sl acquire --purpose test)" = SE-2 ]
  expect "busy device not erased again" [ "$(calls_of 'erase SE-1')" = 1 ]
  expect "the device b got was erased for b" [ "$(calls_of 'erase SE-2')" = 1 ]
  expect "no lease on the busy device" [ ! -f "$(lease SE-1)" ]
}

test_erase_failure_skips_device() {
  erase_pool
  export STUB_ERASE_FAIL=SE-1
  expect "next device" [ "$(sl acquire --purpose test)" = SE-2 ]
  expect "erase of SE 1 was attempted" [ "$(calls_of 'erase SE-1')" = 1 ]
  expect "no lease on SE 1" [ ! -f "$(lease SE-1)" ]
  expect "no locks left behind" [ -z "$(ls "$SIMLEASE_STATE_DIR/locks")" ]
}

test_prepare_runs_after_erase() {
  sticky_pool
  erase_pool
  set_prepare "$PREP_RECORDER"
  expect "only the UDID on stdout" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "prepare saw the erase" [ "$(cat "$PREP_LOG")" = "erased SE-1 test" ]
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  OWNER=a sl acquire --purpose test >/dev/null
  expect "prepare ran once" [ "$(wc -l < "$PREP_LOG" | tr -d ' ')" = 1 ]
}

test_prepare_runs_after_create() {
  erase_pool
  set_prepare "$PREP_RECORDER"
  edit_config '.pools.test.auto_create = true | .pools.test.max_devices = 4'
  sl acquire --purpose test --count 3 >/dev/null
  local created
  created="$(awk -F'\t' '$2 == "iPhone SE 3" { print $1 }' "$STUB_DIR/devices.tsv")"
  expect "a device was created" [ -n "$created" ]
  expect "prepare saw the creation" grep -qx "created $created test" "$PREP_LOG"
  expect "created device not erased" [ "$(calls_of "erase $created")" = 0 ]
  expect "existing device prepared after its erase" grep -qx "erased SE-1 test" "$PREP_LOG"
  expect "fresh marker consumed" [ ! -e "$SIMLEASE_STATE_DIR/fresh/$created" ]
}

test_prepare_failure_is_not_fatal() {
  erase_pool
  set_prepare 'echo boom >&2; exit 7'
  local out
  out="$(sl acquire --purpose test 2>"$WORK/err")"
  expect "acquired anyway" [ "$out" = SE-1 ]
  expect "warning printed" grep -q 'prepare failed for SE-1 (exit 7); continuing' "$WORK/err"
  expect "lease written" [ -f "$(lease SE-1)" ]
  expect "no locks left behind" [ -z "$(ls "$SIMLEASE_STATE_DIR/locks")" ]
}

test_prepare_timeout_is_not_fatal() {
  erase_pool
  set_prepare 'sleep 30'
  export SIMLEASE_PREPARE_TIMEOUT=1
  local out start="$SECONDS"
  out="$(sl acquire --purpose test 2>"$WORK/err")"
  expect "acquired anyway" [ "$out" = SE-1 ]
  expect "timeout reported" grep -q 'prepare failed for SE-1 (exit 124)' "$WORK/err"
  expect "did not wait for the hung command" [ $(( SECONDS - start )) -lt 15 ]
  expect "no locks left behind" [ -z "$(ls "$SIMLEASE_STATE_DIR/locks")" ]
}

test_invalid_sticky_config_is_a_config_error() {
  edit_config '.pools.test.on_owner_change = "wipe"'
  local rc=0
  sl acquire --purpose test >/dev/null 2>&1 || rc=$?
  expect "exit 2" [ "$rc" = 2 ]
  expect "nothing booted" [ "$(state_of SE-1)" = Shutdown ]
}

test_heartbeat_all_mine() {
  OWNER=a sl acquire --purpose test --count 2 >/dev/null
  OWNER=b sl acquire --purpose visual >/dev/null
  age_lease SE-1
  age_lease SE-2
  age_lease PRO-1
  expect "prints nothing" [ -z "$(OWNER=a sl heartbeat --all-mine 2>&1)" ]
  expect "SE 1 refreshed" [ "$(heartbeat_of SE-1)" -gt 1 ]
  expect "SE 2 refreshed" [ "$(heartbeat_of SE-2)" -gt 1 ]
  expect "other session untouched" [ "$(heartbeat_of PRO-1)" = 1 ]
  age_lease SE-1
  OWNER=a sl heartbeat --all-mine --purpose visual
  expect "purpose filter respected" [ "$(heartbeat_of SE-1)" = 1 ]
  expect "no leases: silent success" [ -z "$(OWNER=nobody sl heartbeat --all-mine 2>&1)" ]
}

test_status_mine_prints_udids() {
  expect "nothing leased: empty" [ -z "$(OWNER=a sl status --mine --print udid)" ]
  OWNER=a sl acquire --purpose test --count 2 >/dev/null
  OWNER=b sl acquire --purpose visual >/dev/null
  expect "a's devices" [ "$(OWNER=a sl status --mine --print udid)" = "SE-1
SE-2" ]
  expect "purpose filter" [ -z "$(OWNER=a sl status --mine --print udid --purpose visual)" ]
  expect "b's device" [ "$(OWNER=b sl status --mine --print udid)" = PRO-1 ]
  age_lease PRO-1
  expect "stale lease not printed" [ -z "$(OWNER=b sl status --mine --print udid)" ]
  OWNER=a sl status --mine > "$WORK/table"
  expect "table shows mine" grep -q '^SE-1 ' "$WORK/table"
  expect "table hides others" [ -z "$(grep '^PRO-1 ' "$WORK/table" || true)" ]
}

test_last_owner_survives_release_and_gc() {
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  sl gc >/dev/null 2>&1
  expect "last owner kept" [ "$(last_owner_of SE-1)" = a ]
  awk -F'\t' '$1 != "SE-1"' "$STUB_DIR/devices.tsv" > "$STUB_DIR/t"
  mv "$STUB_DIR/t" "$STUB_DIR/devices.tsv"
  sl gc >/dev/null 2>&1
  expect "dropped once the device is gone" [ ! -f "$SIMLEASE_STATE_DIR/last/SE-1" ]
}

hold_lock() {
  mkdir -p "$SIMLEASE_STATE_DIR/locks/$1"
  printf '%s\n%s\nother\n%s\n' "$$" "$(date +%s)" "${2:-}" > "$SIMLEASE_STATE_DIR/locks/$1/meta"
}

test_capacity_block_does_not_erase_or_hand_over() {
  sticky_pool
  erase_pool
  edit_config '.pools.test.max_devices = 1'
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  hold_lock boot-capacity lifecycle
  local rc=0
  OWNER=b sl acquire --purpose test >/dev/null 2>"$WORK/err" || rc=$?
  expect "exit 3 while another session boots" [ "$rc" = 3 ]
  expect "not erased for b" [ "$(calls_of 'erase SE-1')" = 1 ]
  expect "last owner unchanged" [ "$(last_owner_of SE-1)" = a ]
  rm -rf "$SIMLEASE_STATE_DIR/locks/boot-capacity"
  edit_config '.guards.max_booted_devices = 0'
  rc=0
  OWNER=b sl acquire --purpose test >/dev/null 2>>"$WORK/err" || rc=$?
  expect "exit 3 at the boot limit" [ "$rc" = 3 ]
  expect "still not erased for b" [ "$(calls_of 'erase SE-1')" = 1 ]
  expect "no lease" [ ! -f "$(lease SE-1)" ]
}

test_handover_note_only_after_the_lease() {
  sticky_pool
  edit_config '.pools.test.max_devices = 1'
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  edit_config '.guards.max_booted_devices = 0'
  OWNER=b sl acquire --purpose test >/dev/null 2>"$WORK/err" || true
  expect "no note when nothing was handed over" [ "$(grep -c 'is yours now' "$WORK/err")" = 0 ]
}

test_boot_queue_hint_matches_wait() {
  hold_lock boot-capacity lifecycle
  sl acquire --purpose test >/dev/null 2>"$WORK/nowait.err" || true
  expect "without --wait: suggests it" grep -q 'pass --wait' "$WORK/nowait.err"
  sl acquire --purpose test --wait 12 >/dev/null 2>"$WORK/wait.err" || true
  expect "with --wait: no suggestion" [ "$(grep -c 'pass --wait' "$WORK/wait.err")" = 0 ]
  expect "with --wait: one waiting line" [ "$(grep -c 'waiting for it' "$WORK/wait.err")" = 1 ]
}

test_prepare_timeout_stops_the_hooks_children() {
  erase_pool
  set_prepare "(sleep 3; echo late > '$WORK/late') & sleep 30"
  export SIMLEASE_PREPARE_TIMEOUT=1
  expect "acquired anyway" [ "$(sl acquire --purpose test 2>/dev/null)" = SE-1 ]
  sleep 4
  expect "the child did not outlive the timeout" [ ! -e "$WORK/late" ]
}

test_prepare_children_stop_when_the_hook_returns() {
  erase_pool
  set_prepare "(sleep 2; echo late > '$WORK/late') >/dev/null 2>&1 &"
  expect "acquired" [ "$(sl acquire --purpose test 2>/dev/null)" = SE-1 ]
  sleep 3
  expect "no background work after the hand-over" [ ! -e "$WORK/late" ]
}

test_sticky_reuse_of_booted_device_ignores_boot_queue() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  hold_lock boot-capacity lifecycle
  expect "booted device comes back at once" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  set_state SE-1 Shutdown
  local rc=0
  OWNER=a sl acquire --purpose test >/dev/null 2>"$WORK/err" || rc=$?
  expect "a boot still queues" [ "$rc" = 3 ]
  expect "and says why" grep -q 'another session is booting' "$WORK/err"
}

test_sticky_reuse_drops_device_that_left_the_pool() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  sed 's/^SE-1	iPhone SE 1	/SE-1	Renamed 1	/' "$STUB_DIR/devices.tsv" > "$STUB_DIR/t" && mv "$STUB_DIR/t" "$STUB_DIR/devices.tsv"
  expect "gets a device of the pool" [ "$(OWNER=a sl acquire --purpose test 2>"$WORK/err")" = SE-2 ]
  expect "says why" grep -q 'no longer in pool' "$WORK/err"
  expect "old lease released" [ ! -f "$(lease SE-1)" ]
}

test_gc_keeps_marker_being_written() {
  : > "$SIMLEASE_STATE_DIR/last/SE-1.tmp.4242" 2>/dev/null || { mkdir -p "$SIMLEASE_STATE_DIR/last"; : > "$SIMLEASE_STATE_DIR/last/SE-1.tmp.4242"; }
  : > "$SIMLEASE_STATE_DIR/last/GONE"
  sl gc >/dev/null 2>&1
  expect "in-flight temp file kept" [ -e "$SIMLEASE_STATE_DIR/last/SE-1.tmp.4242" ]
  expect "marker of a deleted device removed" [ ! -e "$SIMLEASE_STATE_DIR/last/GONE" ]
}

test_unknown_purpose_fails_for_heartbeat_and_status() {
  local rc=0
  sl heartbeat --all-mine --purpose tset >/dev/null 2>&1 || rc=$?
  expect "heartbeat exits 2" [ "$rc" = 2 ]
  rc=0
  sl status --purpose tset >/dev/null 2>&1 || rc=$?
  expect "status exits 2" [ "$rc" = 2 ]
}

test_heartbeat_all_mine_reports_locked_lease() {
  OWNER=a sl acquire --purpose test >/dev/null
  age_lease SE-1
  hold_lock SE-1 lifecycle
  local rc=0
  OWNER=a sl heartbeat --all-mine 2>"$WORK/err" || rc=$?
  expect "exit 4" [ "$rc" = 4 ]
  expect "names the device" grep -q 'SE-1 is locked right now' "$WORK/err"
  expect "lease not extended" [ "$(heartbeat_of SE-1)" = 1 ]
}

test_sticky_must_be_a_boolean() {
  edit_config '.pools.test.sticky = "true"'
  local rc=0
  sl acquire --purpose test >/dev/null 2>&1 || rc=$?
  expect "exit 2" [ "$rc" = 2 ]
}

test_gc_gives_running_app_a_second_ttl() {
  local app="/Users/x/Library/Developer/CoreSimulator/Devices/SE-1/data/Containers/Bundle/Application/A/App.app/App" ttl
  OWNER=a sl acquire --purpose test >/dev/null
  ttl="$(jq -r '.pools.test.lease_ttl_seconds // 1200' "$SIMLEASE_CONFIG")"
  jq --argjson at "$(( $(date +%s) - ttl - 60 ))" '.heartbeat_at = $at' "$(lease SE-1)" > "$WORK/t" && mv "$WORK/t" "$(lease SE-1)"
  fake_ps "$app"
  sl gc >/dev/null 2>&1
  expect "stale lease kept while the app runs" [ -f "$(lease SE-1)" ]
  jq --argjson at "$(( $(date +%s) - ttl * 2 - 60 ))" '.heartbeat_at = $at' "$(lease SE-1)" > "$WORK/t" && mv "$WORK/t" "$(lease SE-1)"
  sl gc >/dev/null 2>&1
  expect "reclaimed after twice the TTL" [ ! -f "$(lease SE-1)" ]
  OWNER=b sl acquire --purpose test >/dev/null
  jq --argjson at "$(( $(date +%s) - ttl - 60 ))" '.heartbeat_at = $at' "$(lease SE-2)" > "$WORK/t" && mv "$WORK/t" "$(lease SE-2)"
  sl gc >/dev/null 2>&1
  expect "no app: reclaimed after one TTL" [ ! -f "$(lease SE-2)" ]
}

APP_ON_SE1="/Users/x/Library/Developer/CoreSimulator/Devices/SE-1/data/Containers/Bundle/Application/A/App.app/App"

test_sticky_reuse_keeps_device_when_the_listing_fails() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  local rc=0
  STUB_LIST_FAIL=1 OWNER=a sl acquire --purpose test >/dev/null 2>"$WORK/err" || rc=$?
  expect "exit 3" [ "$rc" = 3 ]
  expect "lease kept" [ -f "$(lease SE-1)" ]
  expect "device not shut down" [ "$(calls_of 'shutdown SE-1')" = 0 ]
  expect "still booted" [ "$(state_of SE-1)" = Booted ]
}

test_sticky_reuse_does_not_probe_a_busy_device() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  fake_ps "$APP_ON_SE1"
  export STUB_PROBE_FAIL=SE-1
  expect "busy device comes back as it is" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "not restarted" [ "$(calls_of 'shutdown SE-1')" = 0 ]
  expect "lease kept" [ -f "$(lease SE-1)" ]
}

test_sticky_reuse_restarts_an_idle_device_only_under_the_boot_lock() {
  sticky_pool
  OWNER=a sl acquire --purpose test >/dev/null
  export STUB_PROBE_FAIL=SE-1
  hold_lock boot-capacity lifecycle
  local rc=0
  OWNER=a sl acquire --purpose test >/dev/null 2>"$WORK/err" || rc=$?
  expect "queues behind the other boot" [ "$rc" = 3 ]
  expect "not restarted without the lock" [ "$(calls_of 'shutdown SE-1')" = 0 ]
  expect "lease kept" [ -f "$(lease SE-1)" ]
}

test_sticky_stale_own_lease_with_running_app_returns_same_device() {
  sticky_pool
  erase_pool
  OWNER=a sl acquire --purpose test >/dev/null
  age_lease SE-1
  fake_ps "$APP_ON_SE1"
  expect "own device, not a second one" [ "$(OWNER=a sl acquire --purpose test)" = SE-1 ]
  expect "exactly one lease" [ "$(ls "$SIMLEASE_STATE_DIR/leases" | wc -l | tr -d ' ')" = 1 ]
  expect "heartbeat refreshed" [ "$(heartbeat_of SE-1)" -gt 1 ]
  expect "nothing else erased" [ "$(calls_of 'erase SE-2')" = 0 ]
}

test_erase_path_keeps_boot_marker_when_shutdown_fails() {
  erase_pool
  set_state SE-1 Booted
  export STUB_SHUTDOWN_FAIL=1
  expect "skips the device it could not shut down" [ "$(sl acquire --purpose test 2>"$WORK/err")" = SE-2 ]
  expect "SE 1 not erased while booted" [ "$(calls_of 'erase SE-1')" = 0 ]
  expect "boot marker left for gc" [ -f "$SIMLEASE_STATE_DIR/booted/SE-1" ]
  expect "says so" grep -q 'could not shut down iPhone SE 1' "$WORK/err"
}

test_failed_boot_after_erase_forgets_the_last_owner() {
  sticky_pool
  erase_pool
  set_prepare "$PREP_RECORDER"
  edit_config '.pools.test.max_devices = 1'
  OWNER=a sl acquire --purpose test >/dev/null
  OWNER=a sl release SE-1
  local rc=0
  STUB_PROBE_FAIL=SE-1 OWNER=b sl acquire --purpose test >/dev/null 2>&1 || rc=$?
  expect "b did not get the device" [ "$rc" = 3 ]
  expect "last owner forgotten" [ ! -e "$SIMLEASE_STATE_DIR/last/SE-1" ]
  expect "a gets it back" [ "$(OWNER=a sl acquire --purpose test 2>/dev/null)" = SE-1 ]
  expect "erased for a, for b and again for a" [ "$(calls_of 'erase SE-1')" = 3 ]
  expect "prepared each time" [ "$(wc -l < "$PREP_LOG" | tr -d ' ')" = 3 ]
}

start_acquire_with_slow_hook() {
  erase_pool
  set_prepare "sleep 3; echo late > '$WORK/late'"
  SIMLEASE_SESSION=me "$BASH_BIN" "$ROOT/bin/simlease" acquire --purpose test >/dev/null 2>&1 &
  ACQUIRE_PID=$!
  local tries=0
  until grep -qx 'simctl erase SE-1' "$STUB_DIR/calls.log" || (( tries >= 50 )); do
    sleep 0.1
    tries=$(( tries + 1 ))
  done
  sleep 0.5
}

test_prepare_hook_stops_when_simlease_is_killed() {
  start_acquire_with_slow_hook
  kill -KILL "$ACQUIRE_PID"
  wait "$ACQUIRE_PID" 2>/dev/null || true
  sleep 4
  expect "the hook did not outlive simlease" [ ! -e "$WORK/late" ]
}

test_prepare_hook_stops_on_hangup() {
  start_acquire_with_slow_hook
  kill -HUP "$ACQUIRE_PID"
  local rc=0
  wait "$ACQUIRE_PID" 2>/dev/null || rc=$?
  sleep 4
  expect "exit 129" [ "$rc" = 129 ]
  expect "the hook stopped" [ ! -e "$WORK/late" ]
  expect "no locks left behind" [ -z "$(ls "$SIMLEASE_STATE_DIR/locks")" ]
}

install_copy() {
  mkdir -p "$WORK/inst"
  cp "$ROOT/bin/simlease" "$WORK/inst/simlease"
  chmod 0755 "$WORK/inst/simlease"
}

update_copy() { SIMLEASE_UPDATE_URL="file://$1" "$BASH_BIN" "$WORK/inst/simlease" "${2:-update}"; }

# Publishes "<file>.sha256" next to each file, the way a release does.
with_checksums() {
  local file
  for file in "$@"; do
    (cd "$(dirname "$file")" && shasum -a 256 "$(basename "$file")") > "$file.sha256"
  done
}

test_update_replaces_installed_script() {
  install_copy
  sed 's/^SIMLEASE_VERSION=.*/SIMLEASE_VERSION="9.9.9"/' "$ROOT/bin/simlease" > "$WORK/new"
  with_checksums "$WORK/new"
  update_copy "$WORK/new" upgrade | grep -q -- '-> 9.9.9'
  expect "new script installed" cmp -s "$WORK/new" "$WORK/inst/simlease"
  expect "still executable" [ -x "$WORK/inst/simlease" ]
  expect "no temp file left" [ "$(ls -A "$WORK/inst")" = simlease ]
  update_copy "$WORK/new" | grep -q 'up to date'
  expect "no temp file left when up to date" [ "$(ls -A "$WORK/inst")" = simlease ]
  local rc=0
  SIMLEASE_UPDATE_URL="file://$WORK/new" "$BASH_BIN" "$WORK/inst/simlease" update --dry-run >/dev/null 2>&1 || rc=$?
  expect "extra arguments are a usage error" [ "$rc" = 2 ]
}

test_update_rejects_each_kind_of_bad_download() {
  install_copy
  echo '<html>not found</html>' > "$WORK/junk"
  tail -n +2 "$ROOT/bin/simlease" > "$WORK/no-shebang"
  grep -v '^SIMLEASE_VERSION=' "$ROOT/bin/simlease" > "$WORK/no-version"
  awk 'NR == 2 { print "if then" } { print }' "$ROOT/bin/simlease" > "$WORK/syntax-error"
  awk '/^cmd_gc\(\) \{/ { exit } { print }' "$ROOT/bin/simlease" > "$WORK/truncated"
  awk '{ print } /^esac$/ { exit }' "$ROOT/bin/simlease" > "$WORK/cut-after-first-esac"
  # Each fixture matches its checksum, so the script checks are what reject it.
  with_checksums "$WORK/junk" "$WORK/no-shebang" "$WORK/no-version" "$WORK/syntax-error" "$WORK/truncated" "$WORK/cut-after-first-esac"
  local fixture rc
  for fixture in junk no-shebang no-version syntax-error truncated cut-after-first-esac missing; do
    rc=0
    update_copy "$WORK/$fixture" >/dev/null 2>&1 || rc=$?
    expect "$fixture rejected with exit 1" [ "$rc" = 1 ]
  done
  expect "installed script unchanged" cmp -s "$ROOT/bin/simlease" "$WORK/inst/simlease"
  expect "no temp file left" [ "$(ls -A "$WORK/inst")" = simlease ]
}

test_update_requires_a_matching_checksum() {
  install_copy
  sed 's/^SIMLEASE_VERSION=.*/SIMLEASE_VERSION="9.9.9"/' "$ROOT/bin/simlease" > "$WORK/new"
  local kind rc
  for kind in missing empty not-a-hash other-file; do
    rm -f "$WORK/new.sha256"
    case "$kind" in
      empty) : > "$WORK/new.sha256" ;;
      not-a-hash) echo 'Not Found' > "$WORK/new.sha256" ;;
      other-file) (cd "$ROOT/bin" && shasum -a 256 simlease) > "$WORK/new.sha256" ;;
    esac
    rc=0
    update_copy "$WORK/new" >/dev/null 2>"$WORK/err" || rc=$?
    expect "$kind checksum rejected with exit 1" [ "$rc" = 1 ]
    expect "$kind checksum reported" grep -q 'update failed: .*sha256' "$WORK/err"
  done
  expect "installed script unchanged" cmp -s "$ROOT/bin/simlease" "$WORK/inst/simlease"
  expect "no temp file left" [ "$(ls -A "$WORK/inst")" = simlease ]

  with_checksums "$WORK/new"
  printf '#!/bin/sh\nexit 127\n' > "$WORK/bin/shasum"
  chmod +x "$WORK/bin/shasum"
  rc=0
  update_copy "$WORK/new" >/dev/null 2>"$WORK/err" || rc=$?
  rm "$WORK/bin/shasum"
  expect "failing shasum is an update failure" [ "$rc" = 1 ]
  expect "failing shasum reported" grep -q 'update failed: cannot compute the sha256' "$WORK/err"
  expect "installed script still unchanged" cmp -s "$ROOT/bin/simlease" "$WORK/inst/simlease"

  tr 'a-f' 'A-F' < "$WORK/new.sha256" > "$WORK/upper" && mv "$WORK/upper" "$WORK/new.sha256"
  update_copy "$WORK/new" | grep -q -- '-> 9.9.9'
  expect "uppercase checksum accepted" cmp -s "$WORK/new" "$WORK/inst/simlease"
}

test_check_version_matches_tag_script_and_changelog() {
  mkdir -p "$WORK/repo/bin" "$WORK/repo/scripts"
  cp "$ROOT/scripts/check-version.sh" "$WORK/repo/scripts/"
  sed 's/^SIMLEASE_VERSION=.*/SIMLEASE_VERSION="1.2.3"/' "$ROOT/bin/simlease" > "$WORK/repo/bin/simlease"
  printf '# Changelog\n\n## Unreleased\n\n## 1.2.3\n\n- x\n' > "$WORK/repo/CHANGELOG.md"
  local check="$WORK/repo/scripts/check-version.sh" rc tag
  expect "matching tag passes outside a git checkout" "$BASH_BIN" "$check" v1.2.3
  expect "no tag checks the changelog only" "$BASH_BIN" "$check"
  for tag in v1.2.4 1.2.3 v1.2 v1.2.3-rc.1 v1.2.30; do
    rc=0
    "$BASH_BIN" "$check" "$tag" >/dev/null 2>&1 || rc=$?
    expect "tag $tag rejected" [ "$rc" = 1 ]
  done

  git -C "$WORK/repo" init -q
  git -C "$WORK/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m t
  git -C "$WORK/repo" tag v1.2.2
  git -C "$WORK/repo" tag v1.2.3
  git -C "$WORK/repo" tag v0.9.0-rc.1
  expect "tag above the others passes" "$BASH_BIN" "$check" v1.2.3
  git -C "$WORK/repo" tag v1.10.0
  rc=0
  "$BASH_BIN" "$check" v1.2.3 >/dev/null 2>"$WORK/err" || rc=$?
  expect "tag below an existing one rejected" [ "$rc" = 1 ]
  expect "higher tag named" grep -q 'v1.10.0' "$WORK/err"
  git -C "$WORK/repo" tag -d v1.10.0 >/dev/null

  printf '# Changelog\n\n## Unreleased\n\n- y\n\n## 1.2.3\n\n- x\n' > "$WORK/repo/CHANGELOG.md"
  expect "entries under Unreleased are fine without a tag" "$BASH_BIN" "$check"
  rc=0
  "$BASH_BIN" "$check" v1.2.3 >/dev/null 2>&1 || rc=$?
  expect "tag with entries under Unreleased rejected" [ "$rc" = 1 ]

  printf '# Changelog\n\n## 1.2.30\n' > "$WORK/repo/CHANGELOG.md"
  rc=0
  "$BASH_BIN" "$check" >/dev/null 2>&1 || rc=$?
  expect "missing changelog section rejected" [ "$rc" = 1 ]
}

test_update_refuses_symlink_and_git_tracked_script() {
  install_copy
  sed 's/^SIMLEASE_VERSION=.*/SIMLEASE_VERSION="9.9.9"/' "$ROOT/bin/simlease" > "$WORK/new"
  with_checksums "$WORK/new"
  mkdir -p "$WORK/link"
  ln -s "$WORK/inst/simlease" "$WORK/link/simlease"
  local rc=0
  SIMLEASE_UPDATE_URL="file://$WORK/new" "$BASH_BIN" "$WORK/link/simlease" update >/dev/null 2>"$WORK/err" || rc=$?
  expect "symlink refused" [ "$rc" = 1 ]
  expect "symlink named as the reason" grep -q 'is a symlink' "$WORK/err"
  git -C "$WORK/inst" init -q
  update_copy "$WORK/new" >/dev/null
  expect "untracked script inside a repo updated" cmp -s "$WORK/new" "$WORK/inst/simlease"
  git -C "$WORK/inst" add simlease
  # A download that would pass every other check, so only the git check can refuse it.
  sed 's/^SIMLEASE_VERSION=.*/SIMLEASE_VERSION="9.9.10"/' "$ROOT/bin/simlease" > "$WORK/newer"
  with_checksums "$WORK/newer"
  rc=0
  update_copy "$WORK/newer" >/dev/null 2>"$WORK/err" || rc=$?
  expect "git-tracked script refused" [ "$rc" = 1 ]
  expect "git named as the reason" grep -q 'is tracked by git' "$WORK/err"
  expect "tracked script unchanged" cmp -s "$WORK/new" "$WORK/inst/simlease"
}

ORIGINAL_PATH="$PATH"
echo "simlease tests with $("$BASH_BIN" -c 'echo "bash $BASH_VERSION"')"
# Every test folder lives in RUN_DIR, so an interrupted run also leaves nothing behind.
# set -m gives each test its own process group: stop_run then stops the test together
# with the simlease, stub and sleep processes it started.
RUN_DIR="$(mktemp -d)"
set -m
stop_run() {
  local pid
  for pid in $(jobs -p); do
    kill -TERM -- "-$pid" 2>/dev/null
  done
  wait 2>/dev/null
  rm -rf "$RUN_DIR"
}
trap stop_run EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
RESULTS="$RUN_DIR/results"
mkdir "$RESULTS"
jobs_max="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
for name in $(declare -F | awk '$3 ~ /^test_/ { print $3 }'); do
  while (( $(jobs -rp | wc -l) >= jobs_max )); do
    sleep 0.1
  done
  run_test "$name" &
done
wait
for name in $(declare -F | awk '$3 ~ /^test_/ { print $3 }'); do
  if [[ ! -f "$RESULTS/$name" ]]; then
    echo "FAIL $name (no result)"
    failed=$(( failed + 1 ))
  elif head -n 1 "$RESULTS/$name" | grep -q '^ok '; then
    cat "$RESULTS/$name"
    passed=$(( passed + 1 ))
  else
    cat "$RESULTS/$name"
    failed=$(( failed + 1 ))
  fi
done
echo "$passed passed, $failed failed"
(( failed == 0 ))
