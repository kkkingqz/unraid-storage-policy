#!/bin/bash
set -o pipefail

sp_state_read_epoch() {
  local file=$1 value=0
  [[ -r "$file" ]] && read -r value < "$file" || true
  [[ "$value" =~ ^[0-9]+$ ]] || value=0
  printf '%s\n' "$value"
}

sp_state_write_atomic() {
  local file value tmp
  file=$1
  value=$2
  mkdir -p -- "$(dirname -- "$file")" || return 1
  tmp="${file}.tmp.$$"
  printf '%s\n' "$value" > "$tmp" || return 1
  mv -f -- "$tmp" "$file"
}

sp_state_due() {
  local file=$1 interval=$2 now=${3:-$(date +%s)} last
  last=$(sp_state_read_epoch "$file")
  (( interval <= 0 || last == 0 || now < last || now - last >= interval ))
}
