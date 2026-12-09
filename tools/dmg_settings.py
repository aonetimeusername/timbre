# dmgbuild settings for Timbre.dmg (used by tools/release.sh).
# Builds the window layout headlessly: no Finder window opens.
import os.path

app = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
appname = os.path.basename(app)

format = "ULFO"            # lzfse, macOS 10.11+
filesystem = "APFS"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = defines.get("volume_icon")  # noqa: F821
background = defines["background"]  # noqa: F821

window_rect = ((200, 140), (600, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
arrange_by = None
icon_size = 112
text_size = 13
icon_locations = {appname: (150, 190), "Applications": (450, 190)}
