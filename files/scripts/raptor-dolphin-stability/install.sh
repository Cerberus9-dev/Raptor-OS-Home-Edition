#!/bin/bash
set -euo pipefail

# ═════════════════════════════════════════════════════════════════════════════
# Raptor OS, Dolphin stability hardening (archive selection freeze/crash)
# ═════════════════════════════════════════════════════════════════════════════
# Selecting or right-clicking files makes Dolphin load every KFileItemAction
# plugin that agrees with the selection's MIME types, to decide which context
# actions to offer. Ark ships three such plugins, "Compress", "Extract" and
# the drag&drop extract, and all three advertise "application/octet-stream",
# so they are queried for virtually ANY selection, archive or not.
#
# To decide whether to show themselves each plugin then calls determineMimeType
# on EVERY selected file; on a big or many-file selection that per-file MIME
# scan blocks the UI for seconds (KDE bug 499551), and loading the kerfuffle
# plugins can segfault Dolphin outright (KDE bugs 482016, 420429). Disabling
# these context actions is the upstream-blessed workaround; it only removes the
# right-click "Compress/Extract" entries. Double-clicking an archive to open
# it in Raptor Ark (wired up via raptor-mimeapps.list) is unaffected.
#
# On top of that, selecting an archive makes Dolphin compute its "Contents"
# through KFileMetaData's in-process archive extractor (libarchive / KF6Archive).
# On a big archive, or a slow/loaded disk, that blocking read wedges the UI.
# and if Baloo was running it queues behind baloo's own content reads (KDE bug
# 495145). We therefore also drop kfilemetadata's archive + AppImage extractors
# (AppImage is an ISO-level reader too), so selecting a .zip can never read the
# file's contents for metadata again. Raptor Ark keeps Ark's own kerfuffle
# engine, so opening archives still works. The image explicitly installs Ark,
# 7-Zip and Info-ZIP unzip, and maps common archive MIME aliases to Raptor Ark
# (raptor-ark.desktop) so opening an archive from the desktop uses the Raptor
# entry point and does not route it back into Dolphin (KDE bug 528054).
#
# KFileItemAction + kfilemetadata plugins can't be turned off through KPlugin
# config, so we drop the plugin .so (+ metadata .json) files from the image at
# build time. Both the lib64 and lib Qt6 plugin roots are covered for
# Fedora/Bazzite.
# ═════════════════════════════════════════════════════════════════════════════

PLUGIN_DIRS=(
    /usr/lib64/qt6/plugins/kf6/kfileitemaction
    /usr/lib/qt6/plugins/kf6/kfileitemaction
)

PLUGINS=(
    compressfileitemaction  # "Compress as ZIP / 7z" context menu
    extractfileitemaction   # "Extract here / Extract to" context menu
    ark_dndextract          # "Extract" drag-and-drop action
)

removed=0
for dir in "${PLUGIN_DIRS[@]}"; do
    [[ -d "${dir}" ]] || continue
    for plugin in "${PLUGINS[@]}"; do
        for ext in so json; do
            if [[ -f "${dir}/${plugin}.${ext}" ]]; then
                rm -f "${dir}/${plugin}.${ext}"
                echo "raptor-dolphin-stability: removed ${dir}/${plugin}.${ext}"
                removed=$((removed + 1))
            fi
        done
    done
done

if ! command -v ark >/dev/null 2>&1; then
    echo "raptor-dolphin-stability: Ark is required for the configured archive associations" >&2
    exit 1
fi
if ! command -v unzip >/dev/null 2>&1; then
    echo "raptor-dolphin-stability: unzip backend is missing" >&2
    exit 1
fi
if command -v 7z >/dev/null 2>&1 || command -v 7zz >/dev/null 2>&1 || command -v 7za >/dev/null 2>&1; then
    echo "raptor-dolphin-stability: applied targeted Ark context-menu workaround (${removed} plugin files removed); Ark, unzip and 7-Zip are available."
else
    echo "raptor-dolphin-stability: applied targeted Ark context-menu workaround (${removed} plugin files removed); Ark and unzip are available, but the 7-Zip backend is missing so 7z archives may not open." >&2
fi

# Raptor Ark is the dedicated archive application. It wraps the installed Ark
# engine with stable Raptor commands and owns the archive MIME handlers, even
# while the slow upstream context-menu plugins stay disabled.

# ── In-process archive metadata extractors (KFileMetaData) ──────────────────
# Name varies across distros (kfilemetadata_archiveextractor.so vs bare
# archiveextractor.so), so match by substring case-insensitively.
METADATA_DIRS=(
    /usr/lib64/qt6/plugins/kf6/kfilemetadata
    /usr/lib/qt6/plugins/kf6/kfilemetadata
)

for dir in "${METADATA_DIRS[@]}"; do
    [[ -d "${dir}" ]] || continue
    while IFS= read -r f; do
        [[ -n "${f}" ]] || continue
        rm -f "${f}"
        echo "raptor-dolphin-stability: removed ${f}"
        removed=$((removed + 1))
    done < <(find "${dir}" -maxdepth 1 -type f \
        \( -iname '*archiveextractor*' -o -iname '*appimageextractor*' \))
done

if [[ "${removed}" -gt 0 ]]; then
    echo "raptor-dolphin-stability: archive metadata reading disabled (${removed} total files removed)."
fi


# ── Raptor Ark: the Raptor-modified archive manager entry point ─────────────
# Everything that opens or acts on archives binds to raptor-ark.desktop /
# /usr/bin/raptor-ark, not the stock org.kde.ark.desktop launcher. The wrapper
# keeps a stable Raptor CLI (--raptor-extract-here, --raptor-extract-to,
# --raptor-add) in front of the installed Ark engine and gives desktop launches
# a predictable helper-tool PATH.
cat > /usr/bin/raptor-ark <<'RAPTOR_ARK'
#!/usr/bin/env bash
# Raptor Ark, the Raptor OS archive manager entry point.
#
# Raptor Ark wraps the system Ark engine with stable Raptor actions used by
# raptor-ark.desktop and the Dolphin KIO service menus. If Ark's command-line
# switches change later, only this wrapper needs to change.
set -u

find_ark() {
    if [[ -n "${RAPTOR_ARK_REAL_BIN:-}" ]]; then
        [[ -x "$RAPTOR_ARK_REAL_BIN" ]] && printf '%s\n' "$RAPTOR_ARK_REAL_BIN" && return 0
        return 1
    fi
    local candidate
    for candidate in /usr/bin/ark /usr/local/bin/ark /usr/libexec/ark; do
        if [[ -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

if ! ARK_BIN="$(find_ark)"; then
    message="Raptor Ark: the Ark archive engine is not installed."
    echo "$message" >&2
    if command -v notify-send >/dev/null 2>&1; then
        notify-send --app-name="Raptor OS" --icon=raptor-ark "Raptor Ark" "$message" 2>/dev/null || true
    fi
    exit 127
fi

# Desktop launchers can start with a minimal PATH. Keep 7z, unzip and other
# Ark helper tools reachable so extraction works from the file manager.
export PATH="/usr/local/bin:/usr/bin:/bin${PATH:+:$PATH}"

# Stable Raptor actions used by raptor-ark.desktop and the KIO service menus.
case "${1:-}" in
    --raptor-extract-here)
        shift
        exec "$ARK_BIN" --autodestination --autosubfolder "$@"
        ;;
    --raptor-extract-to)
        shift
        exec "$ARK_BIN" --dialog "$@"
        ;;
    --raptor-add)
        shift
        # --dialog opens Ark's add dialog to ask for the archive name and
        # format. Without it, passing one or more files makes Ark enter batch
        # mode and fail with "You need to either supply a filename ... or a
        # suffix ... with the --autofilename argument".
        exec "$ARK_BIN" --add --dialog "$@"
        ;;
    --raptor-version)
        printf '%s\n' 'Raptor Ark (Ark archive engine)'
        exec "$ARK_BIN" --version
        ;;
    *)
        exec "$ARK_BIN" "$@"
        ;;
esac
RAPTOR_ARK
chmod 0755 /usr/bin/raptor-ark

# Raptor Ark icon: same badge family as the other Raptor apps, with an archive
# box glyph, so Raptor Ark does not fall back to a generic archive icon.
mkdir -p /usr/share/icons/hicolor/scalable/apps
cat <<'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-ark.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#a970ff"/>
      <stop offset="100%" stop-color="#140b24"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <circle cx="32" cy="32" r="24" fill="none" stroke="#d8b4fe" stroke-width="1.5" stroke-dasharray="12 4" stroke-linecap="round"/>
  <line x1="32" y1="10" x2="32" y2="18" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <line x1="32" y1="46" x2="32" y2="54" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <line x1="10" y1="32" x2="18" y2="32" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <line x1="46" y1="32" x2="54" y2="32" stroke="#ede9fe" stroke-width="2" stroke-linecap="round"/>
  <rect x="19" y="27" width="26" height="17" rx="2.5" fill="white" opacity="0.95"/>
  <rect x="17" y="22" width="30" height="6" rx="2" fill="#f5f3ff"/>
  <rect x="29.5" y="22" width="5" height="22" fill="#7c3aed"/>
  <rect x="30.5" y="25" width="3" height="2" fill="white"/>
  <rect x="30.5" y="29" width="3" height="2" fill="white"/>
  <rect x="30.5" y="33" width="3" height="2" fill="white"/>
  <rect x="30.5" y="37" width="3" height="2" fill="white"/>
</svg>
SVGEOF
gtk-update-icon-cache /usr/share/icons/hicolor 2>/dev/null || true

install -d /usr/share/applications
cat > /usr/share/applications/raptor-ark.desktop <<'RAPTOR_ARK_DESKTOP'
[Desktop Entry]
Type=Application
Version=1.0
Name=Raptor Ark
GenericName=Archive Manager
Comment=Open and manage archives with Raptor Ark
Exec=/usr/bin/raptor-ark %U
TryExec=/usr/bin/raptor-ark
Icon=raptor-ark
Terminal=false
Categories=Qt;KDE;Utility;Archiving;
StartupNotify=true
MimeType=application/zip;application/x-zip;application/x-zip-compressed;application/x-cbz;application/x-tar;application/x-compressed-tar;application/x-7z-compressed;application/x-rar;application/vnd.rar;application/x-rar-compressed;application/x-cbr;application/vnd.comicbook+zip;application/vnd.comicbook-rar;application/x-bzip2;application/x-gzip;application/x-lzma;application/x-lzip;application/x-zstd;application/zstd;application/x-cpio;application/x-archive;application/x-iso9660-image;application/x-cd-image;application/vnd.ms-cab-compressed;application/x-rpm;application/vnd.debian.binary-package;application/java-archive;application/x-bzip;application/x-bzip-compressed-tar;application/gzip;application/x-xz;application/x-xz-compressed-tar;application/x-lzma-compressed-tar;application/x-lzip-compressed-tar;application/x-lz4;application/x-lz4-compressed-tar;application/x-lzop;application/x-lrzip;application/x-compress;application/x-lha;application/x-lzh-compressed;application/x-arj;application/x-zstd-compressed-tar;application/x-gtar;application/x-tgz;application/x-tbz;application/x-tbz2;application/x-txz;application/x-tlz;application/x-cab;application/x-deb;
RAPTOR_ARK_DESKTOP
chmod 0644 /usr/share/applications/raptor-ark.desktop

# Hide the stock Ark menu entry so app launchers and "Open With" offer only
# Raptor Ark. The installed Ark engine stays available to the wrapper.
STOCK_ARK_DESKTOP=/usr/share/applications/org.kde.ark.desktop
if [[ -f "$STOCK_ARK_DESKTOP" ]]; then
    awk '
        BEGIN { in_entry = 0 }
        /^\[Desktop Entry\][[:space:]]*$/ {
            print
            print "NoDisplay=true"
            in_entry = 1
            next
        }
        /^\[/ { in_entry = 0 }
        in_entry && /^NoDisplay=/ { next }
        { print }
    ' "$STOCK_ARK_DESKTOP" > "$STOCK_ARK_DESKTOP.raptor-tmp" \
        && mv "$STOCK_ARK_DESKTOP.raptor-tmp" "$STOCK_ARK_DESKTOP" \
        || rm -f "$STOCK_ARK_DESKTOP.raptor-tmp"
fi
update-desktop-database /usr/share/applications >/dev/null 2>&1 || true

# ── Raptor-owned KIO service menus ──────────────────────────────────────────
# Replace the removed upstream Ark context-menu plugins with small service
# entries that call Raptor Ark's stable command interface. This keeps archive
# actions available without loading the per-selection MIME-scanning plugins.
SERVICE_MENU_DIR=/usr/share/kio/servicemenus
install -d "$SERVICE_MENU_DIR"

cat > "$SERVICE_MENU_DIR/raptor-ark-extract.desktop" <<'ARK_EXTRACT'
[Desktop Entry]
Type=Service
Name=Raptor Ark
Icon=raptor-ark
TryExec=/usr/bin/raptor-ark
X-KDE-Submenu=Raptor Ark
X-KDE-Protocols=file
X-KDE-RequiredNumberOfUrls=1
MimeType=application/zip;application/x-zip;application/x-zip-compressed;application/x-tar;application/x-compressed-tar;application/x-7z-compressed;application/x-rar;application/vnd.rar;application/x-rar-compressed;application/x-bzip;application/x-bzip2;application/x-bzip-compressed-tar;application/gzip;application/x-gzip;application/x-xz;application/x-xz-compressed-tar;application/x-lzma;application/x-lzma-compressed-tar;application/x-lzip;application/x-lzip-compressed-tar;application/x-lz4;application/x-lz4-compressed-tar;application/x-lzop;application/x-lrzip;application/x-compress;application/x-lha;application/x-lzh-compressed;application/x-arj;application/x-zstd;application/zstd;application/x-zstd-compressed-tar;application/x-cpio;application/x-archive;application/x-gtar;application/x-tgz;application/x-tbz;application/x-tbz2;application/x-txz;application/x-tlz;application/x-iso9660-image;application/x-cd-image;application/vnd.ms-cab-compressed;application/x-cab;application/x-rpm;application/vnd.debian.binary-package;application/x-deb;application/java-archive;application/x-cbz;application/x-cbr;application/vnd.comicbook+zip;application/vnd.comicbook-rar;
Actions=extractHere;extractTo;openInRaptorArk;

[Desktop Action extractHere]
Name=Extract Here (into a folder)
Icon=raptor-ark
# Raptor Ark keeps Ark's own interface (no --batch) so the user sees progress
# and knows when extraction finishes; the wrapper maps this to Ark's
# --autodestination --autosubfolder options.
Exec=/usr/bin/raptor-ark --raptor-extract-here %F

[Desktop Action extractTo]
Name=Extract To
Icon=raptor-ark
Exec=/usr/bin/raptor-ark --raptor-extract-to %F

[Desktop Action openInRaptorArk]
Name=Open in Raptor Ark
Icon=raptor-ark
Exec=/usr/bin/raptor-ark %F
ARK_EXTRACT
chmod 0755 "$SERVICE_MENU_DIR/raptor-ark-extract.desktop"

cat > "$SERVICE_MENU_DIR/raptor-ark-create.desktop" <<'ARK_CREATE'
[Desktop Entry]
Type=Service
Name=Raptor Ark
Icon=raptor-ark
TryExec=/usr/bin/raptor-ark
X-KDE-Submenu=Raptor Ark
X-KDE-Protocols=file
X-KDE-MinNumberOfUrls=1
MimeType=application/*;audio/*;font/*;image/*;inode/directory;message/*;model/*;multipart/*;text/*;video/*;x-content/*;
Actions=createArchive;

[Desktop Action createArchive]
Name=Create Archive
Icon=raptor-ark
Exec=/usr/bin/raptor-ark --raptor-add %F
ARK_CREATE
chmod 0755 "$SERVICE_MENU_DIR/raptor-ark-create.desktop"

echo "raptor-dolphin-stability: installed Raptor Ark wrapper, desktop entry and extract/create context actions."

# ── Self-check ────────────────────────────────────────────────────────────────
for required in \
    /usr/bin/raptor-ark \
    /usr/share/icons/hicolor/scalable/apps/raptor-ark.svg \
    /usr/share/applications/raptor-ark.desktop \
    "$SERVICE_MENU_DIR/raptor-ark-extract.desktop" \
    "$SERVICE_MENU_DIR/raptor-ark-create.desktop"; do
    if [[ ! -s "$required" ]]; then
        echo "RAPTOR_ARK_PAYLOAD_MISSING:$required" >&2
        exit 1
    fi
done
bash -n /usr/bin/raptor-ark || exit 1
if ! grep -q '^Exec=/usr/bin/raptor-ark %U$' /usr/share/applications/raptor-ark.desktop; then
    echo "RAPTOR_ARK_DESKTOP_EXEC_INVALID" >&2
    exit 1
fi
if ! grep -q '^MimeType=.*application/zip;.*application/x-deb;$' /usr/share/applications/raptor-ark.desktop; then
    echo "RAPTOR_ARK_DESKTOP_MIME_INVALID" >&2
    exit 1
fi
if ! grep -q '^Exec=/usr/bin/raptor-ark --raptor-extract-here %F$' "$SERVICE_MENU_DIR/raptor-ark-extract.desktop" \
    || ! grep -q '^Exec=/usr/bin/raptor-ark --raptor-extract-to %F$' "$SERVICE_MENU_DIR/raptor-ark-extract.desktop" \
    || ! grep -q '^Exec=/usr/bin/raptor-ark %F$' "$SERVICE_MENU_DIR/raptor-ark-extract.desktop" \
    || ! grep -q '^Exec=/usr/bin/raptor-ark --raptor-add %F$' "$SERVICE_MENU_DIR/raptor-ark-create.desktop"; then
    echo "RAPTOR_ARK_SERVICE_MENU_EXEC_INVALID" >&2
    exit 1
fi
if [[ -f "$STOCK_ARK_DESKTOP" ]] && ! grep -q '^NoDisplay=true$' "$STOCK_ARK_DESKTOP"; then
    echo "RAPTOR_ARK_STOCK_LAUNCHER_VISIBLE" >&2
    exit 1
fi
