#!/bin/zsh
# Quit SketchCAD. A build in progress is abandoned; its attempts folder is kept.
/usr/bin/pkill -f "${0:A:h}/SketchCAD.app/Contents/MacOS/SketchCAD" && echo "SketchCAD quit" || echo "SketchCAD wasn't running"
