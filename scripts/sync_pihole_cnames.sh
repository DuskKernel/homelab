#!/usr/bin/env bash
set -euo pipefail

DOCKER_DIR="${1:-$HOME/docker}"
PIHOLE_TOML="${2:-$HOME/docker/pihole/etc-pihole/pihole.toml}"
TARGET="${3:-local.kosuiroom.com}"

if [[ ! -d "$DOCKER_DIR" ]]; then
  echo "[ERROR] Docker directory not found: $DOCKER_DIR" >&2
  exit 1
fi

if [[ ! -f "$PIHOLE_TOML" ]]; then
  echo "[ERROR] Pi-hole config not found: $PIHOLE_TOML" >&2
  exit 1
fi

mapfile -t CNAMES < <(
  find "$DOCKER_DIR" -type f \( -name "*.yml" -o -name "*.yaml" \) -print0 |
    xargs -0 awk '
      /^[[:space:]]*#/ { next }
      {
        line = $0
        if (index(line, "Host(`") > 0) {
          sub(/.*Host\(`/, "", line)
          sub(/`\).*/, "", line)
          if (line != "") print line
        }
      }
    ' | sort -u | awk -v target="$TARGET" '$0 != target { print $0 "," target }'
)

if [[ ${#CNAMES[@]} -eq 0 ]]; then
  echo "[ERROR] No host rules found under $DOCKER_DIR" >&2
  exit 1
fi

TMP_FILE="$(mktemp)"
trap 'rm -f "$TMP_FILE"' EXIT

awk -v items="$(printf '%s\n' "${CNAMES[@]}")" '
  BEGIN {
    in_block = 0
    n = split(items, arr, "\n")
  }
  {
    if ($0 ~ /^  cnameRecords = \[/) {
      print
      in_block = 1
      count = 0
      for (i = 1; i <= n; i++) {
        if (arr[i] != "") {
          out[++count] = arr[i]
        }
      }
      for (i = 1; i <= count; i++) {
        comma = (i < count) ? "," : ""
        printf "    \"%s\"%s\n", out[i], comma
      }
      next
    }

    if (in_block == 1) {
      if ($0 ~ /^  \] ### CHANGED, default = \[\]/) {
        print
        in_block = 0
      }
      next
    }

    print
  }
' "$PIHOLE_TOML" > "$TMP_FILE"

mv "$TMP_FILE" "$PIHOLE_TOML"

echo "[OK] Updated cnameRecords in $PIHOLE_TOML"
echo "[INFO] Restart Pi-hole container to apply changes:"
echo "       cd $HOME/docker/pihole && docker compose restart pihole"
