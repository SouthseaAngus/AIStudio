#!/bin/zsh
# Opens SketchCAD, building it first if needed. Safe to run from Stream Deck or Finder.
APP_DIR="${0:A:h}"
if [[ ! -x "$APP_DIR/SketchCAD.app/Contents/MacOS/SketchCAD" ]]; then
  "$APP_DIR/build.sh" >"$APP_DIR/build.log" 2>&1 || { /usr/bin/open -a Console "$APP_DIR/build.log"; exit 1 }
fi
/usr/bin/open "$APP_DIR/SketchCAD.app"
