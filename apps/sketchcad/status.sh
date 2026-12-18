#!/bin/zsh
# Exit 0 and print "running" while SketchCAD is open, else exit 1: for Stream Deck polling.
if /usr/bin/pgrep -f "${0:A:h}/SketchCAD.app/Contents/MacOS/SketchCAD" >/dev/null; then echo running; exit 0; fi
echo stopped; exit 1
