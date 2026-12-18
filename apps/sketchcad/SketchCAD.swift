// SketchCAD: a sketch and/or a description in; a parametric FreeCAD model and a print-ready STL out.
//
// 1. A local vision model in Ollama reads the sketch and description and writes a build plan.
// 2. A local model turns the plan into a FreeCAD Python script.
// 3. A headless FreeCAD runs the script, with a time limit; the result opens in FreeCAD through its MCP bridge.
// 4. The result is checked for printing; failures and heavy overhangs go back to the model to fix.
//
// Build with ./build.sh. Settings live in settings.json next to the app.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings

struct Settings: Codable {
    var ollamaHost = "http://127.0.0.1:11434"
    var visionModel = "gemma4:26b"      // reads the sketch; must accept images
    var designModel = "gpt-oss:120b"    // writes the build plan
    var codeModel = "gpt-oss:120b"      // slower than gemma4, but far better at FreeCAD scripts
    var visionThink: Bool? = false
    var designThink: Bool? = nil        // gpt-oss can't turn thinking off, so don't send it
    var codeThink: Bool? = nil          // gpt-oss can't turn thinking off, so don't send it
    var numCtx = 16384
    var freecadBridgeURL = "http://127.0.0.1:39280/mcp"
    var freecadCmd = "/Applications/FreeCAD.app/Contents/Resources/bin/freecadcmd"
    var maxAttempts = 4
    var buildTimeoutSeconds = 300.0
    var improveOverhangs = true
    var overhangLimitPercent = 3.0
    var bedX = 300.0
    var bedY = 300.0
    var bedZ = 300.0
    var nozzle = 0.4
    var material = "PLA"
    var printer = "Creality K2 Pro"

    /// Defaults, overlaid with whatever keys settings.json sets. Writes the defaults if the file is missing.
    static func load(from url: URL) -> Settings {
        let defaults = Settings()
        guard let data = try? Data(contentsOf: url) else {
            if let out = try? prettyEncoder().encode(defaults) { try? out.write(to: url) }
            return defaults
        }
        guard let user = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let defData = try? JSONEncoder().encode(defaults),
              var merged = (try? JSONSerialization.jsonObject(with: defData)) as? [String: Any]
        else { return defaults }
        for (key, value) in user { merged[key] = value }
        guard let mergedData = try? JSONSerialization.data(withJSONObject: merged),
              let settings = try? JSONDecoder().decode(Settings.self, from: mergedData)
        else { return defaults }
        return settings
    }

    static func prettyEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

enum Paths {
    /// apps/sketchcad (the folder holding SketchCAD.app)
    static let appDir = Bundle.main.bundleURL.deletingLastPathComponent()
    /// ~/AIStudio
    static let root = appDir.deletingLastPathComponent().deletingLastPathComponent()
    static let output = root.appendingPathComponent("Output")
    static let settings = appDir.appendingPathComponent("settings.json")
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Ollama

struct Ollama {
    let host: String
    let numCtx: Int

    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 1200
        c.timeoutIntervalForResource = 3600
        return URLSession(configuration: c)
    }()

    func installedModels() async throws -> [String] {
        guard let url = URL(string: host + "/api/tags") else { throw AppError("Bad Ollama host: \(host)") }
        let (data, _) = try await Ollama.session.data(from: url)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let models = json?["models"] as? [[String: Any]] ?? []
        return models.compactMap { $0["name"] as? String }
    }

    func chat(model: String, system: String, user: String, images: [Data] = [],
              json: Bool = false, think: Bool? = nil) async throws -> String {
        guard let url = URL(string: host + "/api/chat") else { throw AppError("Bad Ollama host: \(host)") }
        var userMessage: [String: Any] = ["role": "user", "content": user]
        if !images.isEmpty { userMessage["images"] = images.map { $0.base64EncodedString() } }
        var payload: [String: Any] = [
            "model": model,
            "stream": false,
            "options": ["temperature": 0.2, "num_ctx": numCtx],
            "messages": [["role": "system", "content": system], userMessage],
        ]
        if json { payload["format"] = "json" }
        if let think { payload["think"] = think }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await Ollama.session.data(for: request)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let detail = body?["error"] as? String ?? String(decoding: data, as: UTF8.self)
            throw AppError("Ollama (\(model)) returned \(http.statusCode): \(detail)")
        }
        let content = (body?["message"] as? [String: Any])?["content"] as? String ?? ""
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AppError("\(model) returned an empty reply.")
        }
        return content
    }
}

// MARK: - FreeCAD MCP bridge (streamable HTTP)

final class FreeCADBridge {
    let url: URL
    private var sessionID: String?
    private var protocolVersion: String?
    private var nextID = 1
    private var toolName = "execute_python"
    private var argName = "code"

    init(url: URL) { self.url = url }

    private func post(_ body: [String: Any], timeout: TimeInterval = 30) async throws -> [String: Any]? {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        // Every request after initialize must name the protocol version agreed there.
        if let protocolVersion { request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        if let id = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = id }
        guard (200..<300).contains(http.statusCode) else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let detail = (obj?["error"] as? [String: Any])?["message"] as? String ?? String(decoding: data, as: UTF8.self)
            throw AppError("FreeCAD bridge returned HTTP \(http.statusCode): \(detail)")
        }
        if data.isEmpty { return nil }
        let text = String(decoding: data, as: UTF8.self)
        let type = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        if type.contains("text/event-stream") {
            // Take the last data: line that carries a JSON-RPC reply.
            var reply: [String: Any]?
            for line in text.split(separator: "\n") where line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                   obj["result"] != nil || obj["error"] != nil {
                    reply = obj
                }
            }
            return reply
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func request(_ method: String, _ params: [String: Any], timeout: TimeInterval = 30) async throws -> [String: Any] {
        let id = nextID
        nextID += 1
        let reply = try await post(["jsonrpc": "2.0", "id": id, "method": method, "params": params], timeout: timeout)
        if let error = reply?["error"] as? [String: Any] {
            throw AppError("FreeCAD bridge: \(error["message"] as? String ?? "error")")
        }
        return reply?["result"] as? [String: Any] ?? [:]
    }

    /// Connects and finds the tool that runs Python code.
    func connect() async throws {
        let hello = try await request("initialize", [
            "protocolVersion": "2025-11-25",
            "capabilities": [String: Any](),
            "clientInfo": ["name": "SketchCAD", "version": "0.1"],
        ], timeout: 5)
        protocolVersion = hello["protocolVersion"] as? String ?? "2025-11-25"
        _ = try? await post(["jsonrpc": "2.0", "method": "notifications/initialized"], timeout: 5)
        if let tools = (try? await request("tools/list", [:], timeout: 5))?["tools"] as? [[String: Any]] {
            let pick = tools.first { t in
                let n = (t["name"] as? String ?? "").lowercased()
                return n.contains("exec") && !n.contains("file")
            }
            if let pick, let name = pick["name"] as? String {
                toolName = name
                let props = (pick["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
                if props["code"] == nil, let first = props.keys.sorted().first { argName = first }
            }
        }
    }

    /// Runs Python inside the FreeCAD GUI. Returns whatever text the tool sent back.
    func run(code: String, timeout: TimeInterval = 60) async throws -> String {
        let result = try await request("tools/call", ["name": toolName, "arguments": [argName: code]], timeout: timeout)
        let content = result["content"] as? [[String: Any]] ?? []
        let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        if result["isError"] as? Bool == true { throw AppError("FreeCAD: \(text)") }
        return text
    }
}

// MARK: - Plan

struct Parameter {
    var name: String
    var value: Double
    var unit: String
    var description: String
}

struct Plan {
    var name: String
    var summary: String
    var parameters: [Parameter]
    var json: String          // the plan as sent to the code model, with tidied parameter names
    var markdown: String

    static func parse(_ text: String, fallbackName: String) throws -> Plan {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"),
              var obj = (try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8))) as? [String: Any]
        else { throw AppError("The design model didn't return a readable plan:\n\(text.prefix(800))") }

        var used = Set<String>()
        var params: [Parameter] = []
        var rawParams: [[String: Any]] = []
        for var p in obj["parameters"] as? [[String: Any]] ?? [] {
            let value: Double? = (p["value"] as? NSNumber)?.doubleValue ?? Double("\(p["value"] ?? "")")
            guard let value, value.isFinite else { continue }
            var name = safeName(p["name"] as? String ?? "p")
            var n = 2
            let base = name
            while used.contains(name) { name = "\(base)_\(n)"; n += 1 }
            used.insert(name)
            p["name"] = name
            p["value"] = value
            rawParams.append(p)
            params.append(Parameter(name: name, value: value,
                                    unit: p["unit"] as? String ?? "mm",
                                    description: p["description"] as? String ?? ""))
        }
        obj["parameters"] = rawParams

        let name = (obj["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        let summary = obj["summary"] as? String ?? ""
        let pretty = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? text

        var md = "# \(name)\n\n\(summary)\n\n## Parameters\n\n| Name | Value | Description |\n|---|---|---|\n"
        for p in params { md += "| \(p.name) | \(fmt(p.value)) \(p.unit) | \(p.description) |\n" }
        if let steps = obj["steps"] as? [String], !steps.isEmpty {
            md += "\n## Steps\n\n" + steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n") + "\n"
        }
        for (key, title) in [("print_notes", "Print notes"), ("assumptions", "Assumptions")] {
            if let items = obj[key] as? [String], !items.isEmpty {
                md += "\n## \(title)\n\n" + items.map { "- \($0)" }.joined(separator: "\n") + "\n"
            }
        }
        if let o = obj["print_orientation"] as? String { md += "\n**Print orientation:** \(o)\n" }
        return Plan(name: name, summary: summary, parameters: params, json: pretty, markdown: md)
    }

    /// A Python identifier that FreeCAD also accepts as a spreadsheet alias.
    static func safeName(_ s: String) -> String {
        var out = s.lowercased().map { ($0.isLetter && $0.isASCII) || $0.isNumber ? String($0) : "_" }.joined()
        while out.contains("__") { out = out.replacingOccurrences(of: "__", with: "_") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if out.isEmpty { out = "p" }
        let looksLikeCell = out.range(of: "^[a-z]{1,3}[0-9]+$", options: .regularExpression) != nil
        if out.first!.isNumber || looksLikeCell { out = "p_" + out }
        return out
    }

    /// The capacity asked for, in ml, if the plan has one.
    var capacityTargetML: Double? {
        for p in parameters {
            let n = p.name.lowercased(), u = p.unit.lowercased()
            guard n.contains("capacity") || n.contains("volume") else { continue }
            if u == "ml" || u.hasPrefix("millil") { return p.value }
            if u == "l" || u.hasPrefix("lit") { return p.value * 1000 }
            if u.contains("cm") { return p.value }
        }
        return nil
    }

    /// Scales every overall size; leaves wall, floor, flute and fit sizes alone.
    mutating func scaleSizes(by factor: Double) {
        let keep = ["wall", "floor", "thick", "flute", "lobe", "depth", "clearance", "chamfer", "fillet",
                    "tolerance", "gap", "hole", "count", "twist", "angle", "capacity", "volume"]
        for i in parameters.indices where parameters[i].unit.lowercased() == "mm"
            && !keep.contains(where: { parameters[i].name.lowercased().contains($0) }) {
            parameters[i].value = (parameters[i].value * factor * 10).rounded() / 10
        }
    }

    var paramsJSON: String {
        let lines = parameters.map { "  \"\($0.name)\": \(fmt($0.value))" }
        return "{\n" + lines.joined(separator: ",\n") + "\n}\n"
    }
}

func fmt(_ v: Double) -> String {
    v == v.rounded() && abs(v) < 1e9 ? String(Int(v)) : String(format: "%.4g", v)
}

/// Letters, digits, spaces, - and _ only: safe for file names and Python string literals.
func safeFileName(_ s: String) -> String {
    let kept = s.map { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" ? String($0) : " " }.joined()
    let words = kept.split(separator: " ").joined(separator: " ")
    return words.isEmpty ? "Part" : String(words.prefix(60))
}

// MARK: - Prompts

enum Prompts {
    static let sketchReader = """
        You are reading a hand-drawn sketch of a part to be modelled in CAD. Describe it precisely and plainly:
        - what the object is and its overall shape, view by view if there are several views
        - every dimension written on it, with what it measures (keep the numbers and units exactly as written)
        - any notes, labels, arrows, hole positions, angles, patterns or decoration
        - anything ambiguous or hard to read, said as such
        Don't invent dimensions that aren't on the sketch. Plain text, no JSON.
        """

    static func designer(_ s: Settings) -> String {
        """
        You are a mechanical designer preparing a part for FDM 3D printing on a \(s.printer) \
        (build volume \(fmt(s.bedX)) x \(fmt(s.bedY)) x \(fmt(s.bedZ)) mm, \(fmt(s.nozzle)) mm nozzle, \(s.material)).
        You receive a rough sketch, a description, or both. Turn them into a precise build plan.

        Reply with one JSON object with these keys:
        - "name": a short Title Case name for the part
        - "summary": one sentence saying what it is
        - "parameters": a list of {"name": snake_case, "value": number, "unit": "mm" | "deg" | "count", "description": text}.
          Every dimension the model needs is a parameter.
        - "steps": ordered plain-English modelling steps that refer to the parameters by name
        - "print_orientation": which face goes on the bed and why
        - "print_notes": short list of slicer advice (supports, infill, perimeters)
        - "assumptions": every dimension or detail you had to guess

        Rules:
        - All lengths in mm. Read dimensions from the sketch's labels and the description; when one is missing,
          choose a sensible value and list it under assumptions.
        - Design for printing: a large flat face on the bed; overhangs no steeper than 45 degrees from vertical;
          on straight-edged parts, 45-degree chamfers rather than fillets on downward-facing edges
          (curved and lofted parts need none); walls at least \(fmt(s.nozzle * 3)) mm;
          no feature thinner than \(fmt(s.nozzle * 2)) mm; holes for screws or pins 0.2 mm oversize;
          0.3 mm clearance between mating printed parts; no unsupported bridge longer than 10 mm;
          avoid needing supports wherever the function allows.
        - The part must fit the build volume.
        - Capacities: 1 ml = 1000 mm³, so 0.2 litre = 200 ml = 200000 mm³. Size the part so it holds what was asked.
          Give a capacity parameter in ml (unit "ml"), never in mm³. Estimate sizes with: a cylinder of inner
          radius r and height h (mm) holds 3.1416 × r² × h / 1000 ml; e.g. 200 ml ≈ 30 mm radius × 70 mm high.
          The app measures the real capacity and rescales, so a close estimate is enough.
        - Vessels (vases, cups, pots, bottles) are one lathe-like body: describe the silhouette as radii at a
          few heights from base to rim (parameters such as base_radius, belly_radius, belly_height,
          neck_radius, neck_height, rim_radius), plus wall_thickness, floor_thickness, and any lobe_count,
          flute_depth (mm) and twist_deg. Not a body with a separate neck fused on.
        - Honour every word about looks. "Decorative", "ornate", "patterned", "fancy", "textured" and the like mean
          the plan MUST include specific decorative features, each with its own parameters, and a step for each.
          Suitable printable decoration: vertical lobes or flutes in the outline (lobe count, lobe depth),
          a twist up the height (twist angle), faceted sides (facet count), horizontal ribs or bands, a scalloped
          or flared rim. Keep decoration within the 45-degree overhang rule. A plain body is wrong for these words.
        """
    }

    static let coder = """
        Write a FreeCAD 1.0 Python script that builds the part in the build plan.

        Already defined when your script runs: App (the FreeCAD module), Part, math, doc (a new empty document),
        and P, a dict holding every plan parameter by name (numbers, mm or degrees). A spreadsheet object named
        Params already exists in doc, with one alias per parameter, named exactly as the keys of P.

        Rules:
        - Take every dimension from P, e.g. P['length']. Never hard-code a number that is a plan parameter.
        - Build with parametric document objects so the model stays editable:
          doc.addObject('Part::Box' | 'Part::Cylinder' | 'Part::Cone' | 'Part::Sphere' | 'Part::Torus' |
          'Part::Prism' | 'Part::Wedge', 'Name'), then 'Part::Cut' (set .Base and .Tool),
          'Part::MultiFuse' and 'Part::MultiCommon' (set .Shapes to a list).
        - Link sizes to the spreadsheet: set the value and an expression, e.g.
          box.Length = P['length']; box.setExpression('Length', 'Params.length')
        - Position with obj.Placement = App.Placement(App.Vector(x, y, z), App.Rotation(App.Vector(ax, ay, az), angle_deg)).
        - For shapes the primitives can't make (profiles, extrusions, lofts), build a Part shape in code and put it in
          f = doc.addObject('Part::Feature', 'Name'); f.Shape = shape.
        - Chamfers and fillets: only on straight edges or circles of simple solids, with
          shape.makeChamfer(size, edges) or shape.makeFillet(radius, edges). NEVER on lofted, B-spline or
          shelled bodies: FreeCAD hangs. Shape a bottom bevel into the profile or cross-sections instead.
        - setExpression only on numeric properties of primitives (Length, Width, Height, Radius, Angle...),
          never on Shape or Placement.
        - The final part must be ONE solid, oriented for printing: its bed face at Z = 0, the part in +Z.
        - Leave the Params spreadsheet alone: don't add to it, rename it or change its cells.
        - Do not import FreeCADGui, do not save or export files,
          do not open dialogs, do not create a new document.
        - End with: result = <the final object>  and  doc.recompute()
        - Reply with Python code only. No explanation, no markdown fences.

        FreeCAD Part API that works (V = App.Vector). Use these exact forms; there is no Part.makeRevolution
        for faces or wires.
        - Smooth curve through points: c = Part.BSplineCurve(); c.interpolate([V(..), V(..), ...]); edge = c.toShape()
        - Straight edge: Part.makeLine(V(..), V(..))      Closed polygon: Part.makePolygon([V(..), ..., first point again])
        - Circle wire: Part.Wire(Part.makeCircle(radius, centre_vector))
        - Profile: wire = Part.Wire([edge1, edge2, ...]) (edges end to end, closed); face = Part.Face(wire)
        - Revolve (lathe) a face drawn in the XZ plane (x = radius, z = height) around Z:
          solid = face.revolve(V(0, 0, 0), V(0, 0, 1), 360)
        - Extrude: solid = face.extrude(V(0, 0, height))
        - Loft: solid = Part.makeLoft([wire1, wire2, ...], True)
        - Hollow out (vases, boxes, cups): pick the face(s) to open, then
          shell = solid.makeThickness([open_face], -wall, 1e-3)
          e.g. open_face = max(solid.Faces, key=lambda f: f.CenterOfMass.z) for an open top
        - Booleans on shapes: a.cut(b), a.fuse(b), a.common(b); then .removeSplitter() to tidy faces
        - Edge finishing: shape.makeChamfer(size, [edges]), shape.makeFillet(radius, [edges])
        - A volume in ml is that many thousand mm³ (shape.Volume is in mm³).
        VESSELS (vase, cup, pot, planter, bottle): don't build them by hand. Call the tested helper that is
        already defined:
            shape = vessel(profile, wall, floor, lobes=0, twist_deg=0)
        profile is a list of (z, outer_radius, flute_depth_mm) from z = 0 to the rim, z increasing, 4 to 8
        entries; the radii draw the silhouette (bulb, waist, neck, flared rim) in ONE piece, so never fuse a
        separate neck or base on. lobes = number of vertical flutes (0 = smooth); twist_deg twists them
        up the height. Keep every radius change between neighbouring entries no steeper than 45 degrees
        (radius change <= height change) and keep outer_radius - wall > flute depth + 1. Then:
            f = doc.addObject('Part::Feature', 'Vase'); f.Shape = shape; result = f
        Do not add chamfers, fillets or makeThickness to a vessel. Never trim a part with a box to make it fit. Also available: section(z, R, lobes, depth,
        twist_deg) returns one closed cross-section wire, for other lofted parts.
        If a shape comes out invalid, check intermediates with shape.isValid() and simplify.
        """
}

// MARK: - FreeCAD runner script

enum Runner {
    /// The Python file FreeCAD runs for one attempt. It builds, checks, and writes report.json.
    static func script(outDir: URL, name: String, settings s: Settings) -> String {
        "OUT_DIR = r'\(outDir.path)'\nNAME = '\(name)'\nBED = (\(s.bedX), \(s.bedY), \(s.bedZ))\n" + body
    }

    static let body = #"""
import os, json, math, traceback
import FreeCAD as App
import Part


_INFO = {}


def section(z, R, lobes=0, depth=0.0, twist_deg=0.0, n=72):
    """Closed horizontal cross-section at height z: a circle of radius R, with `lobes` flutes
    `depth` mm deep, turned by twist_deg."""
    pts = []
    for i in range(n):
        t = 2 * math.pi * i / n
        r = R + (depth * math.cos(lobes * (t + math.radians(twist_deg))) if lobes else 0.0)
        pts.append(App.Vector(r * math.cos(t), r * math.sin(t), z))
    c = Part.BSplineCurve()
    c.interpolate(pts, PeriodicFlag=True)
    return Part.Wire(c.toShape())


def _smooth(xs, ys):
    """Monotone cubic through the points: smooth, and never bulges past them."""
    n = len(xs)
    h = [xs[i + 1] - xs[i] for i in range(n - 1)]
    dl = [(ys[i + 1] - ys[i]) / h[i] for i in range(n - 1)]
    m = [dl[0]] + [0.0] * (n - 2) + [dl[-1]]
    for i in range(1, n - 1):
        if dl[i - 1] * dl[i] > 0:
            w1, w2 = 2 * h[i] + h[i - 1], h[i] + 2 * h[i - 1]
            m[i] = (w1 + w2) / (w1 / dl[i - 1] + w2 / dl[i])

    def f(x):
        x = min(max(x, xs[0]), xs[-1])
        i = 0
        while i < n - 2 and x > xs[i + 1]:
            i += 1
        t = (x - xs[i]) / h[i]
        t2, t3 = t * t, t * t * t
        return ((2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h[i] * m[i]
                + (-2 * t3 + 3 * t2) * ys[i + 1] + (t3 - t2) * h[i] * m[i + 1])
    return f


def vessel(profile, wall, floor, lobes=0, twist_deg=0.0):
    """An open-topped vessel (vase, cup, pot, bottle) as one valid solid, base at Z = 0.
    profile: list of (z, outer_radius, flute_depth) from z = 0 up to the rim, z increasing.
    wall: wall thickness in mm. floor: base thickness in mm. lobes: number of flutes (0 = round).
    twist_deg: total twist from base to rim.
    The profile is tidied (sorted, repeated heights merged), smoothed, and kept within 45 degrees,
    and every change is noted in the report."""
    notes = _INFO.setdefault('notes', [])
    lobes = int(lobes or 0)
    pts = sorted((float(z), float(r), float(d or 0.0)) for z, r, d in profile)
    tidy = []
    for z, r, d in pts:
        if tidy and z - tidy[-1][0] < 0.5:          # same height twice: keep the later radius
            tidy[-1] = (tidy[-1][0], r, d)
            notes.append('Merged profile points at z = %.1f mm.' % z)
        else:
            tidy.append((z, r, d))
    if tidy[0][0] > 0.001:
        tidy.insert(0, (0.0, tidy[0][1], tidy[0][2]))
    if len(tidy) < 2:
        raise ValueError('vessel() needs at least two profile points at different heights.')
    H = tidy[-1][0]
    if floor >= H - 1:
        raise ValueError('The floor is as thick as the vessel is tall.')
    zs = [p[0] for p in tidy]
    radius = _smooth(zs, [p[1] for p in tidy])
    depth = _smooth(zs, [p[2] for p in tidy])

    # Sample the outline densely, then keep every step within 45 degrees.
    step = max(1.5, H / 80.0)
    n = max(2, int(math.ceil(H / step)))
    samples = [H * i / n for i in range(n + 1)]
    rs = [radius(z) for z in samples]
    limited = False
    for _ in range(3):
        for i in range(1, len(rs)):
            dz = samples[i] - samples[i - 1]
            if rs[i] - rs[i - 1] > 0.84 * dz:          # 40 degrees, a margin inside the 45-degree limit
                rs[i] = rs[i - 1] + 0.84 * dz; limited = True
        for i in range(len(rs) - 2, -1, -1):
            dz = samples[i + 1] - samples[i]
            if rs[i] - rs[i + 1] > 0.84 * dz:
                rs[i] = rs[i + 1] + 0.84 * dz; limited = True
    if limited:
        notes.append('Eased the outline where it was steeper than 45 degrees.')
    ds = [max(0.0, min(depth(z), r - wall - 1.0)) if lobes else 0.0 for z, r in zip(samples, rs)]
    if lobes and max(ds) <= 0.05:
        lobes = 0

    def tw(z):
        return twist_deg * z / H

    outer = Part.makeLoft([section(z, r, lobes, d, tw(z)) for z, r, d in zip(samples, rs, ds)], True, True)

    # Inner surface: the same outline moved in by the wall, thicker on slopes, from the floor to past the rim.
    inner_secs = []
    for i, (z, r, d) in enumerate(zip(samples, rs, ds)):
        if z < floor:
            continue
        j = min(i, len(rs) - 2)
        k = (rs[j + 1] - rs[j]) / (samples[j + 1] - samples[j])
        inner_secs.append((z, r - wall * math.sqrt(1 + k * k), d))
    if not inner_secs or inner_secs[0][0] > floor + 0.01:
        r0 = rs[0] + (rs[1] - rs[0]) * (floor - samples[0]) / (samples[1] - samples[0]) if floor < samples[1] else inner_secs[0][1] + wall
        inner_secs.insert(0, (floor, (inner_secs[0][1] if inner_secs else r0 - wall), ds[0]))
    z, r, d = inner_secs[-1]
    k = (rs[-1] - rs[-2]) / (samples[-1] - samples[-2])
    inner_secs.append((H + 1.0, r + k, d))
    if min(r for _, r, _ in inner_secs) <= 1.0:
        raise ValueError('The wall is too thick for the narrowest part of the outline.')
    inner = Part.makeLoft([section(z, r, lobes, d, tw(z)) for z, r, d in inner_secs], True, True)

    _INFO['capacity_ml'] = round(inner.common(outer).Volume / 1000.0, 1)
    result = outer.cut(inner).removeSplitter()
    if len(result.Solids) == 1:
        result = result.Solids[0]
    return result


def _write_report(rep):
    tmp = os.path.join(OUT_DIR, 'report.json.tmp')
    with open(tmp, 'w') as f:
        json.dump(rep, f, indent=2)
    os.replace(tmp, os.path.join(OUT_DIR, 'report.json'))


def _run():
    rep = {'ok': False, 'problems': [], 'warnings': []}
    doc = None
    try:
        with open(os.path.join(OUT_DIR, 'params.json')) as f:
            P = json.load(f)
        doc = App.newDocument()
        doc.Label = NAME
        sheet = doc.addObject('Spreadsheet::Sheet', 'Params')
        for i, (k, v) in enumerate(P.items(), start=1):
            sheet.set('A%d' % i, k)
            sheet.set('B%d' % i, repr(float(v)))
            sheet.setAlias('B%d' % i, k)
        doc.recompute()

        path = os.path.join(OUT_DIR, 'model.py')
        with open(path) as f:
            src = f.read()
        ns = {'__name__': '__model__', 'App': App, 'FreeCAD': App, 'Part': Part,
              'doc': doc, 'P': P, 'math': math, 'section': section, 'vessel': vessel}
        exec(compile(src, path, 'exec'), ns)
        doc.recompute()

        bad = [o.Label for o in doc.Objects if 'Invalid' in o.State or 'Error' in o.State]
        if bad:
            rep['problems'].append('These objects failed to recompute: ' + ', '.join(bad))
        result = ns.get('result')
        if result is None:
            raise RuntimeError('The script did not set result to the final object.')
        shape = result.Shape if hasattr(result, 'Shape') else result
        if shape.isNull() or not shape.Solids:
            raise RuntimeError('The final object has no solid geometry.')
        if len(shape.Solids) > 1:
            solids = sorted(shape.Solids, key=lambda x: x.Volume, reverse=True)
            if sum(x.Volume for x in solids[1:]) < 0.01 * solids[0].Volume:
                rep['warnings'].append('Dropped %d tiny loose fragment(s).' % (len(solids) - 1))
                shape = solids[0]
            else:
                rep['problems'].append('The final shape is %d separate solids; it must be one.' % len(shape.Solids))
        if not shape.isValid():
            rep['problems'].append('The final shape is not valid geometry (broken or self-intersecting).')

        # Measure from the print mesh: shape.BoundBox can be far too big on curved (B-spline) surfaces.
        import MeshPart
        mesh = MeshPart.meshFromShape(Shape=shape, LinearDeflection=0.05,
                                      AngularDeflection=0.0873, Relative=False)
        bb = mesh.BoundBox
        size = [bb.XLength, bb.YLength, bb.ZLength]
        rep['size_mm'] = [round(v, 2) for v in size]
        rep['volume_mm3'] = round(shape.Volume, 1)
        if 'capacity_ml' in _INFO:
            rep['capacity_ml'] = _INFO['capacity_ml']
        rep['warnings'] += _INFO.get('notes', [])
        if size[0] > BED[0] or size[1] > BED[1] or size[2] > BED[2]:
            rep['problems'].append('The part is %.1f x %.1f x %.1f mm, larger than the %g x %g x %g mm build volume.'
                                   % (size[0], size[1], size[2], BED[0], BED[1], BED[2]))
        if abs(bb.ZMin) > 0.001:
            mesh.translate(0, 0, -bb.ZMin)
            rep['warnings'].append('The STL was moved %.2f mm in Z so the part sits on the bed.' % -bb.ZMin)

        total = over = bed = 0.0
        limit = -math.cos(math.radians(45))
        for fct in mesh.Facets:
            a = fct.Area
            total += a
            if fct.Normal.z < limit:
                if max(p[2] for p in fct.Points) < 0.05:
                    bed += a
                else:
                    over += a
        rep['overhang_area_mm2'] = round(over, 1)
        rep['overhang_percent'] = round(100.0 * over / total, 2) if total else 0.0
        rep['bed_contact_mm2'] = round(bed, 1)
        if bed < 1.0:
            rep['problems'].append('Almost nothing touches the bed; put a flat face at Z = 0.')

        stl = os.path.join(OUT_DIR, NAME + '.stl')
        mesh.write(stl)
        fcstd = os.path.join(OUT_DIR, NAME + '.FCStd')
        doc.saveAs(fcstd)
        rep['stl'] = stl
        rep['fcstd'] = fcstd
        rep['ok'] = True
        if App.GuiUp:
            try:
                import FreeCADGui
                FreeCADGui.ActiveDocument.ActiveView.viewIsometric()
                FreeCADGui.SendMsgToActiveView('ViewFit')
            except Exception:
                pass
    except Exception as e:
        rep['error'] = '%s: %s' % (type(e).__name__, e)
        rep['traceback'] = traceback.format_exc()
    if doc is not None and (not rep['ok'] or rep['problems']):
        try:
            App.closeDocument(doc.Name)
        except Exception:
            pass
    _write_report(rep)


_run()
"""#
}

// MARK: - Pipeline

@MainActor
final class Pipeline: ObservableObject {
    @Published var image: NSImage?
    @Published var imageURL: URL?
    @Published var details = ""
    @Published var name = ""
    @Published var log: [String] = []
    @Published var status = "Drop a sketch, describe the part, or both."
    @Published var running = false
    @Published var outDir: URL?
    @Published var fcstd: URL?
    @Published var stl: URL?
    @Published var dropTargeted = false

    private var task: Task<Void, Never>?

    func setImage(url: URL) -> Bool {
        guard let img = NSImage(contentsOf: url) else { return false }
        image = img
        imageURL = url
        return true
    }

    func pasteImage() {
        guard let img = NSPasteboard.general.readObjects(forClasses: [NSImage.self])?.first as? NSImage else {
            status = "There's no image on the clipboard."
            return
        }
        image = img
        imageURL = nil
    }

    func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { _ = setImage(url: url) }
    }

    func clear() {
        image = nil; imageURL = nil; details = ""; name = ""
        log = []; outDir = nil; fcstd = nil; stl = nil
        status = "Drop a sketch, describe the part, or both."
    }

    func start() {
        guard !running else { return }
        task = Task { await run() }
    }

    func stop() { task?.cancel() }

    private func say(_ line: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        log.append("\(stamp)  \(line)")
        if let outDir {
            let file = outDir.appendingPathComponent("log.txt")
            let data = Data((log.last! + "\n").utf8)
            if let h = try? FileHandle(forWritingTo: file) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: file)
            }
        }
    }

    private func run() async {
        running = true
        defer { running = false }
        log = []; outDir = nil; fcstd = nil; stl = nil
        let settings = Settings.load(from: Paths.settings)
        let ollama = Ollama(host: settings.ollamaHost, numCtx: settings.numCtx)
        let text = details.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            guard image != nil || !text.isEmpty else { throw AppError("Add a sketch or a description first.") }

            // Models installed?
            status = "Checking Ollama…"
            let installed = try await ollama.installedModels()
            for m in Set([settings.visionModel, settings.designModel, settings.codeModel]) where !installed.contains(where: {
                $0 == m || $0 == m + ":latest" || $0.split(separator: ":").first.map { String($0) } == m
            }) {
                throw AppError("Ollama doesn't have \(m). Run: ollama pull \(m)")
            }

            // 1. Plan
            var sketchReading = ""
            var images: [Data] = []
            if let image, let jpeg = jpegData(image) { images.append(jpeg) }
            var userPrompt = text.isEmpty ? "No description; work from the sketch." : "Description:\n\(text)"
            if !images.isEmpty {
                status = "Reading the sketch…"
                say("Reading the sketch with \(settings.visionModel)")
                let reading = try await ollama.chat(model: settings.visionModel, system: Prompts.sketchReader,
                                                    user: "Describe this sketch.", images: images,
                                                    think: settings.visionThink)
                try Task.checkCancellation()
                sketchReading = reading
                userPrompt += "\n\nWhat the sketch shows (read by a vision model):\n\(reading)"
            } else {
                userPrompt += "\n\nNo sketch is attached."
            }
            if !name.isEmpty { userPrompt += "\n\nCall the part: \(name)" }
            status = "Planning…"
            say("Planning with \(settings.designModel)")
            let planText = try await ollama.chat(model: settings.designModel, system: Prompts.designer(settings),
                                                 user: userPrompt, json: true, think: settings.designThink)
            try Task.checkCancellation()
            let fallback = name.isEmpty ? "Part" : name
            var plan = try Plan.parse(planText, fallbackName: fallback)
            let partName = safeFileName(name.isEmpty ? plan.name : name)
            let dir = try makeOutputFolder(partName)
            outDir = dir
            say("Plan: \(plan.name), \(plan.parameters.count) parameters. \(plan.summary)")
            try plan.markdown.write(to: dir.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
            try plan.json.write(to: dir.appendingPathComponent("plan.json"), atomically: true, encoding: .utf8)
            if !text.isEmpty {
                try text.write(to: dir.appendingPathComponent("description.txt"), atomically: true, encoding: .utf8)
            }
            if let jpeg = images.first { try jpeg.write(to: dir.appendingPathComponent("sketch.jpg")) }
            if !sketchReading.isEmpty {
                try sketchReading.write(to: dir.appendingPathComponent("sketch reading.txt"), atomically: true, encoding: .utf8)
            }

            // 2–4. Script, run, check, repeat
            var code = ""
            var feedback = ""
            var best: (dir: URL, report: [String: Any])?
            var triedOverhangs = false
            var lastError = ""
            let keys = plan.parameters.map(\.name).joined(separator: ", ")

            for attempt in 1...max(1, settings.maxAttempts) {
                try Task.checkCancellation()
                status = "Writing the FreeCAD script (attempt \(attempt))…"
                say("Attempt \(attempt): writing the script with \(settings.codeModel)")
                var prompt = "Build plan:\n\(plan.json)\n\nP has exactly these keys: \(keys)\n"
                if !code.isEmpty {
                    prompt += "\nYour previous script:\n\(code)\n\nWhat needs fixing:\n\(feedback)\n\nReply with the complete corrected script."
                }
                let reply = try await ollama.chat(model: settings.codeModel, system: Prompts.coder, user: prompt,
                                                  think: settings.codeThink)
                code = stripFences(reply)

                status = "FreeCAD is building the model (attempt \(attempt))…"
                var (attemptDir, report) = try await build(code: code, plan: plan, in: dir.appendingPathComponent("attempts/\(attempt)"),
                                                           partName: partName, settings: settings)
                var problems = report["problems"] as? [String] ?? []
                var ok = report["ok"] as? Bool ?? false

                // Capacity: models can't do the volume maths, so scale the plan's sizes until it holds what was asked.
                var rescales = 0
                while ok, problems.allSatisfy({ $0.contains("build volume") }), rescales < 3,
                      let target = plan.capacityTargetML,
                      let held = report["capacity_ml"] as? Double, held > 0, abs(held / target - 1) > 0.08 {
                    rescales += 1
                    let factor = pow(target / held, 1.0 / 3.0)
                    plan.scaleSizes(by: factor)
                    say("It holds \(fmt(held)) ml but should hold \(fmt(target)) ml, so scaling its size by \(String(format: "%.2f", factor)) and rebuilding.")
                    status = "Resizing for capacity…"
                    (attemptDir, report) = try await build(code: code, plan: plan,
                                                           in: dir.appendingPathComponent("attempts/\(attempt)-resized-\(rescales)"),
                                                           partName: partName, settings: settings)
                    problems = report["problems"] as? [String] ?? []
                    ok = report["ok"] as? Bool ?? false
                }
                if rescales > 0 {
                    try plan.paramsJSON.write(to: dir.appendingPathComponent("params.json"), atomically: true, encoding: .utf8)
                }

                if !ok {
                    let err = report["error"] as? String ?? "Unknown error"
                    say("Failed: \(err)")
                    let repeated = err == lastError
                    lastError = err
                    feedback = "Running it in FreeCAD failed:\n\(report["traceback"] as? String ?? err)"
                    if repeated {
                        feedback += "\n\nThis is the same error as last time. Don't repeat that call: use a different method from the API list in your instructions."
                    }
                    continue
                }
                if !problems.isEmpty {
                    say("Built, but: " + problems.joined(separator: " "))
                    feedback = problems.joined(separator: "\n")
                    if code.contains("vessel("),
                       ["makeChamfer", "makeFillet", "makeThickness", ".fuse(", ".cut(", "common("].contains(where: { code.contains($0) }) {
                        feedback += "\nYou changed the vessel() result afterwards (a chamfer, fillet, shell or boolean). That breaks it. Use the vessel() result exactly as returned."
                    }
                    continue
                }

                let pct = report["overhang_percent"] as? Double ?? 0
                let area = report["overhang_area_mm2"] as? Double ?? 0
                say("Built and checked: \(describe(report))")
                let previousPct = best?.report["overhang_percent"] as? Double ?? .infinity
                if best == nil || pct < previousPct { best = (attemptDir, report) }

                if settings.improveOverhangs, pct > settings.overhangLimitPercent, !triedOverhangs,
                   attempt < settings.maxAttempts {
                    triedOverhangs = true
                    say("\(fmt(area)) mm² of overhang (\(fmt(pct))% of the surface) would need support. Asking for a printable revision.")
                    feedback = """
                        It builds, but \(fmt(area)) mm² (\(fmt(pct))% of the surface) overhangs more than 45 degrees \
                        and would need support. Reduce it: reorient so the largest flat face is on the bed at Z = 0, \
                        replace downward-facing fillets with 45-degree chamfers, and slope unavoidable overhangs at \
                        45 degrees. Keep the plan's dimensions and function.
                        """
                    continue
                }
                break
            }

            guard let best else { throw AppError("No attempt produced a valid model. See the attempts folder.") }
            for ext in ["FCStd", "stl"] {
                let src = best.dir.appendingPathComponent("\(partName).\(ext)")
                let dst = dir.appendingPathComponent("\(partName).\(ext)")
                try? FileManager.default.removeItem(at: dst)
                try FileManager.default.copyItem(at: src, to: dst)
            }
            for file in ["model.py", "report.json"] {
                let dst = dir.appendingPathComponent(file)
                try? FileManager.default.removeItem(at: dst)
                try? FileManager.default.copyItem(at: best.dir.appendingPathComponent(file), to: dst)
            }
            fcstd = dir.appendingPathComponent("\(partName).FCStd")
            stl = dir.appendingPathComponent("\(partName).stl")
            status = "Done: \(partName)"
            say("Saved \(partName).FCStd and \(partName).stl in \(dir.path)")
            if let fcstd { await showInFreeCAD(fcstd, settings: settings) }
        } catch is CancellationError {
            status = "Stopped."
            say("Stopped.")
        } catch {
            status = "Couldn't finish."
            say("Error: \(error.localizedDescription)")
        }
    }

    /// Writes one attempt's files and builds it. Returns the attempt folder and its report.
    private func build(code: String, plan: Plan, in attemptDir: URL, partName: String,
                       settings: Settings) async throws -> (URL, [String: Any]) {
        try FileManager.default.createDirectory(at: attemptDir, withIntermediateDirectories: true)
        try code.write(to: attemptDir.appendingPathComponent("model.py"), atomically: true, encoding: .utf8)
        try plan.paramsJSON.write(to: attemptDir.appendingPathComponent("params.json"), atomically: true, encoding: .utf8)
        let runPath = attemptDir.appendingPathComponent("run.py")
        try Runner.script(outDir: attemptDir, name: partName, settings: settings)
            .write(to: runPath, atomically: true, encoding: .utf8)
        let report = try await runInFreeCAD(runPath: runPath, attemptDir: attemptDir, settings: settings)
        return (attemptDir, report)
    }

    private func describe(_ r: [String: Any]) -> String {
        let size = (r["size_mm"] as? [Double] ?? []).map(fmt).joined(separator: " x ")
        let vol = (r["volume_mm3"] as? Double).map { fmt($0 / 1000) + " cm³" } ?? "?"
        let over = (r["overhang_percent"] as? Double).map { fmt($0) + "% overhang" } ?? ""
        let cap = (r["capacity_ml"] as? Double).map { ", holds \(fmt($0)) ml" } ?? ""
        return "\(size) mm, \(vol)\(cap), \(over)"
    }

    /// Builds one attempt in a separate headless FreeCAD, killed if it runs past the time limit.
    /// (Building inside the open FreeCAD froze it when a geometry operation never finished.)
    private func runInFreeCAD(runPath: URL, attemptDir: URL, settings: Settings) async throws -> [String: Any] {
        let reportURL = attemptDir.appendingPathComponent("report.json")
        try? FileManager.default.removeItem(at: reportURL)
        let path = runPath.path
        let launcher = "exec(compile(open(r'\(path)').read(), r'\(path)', 'exec'), {'__name__': '__sketchcad__'})"

        guard let cmd = Self.findFreeCADCmd(settings.freecadCmd) else {
            throw AppError("Can't find FreeCAD's command-line tool (freecadcmd). Set freecadCmd in settings.json.")
        }
        let logURL = attemptDir.appendingPathComponent("freecad.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logURL)
        defer { try? logHandle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cmd)
        process.arguments = ["-c", launcher]
        process.standardOutput = logHandle
        process.standardError = logHandle
        try process.run()

        let limit = Date().addingTimeInterval(settings.buildTimeoutSeconds)
        do {
            while process.isRunning {
                try Task.checkCancellation()
                if Date() > limit {
                    process.terminate()
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    return [
                        "ok": false,
                        "error": "FreeCAD was still working after \(Int(settings.buildTimeoutSeconds)) seconds and was stopped.",
                        "traceback": """
                            FreeCAD hung for over \(Int(settings.buildTimeoutSeconds)) seconds without finishing. A geometry \
                            operation never completed: most often makeChamfer or makeFillet on curved (B-spline or \
                            lofted) edges, or makeThickness on a complicated body. Remove chamfers and fillets from \
                            curved edges, keep only operations from the tested recipes, and simplify the geometry.
                            """,
                    ]
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
        return try await waitForReport(reportURL, timeout: 10)
    }

    /// Opens the finished model in the running FreeCAD, if its MCP bridge is on. Never fatal.
    private func showInFreeCAD(_ file: URL, settings: Settings) async {
        guard let url = URL(string: settings.freecadBridgeURL) else { return }
        do {
            let b = FreeCADBridge(url: url)
            try await b.connect()
            let code = """
                d = App.openDocument(r'\(file.path)')
                try:
                    import FreeCADGui
                    FreeCADGui.ActiveDocument.ActiveView.viewIsometric()
                    FreeCADGui.SendMsgToActiveView('ViewFit')
                except Exception:
                    pass
                """
            _ = try await b.run(code: code, timeout: 20)
            say("Opened in FreeCAD.")
        } catch {
            say("Saved, but couldn't open it in FreeCAD (is the MCP Bridge on?). Use Open in FreeCAD.")
        }
    }

    static func findFreeCADCmd(_ configured: String) -> String? {
        let fm = FileManager.default
        var candidates = [configured]
        let apps = (try? fm.contentsOfDirectory(atPath: "/Applications")) ?? []
        for app in apps.filter({ $0.hasPrefix("FreeCAD") && $0.hasSuffix(".app") }).sorted().reversed() {
            for rel in ["Contents/Resources/bin/freecadcmd", "Contents/Resources/bin/FreeCADCmd",
                        "Contents/MacOS/FreeCADCmd", "Contents/MacOS/freecadcmd"] {
                candidates.append("/Applications/\(app)/\(rel)")
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private func waitForReport(_ url: URL, timeout: TimeInterval) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let data = try? Data(contentsOf: url),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                return obj
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw AppError("FreeCAD didn't finish within \(Int(timeout)) seconds. Its log is in \(url.deletingLastPathComponent().path).")
    }

    private func makeOutputFolder(_ name: String) throws -> URL {
        let now = Date()
        let f = DateFormatter()
        f.dateFormat = "yyyy/MM"
        let month = Paths.output.appendingPathComponent(f.string(from: now))
        f.dateFormat = "yyyy-MM-dd"
        let base = "\(f.string(from: now)) \(name) CAD"
        var dir = month.appendingPathComponent(base)
        var n = 2
        while FileManager.default.fileExists(atPath: dir.path) {
            dir = month.appendingPathComponent("\(base) (\(n))")
            n += 1
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

func stripFences(_ s: String) -> String {
    guard s.contains("```") else { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
    let parts = s.components(separatedBy: "```")
    guard parts.count >= 3 else { return s.replacingOccurrences(of: "```", with: "") }
    var block = parts[1]
    if let firstLine = block.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first,
       !firstLine.contains(" "), !firstLine.contains("(") {
        block = String(block.dropFirst(firstLine.count))   // drop the language tag, e.g. "python"
    }
    return block.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The sketch as a JPEG no larger than 1536 px, on white (sketches often have transparent backgrounds).
func jpegData(_ img: NSImage, maxSide: CGFloat = 1536) -> Data? {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let w = CGFloat(cg.width), h = CGFloat(cg.height)
    let scale = min(1, maxSide / max(w, h))
    let nw = max(1, Int(w * scale)), nh = max(1, Int(h * scale))
    guard let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    let rect = CGRect(x: 0, y: 0, width: nw, height: nh)
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(rect)
    ctx.interpolationQuality = .high
    ctx.draw(cg, in: rect)
    guard let out = ctx.makeImage() else { return nil }
    return NSBitmapImageRep(cgImage: out).representation(using: .jpeg, properties: [.compressionFactor: 0.9])
}

// MARK: - Interface

struct DropZone: View {
    // No @State here: on a Mac without full Xcode, swiftc lacks the SwiftUI macro plugin it needs.
    @ObservedObject var p: Pipeline

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
                .foregroundStyle(p.dropTargeted ? Color.accentColor : Color.secondary.opacity(0.6))
            if let img = p.image {
                Image(nsImage: img).resizable().scaledToFit().padding(8)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "pencil.and.outline").font(.largeTitle)
                    Text("Drop a sketch here")
                    Text("A photo or scan with dimensions written on it works best.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(minHeight: 220)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            return p.setImage(url: url)
        } isTargeted: { p.dropTargeted = $0 }
    }
}

struct ContentView: View {
    @StateObject private var p = Pipeline()

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 10) {
                DropZone(p: p)
                HStack {
                    Button("Choose…") { p.chooseImage() }
                    Button("Paste") { p.pasteImage() }
                    Spacer()
                    if p.image != nil { Button("Remove sketch") { p.image = nil; p.imageURL = nil } }
                }
                Text("Description").font(.headline)
                TextEditor(text: $p.details)
                    .font(.body)
                    .frame(minHeight: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                TextField("Name (optional)", text: $p.name)
                HStack {
                    if p.running {
                        Button("Stop") { p.stop() }
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Generate") { p.start() }
                            .keyboardShortcut(.return, modifiers: .command)
                            .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                    Button("Clear") { p.clear() }.disabled(p.running)
                }
            }
            .padding()
            .frame(minWidth: 360, idealWidth: 420)

            VStack(alignment: .leading, spacing: 10) {
                Text(p.status).font(.headline)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(p.log.enumerated()), id: \.offset) { i, line in
                                Text(line)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(i)
                            }
                        }
                    }
                    .onChange(of: p.log.count) { _, n in
                        if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                    }
                }
                HStack {
                    if let f = p.fcstd { Button("Open in FreeCAD") { NSWorkspace.shared.open(f) } }
                    if let s = p.stl { Button("Open STL") { NSWorkspace.shared.open(s) } }
                    if let d = p.outDir { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([d]) } }
                    Spacer()
                    Button("Settings") {
                        _ = Settings.load(from: Paths.settings)   // makes the file if it's missing
                        NSWorkspace.shared.open(Paths.settings)
                    }
                }
            }
            .padding()
            .frame(minWidth: 420)
        }
        .frame(minWidth: 860, minHeight: 560)
    }
}

@main
struct SketchCADApp: App {
    var body: some Scene {
        WindowGroup("SketchCAD") { ContentView() }
    }
}
