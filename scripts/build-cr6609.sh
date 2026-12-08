#!/usr/bin/env bash
set -Eeuo pipefail

UPSTREAM_URL="https://github.com/immortalwrt/immortalwrt.git"
REPO_ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
REPO_ROOT="$(cd "$REPO_ROOT" && pwd -P)"
UPSTREAM_TAG="$(sed -n 's/^UPSTREAM_TAG=//p' "$REPO_ROOT/SOURCE.lock")"
SOURCE_COMMIT="$(sed -n 's/^UPSTREAM_COMMIT=//p' "$REPO_ROOT/SOURCE.lock")"
UPSTREAM_REF="refs/tags/upstream-${UPSTREAM_TAG}"
if [[ -z "$UPSTREAM_TAG" || -z "$SOURCE_COMMIT" ]]; then
  echo "SOURCE.lock is missing UPSTREAM_TAG or UPSTREAM_COMMIT" >&2
  exit 2
fi
BUILD_ROOT="${BUILD_ROOT:-${RUNNER_TEMP:-/tmp}/cr6609-immortalwrt-24.10.7}"
JOBS="${JOBS:-$(nproc)}"

# Normalize ../ segments and symlinks before checking that the worktree is external.
BUILD_ROOT="$(realpath -m "$BUILD_ROOT")"

if [[ "$BUILD_ROOT" == "$REPO_ROOT" || "$BUILD_ROOT" == "$REPO_ROOT/"* ]]; then
  echo "BUILD_ROOT must be outside the configuration repository/worktree: $BUILD_ROOT" >&2
  exit 2
fi

echo "==> Fetch and verify upstream ${UPSTREAM_TAG}"
git -C "$REPO_ROOT" fetch --no-tags "$UPSTREAM_URL" \
  "refs/tags/${UPSTREAM_TAG}:${UPSTREAM_REF}"

ACTUAL_COMMIT="$(git -C "$REPO_ROOT" rev-parse "${UPSTREAM_REF}^{commit}")"
if [[ "$ACTUAL_COMMIT" != "$SOURCE_COMMIT" ]]; then
  echo "Release commit mismatch: expected $SOURCE_COMMIT, got $ACTUAL_COMMIT" >&2
  exit 1
fi

echo "==> Prepare isolated source worktree"
if [[ -e "$BUILD_ROOT" ]]; then
  if git -C "$REPO_ROOT" worktree list --porcelain | grep -Fqx "worktree $BUILD_ROOT"; then
    git -C "$REPO_ROOT" worktree remove --force "$BUILD_ROOT"
  else
    rm -rf "$BUILD_ROOT"
  fi
fi
mkdir -p "$(dirname "$BUILD_ROOT")"
git -C "$REPO_ROOT" worktree add --detach "$BUILD_ROOT" "$SOURCE_COMMIT"

echo "==> Install CR6609 configuration, firewall4 overlay, and first-boot defaults"
cp "$REPO_ROOT/config/cr6609.config" "$BUILD_ROOT/.config"

# The build uses a detached upstream worktree, not this fork's working tree.
# Explicitly overlay the firewall4 package Makefile and FullCone patch so the
# firmware build actually compiles the code maintained on this branch.
FW4_OVERLAY="$REPO_ROOT/package/network/config/firewall4"
FW4_TARGET="$BUILD_ROOT/package/network/config/firewall4"
test -s "$FW4_OVERLAY/Makefile"
test -s "$FW4_OVERLAY/patches/950-fullcone-masq-dest.patch"
grep -Fqx 'PKG_SOURCE_VERSION:=3722eadc088c3ab81389596ca9796112b436583a' "$FW4_OVERLAY/Makefile"
mkdir -p "$FW4_TARGET/patches"
cp "$FW4_OVERLAY/Makefile" "$FW4_TARGET/Makefile"

# ImmortalWrt 24.10.7 ships a generic FullCone patch named 001. The local
# 950 patch is a replacement: it adds per-zone switches and carries the
# masq_src/masq_dest selectors into FullCone SNAT. Applying both patches
# edits the same firewall4 files and causes predictable hunk conflicts.
UPSTREAM_FULLCONE_PATCH="$FW4_TARGET/patches/001-firewall4-add-support-for-fullcone-nat.patch"
if [[ ! -s "$UPSTREAM_FULLCONE_PATCH" ]]; then
  echo "ERROR: expected pinned upstream FullCone patch is missing: $UPSTREAM_FULLCONE_PATCH" >&2
  exit 1
fi
rm -f "$UPSTREAM_FULLCONE_PATCH"
cp "$FW4_OVERLAY/patches/950-fullcone-masq-dest.patch" "$FW4_TARGET/patches/950-fullcone-masq-dest.patch"

mapfile -t FULLCONE_PATCHES < <(
  find "$FW4_TARGET/patches" -maxdepth 1 -type f -name '*fullcone*.patch' -printf '%f\n' | sort
)
if [[ "${#FULLCONE_PATCHES[@]}" -ne 1 || "${FULLCONE_PATCHES[0]}" != "950-fullcone-masq-dest.patch" ]]; then
  printf 'ERROR: unexpected firewall4 FullCone patch stack: %s\n' "${FULLCONE_PATCHES[*]:-<none>}" >&2
  exit 1
fi

echo "Firewall4 overlay installed (local 950 replaces upstream 001):"
grep -E '^(PKG_RELEASE|PKG_SOURCE_VERSION):=' "$FW4_TARGET/Makefile"
printf 'Active FullCone patch: %s\n' "${FULLCONE_PATCHES[0]}"

mkdir -p "$BUILD_ROOT/files/etc/uci-defaults"
cp "$REPO_ROOT/files/cr6609/etc/uci-defaults/99zz-cr6609-firstboot" \
  "$BUILD_ROOT/files/etc/uci-defaults/99zz-cr6609-firstboot"
chmod 0755 "$BUILD_ROOT/files/etc/uci-defaults/99zz-cr6609-firstboot"

echo "==> Update feeds and pin exact revisions from SOURCE.lock"
"$BUILD_ROOT/scripts/feeds" update -a

for feed in packages luci routing telephony; do
  feed_spec="$(sed -n "s/^FEED_${feed}=//p" "$REPO_ROOT/SOURCE.lock")"
  if [[ "$feed_spec" != *@* ]]; then
    echo "SOURCE.lock has no pinned revision for feed: $feed" >&2
    exit 1
  fi
  feed_url="${feed_spec%@*}"
  feed_commit="${feed_spec##*@}"
  feed_dir="$BUILD_ROOT/feeds/$feed"
  test -d "$feed_dir/.git"
  git -C "$feed_dir" remote set-url origin "$feed_url"
  git -C "$feed_dir" fetch --no-tags origin "$feed_commit"
  git -C "$feed_dir" checkout --detach "$feed_commit"
  actual_feed_commit="$(git -C "$feed_dir" rev-parse HEAD)"
  if [[ "$actual_feed_commit" != "$feed_commit" ]]; then
    echo "Feed revision mismatch for $feed: expected $feed_commit, got $actual_feed_commit" >&2
    exit 1
  fi
  echo "Pinned feed $feed: $actual_feed_commit"
done

echo "==> Install packages from pinned feeds"
"$BUILD_ROOT/scripts/feeds" install -a

echo "==> Generate package metadata after feed installation"
make -C "$BUILD_ROOT" -s prepare-tmpinfo

echo "==> Restore the requested CR6609 configuration fragment"
# scripts/feeds install -a calls prepare-tmpinfo while refreshing its
# installed-package index. Detect and record any rewrite before restoring the
# user-maintained fragment, so the pre-defconfig snapshot is deterministic.
if ! cmp -s "$REPO_ROOT/config/cr6609.config" "$BUILD_ROOT/.config"; then
  echo "WARNING: .config changed during feed setup/metadata generation; restoring the requested fragment."
  echo "Pre-restore .config SHA-256:"
  sha256sum "$BUILD_ROOT/.config"
  diff -u "$REPO_ROOT/config/cr6609.config" "$BUILD_ROOT/.config" | sed -n '1,100p' || true
else
  echo "Configuration fragment remained unchanged during feed setup."
fi
cp "$REPO_ROOT/config/cr6609.config" "$BUILD_ROOT/.config"
if ! cmp -s "$REPO_ROOT/config/cr6609.config" "$BUILD_ROOT/.config"; then
  echo "ERROR: requested CR6609 configuration was not restored exactly." >&2
  exit 1
fi
echo "Requested configuration SHA-256:"
sha256sum "$REPO_ROOT/config/cr6609.config"
echo "Active pre-defconfig configuration SHA-256:"
sha256sum "$BUILD_ROOT/.config"
cp "$BUILD_ROOT/.config" "$BUILD_ROOT/.config.before-defconfig"

echo "==> Verify critical feed links/Kconfig symbols"
python3 "$REPO_ROOT/scripts/diagnose-cr6609-config.py" feed-install "$BUILD_ROOT" \
  | tee -a "$BUILD_ROOT/cr6609-config-diagnostics.txt"

echo "==> Resolve Kconfig dependencies"
make -C "$BUILD_ROOT" defconfig
cp "$BUILD_ROOT/.config" "$BUILD_ROOT/.config.after-defconfig"
python3 "$REPO_ROOT/scripts/diagnose-cr6609-config.py" post-defconfig "$BUILD_ROOT" \
  | tee -a "$BUILD_ROOT/cr6609-config-diagnostics.txt"
"$REPO_ROOT/scripts/verify-cr6609-config.sh" "$BUILD_ROOT"

echo "==> Download package sources"
make -C "$BUILD_ROOT" -j"$JOBS" download

# The isolated package compile depends on the target toolchain being installed.
# A download-only pass does not build staging_dir/toolchain-*; without this
# step package/libs/toolchain fails while staging libc (ld-musl-*.so*).
echo "==> Build and install the target toolchain"
make -C "$BUILD_ROOT" -j"$JOBS" toolchain/install

# A direct package compile can reach selected kernel-module dependencies
# without first traversing target/linux's configure step. Those modules require
# the generated Linux .config, which toolchain/install does not create.
echo "==> Configure and compile the target Linux kernel"
make -C "$BUILD_ROOT" -j"$JOBS" target/linux/compile

KERNEL_CONFIG="$(find "$BUILD_ROOT/build_dir" -type f \
  -path '*/linux-ramips_mt7621/linux-*/.config' -print -quit)"
if [[ -z "$KERNEL_CONFIG" || ! -s "$KERNEL_CONFIG" ]]; then
  echo "ERROR: target/linux/compile did not produce the ramips/mt7621 kernel .config." >&2
  exit 1
fi
echo "Verified kernel configuration: $KERNEL_CONFIG"

echo "==> Prepare and compile patched firewall4 independently"
make -C "$BUILD_ROOT" package/network/config/firewall4/prepare V=s
make -C "$BUILD_ROOT" package/network/config/firewall4/compile V=s

echo "==> Compile CR6609 firmware"
make -C "$BUILD_ROOT" -j"$JOBS" V=s

echo "==> Build outputs"
find "$BUILD_ROOT/bin/targets/ramips/mt7621" -maxdepth 1 -type f \
  \( -name '*cr6609*' -o -name '*CR6609*' \) -print

if ! find "$BUILD_ROOT/bin/targets/ramips/mt7621" -maxdepth 1 -type f \
  \( -name '*cr6609*sysupgrade.bin' -o -name '*cr6609*firmware.bin' \
     -o -name '*CR6609*sysupgrade.bin' -o -name '*CR6609*firmware.bin' \) \
  | grep -q .; then
  echo "ERROR: expected CR6609 firmware images were not found." >&2
  exit 1
fi

echo "Build completed. Output directory: $BUILD_ROOT/bin/targets/ramips/mt7621"
