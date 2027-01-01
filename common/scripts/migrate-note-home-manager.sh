#!/usr/bin/env bash
# Stateful, resumable migration helper for unifying Home Manager into NixOS on `note`.
#
# Run repeatedly from the repository root on `note` as `lotus`. Each invocation
# validates preconditions, executes the next migration step, persists progress
# outside the repository, and tells you what to check or do before the next run
# (including across i3 re-login and system reboots).
#
# Usage:
#   common/scripts/migrate-note-home-manager.sh [next|status|rollback|reset] [options]
set -euo pipefail

# --- Configurable paths (overridable via environment for testing) ---
STATE_FILE="${MIGRATE_STATE_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/note-home-manager-migration/state.env}"
DEFAULT_ROLLBACK_ROOT="${MIGRATE_ROLLBACK_ROOT:-$HOME/note-home-before}"
CURRENT_HOME_GCROOT="${MIGRATE_CURRENT_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/home-manager/gcroots/current-home}"
CURRENT_SYSTEM_LINK="${MIGRATE_CURRENT_SYSTEM:-/run/current-system}"
BOOT_PROFILE_LINK="${MIGRATE_BOOT_PROFILE:-/nix/var/nix/profiles/system}"
BOOT_ID_FILE="${MIGRATE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
PAUSE_DROPIN_PATH="${MIGRATE_PAUSE_DROPIN:-/run/systemd/system/nix-auto-update.service.d/99-migration-pause.conf}"
PAUSE_MARKER_PATH="${MIGRATE_PAUSE_MARKER:-/run/note-home-manager-migration.pause}"
USER_PROFILE_DIR="${MIGRATE_USER_PROFILE:-/etc/profiles/per-user/lotus}"
HM_XSESSION_PATH="${MIGRATE_HM_XSESSION:-$HOME/.hm-xsession}"
AGENIX_TOKEN_PATH="${MIGRATE_AGENIX_TOKEN:-${XDG_CONFIG_HOME:-$HOME/.config}/agenix/nix-access-tokens}"
CI_STATUS_URL_TEMPLATE="${MIGRATE_CI_URL_TEMPLATE:-https://git.fryuni.dev/api/v1/repos/Fryuni/nix-files/commits/{rev}/status}"
POLL_INTERVAL="${MIGRATE_POLL_INTERVAL:-2}"
WAIT_TIMEOUT="${MIGRATE_WAIT_TIMEOUT:-600}"
EXPECTED_HOST="${MIGRATE_EXPECTED_HOST:-note}"
EXPECTED_USER="${MIGRATE_EXPECTED_USER:-lotus}"

REQUIRED_CI_CONTEXTS=(
  "Validate / NixOS note toplevel (push)"
  "Validate / Flake checks (x86_64-linux) (push)"
)

STATE_KEYS=(
  STEP
  REPO_ROOT
  TARGET_COMMIT
  PRIOR_TIMER_ACTIVE
  BEFORE_SYSTEM_PATH
  BEFORE_BOOT_PROFILE_PATH
  BEFORE_SYSTEM_GENERATION
  BEFORE_HOME_PATH
  ROLLBACK_ROOT
  PREPARED_AT
  OS_TEST_ATTEMPTED
  OS_SWITCH_ATTEMPTED
  TEST_BOOT_ID
  TESTED_AT
  AFTER_SYSTEM_PATH
  SWITCH_BOOT_ID
  SWITCH_SESSION_ID
  SWITCHED_AT
  RESUMED_AT
  FINAL_BOOT_ID
  COMPLETED_AT
  ROLLED_BACK_AT
)

# --- CLI options ---
ACTION="next"
ALLOW_NON_MAIN=0
SKIP_CI_CHECK=0
SKIP_RELOGIN_CHECK=0
IGNORE_FAILED_USER_UNITS=0

# --- Output helpers ---
info() {
  printf '[migrate] %s\n' "$*"
}

warn() {
  printf '[migrate] WARNING: %s\n' "$*" >&2
}

err() {
  printf '[migrate] ERROR: %s\n' "$*" >&2
}

die() {
  err "$*"
  exit 1
}

banner() {
  printf '\n=== %s ===\n' "$*"
}

usage() {
  cat <<'EOF'
Usage:
  common/scripts/migrate-note-home-manager.sh [command] [options]

Commands:
  next       Run the next migration step (default)
  status     Show persisted migration state, live host status, and next step
  rollback   Guide or execute rollback back to the pre-migration standalone home
  reset      Clear the local migration state file (leaves ~/note-home-before intact)
  help       Show this help text

Options:
  --allow-non-main             Allow starting from a clean checkout not on `main`
  --skip-ci-check              Skip querying Forgejo CI commit status in step 1
  --skip-relogin-check         Proceed past the i3 re-login check in step 4
  --ignore-failed-user-units   Warn instead of failing if `systemctl --user --failed` is non-empty

Steps executed across repeated runs:
  1. prepare   Verify clean green checkout, pause updates, show diffs, pin ~/note-home-before
  2. test      Run `nix run .#os-test` and verify embedded Home Manager and user services
  3. switch    Run `nix run .#os-switch`, verify clean revision metadata, prompt for i3 re-login
  4. resume    Verify refreshed session, unmask/start nix-auto-update.timer, prompt for reboot
  5. finalize  Verify fresh boot on the migrated system, then unlink ~/note-home-before
EOF
}

# --- Argument parsing ---
parse_args() {
  local seen_action=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      next|status|rollback|reset|help)
        if [[ $seen_action -eq 1 ]]; then
          die "Unexpected extra command: $1"
        fi
        ACTION="$1"
        seen_action=1
        ;;
      --allow-non-main)
        ALLOW_NON_MAIN=1
        ;;
      --skip-ci-check)
        SKIP_CI_CHECK=1
        ;;
      --skip-relogin-check)
        SKIP_RELOGIN_CHECK=1
        ;;
      --ignore-failed-user-units)
        IGNORE_FAILED_USER_UNITS=1
        ;;
      -h|--help)
        ACTION="help"
        ;;
      *)
        die "Unknown argument: $1 (run with --help for usage)"
        ;;
    esac
    shift
  done
}

# --- State persistence ---
is_known_state_key() {
  local needle="$1" key
  for key in "${STATE_KEYS[@]}"; do
    [[ "$key" == "$needle" ]] && return 0
  done
  return 1
}

reset_state_vars() {
  local key
  for key in "${STATE_KEYS[@]}"; do
    printf -v "$key" '%s' ""
  done
  STEP="pending"
  OS_TEST_ATTEMPTED="0"
  OS_SWITCH_ATTEMPTED="0"
}

load_state() {
  reset_state_vars
  [[ -f "$STATE_FILE" ]] || return 0

  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || die "Malformed line in state file $STATE_FILE: $line"
    key="${line%%=*}"
    val="${line#*=}"
    is_known_state_key "$key" || die "Unknown key in state file $STATE_FILE: $key"
    printf -v "$key" '%s' "$val"
  done < "$STATE_FILE"
}

save_state() {
  local dir tmp key
  dir="$(dirname "$STATE_FILE")"
  mkdir -p "$dir"
  tmp="$(mktemp "$dir/.state.XXXXXX")"
  chmod 600 "$tmp"
  {
    printf '# State for note Home Manager -> NixOS migration\n'
    for key in "${STATE_KEYS[@]}"; do
      printf '%s=%s\n' "$key" "${!key}"
    done
  } > "$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

now_utc() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# --- Host & environment probes ---
current_boot_id() {
  if [[ -r "$BOOT_ID_FILE" ]]; then
    tr -d '[:space:]' < "$BOOT_ID_FILE"
  else
    printf '\n'
  fi
}

current_session_id() {
  local display_session=""
  if command -v loginctl >/dev/null 2>&1; then
    display_session="$(loginctl show-user "$EXPECTED_USER" -p Display --value 2>/dev/null || true)"
  fi
  if [[ -n "$display_session" ]]; then
    printf 'display:%s\n' "$display_session"
  elif [[ -n "${XDG_SESSION_ID:-}" ]]; then
    printf 'env:%s\n' "$XDG_SESSION_ID"
  else
    printf '\n'
  fi
}

current_system_generation() {
  local link
  link="$(readlink "$BOOT_PROFILE_LINK" 2>/dev/null || true)"
  if [[ "$link" =~ system-([0-9]+)-link$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '%s\n' "${link:-unknown}"
  fi
}

is_embedded_hm_loaded() {
  local load_state
  load_state="$(systemctl show -p LoadState --value home-manager-lotus.service 2>/dev/null || true)"
  [[ "$load_state" == "loaded" ]]
}

is_on_pre_migration_system() {
  local cur_sys="$1"
  if is_embedded_hm_loaded; then
    return 1
  fi
  [[ "$cur_sys" == "$BEFORE_SYSTEM_PATH" || ( -n "$BEFORE_BOOT_PROFILE_PATH" && "$cur_sys" == "$BEFORE_BOOT_PROFILE_PATH" ) ]]
}

check_host_and_user() {
  local host user
  host="$(hostname -s)"
  user="$(id -un)"

  if [[ "$EUID" -eq 0 ]]; then
    die "Run this script as $EXPECTED_USER, not root (sudo is invoked only when needed)."
  fi
  if [[ "$user" != "$EXPECTED_USER" ]]; then
    die "Expected user '$EXPECTED_USER', got '$user'."
  fi
  if [[ "$host" != "$EXPECTED_HOST" ]]; then
    die "Expected host '$EXPECTED_HOST', got '$host'. Run this directly on the notebook."
  fi
}

check_repo_root() {
  local top physical_pwd
  top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  physical_pwd="$(pwd -P)"
  if [[ -z "$top" || "$top" != "$physical_pwd" ]]; then
    die "Run this script from the root of the git repository (current directory: $PWD)."
  fi
  if [[ ! -f flake.nix || ! -f nixos/notebook/default.nix || ! -f nixos/modules/home-manager.nix ]]; then
    die "Current repository checkout does not look like the unified note Home Manager flake."
  fi
}

check_clean_checkout() {
  if [[ -n "$(git status --porcelain)" ]]; then
    git status --short >&2
    die "Working tree is dirty. Commit, stash, or discard changes so nix-auto-update records a clean build."
  fi
}

check_same_target_commit() {
  local head
  head="$(git rev-parse HEAD)"
  if [[ "$head" != "$TARGET_COMMIT" ]]; then
    die "HEAD ($head) does not match the commit recorded during step 1 ($TARGET_COMMIT). Checkout $TARGET_COMMIT before continuing."
  fi
}

check_rollback_pin() {
  local pin="${ROLLBACK_ROOT:-$DEFAULT_ROLLBACK_ROOT}"
  if [[ ! -L "$pin" ]]; then
    die "Rollback pin is missing at $pin."
  fi
  if [[ ! -x "$pin/activate" ]]; then
    die "Rollback pin $pin/activate is missing or not executable."
  fi
  if [[ -n "$BEFORE_HOME_PATH" ]]; then
    local resolved
    resolved="$(readlink -f "$pin")"
    if [[ "$resolved" != "$BEFORE_HOME_PATH" ]]; then
      die "Rollback pin $pin points to $resolved, expected $BEFORE_HOME_PATH."
    fi
  fi
}

# --- JSON helpers (jq) ---
require_jq() {
  command -v jq >/dev/null 2>&1 || die "jq is required on PATH."
}

check_ci_status() {
  local rev="$1"
  local url payload ctx_json check_out=""
  require_jq
  url="${CI_STATUS_URL_TEMPLATE//\{rev\}/$rev}"
  info "Checking Forgejo CI status for $rev..."

  if ! payload="$(curl -fsSL --max-time 30 -H 'Accept: application/json' -H 'User-Agent: note-home-manager-migration' "$url")"; then
    die "Failed to fetch CI status from $url. Re-run when online or pass --skip-ci-check."
  fi

  ctx_json="$(printf '%s\n' "${REQUIRED_CI_CONTEXTS[@]}" | jq -R . | jq -s .)"
  if ! check_out="$(printf '%s' "$payload" | jq -er --argjson req "$ctx_json" '
    if (.total_count // 0) <= 0 then
      "no commit statuses reported yet (state=\(.state // ""), total_count=\(.total_count // 0))" | halt_error(1)
    elif (.state // "") != "success" then
      "combined commit status is \(.state // "") (total_count=\(.total_count // 0))" | halt_error(1)
    else
      (reduce (.statuses // [])[] as $s ({};
        if ($s | type) == "object" and ($s.context | type) == "string" then
          .[$s.context] = ($s.status // "")
        else . end
      )) as $by_ctx |
      ([$req[] | select(($by_ctx[.] // "") != "success") | "\(.): \($by_ctx[.] // "missing")"]) as $bad |
      if ($bad | length) > 0 then
        "required CI context(s) not green: \($bad | join(", "))" | halt_error(1)
      else
        "CI passed (state=success, total_count=\(.total_count))"
      end
    end
  ' 2>&1)"; then
    die "Commit $rev is not green in Forgejo CI: $check_out (use --skip-ci-check to bypass)."
  fi

  info "$check_out"
}

read_revision_json() {
  local path="$1"
  local expected_rev="${2:-}"
  require_jq

  if [[ ! -r "$path" ]]; then
    err "Revision metadata missing at $path"
    return 1
  fi

  jq -er --arg expected "$expected_rev" '
    if .dirty != false then
      "dirty build (\(.dirty))" | halt_error(1)
    elif ($expected != "" and .rev != $expected) then
      "rev \(.rev) != expected \($expected)" | halt_error(1)
    elif (.rev | type) != "string" or (.rev | test("^[0-9a-f]{40}$") | not) then
      "invalid rev \(.rev)" | halt_error(1)
    else
      .rev
    end
  ' "$path"
}

# --- Systemd & health helpers ---
# Returns: 0 = pause condition loaded, 1 = absent, 2 = D-Bus/jq query failed
check_pause_condition_loaded() {
  require_jq
  local unit_json unit_path cond_json
  if ! unit_json="$(busctl call --json=short org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager LoadUnit s nix-auto-update.service)"; then
    err "Failed to query systemd D-Bus for nix-auto-update.service unit path."
    return 2
  fi
  if ! unit_path="$(printf '%s' "$unit_json" | jq -er '.data[0] | select(type == "string" and length > 0)')"; then
    err "Failed to parse systemd D-Bus unit path for nix-auto-update.service."
    return 2
  fi
  if ! cond_json="$(busctl get-property --json=short org.freedesktop.systemd1 "$unit_path" org.freedesktop.systemd1.Unit Conditions)"; then
    err "Failed to read systemd D-Bus Conditions property for nix-auto-update.service."
    return 2
  fi
  if ! printf '%s' "$cond_json" | jq -e '(.data | type) == "array"' >/dev/null; then
    err "Unexpected D-Bus Conditions payload for nix-auto-update.service: $cond_json"
    return 2
  fi
  if printf '%s' "$cond_json" | jq -e --arg marker "$PAUSE_MARKER_PATH" '
    any(.data[];
      (type == "array")
      and (.[0] == "ConditionPathExists")
      and (.[2] == true)
      and (.[3] == $marker)
    )
  ' >/dev/null; then
    return 0
  fi
  return 1
}

pause_auto_update() {
  info "Installing runtime pause drop-in for nix-auto-update.service..."
  sudo install -D -m 644 /dev/stdin "$PAUSE_DROPIN_PATH" <<EOF
[Unit]
ConditionPathExists=!${PAUSE_MARKER_PATH}
EOF
  sudo touch "$PAUSE_MARKER_PATH"
  sudo systemctl daemon-reload

  local cond_rc=0
  check_pause_condition_loaded || cond_rc=$?
  if [[ ! -e "$PAUSE_MARKER_PATH" || "$cond_rc" -ne 0 ]]; then
    die "Failed to verify pause condition on nix-auto-update.service (marker_present=$([[ -e "$PAUSE_MARKER_PATH" ]] && echo yes || echo no), condition_rc=$cond_rc)."
  fi
  info "OK: nix-auto-update.service inhibited (ConditionPathExists=!$PAUSE_MARKER_PATH)"

  sudo systemctl stop nix-auto-update.timer

  local elapsed=0 state=""
  while true; do
    state="$(systemctl is-active nix-auto-update.service 2>/dev/null || true)"
    case "$state" in
      active|activating|reloading|deactivating)
        if [[ "$elapsed" -ge "$WAIT_TIMEOUT" ]]; then
          die "Timed out after ${WAIT_TIMEOUT}s waiting for nix-auto-update.service (still '$state')."
        fi
        info "Waiting for nix-auto-update.service to finish (state: $state)..."
        sleep "$POLL_INTERVAL"
        elapsed=$((elapsed + POLL_INTERVAL))
        ;;
      *)
        info "nix-auto-update.service is $state."
        break
        ;;
    esac
  done
}

resume_auto_update() {
  local want_state="${1:-active}"
  local timer_active cond_rc

  # If restoring an initially inactive timer, stop and verify it BEFORE lifting the pause.
  if [[ "$want_state" != "active" ]]; then
    timer_active="$(systemctl is-active nix-auto-update.timer 2>/dev/null || true)"
    if [[ "$timer_active" == "active" ]]; then
      sudo -v
      sudo systemctl stop nix-auto-update.timer
    fi
    timer_active="$(systemctl is-active nix-auto-update.timer 2>/dev/null || true)"
    if [[ "$timer_active" == "active" ]]; then
      die "Failed to stop nix-auto-update.timer while restoring prior state ($want_state); keeping pause in place."
    fi
  fi

  if [[ -e "$PAUSE_MARKER_PATH" || -e "$PAUSE_DROPIN_PATH" ]]; then
    sudo -v
    sudo rm -f "$PAUSE_MARKER_PATH" "$PAUSE_DROPIN_PATH"
    sudo rmdir "$(dirname "$PAUSE_DROPIN_PATH")" 2>/dev/null || true
    sudo systemctl daemon-reload
  fi

  cond_rc=0
  check_pause_condition_loaded || cond_rc=$?
  if [[ -e "$PAUSE_MARKER_PATH" || "$cond_rc" -ne 1 ]]; then
    die "Failed to confirm migration pause condition was cleared on nix-auto-update.service (condition_rc=$cond_rc)."
  fi

  if [[ "$want_state" != "active" ]]; then
    info "Cleared migration pause; nix-auto-update.timer remains stopped (prior state: $want_state)."
    return 0
  fi

  timer_active="$(systemctl is-active nix-auto-update.timer 2>/dev/null || true)"
  if [[ "$timer_active" != "active" ]]; then
    sudo -v
    sudo systemctl start nix-auto-update.timer
  fi

  timer_active="$(systemctl is-active nix-auto-update.timer 2>/dev/null || true)"
  if [[ "$timer_active" != "active" ]]; then
    die "nix-auto-update.timer failed to start (state: ${timer_active:-unknown})."
  fi
  info "OK: nix-auto-update.timer is active"
}

verify_hm_and_user_services() {
  local require_path_entry=0
  if [[ "${1:-}" == "--require-path" ]]; then
    require_path_entry=1
  fi
  local ok=1

  banner "Verifying Home Manager and user services"

  local hm_active hm_result
  hm_active="$(systemctl is-active home-manager-lotus.service 2>/dev/null || true)"
  hm_result="$(systemctl show -p Result --value home-manager-lotus.service 2>/dev/null || true)"
  if [[ "$hm_active" == "active" && "$hm_result" == "success" ]]; then
    info "OK: home-manager-lotus.service is active (Result=success)"
  else
    err "home-manager-lotus.service is not healthy (ActiveState=$hm_active, Result=$hm_result)"
    systemctl status --no-pager home-manager-lotus.service || true
    journalctl -b -u home-manager-lotus.service --no-pager -n 40 || true
    ok=0
  fi

  if [[ -x "$HM_XSESSION_PATH" ]]; then
    info "OK: $HM_XSESSION_PATH is executable"
  else
    err "Missing or non-executable $HM_XSESSION_PATH"
    ok=0
  fi

  if [[ -r "$AGENIX_TOKEN_PATH" ]]; then
    info "OK: $AGENIX_TOKEN_PATH is readable"
  else
    err "Missing or unreadable $AGENIX_TOKEN_PATH"
    ok=0
  fi

  if [[ -d "$USER_PROFILE_DIR/bin" ]]; then
    info "OK: $USER_PROFILE_DIR/bin exists"
  else
    err "Missing user profile directory $USER_PROFILE_DIR/bin"
    ok=0
  fi

  if [[ "$require_path_entry" -eq 1 ]]; then
    if [[ ":$PATH:" == *":${USER_PROFILE_DIR}/bin:"* ]]; then
      info "OK: PATH includes $USER_PROFILE_DIR/bin"
    else
      err "PATH does not include $USER_PROFILE_DIR/bin (current PATH: $PATH)"
      ok=0
    fi
  fi

  local svc svc_state
  for svc in syncthing.service node-red.service; do
    svc_state="$(systemctl --user is-active "$svc" 2>/dev/null || true)"
    if [[ "$svc_state" == "active" ]]; then
      info "OK: user unit $svc is active"
    else
      err "User unit $svc is not active (state: ${svc_state:-unknown})"
      systemctl --user status --no-pager "$svc" || true
      ok=0
    fi
  done

  local failed_units
  failed_units="$(systemctl --user --failed --no-legend --plain 2>/dev/null || true)"
  if [[ -z "$failed_units" ]]; then
    info "OK: no failed systemd user units"
  elif [[ "$IGNORE_FAILED_USER_UNITS" -eq 1 ]]; then
    warn "Failed systemd user units present (ignored via --ignore-failed-user-units):"
    printf '%s\n' "$failed_units" >&2
  else
    err "Failed systemd user units detected:"
    printf '%s\n' "$failed_units" >&2
    info "Fix or reset them (or re-run with --ignore-failed-user-units if unrelated)."
    ok=0
  fi

  [[ "$ok" -eq 1 ]]
}

# --- Migration steps ---
step_prepare() {
  banner "Step 1/5: Prepare, pause updates, inspect diffs, and pin rollback"

  check_host_and_user
  check_repo_root
  check_clean_checkout

  if is_embedded_hm_loaded; then
    die "home-manager-lotus.service is already loaded on this system. This machine appears to already be migrated."
  fi

  local branch head
  branch="$(git rev-parse --abbrev-ref HEAD)"
  head="$(git rev-parse HEAD)"
  if [[ "$ALLOW_NON_MAIN" -ne 1 && "$branch" != "main" ]]; then
    die "Current git branch is '$branch', expected 'main' (pass --allow-non-main to override)."
  fi

  if [[ "$SKIP_CI_CHECK" -ne 1 ]]; then
    check_ci_status "$head"
  else
    warn "Skipping Forgejo CI status check (--skip-ci-check)."
  fi

  if [[ ! -e "$CURRENT_HOME_GCROOT" ]]; then
    die "Standalone Home Manager GC root not found at $CURRENT_HOME_GCROOT."
  fi

  banner "Pausing automatic updates"
  if [[ "$STEP" != "preparing" || -z "$PRIOR_TIMER_ACTIVE" ]]; then
    PRIOR_TIMER_ACTIVE="$(systemctl is-active nix-auto-update.timer 2>/dev/null || true)"
    [[ -n "$PRIOR_TIMER_ACTIVE" ]] || PRIOR_TIMER_ACTIVE="inactive"
  fi
  REPO_ROOT="$(pwd -P)"
  TARGET_COMMIT="$head"
  STEP="preparing"
  save_state

  sudo -v
  pause_auto_update

  info "Review reminder: confirm a recent backup exists and save open work before running step 2."

  banner "System diff (nix run .#os-diff)"
  nix run .#os-diff

  banner "Home Manager diff (nix run .#diff)"
  nix run .#diff

  if command -v home-manager >/dev/null 2>&1; then
    banner "Recent standalone Home Manager generations"
    home-manager generations | head -n 5 || true
  fi

  banner "Recording current system generation and pinning standalone home"
  nixos-rebuild list-generations | head -n 10 || true

  local before_sys before_boot before_gen before_home rollback_root
  before_sys="$(readlink -f "$CURRENT_SYSTEM_LINK")"
  before_boot="$(readlink -f "$BOOT_PROFILE_LINK")"
  before_gen="$(current_system_generation)"
  before_home="$(realpath -e "$CURRENT_HOME_GCROOT")"
  rollback_root="$DEFAULT_ROLLBACK_ROOT"

  nix-store --add-root "$rollback_root" --realise "$before_home" >/dev/null
  if [[ ! -x "$rollback_root/activate" ]]; then
    die "Rollback pin verification failed: $rollback_root/activate is not executable."
  fi
  if [[ "$(readlink -f "$rollback_root")" != "$before_home" ]]; then
    die "Rollback pin verification failed: $rollback_root does not point to $before_home."
  fi

  REPO_ROOT="$(pwd -P)"
  TARGET_COMMIT="$head"
  BEFORE_SYSTEM_PATH="$before_sys"
  BEFORE_BOOT_PROFILE_PATH="$before_boot"
  BEFORE_SYSTEM_GENERATION="$before_gen"
  BEFORE_HOME_PATH="$before_home"
  ROLLBACK_ROOT="$rollback_root"
  PREPARED_AT="$(now_utc)"
  STEP="prepared"
  save_state

  banner "Step 1/5 complete"
  info "Recorded commit:            $TARGET_COMMIT"
  info "Recorded system generation: $BEFORE_SYSTEM_GENERATION ($BEFORE_SYSTEM_PATH)"
  info "Pinned standalone home:     $ROLLBACK_ROOT -> $BEFORE_HOME_PATH"
  info "State saved to:             $STATE_FILE"
  printf '\nNext: review the diffs above, confirm you have a recent backup and saved work,\n'
  printf '      then run this script again for step 2/5 (nix run .#os-test).\n'
}

step_test() {
  banner "Step 2/5: Test unified configuration (nix run .#os-test)"

  check_host_and_user
  check_repo_root
  check_clean_checkout
  check_same_target_commit
  check_rollback_pin

  sudo -v
  # Re-apply runtime mask in case the machine rebooted after step 1.
  pause_auto_update

  OS_TEST_ATTEMPTED="1"
  save_state

  info "Running nix run .#os-test ..."
  if ! nix run .#os-test; then
    err "nix run .#os-test failed."
    journalctl -b -u home-manager-lotus.service --no-pager -n 40 || true
    printf '\nIf activation reported a file collision, inspect and back up that file, then\n' >&2
    printf 're-run this script to retry step 2/5.\n' >&2
    printf 'To abort instead, reboot into generation %s and run:\n' "$BEFORE_SYSTEM_GENERATION" >&2
    printf '  common/scripts/migrate-note-home-manager.sh rollback\n' >&2
    exit 1
  fi

  if ! verify_hm_and_user_services; then
    err "Health checks failed after os-test. State remains at 'prepared'."
    printf '\nFix the issue and re-run this script to retry step 2/5, or reboot into\n' >&2
    printf 'generation %s and run: common/scripts/migrate-note-home-manager.sh rollback\n' "$BEFORE_SYSTEM_GENERATION" >&2
    exit 1
  fi

  TEST_BOOT_ID="$(current_boot_id)"
  TESTED_AT="$(now_utc)"
  STEP="tested"
  save_state

  banner "Step 2/5 complete"
  info "os-test succeeded and live services are healthy (boot ID: $TEST_BOOT_ID)."
  printf '\nNext: sanity-check your desktop, shells, and apps, then run this script again\n'
  printf '      for step 3/5 (nix run .#os-switch).\n'
}

step_switch() {
  banner "Step 3/5: Switch to unified configuration (nix run .#os-switch)"

  check_host_and_user
  check_repo_root
  check_clean_checkout
  check_same_target_commit
  check_rollback_pin

  local boot_id
  boot_id="$(current_boot_id)"
  if [[ -n "$TEST_BOOT_ID" && "$boot_id" != "$TEST_BOOT_ID" ]]; then
    if is_embedded_hm_loaded && [[ "${OS_SWITCH_ATTEMPTED:-0}" == "1" ]]; then
      info "Detected fresh boot into an already-switched unified system after an earlier os-switch attempt."
    else
      warn "System rebooted since step 2 (test boot: $TEST_BOOT_ID, current boot: $boot_id)."
      warn "Because os-test does not change the boot default, returning to step 2 (prepared)."
      STEP="prepared"
      TEST_BOOT_ID=""
      TESTED_AT=""
      save_state
      printf '\nNext: run this script again to re-run step 2/5 (os-test), or run:\n'
      printf '      common/scripts/migrate-note-home-manager.sh rollback\n'
      printf '      to restore standalone Home Manager.\n'
      exit 0
    fi
  fi

  sudo -v
  pause_auto_update

  OS_SWITCH_ATTEMPTED="1"
  save_state

  info "Running nix run .#os-switch ..."
  if ! nix run .#os-switch; then
    err "nix run .#os-switch failed."
    journalctl -b -u home-manager-lotus.service --no-pager -n 40 || true
    exit 1
  fi

  if ! verify_hm_and_user_services; then
    err "Health checks failed after os-switch. State remains at 'tested'."
    printf '\nInspect the errors above, or roll back to generation %s with:\n' "$BEFORE_SYSTEM_GENERATION" >&2
    printf '  sudo nixos-rebuild switch --rollback\n' >&2
    printf '  common/scripts/migrate-note-home-manager.sh rollback\n' >&2
    exit 1
  fi

  local cur_rev boot_rev
  if ! cur_rev="$(read_revision_json "$CURRENT_SYSTEM_LINK/etc/nix-auto-update/revision.json" "$TARGET_COMMIT" 2>&1)"; then
    die "Current system revision check failed after os-switch: $cur_rev"
  fi
  if ! boot_rev="$(read_revision_json "$BOOT_PROFILE_LINK/etc/nix-auto-update/revision.json" "$TARGET_COMMIT" 2>&1)"; then
    die "Boot profile revision check failed after os-switch: $boot_rev"
  fi
  info "OK: clean revision metadata verified ($cur_rev)"

  AFTER_SYSTEM_PATH="$(readlink -f "$CURRENT_SYSTEM_LINK")"
  SWITCH_BOOT_ID="$boot_id"
  SWITCH_SESSION_ID="$(current_session_id)"
  SWITCHED_AT="$(now_utc)"
  STEP="switched"
  save_state

  banner "Step 3/5 complete"
  info "Switched system to: $AFTER_SYSTEM_PATH"
  info "Boot ID at switch:  $SWITCH_BOOT_ID"
  info "Session at switch:  ${SWITCH_SESSION_ID:-<undetected>}"
  printf '\nNext: log out and log back into i3 to refresh the session environment\n'
  printf '      (or reboot directly), then run this script again for step 4/5.\n'
}

step_resume() {
  banner "Step 4/5: Verify refreshed session and resume automatic updates"

  check_host_and_user
  check_repo_root
  check_rollback_pin

  local cur_sys boot_id session_id
  cur_sys="$(readlink -f "$CURRENT_SYSTEM_LINK")"
  boot_id="$(current_boot_id)"
  session_id="$(current_session_id)"

  if is_on_pre_migration_system "$cur_sys" || ! is_embedded_hm_loaded; then
    err "This host appears to be running the pre-migration system ($cur_sys)."
    printf '\nIf you rolled back, run:\n' >&2
    printf '  common/scripts/migrate-note-home-manager.sh rollback\n' >&2
    exit 1
  fi

  local rebooted=0
  if [[ -n "$SWITCH_BOOT_ID" && "$boot_id" != "$SWITCH_BOOT_ID" ]]; then
    rebooted=1
    info "Detected fresh boot since os-switch ($SWITCH_BOOT_ID -> $boot_id)."
  elif [[ "$SKIP_RELOGIN_CHECK" -eq 1 ]]; then
    warn "Skipping i3 re-login check (--skip-relogin-check)."
  elif [[ -n "$SWITCH_SESSION_ID" && "$session_id" == "$SWITCH_SESSION_ID" ]]; then
    info "Still in the pre-switch login session ($SWITCH_SESSION_ID) on the same boot."
    printf '\nAction required: log out and log back into i3 (or reboot) to refresh the\n'
    printf 'session environment, then run this script again.\n'
    printf '(Pass --skip-relogin-check if you already logged back in.)\n'
    exit 0
  elif [[ -z "$SWITCH_SESSION_ID" ]]; then
    warn "Could not detect a login session ID during step 3; verify you have logged back into i3."
  else
    info "Detected refreshed login session ($SWITCH_SESSION_ID -> ${session_id:-new})."
  fi

  local cur_rev
  if ! cur_rev="$(read_revision_json "$CURRENT_SYSTEM_LINK/etc/nix-auto-update/revision.json" "" 2>&1)"; then
    die "Current system revision metadata is not clean: $cur_rev"
  fi
  if [[ "$cur_rev" != "$TARGET_COMMIT" ]]; then
    info "Current system revision has already advanced to $cur_rev (from $TARGET_COMMIT)."
  else
    info "OK: current system revision is clean ($cur_rev)"
  fi

  if ! verify_hm_and_user_services --require-path; then
    die "Health checks failed in the refreshed session. Resolve the issue and re-run step 4/5."
  fi

  banner "Resuming nix-auto-update.timer"
  resume_auto_update
  systemctl list-timers --no-pager nix-auto-update.timer || true

  RESUMED_AT="$(now_utc)"
  STEP="resumed"
  save_state

  banner "Step 4/5 complete"
  if [[ "$rebooted" -eq 1 ]]; then
    printf '\nA fresh boot has already occurred and automatic updates are active.\n'
    printf 'Next: run this script one final time (step 5/5) to confirm boot health and\n'
    printf '      remove the rollback link (%s).\n' "$ROLLBACK_ROOT"
  else
    printf '\nAutomatic updates are resumed and the refreshed session is healthy.\n'
    printf 'Next: reboot the notebook to verify a fresh boot, then run this script one\n'
    printf '      final time (step 5/5) to verify boot health and unlink %s.\n' "$ROLLBACK_ROOT"
  fi
}

step_finalize() {
  banner "Step 5/5: Verify fresh boot and remove rollback pin"

  check_host_and_user
  check_repo_root

  local cur_sys boot_id
  cur_sys="$(readlink -f "$CURRENT_SYSTEM_LINK")"
  boot_id="$(current_boot_id)"

  if [[ -n "$SWITCH_BOOT_ID" && "$boot_id" == "$SWITCH_BOOT_ID" ]]; then
    info "Still on the same boot as os-switch ($SWITCH_BOOT_ID)."
    printf '\nAction required: reboot the notebook first to verify a clean boot on the\n'
    printf 'migrated system, then run this script again to unlink %s.\n' "${ROLLBACK_ROOT:-$DEFAULT_ROLLBACK_ROOT}"
    exit 0
  fi

  if is_on_pre_migration_system "$cur_sys" || ! is_embedded_hm_loaded; then
    err "This host booted into the pre-migration system ($cur_sys) instead of the migrated system."
    printf '\nIf you intended to roll back, run:\n' >&2
    printf '  common/scripts/migrate-note-home-manager.sh rollback\n' >&2
    exit 1
  fi

  local cur_rev boot_rev
  if ! cur_rev="$(read_revision_json "$CURRENT_SYSTEM_LINK/etc/nix-auto-update/revision.json" "" 2>&1)"; then
    die "Current system revision metadata is not clean after reboot: $cur_rev"
  fi
  if ! boot_rev="$(read_revision_json "$BOOT_PROFILE_LINK/etc/nix-auto-update/revision.json" "" 2>&1)"; then
    die "Boot profile revision metadata is not clean after reboot: $boot_rev"
  fi
  info "OK: clean revision metadata after reboot (current: $cur_rev, boot: $boot_rev)"

  if ! verify_hm_and_user_services --require-path; then
    die "Post-reboot health checks failed. Keeping rollback link ${ROLLBACK_ROOT:-$DEFAULT_ROLLBACK_ROOT} intact."
  fi

  local timer_active
  timer_active="$(systemctl is-active nix-auto-update.timer 2>/dev/null || true)"
  if [[ "$timer_active" != "active" ]]; then
    die "nix-auto-update.timer is not active after reboot (state: ${timer_active:-unknown}). Keeping rollback link intact."
  fi
  info "OK: nix-auto-update.timer is active after reboot"
  systemctl list-timers --no-pager nix-auto-update.timer || true

  local pin="${ROLLBACK_ROOT:-$DEFAULT_ROLLBACK_ROOT}"
  if [[ -L "$pin" || -e "$pin" ]]; then
    check_rollback_pin
    info "Removing rollback GC root: $pin"
    unlink "$pin"
  else
    warn "Rollback link $pin was already removed."
  fi

  FINAL_BOOT_ID="$boot_id"
  COMPLETED_AT="$(now_utc)"
  STEP="done"
  save_state

  banner "Migration complete"
  info "note is now running unified NixOS + Home Manager (completed at $COMPLETED_AT)."
  info "Future changes use 'nix run .#os-test' and 'nix run .#os-switch' for both layers."
  info "State file kept at $STATE_FILE for reference."
}

cmd_status() {
  load_state
  local boot_id session_id cur_sys hm_state timer_state pin pin_status
  boot_id="$(current_boot_id)"
  session_id="$(current_session_id)"
  cur_sys="$(readlink -f "$CURRENT_SYSTEM_LINK" 2>/dev/null || printf 'unknown')"
  hm_state="$(systemctl is-active home-manager-lotus.service 2>/dev/null || printf 'not-loaded')"
  timer_state="$(systemctl is-active nix-auto-update.timer 2>/dev/null || printf 'inactive')"
  pin="${ROLLBACK_ROOT:-$DEFAULT_ROLLBACK_ROOT}"
  if [[ -L "$pin" && -x "$pin/activate" ]]; then
    pin_status="present -> $(readlink -f "$pin")"
  elif [[ -e "$pin" ]]; then
    pin_status="exists (unexpected non-symlink or missing activate)"
  else
    pin_status="absent"
  fi

  cat <<EOF
State file:                $STATE_FILE
Current step:              $STEP
Repo root:                 ${REPO_ROOT:-<none>}
Target commit:             ${TARGET_COMMIT:-<none>}
Prepared at:               ${PREPARED_AT:-<not yet>}
Before system generation:  ${BEFORE_SYSTEM_GENERATION:-<none>}
Before system path:        ${BEFORE_SYSTEM_PATH:-<none>}
Before boot profile path:  ${BEFORE_BOOT_PROFILE_PATH:-<none>}
Before home path:          ${BEFORE_HOME_PATH:-<none>}
Rollback pin:              $pin ($pin_status)
Tested at:                 ${TESTED_AT:-<not yet>}
Test boot ID:              ${TEST_BOOT_ID:-<none>}
Switched at:               ${SWITCHED_AT:-<not yet>}
After system path:         ${AFTER_SYSTEM_PATH:-<none>}
Switch boot ID:            ${SWITCH_BOOT_ID:-<none>}
Switch session ID:         ${SWITCH_SESSION_ID:-<none>}
Resumed at:                ${RESUMED_AT:-<not yet>}
Final boot ID:             ${FINAL_BOOT_ID:-<none>}
Completed at:              ${COMPLETED_AT:-<not yet>}
Current boot ID:           ${boot_id:-<unknown>}
Current session ID:        ${session_id:-<unknown>}
Current system path:       $cur_sys
home-manager-lotus.service:$hm_state
nix-auto-update.timer:     $timer_state
EOF

  printf '\nNext action: '
  case "$STEP" in
    pending)
      printf 'run step 1/5 (prepare, pause updates, diff, pin rollback).\n'
      ;;
    preparing)
      printf 'preparation was interrupted; re-run step 1/5 or run rollback to resume updates.\n'
      ;;
    prepared)
      printf 'run step 2/5 (nix run .#os-test and health checks).\n'
      ;;
    tested)
      printf 'run step 3/5 (nix run .#os-switch and revision checks).\n'
      ;;
    switched)
      if [[ -n "$SWITCH_BOOT_ID" && "$boot_id" != "$SWITCH_BOOT_ID" ]]; then
        printf 'run step 4/5 (verify fresh boot session and confirm nix-auto-update.timer).\n'
      elif [[ -n "$SWITCH_SESSION_ID" && "$session_id" == "$SWITCH_SESSION_ID" ]]; then
        printf 'log out and log back into i3 (or reboot), then run step 4/5.\n'
      else
        printf 'run step 4/5 (verify refreshed session and resume nix-auto-update.timer).\n'
      fi
      ;;
    resumed)
      if [[ -n "$SWITCH_BOOT_ID" && "$boot_id" == "$SWITCH_BOOT_ID" ]]; then
        printf 'reboot the notebook, then run step 5/5 (verify boot and unlink rollback pin).\n'
      else
        printf 'run step 5/5 (verify fresh boot and unlink rollback pin).\n'
      fi
      ;;
    done)
      printf 'none (migration complete).\n'
      ;;
    rolled_back)
      printf 'migration was rolled back; run reset before starting a new attempt.\n'
      ;;
    *)
      printf 'unknown step %s\n' "$STEP"
      ;;
  esac
}

cmd_rollback() {
  load_state
  check_host_and_user

  banner "Rollback helper"

  if [[ "$STEP" == "pending" ]]; then
    info "No migration state recorded at $STATE_FILE. Nothing to roll back."
    exit 0
  fi

  local cur_sys pin
  cur_sys="$(readlink -f "$CURRENT_SYSTEM_LINK")"
  pin="${ROLLBACK_ROOT:-$DEFAULT_ROLLBACK_ROOT}"

  # Case 1: Interrupted prepare or prepared only (neither os-test nor os-switch ran)
  if [[ "$STEP" == "preparing" ]] || {
    [[ "$STEP" == "prepared" && "${OS_TEST_ATTEMPTED:-0}" != "1" && "${OS_SWITCH_ATTEMPTED:-0}" != "1" ]] \
      && is_on_pre_migration_system "$cur_sys"
  }; then
    info "Preparation only (system was not tested or switched); restoring automatic updates."
    resume_auto_update "${PRIOR_TIMER_ACTIVE:-active}"
    ROLLED_BACK_AT="$(now_utc)"
    STEP="rolled_back"
    save_state
    if [[ -L "$pin" ]]; then
      info "Rollback complete. You may remove $pin with 'unlink $pin' and run 'reset' to start over."
    else
      info "Rollback complete. Run 'reset' before starting a new migration attempt."
    fi
    exit 0
  fi

  # Case 2: Still running the migrated / tested system
  if ! is_on_pre_migration_system "$cur_sys"; then
    warn "You are still running the migrated/tested NixOS system ($cur_sys)."
    printf '\nTo roll back to the pre-migration system (generation %s):\n' "${BEFORE_SYSTEM_GENERATION:-unknown}"
    if [[ "${OS_SWITCH_ATTEMPTED:-0}" == "1" || "$STEP" == "switched" || "$STEP" == "resumed" ]]; then
      printf '  1. Restore generation %s as the live system and boot default:\n' "${BEFORE_SYSTEM_GENERATION:-unknown}"
      printf '       sudo nix-env -p /nix/var/nix/profiles/system --switch-generation %s\n' "${BEFORE_SYSTEM_GENERATION:-<gen>}"
      printf '       sudo /nix/var/nix/profiles/system/bin/switch-to-configuration switch\n'
      printf '     (Or select generation %s at boot, then run --switch-generation and\n' "${BEFORE_SYSTEM_GENERATION:-<gen>}"
      printf '      switch-to-configuration boot to make it the boot default.)\n'
    else
      printf '  1. Reboot into the unchanged default generation (%s).\n' "${BEFORE_SYSTEM_GENERATION:-previous}"
    fi
    printf '  2. On the old system, from a TTY before starting i3, re-run:\n'
    printf '       common/scripts/migrate-note-home-manager.sh rollback\n'
    printf '     This will verify the boot default and execute %s/activate to restore standalone Home Manager.\n' "$pin"
    exit 0
  fi

  # Case 3: Running pre-migration system, but boot default profile still points elsewhere
  local boot_sys
  boot_sys="$(readlink -f "$BOOT_PROFILE_LINK")"
  if [[ -n "$BEFORE_BOOT_PROFILE_PATH" && "$boot_sys" != "$BEFORE_BOOT_PROFILE_PATH" ]]; then
    warn "Running pre-migration system ($cur_sys), but $BOOT_PROFILE_LINK still points to $boot_sys"
    warn "(expected $BEFORE_BOOT_PROFILE_PATH, generation ${BEFORE_SYSTEM_GENERATION:-unknown})."
    printf '\nRestore the recorded boot default before restoring standalone Home Manager:\n'
    printf '  sudo nix-env -p /nix/var/nix/profiles/system --switch-generation %s\n' "${BEFORE_SYSTEM_GENERATION:-<gen>}"
    printf '  sudo /nix/var/nix/profiles/system/bin/switch-to-configuration boot\n'
    printf 'Then re-run: common/scripts/migrate-note-home-manager.sh rollback\n'
    exit 1
  fi

  # Case 4: Pre-migration system and boot profile verified
  check_rollback_pin

  # After a switch attempt, explicitly refresh the bootloader default entry before
  # restoring standalone Home Manager so the next normal boot cannot undo rollback.
  if [[ "${OS_SWITCH_ATTEMPTED:-0}" == "1" || "$STEP" == "switched" || "$STEP" == "resumed" ]]; then
    info "Installing bootloader default entry for generation ${BEFORE_SYSTEM_GENERATION:-unknown} ($boot_sys)..."
    sudo -v
    if ! sudo "$BOOT_PROFILE_LINK/bin/switch-to-configuration" boot; then
      die "Failed to install bootloader default for generation ${BEFORE_SYSTEM_GENERATION:-unknown}; standalone Home Manager was not restored."
    fi
  fi

  info "Pre-migration system and boot default verified ($cur_sys)."
  info "Restoring standalone Home Manager via $pin/activate ..."
  "$pin/activate"

  resume_auto_update "${PRIOR_TIMER_ACTIVE:-active}"

  info "Checking user services after standalone restore..."
  systemctl --user status --no-pager syncthing.service node-red.service || true
  systemctl --user --failed --no-pager || true

  ROLLED_BACK_AT="$(now_utc)"
  STEP="rolled_back"
  save_state

  banner "Rollback complete"
  info "Standalone Home Manager has been re-activated from $pin."
  info "Keep $pin until you confirm your session is healthy, then unlink it manually."
  info "Run 'common/scripts/migrate-note-home-manager.sh reset' before attempting migration again."
}

cmd_reset() {
  load_state
  local pin="${ROLLBACK_ROOT:-$DEFAULT_ROLLBACK_ROOT}"
  if [[ -f "$STATE_FILE" ]]; then
    rm -f "$STATE_FILE"
    info "Removed migration state file: $STATE_FILE"
  else
    info "No migration state file found at $STATE_FILE."
  fi
  if [[ -L "$pin" || -e "$pin" ]]; then
    warn "Rollback pin $pin was left untouched; remove it manually with 'unlink $pin' only when you no longer need it."
  fi
}

cmd_next() {
  load_state
  case "$STEP" in
    pending|preparing)
      step_prepare
      ;;
    prepared)
      step_test
      ;;
    tested)
      step_switch
      ;;
    switched)
      step_resume
      ;;
    resumed)
      step_finalize
      ;;
    done)
      info "Migration already completed at ${COMPLETED_AT:-unknown} (commit ${TARGET_COMMIT:-unknown})."
      info "Run 'common/scripts/migrate-note-home-manager.sh status' for details."
      ;;
    rolled_back)
      die "Previous migration was rolled back at ${ROLLED_BACK_AT:-unknown}. Run 'common/scripts/migrate-note-home-manager.sh reset' when ready to start over."
      ;;
    *)
      die "Unknown migration step '$STEP' in $STATE_FILE."
      ;;
  esac
}

main() {
  parse_args "$@"
  case "$ACTION" in
    help)
      usage
      ;;
    status)
      cmd_status
      ;;
    rollback)
      cmd_rollback
      ;;
    reset)
      cmd_reset
      ;;
    next)
      cmd_next
      ;;
  esac
}

main "$@"
