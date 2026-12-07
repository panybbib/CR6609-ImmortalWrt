#!/usr/bin/env bash
set -Eeuo pipefail

BUILD_ROOT="\${1:-}"
if [[ -z "$BUILD_ROOT" || ! -f "$BUILD_ROOT/.config" ]]; then
  echo "Usage: $0 <detached-immortalwrt-source-tree>" >&2
  exit 2
fi

CONFIG="$BUILD_ROOT/.config"
REPO_ROOT="$(cd "$(dirname "\${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$REPO_ROOT/config/cr6609-packages.txt"
TRANSLATIONS="$REPO_ROOT/config/cr6609-translations.txt"

require_config() {
  local key="$1"
  if ! grep -Fqx "$key" "$CONFIG"; then
    echo "ERROR: expected config option missing: $key" >&2
    exit 1
  fi
}

require_config 'CONFIG_TARGET_ramips=y'
require_config 'CONFIG_TARGET_ramips_mt7621=y'
require_config 'CONFIG_TARGET_ramips_mt7621_DEVICE_xiaomi_mi-router-cr6609=y'
require_config 'CONFIG_LUCI_LANG_zh_Hans=y'

missing=0
while IFS= read -r package || [[ -n "$package" ]]; do
  [[ -z "$package" || "$package" == \#* ]] && continue
  if ! grep -Fqx "CONFIG_PACKAGE_\${package}=y" "$CONFIG"; then
    echo "ERROR: package not selected after defconfig: $package" >&2
    missing=1
  fi
done < "$MANIFEST"

while IFS= read -r package || [[ -n "$package" ]]; do
  [[ -z "$package" || "$package" == \#* ]] && continue
  if ! grep -Fqx "CONFIG_PACKAGE_\${package}=y" "$CONFIG"; then
    echo "ERROR: expected generated LuCI translation package missing: $package" >&2
    missing=1
  fi
done < "$TRANSLATIONS"

if (( missing )); then
  echo "CR6609 configuration verification failed." >&2
  exit 1
fi

echo "CR6609 target/profile, Simplified Chinese, and package selections verified."
