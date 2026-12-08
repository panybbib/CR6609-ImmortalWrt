#!/usr/bin/env python3
"""Regression tests for OpenWrt package Kconfig parsing."""

from __future__ import annotations

import importlib.util
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "diagnose-cr6609-config.py"
SPEC = importlib.util.spec_from_file_location("diagnose_cr6609_config", SCRIPT)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError(f"Cannot load diagnostic helper: {SCRIPT}")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

SAMPLE = """\
menu "Utilities"

\tmenuconfig PACKAGE_coreutils
\t\ttristate "GNU core utilities"
\t\tselect PACKAGE_libc

\tconfig PACKAGE_coreutils-nohup
\t\ttristate "nohup utility"
\t\tselect PACKAGE_coreutils

\tmenuconfig PACKAGE_libopenssl
\t\ttristate "OpenSSL libraries"
\t\tselect PACKAGE_libc

\tconfig PACKAGE_bash
\t\ttristate "GNU Bourne Again Shell"
\t\tselect PACKAGE_libncurses

\tconfig PACKAGE_nftables-json
\t\ttristate "nftables userspace utility with JSON support"
endmenu
"""


def main() -> None:
    blocks = MODULE.kconfig_blocks(SAMPLE)

    required = {"coreutils", "coreutils-nohup", "libopenssl", "bash"}
    missing = sorted(required - blocks.keys())
    assert not missing, f"Missing Kconfig symbols: {missing}"

    assert blocks["coreutils"][0].strip() == "menuconfig PACKAGE_coreutils"
    assert blocks["libopenssl"][0].strip() == "menuconfig PACKAGE_libopenssl"
    assert blocks["bash"][0].strip() == "config PACKAGE_bash"
    assert any("select PACKAGE_libc" in line for line in blocks["coreutils"])
    assert not any("config PACKAGE_coreutils-nohup" in line for line in blocks["coreutils"]), (
        "A child config block must terminate its parent menuconfig block"
    )

    invalid = MODULE.selected_symbols_without_kconfig(
        {
            "CONFIG_PACKAGE_nftables": "y",
            "CONFIG_PACKAGE_nftables-json": "y",
        },
        blocks,
    )
    assert invalid == ["CONFIG_PACKAGE_nftables"], (
        f"Virtual aliases without Kconfig symbols must be reported: {invalid}"
    )

    print("Kconfig parser regression tests passed (config/menuconfig and invalid aliases).")


if __name__ == "__main__":
    main()
