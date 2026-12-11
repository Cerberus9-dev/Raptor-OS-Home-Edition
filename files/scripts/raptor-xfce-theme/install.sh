#!/bin/bash
set -euo pipefail

# =============================================================================
# Raptor OS (Xfce) — Raptor GTK theme + app launcher category
#
# The full Raptor HUD is Plasma-only, but two of its pieces are plain
# freedesktop files that work on any desktop, so they live here instead:
#
#   - RaptorOS-GTK, the dark GTK theme (plain GTK CSS). Without it every GTK
#     Raptor app on Xfce renders in stock Adwaita instead of matching the
#     Plasma image. The theme is installed system-wide and applied on first
#     login by raptor-xfce-theme-apply.sh, which replaces the stock
#     Adwaita/Greybird default once; a later theme choice wins.
#   - The "Raptor OS" launcher category, a standard XDG menu merge file.
#     Whisker Menu reads the merge directory, so the X-RaptorOS apps group
#     together instead of scattering into generic categories.
#
# The Kvantum config from the HUD is deliberately left out: no Raptor app
# on this image uses Kvantum (Cortex is GTK4, Music is Slint).
# =============================================================================

mkdir -p /usr/share/themes/RaptorOS-GTK/gtk-3.0 /usr/share/themes/RaptorOS-GTK/gtk-4.0
mkdir -p /usr/share/desktop-directories /etc/xdg/menus/applications-merged

cat << 'EOF' > /usr/share/themes/RaptorOS-GTK/gtk-3.0/gtk.css
@define-color bg_color #111c27;
@define-color fg_color #d4e2ed;
@define-color base_color #0b1118;
@define-color text_color #d4e2ed;
@define-color selected_bg_color #58b8e8;
@define-color selected_fg_color #ffffff;
@define-color tooltip_bg_color #0b1118;
@define-color tooltip_fg_color #d4e2ed;
@define-color borders #2b3d4e;
@define-color accent #58b8e8;
* { -gtk-icon-style: symbolic; }
window, .background { background-color: @bg_color; color: @fg_color; }
headerbar { background: linear-gradient(to bottom, #182635, #111c27); border-bottom: 1px solid #58b8e8; padding: 4px 8px; min-height: 36px; }
headerbar .title { font-weight: 700; color: @fg_color; letter-spacing: 0.055em; }
button { background: #182635; border: 1px solid @borders; color: @fg_color; border-radius: 2px; padding: 4px 12px; transition: all 120ms ease; }
button:hover { background: #244b63; border-color: @accent; color: white; }
button.suggested-action  { background: @accent; border-color: @accent; color: white; }
button.destructive-action { background: #8b1a1a; border-color: #cc3333; color: white; }
entry { background: @base_color; border: 1px solid @borders; color: @fg_color; border-radius: 2px; padding: 4px 8px; caret-color: @accent; }
entry:focus { border-color: @accent; box-shadow: 0 0 0 1px @accent; }
treeview.view:selected, row:selected { background-color: @selected_bg_color; color: @selected_fg_color; }
scrollbar slider { background-color: #2b3d4e; border-radius: 2px; min-width: 6px; min-height: 6px; }
scrollbar slider:hover { background-color: @accent; }
tooltip { background-color: @tooltip_bg_color; border: 1px solid @borders; color: @tooltip_fg_color; border-radius: 2px; }
menubar, .menubar { background-color: #182635; border-bottom: 1px solid @borders; }
menu, .menu { background-color: #111c27; border: 1px solid @borders; }
menu menuitem:hover { background-color: @accent; color: white; }
notebook header { background-color: #182635; border-bottom: 1px solid @borders; }
notebook header tab:checked { background-color: @base_color; border-bottom: 2px solid @accent; }
progressbar progress { background-color: @accent; border-radius: 2px; }
/* Adwaita surfaces: restrained instrument-panel hierarchy, not a novelty cockpit. */
.card, .boxed-list { background-color: #182635; border: 1px solid #2b3d4e; border-radius: 6px; }
.navigation-sidebar, .sidebar { background-color: #0e1721; border-right: 1px solid #2b3d4e; }
.navigation-sidebar row:selected, .sidebar row:selected { background-color: #203d52; color: #ffffff; border-left: 2px solid @accent; }
.toolbar, .toolbarview > .toolbar { background-color: #182635; border-bottom: 1px solid #2b3d4e; }
.status-page .icon { color: #58b8e8; }
.dim-label, .caption { color: #9aabba; }
switch:checked, checkbutton check:checked, radiobutton radio:checked { background-color: #287c68; border-color: #65c98f; }
.warning { color: #f5b85c; }
.success { color: #65c98f; }
separator { background-color: #2b3d4e; }

checkbutton check, radiobutton radio { background: @base_color; border: 1px solid @borders; }
checkbutton check:checked, radiobutton radio:checked { background-color: @accent; border-color: @accent; }
scale trough { background-color: #2b3d4e; border-radius: 2px; min-height: 4px; }
scale highlight { background-color: @accent; border-radius: 2px; }
EOF
cp /usr/share/themes/RaptorOS-GTK/gtk-3.0/gtk.css /usr/share/themes/RaptorOS-GTK/gtk-4.0/gtk.css

cat << 'EOF' > /usr/share/themes/RaptorOS-GTK/index.theme
[Desktop Entry]
Type=X-GNOME-Metatheme
Name=RaptorOS-GTK
Comment=Aviation-inspired Raptor OS dark GTK style
Encoding=UTF-8

[X11 Properties]
GtkTheme=RaptorOS-GTK
MetacityTheme=RaptorOS-GTK

CursorTheme=Adwaita
ButtonLayout=close,minimize,maximize:

[KDE]
WidgetStyle=kvantum
EOF

cat << 'EOF' > /usr/share/desktop-directories/raptor-os.directory
[Desktop Entry]
Type=Directory
Name=Raptor OS
Comment=Raptor OS tools and utilities
Icon=computer
EOF

cat << 'MENUEOF' > /etc/xdg/menus/applications-merged/raptor-os.menu
<!DOCTYPE Menu PUBLIC "-//freedesktop//DTD Menu 1.0//EN"
  "http://www.freedesktop.org/standards/menu-spec/menu-1.0.dtd">
<Menu>
  <Name>Applications</Name>
  <Menu>
    <Name>Raptor OS</Name>
    <Directory>raptor-os.directory</Directory>
    <Include>
      <Category>X-RaptorOS</Category>
    </Include>
  </Menu>
</Menu>
MENUEOF

# ── First-login theme apply ───────────────────────────────────────────────────
# The theme is installed system-wide, but xfce4-settings keeps the user's
# choice in xfconf. This runs once from /etc/xdg/autostart on Xfce and only
# replaces the stock default, so a user who picked another theme keeps it.
cat > /usr/bin/raptor-xfce-theme-apply.sh <<'APPLY'
#!/bin/bash
set -euo pipefail

STAMP="${XDG_DATA_HOME:-$HOME/.local/share}/raptor/xfce-theme-applied"
[[ -e "$STAMP" ]] && exit 0
command -v xfconf-query >/dev/null 2>&1 || exit 0

current="$(xfconf-query -c xsettings -p /Net/ThemeName 2>/dev/null || true)"
if [[ -z "$current" || "$current" == "Adwaita" || "$current" == "Greybird" ]]; then
    xfconf-query -c xsettings -p /Net/ThemeName -n -t string -s RaptorOS-GTK 2>/dev/null \
        || xfconf-query -c xsettings -p /Net/ThemeName -s RaptorOS-GTK 2>/dev/null || true
fi

# Papirus-Dark matches the Plasma image's icon set. Only set it when the
# icon theme is still the stock default and Papirus-Dark is installed.
if [[ -d /usr/share/icons/Papirus-Dark ]]; then
    icon_current="$(xfconf-query -c xsettings -p /Net/IconThemeName 2>/dev/null || true)"
    if [[ -z "$icon_current" || "$icon_current" == "Adwaita" ]]; then
        xfconf-query -c xsettings -p /Net/IconThemeName -n -t string -s Papirus-Dark 2>/dev/null \
            || xfconf-query -c xsettings -p /Net/IconThemeName -s Papirus-Dark 2>/dev/null || true
    fi
fi

mkdir -p "$(dirname "$STAMP")"
touch "$STAMP"
APPLY
chmod 0755 /usr/bin/raptor-xfce-theme-apply.sh
bash -n /usr/bin/raptor-xfce-theme-apply.sh

# Self-check: every file this installer owns must exist and be non-empty.
test -s /usr/share/themes/RaptorOS-GTK/gtk-3.0/gtk.css
test -s /usr/share/themes/RaptorOS-GTK/gtk-4.0/gtk.css
test -s /usr/share/themes/RaptorOS-GTK/index.theme
test -s /usr/share/desktop-directories/raptor-os.directory
test -s /etc/xdg/menus/applications-merged/raptor-os.menu
test -x /usr/bin/raptor-xfce-theme-apply.sh
echo "RAPTOR_XFCE_THEME_READY: RaptorOS-GTK theme, first-login apply helper and Raptor OS menu category installed"
