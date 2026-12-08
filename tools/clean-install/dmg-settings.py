# dmgbuild settings for the clean installer's disk image: one icon, the
# installer, in the middle of the window, over art that says to double-click
# it. No Applications shortcut: the installer puts the app there itself.
#
#   dmgbuild -s tools/clean-install/dmg-settings.py \
#            -D app=<path/to/Install App.app> -D background=<path/to/bg.png> \
#            "Install <AppName>" out.dmg
#
# Keep WINDOW and APP_XY in step with tools/clean-install/make-background.py,
# whose caption sits under this icon.
import os.path

app = defines.get("app")
background = defines.get("background")
app_name = os.path.basename(app)

WINDOW = ((240, 180), (540, 380))
APP_XY = (270, 140)

format = "UDZO"
compression_level = 9
files = [app]
symlinks = {}
icon_locations = {app_name: APP_XY}

window_rect = WINDOW
default_view = "icon-view"
icon_size = 128
text_size = 13
arrange_by = None
grid_offset = (0, 0)
label_pos = "bottom"

show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
