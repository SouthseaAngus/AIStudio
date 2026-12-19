# SketchCAD

Turns a rough sketch, a description, or both into a parametric FreeCAD model and a print-ready STL. It runs entirely on this Mac: Ollama does the thinking and FreeCAD does the modelling.

## How it works

1. **Plan.** A vision model (`gemma4:26b`) describes the sketch: its shape, every dimension written on it and any notes. Then `gpt-oss:120b` turns that and your description into a build plan: named dimensions, modelling steps, print orientation and any assumptions it had to make.
2. **Script.** A model turns the plan into a FreeCAD Python script. The script uses parametric objects (boxes, cylinders, cuts, fusions) whose sizes are linked to a spreadsheet called `Params`.
3. **Build.** A headless copy of FreeCAD runs the script in the background. It's stopped if it runs for more than 5 minutes (`buildTimeoutSeconds`), so a stuck geometry operation can't freeze anything. If FreeCAD is open with the MCP Bridge turned on, the finished model opens there.
4. **Look.** Each build is rendered from four directions (`preview.png`). The vision model compares the views with your description and sketch. If a feature you asked for is missing or the form is wrong, for example a bookend that couldn't hold books, its list of fixes goes back to the script writer. This happens up to 2 times (`maxLookFixes`; turn it off with `visualReview`).
5. **Check.** The part must be a single valid solid that sits flat on the bed and fits the K2 Pro's 300 × 300 × 300 mm build volume. Errors and failed checks go back to the model to fix, with up to 4 attempts. If more than 3% of the surface overhangs beyond 45°, the model gets one extra pass to make the part more printable. The version with the least overhang is kept.

The design rules assume PLA and a 0.4 mm nozzle:

- walls at least 1.2 mm thick
- holes 0.2 mm oversize
- 0.3 mm clearance between mating parts
- chamfers instead of fillets on downward-facing edges
- bridges no longer than 10 mm

## Build and open

```zsh
cd ~/AIStudio/apps/sketchcad
./build.sh        # makes SketchCAD.app
./start.sh        # opens it (builds first if needed)
```

To add a Stream Deck button, copy the Photoscan key to an empty key. Change all three of its commands, and set its icon to `apps/sketchcad/button.png`. The button builds SketchCAD the first time if needed, then opens it. The key is lit while SketchCAD is open and greyed out while it's closed.

| Stream Deck setting | Command |
|---|---|
| Run | `/Users/angus/AIStudio/apps/sketchcad/start.sh` |
| Status (running / stopped) | `/Users/angus/AIStudio/apps/sketchcad/status.sh` |
| Stop | `/Users/angus/AIStudio/apps/sketchcad/stop.sh` |

## Use

1. Drop a sketch onto the left panel, or use **Choose…** or **Paste**. A photo or scan works best when the dimensions are written on it.
2. Describe the part. Include what it's for, the sizes that matter and anything it must fit.
3. Optionally give it a name, then press **Generate** (⌘↩).

Each run is saved in `Output/YYYY/MM/YYYY-MM-DD <Name> CAD/`:

| File | What it is |
|---|---|
| `<Name>.FCStd` | The parametric model: one part that rebuilds from its script whenever you change a value in the `Params` spreadsheet. Needs the SketchCAD folder that the first build puts in FreeCAD's Mod folder; restart FreeCAD once after the first build. |
| `<Name>.stl` | Ready to slice in Creality Print. It sits on the bed at Z = 0. |
| `plan.md`, `plan.json` | The build plan, including the assumptions made. |
| `model.py` | The FreeCAD script that built the kept version. |
| `report.json` | Size, volume, capacity (for vessels), overhang area and bed contact. |
| `sketch reading.txt` | What the vision model saw in the sketch. |
| `attempts/` | Every attempt with its script, FreeCAD log and report. |
| `log.txt` | What happened, step by step. |

## Settings

The first run creates `settings.json` next to the app. **Settings** in the app opens it. Change a value and the next run uses it.

| Setting | Default | Notes |
|---|---|---|
| `visionModel` | `gemma4:26b` | Reads the sketch. Must accept images. |
| `designModel` | `gpt-oss:120b` | Writes the build plan. |
| `codeModel` | `qwen3.8:27b` | Won a bake-off against `gpt-oss:120b` and `qwen3-coder-next` on a vase, a bookend and a bridge (Output/sketchcad-bench). |
| `visionThink`, `designThink`, `codeThink` | `false`, `null`, `null` | `false` stops a thinking model using up its reply. `null` sends nothing; it's needed for `gpt-oss`, which can't turn thinking off. |
| `freecadBridgeURL` | `http://127.0.0.1:39280/mcp` | The FreeCAD MCP Bridge. |
| `freecadCmd` | `/Applications/FreeCAD.app/Contents/Resources/bin/freecadcmd` | The headless FreeCAD that builds each attempt. If it isn't there, any FreeCAD app in Applications is searched. |
| `buildTimeoutSeconds` | `300` | How long one build may run before it's stopped and the model is asked to simplify. |
| `maxAttempts` | `4` | |
| `improveOverhangs`, `overhangLimitPercent` | `true`, `3` | |
| `bedX/Y/Z`, `nozzle`, `material`, `printer` | K2 Pro, 0.4 mm, PLA | |

## Vessels

Vases, cups, pots and bottles are built with a tested `vessel()` helper rather than freehand geometry. The script gives it the silhouette as radii at a few heights, plus wall and floor thickness, and optionally a number of flutes and a twist. The result is always one valid, open-topped solid, and its capacity is reported in millilitres. If you ask for a capacity, SketchCAD measures what the model actually holds. It then scales the outer sizes (not the wall, floor or flutes) and rebuilds, up to 3 times, until the capacity is within 8%.

## Limits

- The output is as good as the model's reading of the sketch. Check `plan.md` for the assumptions and measure critical fits before printing a batch.
- Wall thickness isn't measured. It is only asked for in the plan, so check thin areas in the slicer preview.
