#!/bin/bash
set -euo pipefail

find_tty() {
  local pid=$$
  while [[ -n "$pid" && "$pid" -gt 1 ]]; do
    for fd in 0 1 2; do
      local target
      target=$(readlink -f "/proc/${pid}/fd/${fd}" 2>/dev/null || true)
      if [[ "$target" == /dev/pts/* || "$target" == /dev/tty[0-9]* ]]; then
        echo "$target"
        return 0
      fi
    done
    pid=$(awk '{print $4}' "/proc/${pid}/stat" 2>/dev/null || echo "")
  done
  return 1
}

USER_TTY=$(find_tty || true)
PATCH_REPO="/var/cache/custom-kernel-build/kernel-patches"
STATE_FILE="/var/lib/local-kernel-repo-state"
RELEASES_URL=$(printf "%s/%s" "https://kernel.org" "releases.json")

[[ -d "$PATCH_REPO/.git" ]] || exit 0
git -C "$PATCH_REPO" fetch -q --depth 1 origin || exit 0
git -C "$PATCH_REPO" reset -q --hard FETCH_HEAD || exit 0

JSON_DATA=$(curl -fsSL --max-time 5 --proto '=https' --tlsv1.2 "$RELEASES_URL" 2>/dev/null || true)
[[ -n "$JSON_DATA" ]] || exit 0

resolve_track() {
  local dir="$1"
  local patch
  patch=$(find "$PATCH_REPO/patches/$dir" -maxdepth 1 -name '0001-linux*-bore-*.patch' 2>/dev/null | sort -V | tail -n 1)
  [[ -n "$patch" ]] || return 1

  local base series target_ver hash latest
  base=$(basename "$patch")
  series=$(echo "$base" | sed -E 's/^0001-linux([0-9]+\.[0-9]+).*/\1/')
  target_ver=$(echo "$base" | sed -E 's/^0001-linux([0-9]+\.[0-9]+(\.[0-9]+|-rc[0-9]+)?)-bore-.*/\1/')
  hash=$(sha256sum "$patch" | cut -c1-8)

  latest=$(printf '%s' "$JSON_DATA" | python3 -c "
import sys, json
series = '$series'
releases = json.load(sys.stdin)['releases']
matches = [r['version'] for r in releases if r['version'] == series or r['version'].startswith(series + '.') or r['version'].startswith(series + '-rc')]
print(next(iter(matches), ''))
" 2>/dev/null || true)

  [[ -n "$latest" ]] || return 1
  if [[ "$dir" == "testing" && "$latest" != *"-rc"* ]]; then
    return 1
  fi
  if [[ "$latest" == *"-rc"* ]] && [[ "$target_ver" != "$latest" ]]; then
    return 1
  fi
  echo "${latest}+bore-${hash}"
}

CURRENT_ID=$(cat "$STATE_FILE" 2>/dev/null || echo "none")
CURRENT_VER="${CURRENT_ID%%+*}"

STABLE_ID=$(resolve_track "stable" || true)
TESTING_ID=$(resolve_track "testing" || true)

if [[ -n "$STABLE_ID" ]]; then
  STABLE_VER="${STABLE_ID%%+*}"
  if [[ "$STABLE_ID" == "$CURRENT_ID" ]] || { [[ "$CURRENT_VER" != "none" ]] && dpkg --compare-versions "${CURRENT_VER//-rc/~rc}" gt "${STABLE_VER//-rc/~rc}"; }; then
    STABLE_ID=""
  fi
fi

if [[ -n "$TESTING_ID" ]]; then
  TESTING_VER="${TESTING_ID%%+*}"
  if [[ "$TESTING_ID" == "$CURRENT_ID" ]] || { [[ "$CURRENT_VER" != "none" ]] && dpkg --compare-versions "${CURRENT_VER//-rc/~rc}" gt "${TESTING_VER//-rc/~rc}"; }; then
    TESTING_ID=""
  fi
fi

if [[ -z "$STABLE_ID" && -z "$TESTING_ID" ]]; then
  echo "No new kernel version available."
  exit 0
fi

[[ -n "$USER_TTY" && -r "$USER_TTY" && -w "$USER_TTY" ]] || exit 0

if [[ -n "$STABLE_ID" && -n "$TESTING_ID" ]]; then
  echo "New kernel versions available (current: ${CURRENT_ID}):" >"$USER_TTY"
  echo "  1) Stable:       ${STABLE_ID}" >"$USER_TTY"
  echo "  2) Testing (-rc): ${TESTING_ID}" >"$USER_TTY"
  read -rp "Build which version? [1/2/N]: " ans <"$USER_TTY" >"$USER_TTY"
  case "${ans,,}" in
    1) nice -n 15 ionice -c 3 /usr/local/sbin/build-local-kernel-repo.sh stable && echo "$STABLE_ID" > "$STATE_FILE" ;;
    2) nice -n 15 ionice -c 3 /usr/local/sbin/build-local-kernel-repo.sh testing && echo "$TESTING_ID" > "$STATE_FILE" ;;
    *) echo "Skipping custom kernel build." >"$USER_TTY" ;;
  esac
else
  CHOSEN_ID="${STABLE_ID:-$TESTING_ID}"
  CHOSEN_TRACK="testing"
  [[ -n "$STABLE_ID" && "$STABLE_ID" != *"-rc"* ]] && CHOSEN_TRACK="stable"
  echo "New kernel version available (${CHOSEN_ID}, current: ${CURRENT_ID})." >"$USER_TTY"
  read -rp "Build and publish to local apt repo now? [y/N]: " ans <"$USER_TTY" >"$USER_TTY"
  if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
    nice -n 15 ionice -c 3 /usr/local/sbin/build-local-kernel-repo.sh "$CHOSEN_TRACK"
    echo "$CHOSEN_ID" > "$STATE_FILE"
  else
    echo "Skipping custom kernel build." >"$USER_TTY"
  fi
fi
