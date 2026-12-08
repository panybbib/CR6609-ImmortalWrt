#!/usr/bin/env python3
"""Diagnose CR6609 feed links, package metadata, and Kconfig selections."""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

KEY_PACKAGES = {
    "coreutils": "packages",
    "bash": "packages",
    "smartdns": "packages",
    "zerotier": "packages",
    "luci-app-smartdns": "luci",
}


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def package_stanzas(text: str) -> dict[str, str]:
    result: dict[str, str] = {}
    matches = list(re.finditer(r"(?m)^Package:\s*(\S+)\s*$", text))
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(text)
        result[match.group(1)] = text[match.start():end].strip()
    return result


def kconfig_blocks(text: str) -> dict[str, list[str]]:
    lines = text.splitlines()
    result: dict[str, list[str]] = {}
    for index, line in enumerate(lines):
        match = re.fullmatch(r"(?:menu)?config PACKAGE_(\S+)", line.strip())
        if not match:
            continue
        name = match.group(1)
        block = [line]
        cursor = index + 1
        while cursor < len(lines):
            current = lines[cursor]
            if re.fullmatch(r"\s*(?:menu)?config\s+\S+", current) or (current and not current[0].isspace()):
                break
            block.append(current)
            cursor += 1
        result[name] = block
    return result


def selected_packages(path: Path) -> dict[str, str]:
    selected: dict[str, str] = {}
    for line in read_text(path).splitlines():
        match = re.fullmatch(r"(CONFIG_PACKAGE_[^=]+)=(y|m)", line)
        if match:
            selected[match.group(1)] = match.group(2)
    return selected


def selected_symbols_without_kconfig(
    selected: dict[str, str], blocks: dict[str, list[str]]
) -> list[str]:
    known_symbols = {f"CONFIG_PACKAGE_{name}" for name in blocks}
    return sorted(set(selected) - known_symbols)


def report_package_block(name: str, block: str | None) -> None:
    print(f"  package-metadata: {name}")
    if not block:
        print("    MISSING from tmp/.packageinfo")
        return
    wanted = ("Package:", "Source:", "Depends:", "Build-Depends:", "Section:", "Category:")
    found = [line for line in block.splitlines() if line.startswith(wanted)]
    for line in found:
        print(f"    {line}")


def report_kconfig_chain(
    root: str, blocks: dict[str, list[str]], seen: set[str] | None = None, depth: int = 0
) -> None:
    if seen is None:
        seen = set()
    indent = "  " * depth
    if root in seen:
        print(f"{indent}{root} (already shown)")
        return
    seen.add(root)

    block = blocks.get(root)
    if not block:
        print(f"{indent}{root}: Kconfig symbol MISSING")
        return

    print(f"{indent}{root}")
    edges: list[str] = []
    for line in block[1:]:
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith(("bool ", "tristate ", "default ", "depends on ", "select ", "imply ")):
            print(f"{indent}  {stripped}")
        if stripped.startswith(("depends on ", "select ", "imply ")):
            edges.extend(re.findall(r"\bPACKAGE_([A-Za-z0-9_.+-]+)", stripped))

    for dependency in sorted(set(edges)):
        if dependency != root:
            report_kconfig_chain(dependency, blocks, seen, depth + 1)


def feed_install(build: Path) -> int:
    print("========== FEED INSTALL / PACKAGE METADATA DIAGNOSTICS ==========")
    package_info = build / "tmp/.packageinfo"
    kconfig_file = build / "tmp/.config-package.in"
    stanzas = package_stanzas(read_text(package_info))
    kconfig = kconfig_blocks(read_text(kconfig_file))
    errors = 0

    print(f"package metadata: {package_info} ({'present' if package_info.is_file() else 'MISSING'})")
    print(f"package Kconfig:  {kconfig_file} ({'present' if kconfig_file.is_file() else 'MISSING'})")

    selected = selected_packages(build / ".config")
    invalid_symbols = selected_symbols_without_kconfig(selected, kconfig)
    if invalid_symbols:
        print("\\n========== INVALID PACKAGE SYMBOLS IN REQUESTED CONFIG ==========")
        for symbol in invalid_symbols:
            package = symbol.removeprefix("CONFIG_PACKAGE_")
            print(f"  ERROR: {symbol} is selected but has no Kconfig definition")
            report_package_block(package, stanzas.get(package))
            errors += 1
    else:
        print(f"\\nAll {len(selected)} selected CONFIG_PACKAGE_* symbols have Kconfig definitions.")

    for package, feed in KEY_PACKAGES.items():
        link = build / "package/feeds" / feed / package
        print(f"\n[{package}] expected feed={feed}")
        if not link.is_symlink():
            alternatives = sorted((build / "package/feeds").glob(f"*/{package}"))
            if alternatives:
                print("  ERROR: expected feed link missing; found: " +
                      ", ".join(str(item) for item in alternatives))
            else:
                print(f"  ERROR: feed symlink missing: {link}")
            errors += 1
        else:
            raw_target = os.readlink(link)
            try:
                target = link.resolve(strict=True)
            except (OSError, RuntimeError) as exc:
                print(f"  ERROR: broken symlink {link} -> {raw_target}: {exc}")
                errors += 1
            else:
                print(f"  symlink: {link} -> {raw_target}")
                print(f"  resolved: {target}")
                if not (target / "Makefile").is_file():
                    print(f"  ERROR: target Makefile missing: {target / 'Makefile'}")
                    errors += 1
                else:
                    print(f"  Makefile: {target / 'Makefile'}")

        report_package_block(package, stanzas.get(package))
        if package not in stanzas:
            errors += 1
        if package in kconfig:
            print(f"  Kconfig symbol: CONFIG_PACKAGE_{package} (present)")
        else:
            print(f"  ERROR: Kconfig symbol missing: CONFIG_PACKAGE_{package}")
            errors += 1

    print("\n========== KEY PACKAGE KCONFIG DEPENDENCY CHAINS (PRE-DEFCONFIG) ==========")
    for package in KEY_PACKAGES:
        print(f"\n--- {package} ---")
        report_package_block(package, stanzas.get(package))
        report_kconfig_chain(package, kconfig)

    print(f"\nFeed-install diagnostics: {'FAILED' if errors else 'PASSED'} ({errors} issue(s))")
    return 1 if errors else 0


def post_defconfig(build: Path) -> int:
    print("========== DEFCONFIG SELECTION DIFFERENTIAL ==========")
    before_path = build / ".config.before-defconfig"
    after_path = build / ".config.after-defconfig"
    package_info = build / "tmp/.packageinfo"
    kconfig_file = build / "tmp/.config-package.in"

    before = selected_packages(before_path)
    after = selected_packages(after_path)
    stanzas = package_stanzas(read_text(package_info))
    blocks = kconfig_blocks(read_text(kconfig_file))

    print(f"pre-defconfig config:  {before_path} ({len(before)} selected package symbol(s))")
    print(f"post-defconfig config: {after_path} ({len(after)} selected package symbol(s))")
    lost = sorted(set(before) - set(after))
    changed = sorted(key for key in set(before) & set(after) if before[key] != after[key])

    if not lost:
        print("No CONFIG_PACKAGE_* selections were removed by defconfig.")
    else:
        print(f"\nRemoved CONFIG_PACKAGE_* selections: {len(lost)}")
        for key in lost:
            package = key.removeprefix("CONFIG_PACKAGE_")
            print(f"  LOST: {key} (before={before[key]}, after=unset)")
            report_package_block(package, stanzas.get(package))
            if package in blocks:
                print("  Kconfig definition: present")
            else:
                print("  Kconfig definition: MISSING from tmp/.config-package.in")

    if changed:
        print("\nSelection mode changed:")
        for key in changed:
            print(f"  {key}: {before[key]} -> {after[key]}")

    print("\n========== KEY PACKAGE KCONFIG DEPENDENCY CHAINS ==========")
    for package in KEY_PACKAGES:
        print(f"\n--- {package} ---")
        report_package_block(package, stanzas.get(package))
        report_kconfig_chain(package, blocks)

    print("\n========== DEFCONFIG DIFFERENTIAL SUMMARY ==========")
    print(f"selected before: {len(before)}")
    print(f"selected after:  {len(after)}")
    print(f"removed:         {len(lost)}")
    print(f"mode changed:    {len(changed)}")
    print(f"metadata file:   {package_info}")
    print(f"Kconfig file:    {kconfig_file}")
    return 0


def main() -> int:
    if len(sys.argv) != 3 or sys.argv[1] not in {"feed-install", "post-defconfig"}:
        print(f"Usage: {Path(sys.argv[0]).name} <feed-install|post-defconfig> <build-root>", file=sys.stderr)
        return 2

    phase = sys.argv[1]
    build = Path(sys.argv[2]).resolve()
    if not build.is_dir():
        print(f"Build root does not exist: {build}", file=sys.stderr)
        return 2
    if phase == "feed-install":
        return feed_install(build)
    return post_defconfig(build)


if __name__ == "__main__":
    raise SystemExit(main())
