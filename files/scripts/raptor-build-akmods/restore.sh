#!/bin/bash
set -euo pipefail

AKMODSBUILD=/usr/sbin/akmodsbuild
BACKUP=/usr/sbin/akmodsbuild.raptor-orig

if [[ -f "$BACKUP" ]]; then
    if [[ ! -f "$AKMODSBUILD" ]]; then
        echo "ERROR: akmodsbuild disappeared before the original could be restored." >&2
        exit 1
    fi
    cp -p "$BACKUP" "$AKMODSBUILD"
    rm -f "$BACKUP"
    echo "Restored the original akmodsbuild helper; temporary build patch removed."
else
    echo "No temporary akmodsbuild patch was applied; nothing to restore."
fi
