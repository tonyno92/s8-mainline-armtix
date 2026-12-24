#!/usr/bin/env bash

init_paths() {
  REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  export REPO_ROOT
}

load_config() {
  local custom_conf="${1:-}"
  # shellcheck source=/dev/null
  source "$REPO_ROOT/config/defaults.conf"

  if [[ -f "$REPO_ROOT/config/local.conf" ]]; then
    local perms
    perms=$(stat -c '%a' "$REPO_ROOT/config/local.conf" 2>/dev/null || echo "600")
    if [[ "$perms" != "600" && "$perms" != "400" ]]; then
      log_warn "config/local.conf ha permessi $perms (consigliato: chmod 600 config/local.conf)"
    fi
    # shellcheck source=/dev/null
    source "$REPO_ROOT/config/local.conf"
  fi

  if [[ -n "$custom_conf" ]]; then
    [[ -f "$custom_conf" ]] || die "File di configurazione non trovato: $custom_conf"
    # shellcheck source=/dev/null
    source "$custom_conf"
  fi

  mkdir -p "$WORKSPACE_DIR" "$STATE_DIR" "$LOG_DIR"
}

setup_logging() {
  local prefix="${1:-bootstrap}"
  mkdir -p "$LOG_DIR"
  LOG_FILE="$LOG_DIR/${prefix}-$(date +%Y%m%d-%H%M%S).log"
  export LOG_FILE
}

redact_secrets() {
  local line="$1"
  [[ -n "${WIFI_PSK:-}" ]] && line="${line//"$WIFI_PSK"/\*\*\*REDACTED\*\*\*}"
  [[ -n "${TARGET_PASSWORD:-}" ]] && line="${line//"$TARGET_PASSWORD"/\*\*\*REDACTED\*\*\*}"
  printf '%s\n' "$line"
}

_log_write() {
  local level="$1"; shift
  local safe_msg
  safe_msg="$(redact_secrets "$*")"
  if [[ -n "${LOG_FILE:-}" ]]; then
    printf '[%s] [%s] %s\n' "$(date '+%H:%M:%S')" "$level" "$safe_msg" >> "$LOG_FILE"
  fi
}

log_info()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; _log_write "INFO" "$*"; }
log_ok()    { printf '\033[1;32m[OK]\033[0m   %s\n' "$*"; _log_write "OK"   "$*"; }
log_warn()  { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; _log_write "WARN" "$*"; }
log_fail()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*"; _log_write "FAIL" "$*"; }

die() {
  log_fail "$*"
  [[ -n "${LOG_FILE:-}" ]] && printf '\nLog dettagliato: %s\n' "$LOG_FILE" >&2
  exit 1
}

confirm_action() {
  local prompt="$1"
  if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
    die "Conferma interattiva richiesta ma attiva --non-interactive: $prompt"
  fi
  local ans
  read -rp "$prompt [s/N]: " ans
  [[ "$ans" =~ ^[sS]$ ]]
}

prompt_secret_if_empty() {
  local var_name="$1"
  local prompt_text="$2"
  local current_val="${!var_name:-}"
  [[ -n "$current_val" ]] && return 0
  if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
    die "Variabile '$var_name' vuota in --non-interactive. Impostala in config/local.conf."
  fi
  local val1 val2
  while true; do
    read -rsp "$prompt_text: " val1; echo ""
    [[ -n "$val1" ]] || { echo "Il valore non può essere vuoto."; continue; }
    read -rsp "Ripeti per conferma: " val2; echo ""
    if [[ "$val1" == "$val2" ]]; then
      printf -v "$var_name" '%s' "$val1"
      export "${var_name?}"
      break
    fi
    echo "I valori non coincidono, riprova."
  done
}

run_in_box() {
  local script_body="$1"
  local tmp_runner="$WORKSPACE_DIR/.box_runner_$$.sh"
  printf '%s\n' "$script_body" > "$tmp_runner"
  chmod +x "$tmp_runner"
  local rc=0
  distrobox enter "$DISTROBOX_NAME" -- bash "$tmp_runner" 2>&1 | while IFS= read -r line; do
    local safe
    safe="$(redact_secrets "$line")"
    printf '%s\n' "$safe"
    [[ -n "${LOG_FILE:-}" ]] && printf '%s\n' "$safe" >> "$LOG_FILE"
  done || rc=${PIPESTATUS[0]}
  rm -f "$tmp_runner"
  return "$rc"
}
