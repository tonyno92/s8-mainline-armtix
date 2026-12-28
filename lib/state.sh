#!/usr/bin/env bash

state_file() { printf '%s/%s.done\n' "$STATE_DIR" "$1"; }
is_phase_done() { [[ -f "$(state_file "$1")" ]]; }

mark_phase_done() {
  local phase_id="$1" note="${2:-completed}"
  mkdir -p "$STATE_DIR"
  printf 'completed_at=%s\nnote=%s\n' "$(date -Is)" "$note" > "$(state_file "$phase_id")"
  log_ok "Fase '$phase_id' completata e registrata in state/."
}

clear_phase_done() { rm -f "$(state_file "$1")"; }

save_meta() {
  local key="$1" val="$2" meta="$STATE_DIR/meta.env"
  mkdir -p "$STATE_DIR"
  touch "$meta"
  grep -v "^${key}=" "$meta" > "$meta.tmp" || true
  printf '%s=%q\n' "$key" "$val" >> "$meta.tmp"
  mv "$meta.tmp" "$meta"
}

load_meta() {
  local meta="$STATE_DIR/meta.env"
  # shellcheck source=/dev/null
  if [[ -f "$meta" ]]; then
    source "$meta"
  fi
  return 0
}
