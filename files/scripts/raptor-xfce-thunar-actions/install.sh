#!/usr/bin/env bash
# Install the Raptor Wine / Proton right-click entries as Thunar custom
# actions on the Xfce image.
#
# Thunar does not read Dolphin's KIO servicemenus, so the right-click Wine
# entries that ship on the Plasma image (files/scripts/raptor-wine/
# install.sh writes them to /usr/share/kio/servicemenus/) are inert here.
# The Xfce equivalent is a system-wide custom-actions file: Thunar reads
# /etc/xdg/Thunar/uca.xml when no per-user ~/.config/Thunar/uca.xml
# exists, which is the case on a fresh image. A per-user file, if the user
# ever creates one, wins — that is Thunar's own precedence, and it is the
# user's file then.
#
# The actions mirror the Dolphin entries exactly: same names, same icons,
# same commands (raptor-wine-open / raptor-proton-open), same *.exe/*.msi
# patterns. The Wine installer still writes the servicemenu files too —
# they are harmless on Xfce — but only the uca.xml actions are reachable
# from Thunar's right-click menu.
set -euo pipefail

UCA_DIR=/etc/xdg/Thunar
UCA_FILE="$UCA_DIR/uca.xml"

mkdir -p "$UCA_DIR"
cat > "$UCA_FILE" <<'UCAEOF'
<?xml version="1.0" encoding="UTF-8"?>
<actions>
<action>
	<icon>application-x-ms-dos-executable</icon>
	<name>Run with Raptor Wine</name>
	<unique-id>1782000000000000-1</unique-id>
	<command>raptor-wine-open %F</command>
	<description>Run this Windows program with Raptor Wine</description>
	<patterns>*.exe;*.msi</patterns>
	<startup-notify/>
	<other-files/>
</action>
<action>
	<icon>applications-games</icon>
	<name>Run with Raptor Proton</name>
	<unique-id>1782000000000000-2</unique-id>
	<command>raptor-proton-open %F</command>
	<description>Run this Windows program with Raptor Proton</description>
	<patterns>*.exe;*.msi</patterns>
	<startup-notify/>
	<other-files/>
</action>
</actions>
UCAEOF

# Self-check: the file must parse as XML and contain both actions.
python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$UCA_FILE"
grep -q "raptor-wine-open %F" "$UCA_FILE"
grep -q "raptor-proton-open %F" "$UCA_FILE"
grep -q "<other-files/>" "$UCA_FILE"
