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
    var designModel = "qwen3.8:27b"     // writes the build plan (gave far better cross-sections than gpt-oss)
    var codeModel = "qwen3.8:27b"       // won the Dec 2026 bake-off against gpt-oss:120b and qwen3-coder-next
    var visionThink: Bool? = false
    var designThink: Bool? = false
    var codeThink: Bool? = nil          // gpt-oss can't turn thinking off, so don't send it
    var numCtx = 16384
    var freecadBridgeURL = "http://127.0.0.1:39280/mcp"
    var freecadCmd = "/Applications/FreeCAD.app/Contents/Resources/bin/freecadcmd"
    var maxAttempts = 4
    var approvePlans = true             // show a round part's cross-section and wait for Build / Try another
    var maxPlans = 4                    // plan attempts when a cross-section is broken
    var codeMaxTokens = 16000           // stops a model that thinks forever
    var codeTimeoutSeconds = 600.0      // longest wait for one script; a slow one just costs that attempt
    var buildTimeoutSeconds = 300.0
    var improveOverhangs = true
    var visualReview = true
    var maxLookFixes = 2
    var overhangLimitPercent = 5.0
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
              json: Bool = false, think: Bool? = nil, maxTokens: Int? = nil,
              timeout: TimeInterval = 1200) async throws -> String {
        guard let url = URL(string: host + "/api/chat") else { throw AppError("Bad Ollama host: \(host)") }
        var userMessage: [String: Any] = ["role": "user", "content": user]
        if !images.isEmpty { userMessage["images"] = images.map { $0.base64EncodedString() } }
        var payload: [String: Any] = [
            "model": model,
            "stream": false,
            "options": maxTokens.map { ["temperature": 0.2, "num_ctx": numCtx, "num_predict": $0] as [String: Any] }
                ?? ["temperature": 0.2, "num_ctx": numCtx],
            "messages": [["role": "system", "content": system], userMessage],
        ]
        if json { payload["format"] = "json" }
        if let think { payload["think"] = think }

        var request = URLRequest(url: url, timeoutInterval: timeout)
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
    var profile: [(Double, Double)] = []   // (r, z) cross-section, for round parts
    var inUseUp: String? = nil             // axis that points up in use, for parts that must stand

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
        func num(_ v: Any) -> Double? { (v as? NSNumber)?.doubleValue ?? Double("\(v)") }
        let profile: [(Double, Double)] = (obj["profile"] as? [[Any]] ?? []).compactMap { pt in
            guard pt.count >= 2, let r = num(pt[0]), let z = num(pt[1]) else { return nil }
            return (r, z)
        }
        if profile.count >= 3 { md += "\n![Cross-section](plan profile.png)\n" }
        var up = (obj["in_use_up"] as? String)?.trimmingCharacters(in: .whitespaces).uppercased()
        if let u = up, u.count == 1 { up = "+" + u }
        let validUp = ["+X", "-X", "+Y", "-Y", "+Z", "-Z"].contains(up ?? "") ? up : nil
        if let validUp { md += "\n**Stands with \(validUp) up** (checked for tipping).\n" }
        return Plan(name: name, summary: summary, parameters: params, json: pretty, markdown: md,
                    profile: profile.count >= 3 ? profile : [], inUseUp: validUp)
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

    /// What's wrong with the cross-section, if anything: empty when it can be built.
    var profileProblems: [String] {
        guard profile.count >= 3 else { return [] }
        var out: [String] = []
        let pts = profile
        var area = 0.0
        for i in pts.indices {
            let (x0, y0) = pts[i], (x1, y1) = pts[(i + 1) % pts.count]
            area += x0 * y1 - x1 * y0
        }
        if abs(area) / 2 < 1 { out.append("The cross-section has no area.") }
        if pts.contains(where: { $0.0 < -0.01 }) { out.append("Some points have a negative radius; r must be 0 or more.") }
        // edges that cross (not counting neighbours)
        func cross(_ a: (Double, Double), _ b: (Double, Double), _ c: (Double, Double), _ d: (Double, Double)) -> Bool {
            func o(_ p: (Double, Double), _ q: (Double, Double), _ r: (Double, Double)) -> Double {
                (q.0 - p.0) * (r.1 - p.1) - (q.1 - p.1) * (r.0 - p.0)
            }
            let d1 = o(c, d, a), d2 = o(c, d, b), d3 = o(a, b, c), d4 = o(a, b, d)
            return ((d1 > 1e-9 && d2 < -1e-9) || (d1 < -1e-9 && d2 > 1e-9))
                && ((d3 > 1e-9 && d4 < -1e-9) || (d3 < -1e-9 && d4 > 1e-9))
        }
        let n = pts.count
        outer: for i in 0..<n {
            for j in (i + 2)..<(n + i - 1) where j < n + i - 1 {
                let jj = j % n
                if (jj + 1) % n == i { continue }
                if cross(pts[i], pts[(i + 1) % n], pts[jj], pts[(jj + 1) % n]) {
                    out.append("The cross-section's outline crosses itself (near points \(i + 1) and \(jj + 1)).")
                    break outer
                }
            }
        }
        // touching at a single point: a corner on, or nearly on, a part of the outline it isn't next to
        func dist(_ p: (Double, Double), _ a: (Double, Double), _ b: (Double, Double)) -> Double {
            let dx = b.0 - a.0, dy = b.1 - a.1
            let len2 = dx * dx + dy * dy
            let t = len2 == 0 ? 0 : max(0, min(1, ((p.0 - a.0) * dx + (p.1 - a.1) * dy) / len2))
            return hypot(p.0 - (a.0 + t * dx), p.1 - (a.1 + t * dy))
        }
        if out.isEmpty {
            pinch: for i in 0..<n {
                for j in 0..<n {
                    let a = j, b = (j + 1) % n
                    if i == a || i == b || (i + 1) % n == a || (b + 1) % n == i { continue }
                    if dist(pts[i], pts[a], pts[b]) < 0.4 {
                        out.append("The outline touches itself at a single point (point \(i + 1), near r = \(fmt(pts[i].0)), z = \(fmt(pts[i].1))), so the parts there join only at a corner. Make them overlap by at least the wall thickness.")
                        break pinch
                    }
                }
            }
        }
        let height = (pts.map { $0.1 }.max() ?? 0) - (pts.map { $0.1 }.min() ?? 0)
        let width = 2 * (pts.map { $0.0 }.max() ?? 0)
        if height > 3 * width && width > 0 { out.append("It is over 3 times taller than it is wide; check the heights.") }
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
    static let reviewer = """
        You check 3D-printable CAD models against what the customer asked for. You are shown renderings of
        the model (four views from all round, shaded grey-blue), sometimes with the original sketch.
        Judge only clear, important mismatches:
        - a feature the request names is missing or unrecognisable (e.g. asked for a scroll, there is none)
        - the overall form is wrong for the object (e.g. a bookend must be an L: a base plate and an upright
          plate as wide as the base, strong enough to hold books; a thin post is wrong)
        - parts look broken, floating or randomly placed
        Ignore colour, shading, rendering quality and small details.
        The model is shown as laid out for PRINTING, not in use: it may lie flat or face down, and things that
        stand up in use (frames, signs, bookends) are shown lying down. It may be several separate pieces side
        by side (e.g. a frame and its back panel): that is on purpose, not a fault. Before calling a feature
        missing, look for it in every view; if unsure, it matches.
        Reply with JSON: {"matches": true or false, "problems": ["specific, buildable fix", ...]}.
        Each problem says what is wrong and what to build instead, with rough sizes.
        """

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
        - "in_use_up" (only for parts that must stand up by themselves: frames, signs, stands, bookends,
          trophies, holders): which model axis points up when it is in use, "+X", "-X", "+Y", "-Y", "+Z" or "-Z".
          SketchCAD checks that it stands that way without tipping. Omit it for parts that just lie flat.
        - "profile" (only for round parts: helmets, hats, domes, lids, bowls, knobs, wheels): the cross-section as
          a list of [r, z] points in mm, r = distance from the centre axis, z = height, tracing the whole closed
          section in order: along the bed, up the outside, over the top, back down the inside. A shell keeps
          its wall thickness everywhere, including the top. Use 15 to 30 points so curves look curved, and
          make it reach r = 0 at the top unless the part is meant to be open there. It must be ONE solid piece:
          the outline never touches or crosses itself, and parts such as a brim and a crown join along a
          face at least a wall thickness wide, never at a single corner. Work the shape out from real
          proportions. The inside of a part that sits over or around something (a can, a bottle, a post) only
          has to fit it: give it a socket of that size, then rise at 45 degrees so it prints without supports.
          Example, a British WWII Mk II "Brodie" helmet over a 66 mm drinks can (flattened crown 28 mm high,
          wide brim with a rolled rim, 5 mm socket for the can, then a 45-degree cone inside):
          [[56, 0], [56, 4], [53.5, 4], [53.5, 2.5], [36.4, 7.2], [34.6, 12.6], [31.7, 17.2], [27.7, 21.0],
          [22.7, 24.0], [16.6, 26.2], [9.5, 27.6], [0, 28], [0, 25.5], [5.7, 25.4], [11.5, 24.8], [17.2, 22.2],
          [23.0, 16.5], [28.8, 10.8], [34.5, 5], [34.5, 0]]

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
        - Load-bearing parts (bookends, brackets, shelves, stands) need walls and plates 4 to 8 mm thick,
          not the 1.2 mm minimum. A bookend is an L: a base plate the books stand on and an upright,
          about 120 mm wide, with the base reaching 80 to 120 mm under the books. The upright is a PLATE as
          wide as the base (not a post), and its outline can carry the decoration (e.g. a curled top).
        - Describe flat-sided parts as outlines (profiles) extruded to a thickness, plus features added on.
          Decoration such as scrolls, swirls or motifs becomes a raised relief 1.5 to 3 mm proud of a face;
          give its size, number of turns and line width as parameters. A "paper", "parchment" or
          "traditional" scroll is different: a raised flat sheet with a rolled cylinder across its top and
          bottom edges (the rolls or spindles), often with small knobs on the roll ends. Otherwise "scroll",
          "curl" and "swirl" mean spirals: C-scrolls (one spiral) or S-scrolls (two spirals curling opposite ways), large enough to
          read from across a room (40 to 70 mm across on a 150 mm part), line width 3 to 5 mm.
        - Available building blocks: profile_solid (an outline extruded to a thickness), spiral_solid (a spiral
          ribbon relief), boxes and cylinders, vessel (vases and pots), union (join into one solid). Plan the
          part in terms of these.
        - Model railways: 00 scale is 1:76.2 with 16.5 mm track gauge; N is 1:148 (9 mm); O is 1:43.5 (32 mm).
          Leave at least 48 mm clear between bridge sides for 00 (26 mm for N, 90 mm for O), and a deck at
          least 4 mm thick. A "box girder" bridge has two deep, solid-sided girders (about 25 to 40 mm high in
          00) with top and bottom flanges and vertical stiffener ribs, either side of a deck. A "truss",
          "lattice" or "box" (through-truss) bridge has open triangulated sides, often with sloping end posts
          and X-bracing across the top (about 70 mm high in 00 so trains fit through). A sketch or photo
          decides which. Span = the stated length.
        - Orientation words: landscape = wider than tall, portrait = taller than wide (a 10 x 15 cm photo in
          landscape is 150 mm wide and 100 mm high). A free-standing photo frame is TWO printed pieces, both printed
          face down with nothing overhanging: (1) the frame: a front plate with a window slightly smaller than
          the photo, a raised rim round a pocket that takes the photo plus the back panel, a finger notch in the
          top of the rim, and two stand ribs on the back over the side borders that reach the table; (2) a flat
          back panel that presses into the pocket behind the photo. in_use_up "+Y". Never a closed-in slot or a
          solid back bridging over the photo. It is built by the tested photo_frame() helper, so the plan's
          parameters are exactly: photo_width, photo_height (portrait = taller than wide), border, lip,
          stand_angle (degrees to the table, 90 = upright), fit, back_thickness; nothing else.
        - Use the shape the thing really has: balls, heads, snowballs and beads are SPHERES (often overlapping),
          rings are tori, carrots and spikes are cones; never stand in cylinders for round things.
        - Scale models: a scale of 1:N means every real size divided by N. A 00 (1:76.2) snowman 2 m tall with
          its hat is about 26 mm; a person 1.75 m is 23 mm. Figures and ornaments are solid: no wall_thickness.
        - No spiky points: stands, ribs, fins and wedges get rounded tips (every acute outside edge of the
          finished part, sharper than a right angle, gets a 2 mm fillet automatically); never leave a knife-edge or needle point.
        - Dice (d4, d6, d8, d10, d12, d20): a SOLID regular polyhedron, never hollow (it must roll fairly),
          with lightly bevelled edges and the numbers engraved 0.5 to 0.8 mm deep, about a third of the edge
          length tall. Pips only on a d6: they don't fit on a triangle. Parameters: edge_length, bevel,
          number_height, number_depth.
        - The steps describe the geometry only: no exporting, slicing, or filleting or chamfering every edge.
          At most, round or bevel a few named straight edges.
        - Honour every word about looks. "Decorative", "ornate", "patterned", "fancy", "textured" and the like mean
          the plan MUST include specific decorative features, each with its own parameters, and a step for each.
          Suitable printable decoration: vertical lobes or flutes in the outline (lobe count, lobe depth),
          a twist up the height (twist angle), faceted sides (facet count), horizontal ribs or bands, a scalloped
          or flared rim. Keep decoration within the 45-degree overhang rule. A plain body is wrong for these words.
        """
    }

    static let coder = codeInstructions
        .replacingOccurrences(of: "<<EXAMPLE5>>", with: workedExample5)
        .replacingOccurrences(of: "<<EXAMPLE4>>", with: workedExample4)
        .replacingOccurrences(of: "<<EXAMPLE3>>", with: workedExample3)
        .replacingOccurrences(of: "<<EXAMPLE2>>", with: workedExample2)
        .replacingOccurrences(of: "<<EXAMPLE>>", with: workedExample)

    static let workedExample5 = #"""
            # Layout: Z up, snowman centred on the Z axis, facing -Y. Base flattened onto the bed at z = 0.
            # Three overlapping spheres (each overlaps the one below by about a fifth of its diameter),
            # a top hat, a carrot nose, coal eyes and a scarf.
            V = App.Vector
            r1, r2, r3 = P['base_radius'], P['body_radius'], P['head_radius']
            flat = P['base_flat']                              # how much of the bottom ball is sliced off to stand flat
            c1 = r1 - flat
            c2 = c1 + r1 + r2 - 0.4 * r2                       # centres stacked with overlap
            c3 = c2 + r2 + r3 - 0.4 * r3
            balls = [Part.makeSphere(r1, V(0, 0, c1)), Part.makeSphere(r2, V(0, 0, c2)), Part.makeSphere(r3, V(0, 0, c3))]
            body = union(balls).common(Part.makeBox(4 * r1, 4 * r1, 10 * r1, V(-2 * r1, -2 * r1, 0)))   # flat bottom

            top = c3 + r3 * 0.85                                # hat sits a little down on the head
            hat = union(Part.makeCylinder(P['hat_brim_radius'], P['hat_brim'], V(0, 0, top - 0.3)),
                        Part.makeCylinder(P['hat_crown_radius'], P['hat_height'], V(0, 0, top)))
            nose = Part.makeCone(P['nose_radius'], 0.1, P['nose_length'], V(0, -r3 + 0.3, c3), V(0, -1, 0))
            eyes = [Part.makeSphere(P['eye_radius'], V(sx * r3 * 0.38, -r3 * 0.88, c3 + r3 * 0.35)) for sx in (-1, 1)]
            neck = c2 + r2 * 0.72                               # scarf ring where body and head meet
            scarf = Part.makeTorus(r2 * 0.62, P['scarf_thickness'], V(0, 0, neck))
            tail = Part.makeBox(P['scarf_thickness'] * 1.6, P['scarf_thickness'], P['scarf_tail'],
                                V(r2 * 0.3, -r2 * 0.7, neck - P['scarf_tail']))
            f = doc.addObject('Part::Feature', 'Snowman')
            f.Shape = union(body, hat, nose, eyes, scarf, tail)
            result = f
"""#

    static let workedExample4 = #"""
            # Two-piece photo frame from the tested helper: the frame (window, pocket, finger notch, stand ribs set
            # for the stand angle) and the press-in back panel, both laid face down on the bed. Leave the helper's
            # sizes alone except the ones in P.
            f = doc.addObject('Part::Feature', 'PhotoFrame')
            f.Shape = photo_frame(P['photo_width'], P['photo_height'], border=P.get('border', 15), lip=P.get('lip', 4),
                                  stand_angle=P.get('stand_angle', 80), fit=P.get('fit', 0.2),
                                  back_thickness=P.get('back_thickness', 2.4))
            PIECES = True
            result = f
"""#

    static let workedExample3 = #"""
            # Layout: X along the track (span), Y across the bridge, Z up. Deck on the bed at z = 0.
            # Through truss ("box") bridge: two Pratt-truss sides with sloping end posts, X-bracing across the top,
            # and a lattice deck.
            L = P['span']; W = P['width']; H = P['height']; n = int(P['panels'])
            t = P['side_thickness']; ch = P['chord']; wb = P['web']; dk = P['deck_thickness']
            p = L / n                                  # panel length
            zb, zt = ch / 2.0, H - ch / 2.0            # chord centre lines
            parts = []

            # Deck: a plate with a grid of openings, like a laser-cut lattice deck
            deck = Part.makeBox(L, W, dk)
            holes = []
            gx, gy, bar = P['deck_cell'], P['deck_cell'], P['deck_bar']
            nx, ny = int((L - bar) // (gx + bar)), int((W - 2 * t - bar) // (gy + bar))
            x0 = (L - (nx * (gx + bar) + bar)) / 2.0 + bar
            y0 = (W - (ny * (gy + bar) + bar)) / 2.0 + bar
            for i in range(nx):
                for j in range(ny):
                    holes.append(Part.makeBox(gx, gy, dk + 2, App.Vector(x0 + i * (gx + bar), y0 + j * (gy + bar), -1)))
            deck = deck.cut(holes[0].multiFuse(holes[1:])) if holes else deck
            parts.append(deck)

            # Truss sides
            tops = []
            for y in (t / 2.0, W - t / 2.0):
                V = lambda x, z: App.Vector(x, y, z)
                parts.append(strut(V(0, zb), V(L, zb), ch, t))              # bottom chord
                parts.append(strut(V(p, zt), V(L - p, zt), ch, t))          # top chord
                parts.append(strut(V(0, zb), V(p, zt), ch, t))              # sloping end posts
                parts.append(strut(V(L, zb), V(L - p, zt), ch, t))
                for i in range(1, n):                                        # verticals
                    parts.append(strut(V(i * p, zb), V(i * p, zt), wb, t))
                for i in range(1, n - 1):                                    # Pratt diagonals, sloping down to the centre
                    if i < n / 2.0:
                        parts.append(strut(V(i * p, zt), V((i + 1) * p, zb), wb, t))
                    else:
                        parts.append(strut(V(i * p, zb), V((i + 1) * p, zt), wb, t))
                tops.append(y)

            # Top bracing between the top chords: cross struts at panel points, X-bracing in each top panel
            ya, yb = tops
            for i in range(1, n):
                parts.append(strut(App.Vector(i * p, ya, zt), App.Vector(i * p, yb, zt), wb, ch))
            for i in range(1, n - 1):
                parts.append(strut(App.Vector(i * p, ya, zt), App.Vector((i + 1) * p, yb, zt), wb * 0.75, ch * 0.75))
                parts.append(strut(App.Vector(i * p, yb, zt), App.Vector((i + 1) * p, ya, zt), wb * 0.75, ch * 0.75))

            shape = union(parts)
            # trim struts' overrun at the ends and top so the bridge is exactly span x width x height
            shape = shape.common(Part.makeBox(L, W, H))
            f = doc.addObject('Part::Feature', 'LatticeBridge')
            f.Shape = shape.Solids[0] if len(shape.Solids) == 1 else shape
            result = f
"""#

    static let workedExample2 = #"""
            # Layout: X along the track (span), Y across the bridge, Z up.
            # Through box-girder bridge: a deck slab between two deep girders, with flanges and stiffener ribs.
            L = P['span']; gap = P['clear_width']; gw = P['girder_width']; gh = P['girder_height']
            dk = P['deck_thickness']; fl = P['flange_overhang']; ft = P['flange_thickness']
            W = gap + 2 * gw
            deck = Part.makeBox(L, W, dk, App.Vector(0, 0, 0))
            parts = [deck]
            for y0 in (0, W - gw):
                # girder cross-section in the YZ plane: web block with a top and bottom flange, extruded along X
                sec = [(y0 - fl, 0), (y0 + gw + fl, 0), (y0 + gw + fl, ft), (y0 + gw, ft), (y0 + gw, gh - ft),
                       (y0 + gw + fl, gh - ft), (y0 + gw + fl, gh), (y0 - fl, gh), (y0 - fl, gh - ft), (y0, gh - ft),
                       (y0, ft), (y0 - fl, ft)]
                parts.append(profile_solid(sec, L, plane='YZ'))
                # vertical stiffener ribs on the outer face
                out_y = y0 - fl if y0 == 0 else y0 + gw
                n = int(P['stiffeners'])
                for i in range(n + 1):
                    x = L * i / n
                    x = min(max(x - 1.0, 0), L - 2.0)
                    parts.append(Part.makeBox(2.0, fl + 0.5, gh, App.Vector(x, out_y if y0 == 0 else out_y - 0.5, 0)))
            f = doc.addObject('Part::Feature', 'BoxGirderBridge')
            f.Shape = union(parts)
            result = f
"""#

    static let workedExample = #"""
            # Layout: upright plate in the YZ plane at x = 0..t, width along Y (0..W), height up Z.
            # Base plate runs along +X under the books. Decoration sits on the upright's outer face (x < 0).
            t = P['thickness']; W = P['width']; H = P['height']; D = P['depth']
            body = profile_solid([(0, 0), (D, 0), (D, t), (t, t), (t, H), (0, H)], W, plane='XZ')

            # Paper scroll relief on the outer face: a flat sheet with a roll across the top and bottom.
            m = P['scroll_margin']; rr = P['roll_radius']; rel = P['relief']
            sheet = Part.makeBox(rel + 0.5, W - 2 * m, H - 2 * m - 4 * rr, App.Vector(-rel, m, m + 2 * rr))
            rolls = []
            for z in (m + rr, H - m - rr):
                rolls.append(Part.makeCylinder(rr, W - 2 * m + 8, App.Vector(-rr + 0.5, m - 4, z), App.Vector(0, 1, 0)))
                for y, dy in ((m - 4, -1), (W - m + 4, 1)):          # spindle knobs on each end
                    rolls.append(Part.makeCylinder(rr * 0.45, 5, App.Vector(-rr + 0.5, y, z), App.Vector(0, dy, 0)))
            f = doc.addObject('Part::Feature', 'Bookend')
            f.Shape = union(body, sheet, rolls)
            result = f
"""#

    static let codeInstructions = """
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

        OTHER PARTS (brackets, bookends, stands, holders, boxes, plaques): build from solids with these
        tested helpers, then join everything with union():
            photo_frame(photo_width, photo_height, border=15, lip=4, stand_angle=80, fit=0.2, back_thickness=2.4)
                -> compound [frame, back panel]: the tested two-piece standing photo frame; set PIECES = True.
            profile_solid(points, depth, plane='XZ', offset=0.0, smooth=False)
                a flat outline extruded into a solid. points are (u, v) corners in order. plane 'XY': u=x, v=y,
                extruded +Z; 'XZ': u=x, v=z, extruded +Y; 'YZ': u=y, v=z, extruded +X. offset = where the
                outline sits along that third axis. smooth=True = a smooth closed curve through the points.
                Most brackets, L-shapes and bookends are ONE profile extruded across their width.
            spiral_solid(cu, cv, r_start, r_end, turns, width, depth, plane='XZ', offset=0.0, start_deg=0.0)
                a spiral ribbon (scroll, curl) of line `width`, extruded `depth`: for scrollwork and reliefs.
            union(a, b, [c, d], ...)  fuses into ONE solid; raises an error naming pieces that don't touch.
            polyhedron(kind, edge)  a regular solid sitting on one face, base at z = 0: 'tetrahedron' (d4), 'cube' (d6),
                'octahedron' (d8), 'dodecahedron' (d12), 'icosahedron' (d20). Edge length in mm.
            label_faces(solid, labels, height, depth, raised=False)  engraves one label per main flat face, centred
                and upright; with numbers 1..n opposite faces add up to n + 1 (dice). Returns the new solid.
            text_solid(text, height, depth)  text as a solid, centred on the origin, from z = 0 up to depth.
                A d20: die = polyhedron('icosahedron', 25); die = die.makeChamfer(1.0, die.Edges)
                       die = label_faces(die, [str(i) + ('.' if i in (6, 9) else '') for i in range(1, 21)], 7, 0.6)
                For ANY die use exactly this: polyhedron, makeChamfer, label_faces. Never hollow it, and never
                place numbers or pips yourself. (A cut tool that starts at a face and points outward removes
                nothing: recesses must go INTO the part.)
            revolve_solid(points, angle=360.0, smooth=False)
                ROUND PARTS (helmets, hats, domes, lids, caps, knobs, bowls, wheels, finials): ONE closed cross-section
                of (r, z) points, r = distance from the Z axis, revolved around Z. Trace the WHOLE section in
                order: along the bed, up the outside, over the top, back down the inside. The inside of a shell
                stays a wall thickness below the outside, so the top stays closed. If the plan has a "profile"
                list, build exactly that: revolve_solid(plan profile points). Never make domes by cutting one
                solid from another of the same height: that leaves a hole in the top.
            strut(a, b, width, thickness=None, round_bar=False)
                a straight bar between two points (App.Vector or (x, y, z)); its ends overrun by half the width,
                so struts meeting at a point fuse. For frames, braces, legs, railings, lattices.
            truss(length, height, panels, chord, web, depth, y=0, z=0, pattern='warren')
                a whole flat truss side as ONE solid, in the XZ plane from y to y + depth, bottom chord on z.
                pattern: 'warren', 'warren_verticals', 'pratt' or 'lattice'. For truss bridges, girders, gantries.
            Part.makeBox(l, w, h, App.Vector(x, y, z)), Part.makeCylinder(r, h, App.Vector(x, y, z), App.Vector(dx, dy, dz))
        Decoration on a face (scrolls, motifs, borders): make it a relief 1.5 to 3 mm proud of the face, and
        start it 0.5 mm INSIDE the face so it fuses (e.g. face at x = t, relief offset = t - 0.5).
        Then: f = doc.addObject('Part::Feature', 'Part'); f.Shape = union(...); result = f
        Use plain ASCII in your code and comments.
        Before writing geometry, choose a layout and state it in a comment: which axis is width, depth and
        height, where each face is. Keep every part between z = 0 and the top, overlapping what it joins.

        Worked example (tested): an L-shaped bookend with a paper-scroll relief on its upright, using
        P keys thickness, width, height, depth, scroll_margin, roll_radius, relief:
        <<EXAMPLE>>

        Worked example (tested): a through box-girder bridge, P keys span, clear_width, girder_width,
        girder_height, deck_thickness, flange_overhang, flange_thickness, stiffeners:
        <<EXAMPLE2>>

        Worked example (tested): a through-truss ("box") bridge with sloping end posts, top X-bracing and a
        lattice deck, P keys span, width, height, panels, side_thickness, chord, web, deck_thickness,
        deck_cell, deck_bar:
        <<EXAMPLE3>>

        Worked example (tested): ANY free-standing photo frame, portrait or landscape. Always use the
        photo_frame() helper exactly like this, never build a frame by hand (set PIECES = True whenever a
        design prints as separate pieces):
        <<EXAMPLE4>>

        Worked example (tested): a 00-scale snowman from overlapping spheres, with a flattened base, top hat,
        carrot nose, eyes and scarf, P keys base_radius, body_radius, head_radius, base_flat, hat_brim_radius,
        hat_brim, hat_crown_radius, hat_height, nose_radius, nose_length, eye_radius, scarf_thickness, scarf_tail:
        <<EXAMPLE5>>
        Primitives: Part.makeSphere(r, centre), Part.makeCone(r1, r2, h, base, dir), Part.makeTorus(R, r, centre),
        Part.makeCylinder(r, h, base, dir), Part.makeBox(l, w, h, corner).
        When the plan has in_use_up, the part must stand on the faces at the low end of that axis.
        Never put backslashes inside f-string braces; build such strings before the f-string.
        """
}

// MARK: - FreeCAD runner script

enum Runner {
    /// The Python file FreeCAD runs for one attempt. It builds, checks, and writes report.json.
    static func script(outDir: URL, name: String, settings s: Settings) -> String {
        "OUT_DIR = r'\(outDir.path)'\nNAME = '\(name)'\nBED = (\(s.bedX), \(s.bedY), \(s.bedZ))\n" + body
    }

    static let body = #"""
import os, json, math, traceback, sys, importlib
import FreeCAD as App
import Part

_LIB = r'''"""SketchCAD helper library and model builder. Written by SketchCAD's runner; do not edit."""
import math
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


def _plane_vec(u, v, plane, off=0.0):
    if plane == 'XY': return App.Vector(u, v, off)
    if plane == 'XZ': return App.Vector(u, off, v)
    if plane == 'YZ': return App.Vector(off, u, v)
    raise ValueError("plane must be 'XY', 'XZ' or 'YZ'")

def _normal(plane):
    return {'XY': App.Vector(0, 0, 1), 'XZ': App.Vector(0, 1, 0), 'YZ': App.Vector(1, 0, 0)}[plane]

def _round_corners(pts, max_angle, radius):
    """For each corner of the closed outline pts: None, or (arc start, arc middle, arc end) when it is an
    outside corner sharper than max_angle degrees, rounded with up to `radius` mm."""
    n = len(pts)
    area = sum(pts[i][0] * pts[(i + 1) % n][1] - pts[(i + 1) % n][0] * pts[i][1] for i in range(n))
    sign = 1.0 if area > 0 else -1.0
    corners = []
    for i in range(n):
        a, o, c = pts[i - 1], pts[i], pts[(i + 1) % n]
        e1 = (a[0] - o[0], a[1] - o[1]); e2 = (c[0] - o[0], c[1] - o[1])
        l1, l2 = math.hypot(*e1), math.hypot(*e2)
        if l1 < 1e-6 or l2 < 1e-6:
            corners.append(None); continue
        u1 = (e1[0] / l1, e1[1] / l1); u2 = (e2[0] / l2, e2[1] / l2)
        ang = math.acos(max(-1.0, min(1.0, u1[0] * u2[0] + u1[1] * u2[1])))
        convex = sign * ((o[0] - a[0]) * (c[1] - o[1]) - (o[1] - a[1]) * (c[0] - o[0])) > 0
        if not convex or math.degrees(ang) >= max_angle or ang < 1e-3:
            corners.append(None); continue
        t = math.tan(ang / 2)
        d = min(radius / t, 0.45 * l1, 0.45 * l2)       # corner to where the arc starts
        r = d * t
        bis = (u1[0] + u2[0], u1[1] + u2[1]); bl = math.hypot(*bis); bis = (bis[0] / bl, bis[1] / bl)
        k = r / math.sin(ang / 2) - r                    # corner to the arc's midpoint
        corners.append(((o[0] + u1[0] * d, o[1] + u1[1] * d), (o[0] + bis[0] * k, o[1] + bis[1] * k),
                        (o[0] + u2[0] * d, o[1] + u2[1] * d)))
    return corners

def _rounded_wire(pts, plane, offset, max_angle, radius):
    """A closed wire through pts with its spiky outside corners rounded. Each spiky corner is first pushed
    outward so the rounded tip still reaches where the point was (a stand keeps its full length)."""
    n = len(pts)
    first = _round_corners(pts, max_angle, radius)
    if not any(first):
        return None
    # Push each spiky corner outward ALONG one of its edges (an axis-aligned one if it has one, such as the
    # edge a stand sits on, else the longer), so that edge stays exactly where it was.
    axes = []
    for i in range(n):
        if not first[i]:
            axes.append(None); continue
        o, cand = pts[i], []
        for q in (pts[i - 1], pts[(i + 1) % n]):
            dx, dy = o[0] - q[0], o[1] - q[1]; L = math.hypot(dx, dy)
            aligned = abs(dx) < 1e-6 * max(L, 1) or abs(dy) < 1e-6 * max(L, 1)
            cand.append((aligned, L, (dx / L, dy / L)))
        axes.append(max(cand)[2])                        # outward along that edge
    work = list(pts)
    for _ in range(6):                                   # settle until each rounded tip reaches the old point
        cs = _round_corners(work, max_angle, radius)
        for i in range(n):
            if first[i] and cs[i]:
                ax, apex = axes[i], cs[i][1]
                gap = (pts[i][0] - apex[0]) * ax[0] + (pts[i][1] - apex[1]) * ax[1]
                work[i] = (work[i][0] + ax[0] * gap, work[i][1] + ax[1] * gap)
    corners = _round_corners(work, max_angle, radius)
    corners = [cr if first[i] else None for i, cr in enumerate(corners)]
    V = lambda q: _plane_vec(q[0], q[1], plane, offset)
    leave = [cr[2] if cr else work[i] for i, cr in enumerate(corners)]
    arrive = [cr[0] if cr else work[i] for i, cr in enumerate(corners)]
    edges = []
    for i in range(n):
        if corners[i]:
            p0, pm, p1 = corners[i]
            edges.append(Part.Arc(V(p0), V(pm), V(p1)).toShape())
        j = (i + 1) % n
        if math.hypot(arrive[j][0] - leave[i][0], arrive[j][1] - leave[i][1]) > 1e-6:
            edges.append(Part.LineSegment(V(leave[i]), V(arrive[j])).toShape())
    return Part.Wire(Part.__sortEdges__(edges))

def profile_solid(points, depth, plane='XZ', offset=0.0, smooth=False, round_below=0, tip_radius=2.0):
    """A flat profile extruded into a solid. points: (u, v) corners in order, in plane 'XY' (u=x, v=y),
    'XZ' (u=x, v=z) or 'YZ' (u=y, v=z), sitting at `offset` along the third axis and extruded `depth`
    mm along it (+Z, +Y or +X). smooth=True runs a smooth closed curve through the points instead.
    round_below=N rounds outline corners sharper than N degrees with up to tip_radius mm (off by default:
    the finished part's spiky edges are filleted anyway)."""
    pts = [(float(u), float(v)) for u, v in points]
    if len(pts) > 1 and abs(pts[0][0] - pts[-1][0]) < 1e-6 and abs(pts[0][1] - pts[-1][1]) < 1e-6:
        pts = pts[:-1]
    if len(pts) < 3:
        raise ValueError('profile_solid() needs at least 3 points.')
    vs = [_plane_vec(u, v, plane, offset) for u, v in pts]
    if smooth:
        c = Part.BSplineCurve(); c.interpolate(vs, PeriodicFlag=True)
        wire = Part.Wire(c.toShape())
    else:
        wire = None
        if round_below and tip_radius > 0:
            try:
                wire = _rounded_wire(pts, plane, offset, round_below, tip_radius)
            except Exception:
                wire = None
        if wire is None:
            wire = Part.makePolygon(vs + [vs[0]])
    face = Part.Face(wire)
    if not face.isValid() or face.Area < 1e-6:
        raise ValueError('The profile crosses itself or has no area; check the point order.')
    return face.extrude(_normal(plane) * depth)

def spiral_solid(cu, cv, r_start, r_end, turns, width, depth, plane='XZ', offset=0.0, start_deg=0.0, n=None):
    """A spiral ribbon (scroll, curl) of the given line `width`, extruded `depth` mm: for reliefs and
    scrollwork. Centred at (cu, cv) in `plane`, radius growing from r_start to r_end over `turns`."""
    n = n or max(40, int(turns * 60))
    centre = []
    for i in range(n + 1):
        t = i / n
        a = math.radians(start_deg) + 2 * math.pi * turns * t
        r = r_start + (r_end - r_start) * t
        centre.append((cu + r * math.cos(a), cv + r * math.sin(a)))
    left, right = [], []
    for i, (u, v) in enumerate(centre):
        u0, v0 = centre[max(i - 1, 0)]; u1, v1 = centre[min(i + 1, n)]
        du, dv = u1 - u0, v1 - v0; L = math.hypot(du, dv) or 1.0
        nu, nv = -dv / L, du / L
        left.append((u + nu * width / 2, v + nv * width / 2))
        right.append((u - nu * width / 2, v - nv * width / 2))
    ring = left + right[::-1]
    vs = [_plane_vec(u, v, plane, offset) for u, v in ring]
    face = Part.Face(Part.makePolygon(vs + [vs[0]]))
    if not face.isValid():
        raise ValueError('The spiral overlaps itself: give it fewer turns, a narrower width or a bigger change in radius.')
    return face.extrude(_normal(plane) * depth)

def union(*shapes):
    """Fuses solids (or lists of them) into ONE solid, or raises an error saying which pieces don't touch."""
    flat = []
    for s in shapes:
        flat.extend(s if isinstance(s, (list, tuple)) else [s])
    for x in flat:
        if hasattr(x, 'Document') and hasattr(x, 'Shape') and not hasattr(x, 'multiFuse'):
            x.Document.recompute()      # document objects get their shape only on recompute
            break
    flat = [x.Shape if hasattr(x, 'Shape') and not hasattr(x, 'multiFuse') else x for x in flat]
    flat = [x for x in flat if not x.isNull()]
    if not flat:
        raise ValueError('union() was given nothing.')
    result = flat[0]
    if len(flat) > 1:
        result = flat[0].multiFuse(flat[1:])
    result = result.removeSplitter()
    if len(result.Solids) != 1:
        parts = []
        for i, s in enumerate(result.Solids):
            b = s.BoundBox
            parts.append('piece %d: x %.1f..%.1f, y %.1f..%.1f, z %.1f..%.1f' % (i + 1, b.XMin, b.XMax, b.YMin, b.YMax, b.ZMin, b.ZMax))
        raise ValueError('union() made %d separate pieces; they must overlap (by 0.5 mm or more) to join. ' % len(result.Solids) + '; '.join(parts))
    return result.Solids[0]


def strut(a, b, width, thickness=None, round_bar=False):
    """A straight bar from point a to point b (App.Vectors or (x, y, z) tuples), width x thickness mm
    in section (round_bar=True: a rod of diameter `width`). Ends are extended by half the width so
    struts that meet at a point overlap and fuse."""
    a = App.Vector(*a) if isinstance(a, (tuple, list)) else App.Vector(a)
    b = App.Vector(*b) if isinstance(b, (tuple, list)) else App.Vector(b)
    d = b - a
    L = d.Length
    if L < 1e-6:
        raise ValueError('strut() needs two different points.')
    u = App.Vector(d).normalize()
    a2 = a - u * (width / 2.0)
    L2 = L + width
    if round_bar:
        return Part.makeCylinder(width / 2.0, L2, a2, u)
    t = thickness if thickness else width
    bar = Part.makeBox(L2, width, t, App.Vector(0, -width / 2.0, -t / 2.0))
    rot = App.Rotation(App.Vector(1, 0, 0), u)
    bar.Placement = App.Placement(a2, rot)
    return bar


def truss(length, height, panels, chord, web, depth, y=0.0, z=0.0, pattern='warren'):
    """A flat truss side (bridge side, girder, gantry) in the XZ plane, `depth` mm thick from y to y + depth,
    bottom chord on z. length along X, height to the top of the top chord, `panels` bays.
    chord / web: widths of the chords and of the diagonal/vertical members. pattern: 'warren' (zigzag),
    'warren_verticals', 'pratt' or 'lattice' (crossed diagonals). Returns ONE solid."""
    yc = y + depth / 2.0
    zb = z + chord / 2.0
    zt = z + height - chord / 2.0
    xs = [length * i / panels for i in range(panels + 1)]
    parts = [Part.makeBox(length, depth, chord, App.Vector(0, y, z)),
             Part.makeBox(length, depth, chord, App.Vector(0, y, z + height - chord))]
    bar = lambda p, q: strut(p, q, web, depth)
    def P(x, zz): return App.Vector(x, yc, zz)
    for i in range(panels):
        x0, x1 = xs[i], xs[i + 1]
        xm = (x0 + x1) / 2.0
        if pattern in ('warren', 'warren_verticals'):
            parts += [bar(P(x0, zb), P(xm, zt)), bar(P(xm, zt), P(x1, zb))]
            if pattern == 'warren_verticals':
                parts.append(bar(P(xm, zb), P(xm, zt)))
        elif pattern == 'pratt':
            left = i < panels / 2.0
            parts.append(bar(P(x0, zt), P(x1, zb)) if left else bar(P(x0, zb), P(x1, zt)))
        elif pattern == 'lattice':
            parts += [bar(P(x0, zb), P(x1, zt)), bar(P(x0, zt), P(x1, zb))]
        else:
            raise ValueError("pattern must be 'warren', 'warren_verticals', 'pratt' or 'lattice'")
    for x in xs:
        if pattern != 'warren' or x in (xs[0], xs[-1]):
            parts.append(Part.makeBox(web, depth, height, App.Vector(min(max(x - web / 2.0, 0), length - web), y, z)))
    s = parts[0].multiFuse(parts[1:]).removeSplitter()
    # trim anything poking past the ends, top or bottom
    s = s.common(Part.makeBox(length, depth + 2, height, App.Vector(0, y - 1, z)))
    return s.Solids[0] if len(s.Solids) == 1 else s


def revolve_solid(points, angle=360.0, smooth=False):
    """A solid of revolution around the Z axis from ONE closed cross-section. points: (r, z) pairs in
    order (r = distance from the axis, >= 0; z = height), tracing the whole section: outside surface,
    inside surface and any brim or lip, so a shell comes out closed where the section is closed.
    smooth=True runs a smooth curve through the points (only for a section with no sharp corners)."""
    pts = [(max(float(r), 0.0), float(z)) for r, z in points]
    if len(pts) > 1 and pts[0] == pts[-1]:
        pts = pts[:-1]
    clean = []
    for p in pts:
        if not clean or abs(p[0] - clean[-1][0]) > 1e-6 or abs(p[1] - clean[-1][1]) > 1e-6:
            clean.append(p)
    if len(clean) < 3:
        raise ValueError('revolve_solid() needs at least 3 distinct (r, z) points.')
    vs = [App.Vector(r, 0, z) for r, z in clean]
    if smooth:
        c = Part.BSplineCurve(); c.interpolate(vs, PeriodicFlag=True)
        wire = Part.Wire(c.toShape())
    else:
        wire = Part.makePolygon(vs + [vs[0]])
    face = Part.Face(wire)
    if not face.isValid() or face.Area < 1e-6:
        raise ValueError('The cross-section crosses itself or has no area; check the (r, z) point order.')
    return face.revolve(App.Vector(0, 0, 0), App.Vector(0, 0, 1), angle)


def polyhedron(kind, edge, face_down=True):
    """A regular polyhedron (dice and the like) as one solid, edge length `edge` mm. kind: 'tetrahedron' (d4),
    'cube' (d6), 'octahedron' (d8), 'dodecahedron' (d12) or 'icosahedron' (d20). With face_down=True it sits
    on one face, centred on the Z axis with its base at z = 0, ready to print."""
    import itertools
    phi = (1 + 5 ** 0.5) / 2.0
    k = kind.lower()
    if k in ('tetrahedron', 'd4'):
        vs = [(1, 1, 1), (1, -1, -1), (-1, 1, -1), (-1, -1, 1)]
    elif k in ('cube', 'd6'):
        vs = list(itertools.product((-1, 1), repeat=3))
    elif k in ('octahedron', 'd8'):
        vs = [(1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)]
    elif k in ('dodecahedron', 'd12'):
        vs = list(itertools.product((-1, 1), repeat=3))
        for a, b in itertools.product((-1, 1), repeat=2):
            vs += [(0, a / phi, b * phi), (a / phi, b * phi, 0), (a * phi, 0, b / phi)]
    elif k in ('icosahedron', 'd20'):
        vs = []
        for a, b in itertools.product((-1, 1), repeat=2):
            vs += [(0, a, b * phi), (a, b * phi, 0), (a * phi, 0, b)]
    else:
        raise ValueError("kind must be tetrahedron, cube, octahedron, dodecahedron or icosahedron")
    V = [App.Vector(*v) for v in vs]
    # faces of the convex hull: planes through three vertices with every vertex on one side
    planes = []
    for a, b, c in itertools.combinations(range(len(V)), 3):
        n = (V[b] - V[a]).cross(V[c] - V[a])
        if n.Length < 1e-9:
            continue
        n.normalize()
        d = n.dot(V[a])
        side = [n.dot(v) - d for v in V]
        if max(side) < 1e-6:
            pass
        elif min(side) > -1e-6:
            n, d = n * -1, -d
        else:
            continue
        if any(abs(n.dot(p[0]) - 1) < 1e-6 and abs(d - p[1]) < 1e-6 for p in planes):
            continue
        planes.append((n, d))
    faces = []
    for n, d in planes:
        on = [v for v in V if abs(n.dot(v) - d) < 1e-6]
        c = sum(on, App.Vector()) * (1.0 / len(on))
        u = (on[0] - c).normalize()
        w = n.cross(u)
        on.sort(key=lambda v: math.atan2((v - c).dot(w), (v - c).dot(u)))
        faces.append(Part.Face(Part.makePolygon(on + [on[0]])))
    solid = Part.Solid(Part.Shell(faces))
    if solid.Volume < 0:
        solid.reverse()
    e0 = min(e.Length for e in solid.Edges)
    solid.scale(edge / e0)
    if face_down:
        f = solid.Faces[0]
        n = f.normalAt(0.5, 0.5)
        if (f.CenterOfMass - solid.CenterOfMass).dot(n) < 0:
            n = n * -1
        solid.rotate(App.Vector(0, 0, 0), *_axis_angle(n, App.Vector(0, 0, -1)))
        bb = solid.BoundBox
        c = solid.CenterOfMass
        solid.translate(App.Vector(-c.x, -c.y, -bb.ZMin))
    return solid


def _axis_angle(a, b):
    """Rotation (axis, degrees) taking direction a onto direction b."""
    a = App.Vector(a).normalize(); b = App.Vector(b).normalize()
    ax = a.cross(b)
    ang = math.degrees(math.acos(max(-1.0, min(1.0, a.dot(b)))))
    if ax.Length < 1e-9:
        ax = App.Vector(1, 0, 0) if abs(a.x) < 0.9 else App.Vector(0, 1, 0)
        if ang < 1e-6:
            return ax, 0.0
    return ax.normalize(), ang


_FONTS = ['/System/Library/Fonts/Supplemental/Arial Bold.ttf', '/System/Library/Fonts/Supplemental/Arial.ttf',
          '/Library/Fonts/Arial Unicode.ttf']


def text_solid(text, height, depth, font=None):
    """Text as a solid: letters `height` mm tall, `depth` mm thick, centred on the origin in the XY plane,
    extruded from z = 0 to z = depth."""
    import os
    font = font or next((f for f in _FONTS if os.path.exists(f)), None)
    if not font:
        raise ValueError('No font found for text_solid().')
    chars = Part.makeWireString(str(text), font, float(height), 0)
    solids = []
    for wires in chars:
        if not wires:
            continue
        face = Part.makeFace(wires, 'Part::FaceMakerBullseye')
        solids.append(face.extrude(App.Vector(0, 0, depth)))
    if not solids:
        raise ValueError('text_solid() made nothing for %r.' % text)
    s = solids[0].multiFuse(solids[1:]) if len(solids) > 1 else solids[0]
    bb = s.BoundBox
    s.translate(App.Vector(-(bb.XMin + bb.XMax) / 2.0, -(bb.YMin + bb.YMax) / 2.0, 0))
    return s


def label_faces(solid, labels, height, depth, raised=False, faces=None, font=None):
    """Engraves (or with raised=True, embosses) one label per flat face, centred on the face and upright
    towards one of its corners: numbers on dice, letters on blocks. labels: list of strings, one per face,
    in the order of `faces` (default: every flat face, opposite faces paired so that, for numbers 1..n,
    opposite faces add up to n + 1)."""
    if solid.ShapeType == 'Compound' and len(solid.Solids) == 1:
        solid = solid.Solids[0]
    flat = [f for f in (faces or solid.Faces) if f.Surface.__class__.__name__ == 'Plane']
    if faces is None and flat:
        big = max(f.Area for f in flat)
        flat = [f for f in flat if f.Area > 0.5 * big]     # the main faces, not bevels
    if faces is None:
        centre = solid.CenterOfMass
        rest, ordered = list(flat), []
        while rest:
            f = rest.pop(0)
            n = f.CenterOfMass - centre
            opp = min(rest, key=lambda g: (g.CenterOfMass - centre).normalize().dot(App.Vector(n).normalize())) if rest else None
            ordered.append(f)
            if opp is not None:
                rest.remove(opp)
                ordered.append(opp)
        # pair i with n + 1 - i
        m = len(ordered)
        order = [None] * m
        for k in range(m // 2):
            order[k] = ordered[2 * k]
            order[m - 1 - k] = ordered[2 * k + 1]
        if m % 2:
            order[m // 2] = ordered[-1]
        flat = order
    cuts = []
    for f, lab in zip(flat, labels):
        if lab is None or str(lab) == '':
            continue
        c = f.CenterOfMass
        n = f.normalAt(*f.Surface.parameter(c))
        if (c - solid.CenterOfMass).dot(n) < 0:
            n = n * -1
        up = (f.Vertexes[0].Point - c)
        up = (up - n * up.dot(n)).normalize()
        right = up.cross(n).normalize()
        t = text_solid(lab, height, depth + 0.5, font)
        m = App.Matrix(right.x, up.x, n.x, 0, right.y, up.y, n.y, 0, right.z, up.z, n.z, 0, 0, 0, 0, 1)
        t = t.transformGeometry(m)
        offset = (n * 0.0) if raised else (n * -depth)
        t.translate(c + offset)
        cuts.append(t)
    if not cuts:
        return solid
    tool = cuts[0].multiFuse(cuts[1:]) if len(cuts) > 1 else cuts[0]
    out = solid.fuse(tool) if raised else solid.cut(tool)
    out = out.removeSplitter()
    return out.Solids[0] if len(out.Solids) == 1 else out


def _safe_edge_op(shape, kind, size, edges=None, *rest, **kw):
    """Stands in for shape.makeFillet / shape.makeChamfer in the model script. These often fail, or hang,
    on awkward edges, so: only straight and circular edges are used, edges that fail are skipped one by
    one, and if none work the shape comes back unchanged. Never fatal; skips are noted in the report."""
    notes = _INFO.setdefault('notes', [])
    if not hasattr(shape, kind) or shape.isNull():
        return shape
    if shape.ShapeType == 'Compound' and len(shape.Solids) == 1:
        shape = shape.Solids[0]
    if edges is None:
        edges = list(shape.Edges)
    edges = list(edges) if isinstance(edges, (list, tuple)) else [edges]
    simple = [e for e in edges if type(e.Curve).__name__ in ('Line', 'LineSegment', 'Circle')]
    if len(simple) < len(edges):
        notes.append('Skipped %s on %d curved edge(s).' % (kind[4:].lower(), len(edges) - len(simple)))
    if not simple:
        return shape
    op = getattr(shape, kind)
    try:
        out = op(size, simple, *rest, **kw)
        if not out.isNull() and out.isValid():
            return out.Solids[0] if len(out.Solids) == 1 else out
    except Exception:
        pass
    done = shape
    skipped = 0
    for e in simple[:60]:
        try:
            # find the same edge on the shape built so far
            match = [x for x in done.Edges if x.CenterOfMass.distanceToPoint(e.CenterOfMass) < 1e-4
                     and abs(x.Length - e.Length) < 1e-4]
            if not match:
                skipped += 1
                continue
            out = getattr(done, kind)(size, match[:1], *rest, **kw)
            if not out.isNull() and out.isValid():
                done = out
            else:
                skipped += 1
        except Exception:
            skipped += 1
    if skipped:
        notes.append('Skipped %s on %d edge(s) where it would not fit.' % (kind[4:].lower(), skipped))
    return done.Solids[0] if len(done.Solids) == 1 else done


def _protect(src, path):
    """Compiles the model script with every .makeFillet(...) / .makeChamfer(...) routed through _safe_edge_op."""
    import ast

    class EdgeOps(ast.NodeTransformer):
        def visit_Call(self, node):
            self.generic_visit(node)
            f = node.func
            if isinstance(f, ast.Attribute) and f.attr in ('makeFillet', 'makeChamfer'):
                call = ast.Call(func=ast.Name('_safe_edge_op', ast.Load()),
                                args=[f.value, ast.Constant(f.attr)] + node.args, keywords=node.keywords)
                return ast.copy_location(call, node)
            return node

    tree = EdgeOps().visit(ast.parse(src, path))
    ast.fix_missing_locations(tree)
    return compile(tree, path, 'exec')


def namespace(doc, P):
    """What a model script sees."""
    return {'__name__': '__model__', 'App': App, 'FreeCAD': App, 'Part': Part, 'doc': doc, 'P': P, 'math': math,
            'section': section, 'vessel': vessel, 'profile_solid': profile_solid, 'photo_frame': photo_frame, 'spiral_solid': spiral_solid,
            'union': union, 'strut': strut, 'truss': truss, 'revolve_solid': revolve_solid,
            'polyhedron': polyhedron, 'text_solid': text_solid, 'label_faces': label_faces,
            '_safe_edge_op': _safe_edge_op}


def _edge_angle(shape, e):
    """Interior angle (degrees) of the solid along a straight edge, or None where it can't be measured
    or the edge is not an outside corner."""
    faces = shape.ancestorsOfType(e, Part.Face)
    if len(faces) != 2 or not isinstance(e.Curve, Part.Line):
        return None
    p = e.valueAt((e.FirstParameter + e.LastParameter) / 2.0)
    ns = []
    for f in faces:
        try:
            u, v = f.Surface.parameter(p)
            n = f.normalAt(u, v)                    # outward for a properly oriented solid
        except Exception:
            return None
        ns.append(n)
    s = ns[0] + ns[1]
    if s.Length < 1e-9:
        return None                                  # a knife edge folded flat: leave it
    inward = s * (-1.0 / s.Length)
    if not shape.isInside(p + inward * 0.02, 1e-4, False):
        return None                                  # an inside corner (a notch or a joint), not a spike
    c = max(-1.0, min(1.0, ns[0].dot(ns[1])))
    return 180.0 - math.degrees(math.acos(c))

def soften_spikes(shape, max_angle=85.0, radius=2.0, max_trim=3.0):
    """Fillets every outside edge of the FINISHED part whose faces meet at less than max_angle degrees,
    so stands, fins and wedges end in a rounded tip. Corners where parts join are not touched, because
    in the finished part they are not sharp. The radius is kept small enough that the fillet trims no
    more than max_trim mm off the point (a stand keeps its reach), but never under one nozzle width."""
    try:
        if shape.ShapeType == 'Compound' and len(shape.Solids) == 1:
            shape = shape.Solids[0]
        if len(shape.Solids) != 1:
            return shape
        todo = []
        for e in shape.Edges:
            a = _edge_angle(shape, e)
            if a is not None and a < max_angle:
                half = math.radians(a) / 2.0
                r = min(radius, max_trim / (1.0 / math.sin(half) - 1.0))
                todo.append(((e.Vertexes[0].Point, e.Vertexes[-1].Point), max(r, 0.4)))
        done = 0
        for (p0, p1), r in todo:
            match = [x for x in shape.Edges if len(x.Vertexes) == 2 and
                     ((x.Vertexes[0].Point.isEqual(p0, 1e-5) and x.Vertexes[1].Point.isEqual(p1, 1e-5)) or
                      (x.Vertexes[0].Point.isEqual(p1, 1e-5) and x.Vertexes[1].Point.isEqual(p0, 1e-5)))]
            if not match:
                continue
            for rr in (r, r / 2.0):
                try:
                    out = shape.makeFillet(rr, match[:1])
                    if out.isValid() and len(out.Solids) == 1:
                        shape = out; done += 1
                        break
                except Exception:
                    pass
        if done:
            App.Console.PrintMessage('SketchCAD: filleted %d spiky edge(s)\n' % done)
        return shape
    except Exception as ex:
        App.Console.PrintWarning('SketchCAD: could not soften spiky edges: %s\n' % ex)
        return shape

LAST = {}   # facts about the last build: 'pieces' (several printed pieces on purpose), 'up' (stand direction)

def photo_frame(photo_width, photo_height, border=15.0, lip=4.0, front_thickness=2.5, photo_gap=0.6,
                back_thickness=2.4, fit=0.2, stand_angle=80.0, stand_depth=None, stand_height=None,
                rib_thickness=5.0, notch_width=20.0, gap=10.0, bed=290.0):
    """A tested two-piece free-standing photo frame, both pieces laid face down for printing with no
    overhangs. Returns a compound of [frame, back panel]; set PIECES = True in the script.
    The frame: front plate with a window `lip` mm smaller than the photo on every side (so the photo can't
    fall through), a rim round a pocket that takes the photo and the back panel flush, a finger notch in the
    top of the rim, and two stand ribs over the side borders. The back panel presses into the pocket.
    stand_angle: the frame's angle to the table in degrees (90 = upright, 80 = leaning back 10 degrees).
    Layout: X = width, Y = up the frame (bottom edge at y = 0), Z = depth (front face on the bed)."""
    V = App.Vector
    pw, ph, b = float(photo_width), float(photo_height), float(border)
    W, H = pw + 2 * b, ph + 2 * b
    c = 0.4                                          # clearance round the photo
    depth = photo_gap + back_thickness               # the pocket: photo + back panel, flush with the rim
    tf = front_thickness
    lip = max(2.0, min(lip, b - 1.0, pw / 4.0))
    front = Part.makeBox(W, H, tf).cut(Part.makeBox(pw - 2 * lip, ph - 2 * lip, tf + 2, V(b + lip, b + lip, -1)))
    rim = Part.makeBox(W, H, depth, V(0, 0, tf - 0.01)).cut(
        Part.makeBox(pw + 2 * c, ph + 2 * c, depth + 2, V(b - c, b - c, tf - 1)))
    nw = min(notch_width, pw / 2.0)
    rim = rim.cut(Part.makeBox(nw, b + 1, depth + 1, V((W - nw) / 2, H - b - 0.5, tf)))
    # Stand ribs: their foot lies along the table line. Leaning back by t, the frame rests on its back
    # bottom edge, and the table rises D*tan(t) along the frame over a depth D behind it.
    t = math.radians(90.0 - min(90.0, max(60.0, stand_angle)))
    zb = tf + depth
    D = float(stand_depth) if stand_depth else max(40.0, 0.35 * H)
    Hr = float(stand_height) if stand_height else 0.45 * H
    Hr = max(Hr, D * math.tan(t) + 15.0)
    rt = min(rib_thickness, b - 2.0)
    ribs = [profile_solid([(0, zb - 0.5), (D * math.tan(t), zb + D), (Hr, zb - 0.5)], rt, plane='YZ', offset=x)
            for x in ((b - rt) / 2.0, W - (b + rt) / 2.0)]
    frame = union(front, rim, ribs)
    bw, bh = pw + 2 * c - 2 * fit, ph + 2 * c - 2 * fit
    corner = V(W + gap, 0, 0) if W + gap + bw <= bed else V(0, H + gap, 0)
    back = Part.makeBox(bw, bh, back_thickness, corner)
    LAST['up'] = (0.0, math.cos(t), -math.sin(t))    # which way is up when it stands
    return Part.makeCompound([frame, back])

def build(src, P, path='model.py'):
    """Runs a model script in a hidden scratch document and returns (shape, objects that failed)."""
    tmp = App.newDocument('SketchCADScratch', hidden=True)
    try:
        sheet = tmp.addObject('Spreadsheet::Sheet', 'Params')
        for i, (k, v) in enumerate(P.items(), start=1):
            sheet.set('A%d' % i, k)
            sheet.set('B%d' % i, repr(float(v)))
            sheet.setAlias('B%d' % i, k)
        tmp.recompute()
        ns = namespace(tmp, dict(P))
        LAST.clear()
        exec(_protect(src, path), ns)
        tmp.recompute()
        bad = [o.Label for o in tmp.Objects if 'Invalid' in o.State or 'Error' in o.State]
        result = ns.get('result')
        if result is None:
            raise RuntimeError('The script did not set result to the final object.')
        shape = (result.Shape if hasattr(result, 'Shape') else result).copy()
        if shape.ShapeType == 'Compound' and len(shape.Solids) == 1:
            shape = shape.Solids[0]
        LAST['pieces'] = bool(ns.get('PIECES'))
        if ns.get('SOFTEN_SPIKES', True):
            if len(shape.Solids) > 1 and LAST['pieces']:
                shape = Part.makeCompound([soften_spikes(x) for x in shape.Solids])
            else:
                shape = soften_spikes(shape)
        return shape, bad
    finally:
        App.closeDocument(tmp.Name)
'''

_FEATURE = r'''"""SketchCAD parametric part: rebuilds its shape from its script whenever the Params spreadsheet changes.
Written by SketchCAD's runner; do not edit."""
import FreeCAD as App
import sketchcad_lib


class SketchCADPart:
    def __init__(self, obj):
        obj.Proxy = self
        self.ensure(obj)

    def ensure(self, obj):
        if not hasattr(obj, 'Script'):
            obj.addProperty('App::PropertyString', 'Script', 'SketchCAD', 'The script that builds the part')
        if not hasattr(obj, 'Sheet'):
            obj.addProperty('App::PropertyLink', 'Sheet', 'SketchCAD', 'The spreadsheet holding the parameters')
        if not hasattr(obj, 'ParamNames'):
            obj.addProperty('App::PropertyStringList', 'ParamNames', 'SketchCAD', 'Parameter names (spreadsheet aliases)')
        if not hasattr(obj, 'AutoExportSTL'):
            obj.addProperty('App::PropertyBool', 'AutoExportSTL', 'SketchCAD',
                            'After each rebuild, rewrite the STL next to the saved model')
            obj.AutoExportSTL = True
        obj.setEditorMode('Script', 1)

    def onDocumentRestored(self, obj):
        self.ensure(obj)

    def execute(self, obj):
        P = {}
        for k in obj.ParamNames:
            try:
                v = obj.Sheet.get(k)
            except Exception:
                continue
            P[k] = float(getattr(v, 'Value', v))
        shape, bad = sketchcad_lib.build(obj.Script, P)
        obj.Shape = shape
        if getattr(obj, 'AutoExportSTL', False) and obj.Document.FileName:
            try:
                import os, MeshPart
                stl = os.path.join(os.path.dirname(obj.Document.FileName), obj.Label + '.stl')
                s = shape.copy()
                s.translate(App.Vector(0, 0, -s.BoundBox.ZMin))
                MeshPart.meshFromShape(Shape=s, LinearDeflection=0.05, AngularDeflection=0.0873,
                                       Relative=False).write(stl)
                App.Console.PrintMessage('SketchCAD: updated %s\n' % stl)
            except Exception as e:
                App.Console.PrintWarning('SketchCAD: could not write the STL: %s\n' % e)

    def dumps(self):
        return None

    def loads(self, state):
        return None
'''


def _install():
    """Puts the helper library and the parametric part type where FreeCAD finds them (its user Mod folder),
    so a saved model rebuilds when its parameters change, also after FreeCAD restarts."""
    mod = os.path.join(App.getUserAppDataDir(), 'Mod', 'SketchCAD')
    os.makedirs(mod, exist_ok=True)
    for name, text in (('sketchcad_lib.py', _LIB), ('sketchcad_feature.py', _FEATURE), ('Init.py', '')):
        p = os.path.join(mod, name)
        old = open(p, encoding='utf-8').read() if os.path.exists(p) else None
        if old != text:
            with open(p, 'w', encoding='utf-8') as f:
                f.write(text)
    if mod not in sys.path:
        sys.path.insert(0, mod)
    import sketchcad_lib, sketchcad_feature
    importlib.reload(sketchcad_lib)
    importlib.reload(sketchcad_feature)
    return sketchcad_lib, sketchcad_feature


_lib, _feat = _install()
_INFO = _lib._INFO
_axis_angle = _lib._axis_angle


def _stands_up(com, mesh_pts, up):
    """Whether the part stands without tipping when its `up` axis ('+X', '-Y', ...) points up: the centre
    of mass must lie over what it rests on. Returns (margin mm, message); margin < 0 means it falls."""
    axes = {'X': App.Vector(1, 0, 0), 'Y': App.Vector(0, 1, 0), 'Z': App.Vector(0, 0, 1)}
    if isinstance(up, (list, tuple)):
        u = App.Vector(*up); u.normalize()
        up = 'the frame leaning at its stand angle'
    else:
        u = axes[up[-1].upper()] * (-1 if up.startswith('-') else 1)
    rot = App.Rotation(*_axis_angle(u, App.Vector(0, 0, 1)))
    pts = [rot.multVec(App.Vector(*p)) for p in mesh_pts]
    zmin = min(p.z for p in pts)
    foot = sorted({(round(p.x, 2), round(p.y, 2)) for p in pts if p.z < zmin + 0.5})
    com = rot.multVec(com)
    if len(foot) < 3:
        return -1.0, ('Stood with %s up it rests on a point or an edge, so it would fall over. Whatever it stands on '
                      '(the frame edge and the stand foot or ribs) must all reach the same lowest level along that '
                      'axis, spread out in two directions, like the tested photo frame example.' % up)

    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
    lower, upper = [], []
    for p in foot:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
            lower.pop()
        lower.append(p)
    for p in reversed(foot):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
            upper.pop()
        upper.append(p)
    hull = lower[:-1] + upper[:-1]
    if len(hull) < 3:
        return -1.0, ('Stood with %s up it rests on a single line, so it would fall over: the stand does not reach '
                      'the table. Make the stand foot reach the same lowest level as the bottom edge, well behind it.' % up)
    margin = float('inf')
    for i in range(len(hull)):
        a, b = hull[i], hull[(i + 1) % len(hull)]
        L = math.hypot(b[0] - a[0], b[1] - a[1]) or 1.0
        margin = min(margin, cross(a, b, (com.x, com.y)) / L)
    if margin < 2.0:
        return margin, ('Stood with %s up it would tip over: its centre of mass is %.1f mm %s the edge of what '
                        'it stands on. Give it a wider or deeper base, or a stand that reaches the table.'
                        % (up, abs(margin), 'outside' if margin < 0 else 'inside'))
    return margin, ''


def _render_preview(shape, path):
    """Front, side and perspective views of the part, for the look check."""
    import numpy as np
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    from mpl_toolkits.mplot3d.art3d import Poly3DCollection
    import MeshPart
    bb0 = shape.BoundBox
    size = max(bb0.XLength, bb0.YLength, bb0.ZLength)
    m = MeshPart.meshFromShape(Shape=shape, LinearDeflection=max(size / 400.0, 0.1),
                               AngularDeflection=0.5, Relative=False)
    pts, facets = m.Topology
    P = np.array([[p.x, p.y, p.z] for p in pts])
    tri = P[np.array(facets)]
    # Split big triangles so matplotlib draws them in the right order, within a triangle budget.
    limit = size / 30.0
    for _ in range(4):
        e = np.max(np.stack([np.linalg.norm(tri[:, 0] - tri[:, 1], axis=1),
                             np.linalg.norm(tri[:, 1] - tri[:, 2], axis=1),
                             np.linalg.norm(tri[:, 2] - tri[:, 0], axis=1)]), axis=0)
        big = e > limit
        if not big.any() or len(tri) + 3 * big.sum() > 60000:
            break
        a_, b_, c_ = tri[big, 0], tri[big, 1], tri[big, 2]
        ab, bc, ca = (a_ + b_) / 2, (b_ + c_) / 2, (c_ + a_) / 2
        tri = np.concatenate([tri[~big], np.stack([a_, ab, ca], 1), np.stack([ab, b_, bc], 1),
                              np.stack([ca, bc, c_], 1), np.stack([ab, bc, ca], 1)])
    P = tri.reshape(-1, 3)
    n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    ln = np.linalg.norm(n, axis=1, keepdims=True)
    n = n / np.where(ln == 0, 1, ln)
    light = np.array([-0.4, -0.7, 0.6])
    light = light / np.linalg.norm(light)
    shade = 0.3 + 0.7 * np.clip(n @ light, 0, 1)
    colours = np.stack([shade * 0.55, shade * 0.68, shade * 0.9, np.ones_like(shade)], 1)
    lo, hi = P.min(0), P.max(0)
    c, r = (lo + hi) / 2, (hi - lo).max() / 2
    fig = plt.figure(figsize=(12, 3.6), dpi=100)
    views = [('View 1', 22, -60), ('View 2', 22, 30), ('View 3', 22, 120), ('View 4', 22, 210)]
    for i, (title, el, az) in enumerate(views):
        ax = fig.add_subplot(1, 4, i + 1, projection='3d')
        ax.add_collection3d(Poly3DCollection(tri, facecolors=colours, edgecolors=colours, linewidths=0.2))
        ax.set_xlim(c[0] - r, c[0] + r); ax.set_ylim(c[1] - r, c[1] + r); ax.set_zlim(c[2] - r, c[2] + r)
        ax.set_box_aspect((1, 1, 1)); ax.view_init(elev=el, azim=az); ax.set_axis_off(); ax.set_title(title)
    fig.tight_layout()
    fig.savefig(path)
    plt.close(fig)


def _write_report(rep):
    tmp = os.path.join(OUT_DIR, 'report.json.tmp')
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(rep, f, indent=2)
    os.replace(tmp, os.path.join(OUT_DIR, 'report.json'))


def _run():
    rep = {'ok': False, 'problems': [], 'warnings': []}
    doc = None
    try:
        with open(os.path.join(OUT_DIR, 'params.json'), encoding='utf-8') as f:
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
        with open(path, encoding='utf-8') as f:
            src = f.read()
        _INFO.clear()
        shape, bad = _lib.build(src, P, path)
        if bad:
            rep['problems'].append('These objects failed to recompute: ' + ', '.join(bad))
        # The saved model is ONE parametric part that reruns the script when the Params sheet changes.
        part = doc.addObject('Part::FeaturePython', 'Part')
        part.Label = NAME
        _feat.SketchCADPart(part)
        part.Script = src
        part.Sheet = sheet
        part.ParamNames = list(P.keys())
        part.Shape = shape
        part.purgeTouched()
        if shape.ShapeType == 'Compound' and len(shape.Solids) == 1:
            shape = shape.Solids[0]      # a one-solid compound: use the solid (compounds have no centre of mass)
        if shape.isNull() or not shape.Solids:
            what = 'nothing' if shape.isNull() else '%s with %d faces, %d shells, 0 solids' % (
                shape.ShapeType, len(shape.Faces), len(shape.Shells))
            raise RuntimeError('The final object has no solid geometry (it is %s). Build solids: extrude a '
                               'Part.Face, use profile_solid(), or wrap a closed shell with Part.Solid(shell).' % what)
        pieces = bool(getattr(_lib, 'LAST', {}).get('pieces'))
        if pieces and len(shape.Solids) > 1:
            rep['pieces'] = len(shape.Solids)
            for i, x in enumerate(shape.Solids):
                for y in shape.Solids[i + 1:]:
                    try:
                        if x.common(y).Volume > 1.0:
                            rep['problems'].append('Two of the printed pieces overlap on the bed; lay them apart.')
                    except Exception:
                        pass
        elif len(shape.Solids) > 1:
            solids = sorted(shape.Solids, key=lambda x: x.Volume, reverse=True)
            if sum(x.Volume for x in solids[1:]) < 0.01 * solids[0].Volume:
                rep['warnings'].append('Dropped %d tiny loose fragment(s).' % (len(solids) - 1))
                shape = solids[0]
            else:
                where = '; '.join('piece %d: x %.1f..%.1f, y %.1f..%.1f, z %.1f..%.1f' % (
                    i + 1, x.BoundBox.XMin, x.BoundBox.XMax, x.BoundBox.YMin, x.BoundBox.YMax,
                    x.BoundBox.ZMin, x.BoundBox.ZMax) for i, x in enumerate(solids[:6]))
                rep['problems'].append('The final shape is %d separate solids; it must be one. Pieces must overlap '
                                       'by 0.5 mm or more; join them with union(). %s' % (len(shape.Solids), where))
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
        use_file = os.path.join(OUT_DIR, 'use.json')
        if os.path.exists(use_file):
            up = json.load(open(use_file, encoding='utf-8')).get('up')
            if getattr(_lib, 'LAST', {}).get('up'):
                up = list(_lib.LAST['up'])
            if up:
                sol = shape.Solids
                pts_mesh = mesh
                if pieces and len(sol) > 1:      # the piece that stands is the biggest one (the frame)
                    sol = [max(sol, key=lambda x: x.Volume)]
                    pts_mesh = MeshPart.meshFromShape(Shape=sol[0], LinearDeflection=0.1,
                                                      AngularDeflection=0.0873, Relative=False)
                    pts_mesh.translate(0, 0, -bb.ZMin)
                vol = sum(x.Volume for x in sol) or 1.0
                com = sum((x.CenterOfMass * (x.Volume / vol) for x in sol), App.Vector()) + App.Vector(0, 0, -bb.ZMin)
                margin, msg = _stands_up(com, [(q.x, q.y, q.z) for q in pts_mesh.Points], up)
                rep['stands_margin_mm'] = round(margin, 1)
                if msg:
                    rep['problems'].append(msg)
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
        try:
            preview = os.path.join(OUT_DIR, 'preview.png')
            _render_preview(shape, preview)
            rep['preview'] = preview
        except Exception as e:
            rep['warnings'].append('No preview: %s' % e)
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
    @Published var planImage: NSImage?
    @Published var planSummary = ""
    private var approval: CheckedContinuation<Bool, Never>?

    /// The answer to "Check the planned cross-section".
    func answerPlan(_ ok: Bool) {
        approval?.resume(returning: ok)
        approval = nil
    }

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

    func stop() {
        task?.cancel()
        answerPlan(false)
    }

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
            let fallback = name.isEmpty ? "Part" : name
            var plan: Plan! = nil
            var planNote = ""
            for planTry in 1...max(1, settings.maxPlans) {
                status = "Planning…"
                say("Planning with \(settings.designModel)" + (planTry > 1 ? " (plan \(planTry))" : ""))
                let planText: String
                do {
                    planText = try await ollama.chat(model: settings.designModel, system: Prompts.designer(settings),
                                                     user: userPrompt + planNote, json: true, think: settings.designThink,
                                                     timeout: 600)
                } catch is CancellationError { throw CancellationError() }
                catch { say("Planning failed (\(error.localizedDescription))."); continue }
                try Task.checkCancellation()
                guard let candidate = try? Plan.parse(planText, fallbackName: fallback) else {
                    say("That plan couldn't be read."); continue
                }
                let issues = candidate.profileProblems
                if !issues.isEmpty {
                    say("Plan \(planTry)'s cross-section is broken: " + issues.joined(separator: " "))
                    planNote = "\n\nA previous plan's profile was rejected: " + issues.joined(separator: " ")
                    continue
                }
                if settings.approvePlans, !candidate.profile.isEmpty {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sketchcad-plan.png")
                    drawProfile(candidate.profile, to: tmp)
                    planImage = NSImage(contentsOf: tmp)
                    planSummary = "\(candidate.name): \(candidate.summary)"
                    status = "Check the planned cross-section"
                    say("Waiting for you to check the plan's cross-section.")
                    let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in approval = c }
                    planImage = nil
                    try Task.checkCancellation()
                    if !ok {
                        planNote = "\n\nThe user rejected a previous plan's cross-section as the wrong shape; make a different, better one."
                        continue
                    }
                }
                plan = candidate
                break
            }
            guard plan != nil else { throw AppError("No usable plan after \(settings.maxPlans) tries.") }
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
            if !plan.profile.isEmpty {
                drawProfile(plan.profile, to: dir.appendingPathComponent("plan profile.png"))
                say("The plan's cross-section is drawn in plan profile.png.")
            }
            if !sketchReading.isEmpty {
                try sketchReading.write(to: dir.appendingPathComponent("sketch reading.txt"), atomically: true, encoding: .utf8)
            }

            // 2–4. Script, run, check, repeat
            var code = ""
            var feedback = ""
            var best: (dir: URL, report: [String: Any])?
            var triedOverhangs = false
            var lastError = ""
            var bestLooksRight = false
            var reviewsUsed = 0
            let keys = plan.parameters.map(\.name).joined(separator: ", ")

            for attempt in 1...max(1, settings.maxAttempts) {
                try Task.checkCancellation()
                status = "Writing the FreeCAD script (attempt \(attempt))…"
                say("Attempt \(attempt): writing the script with \(settings.codeModel)")
                var prompt = "Build plan:\n\(plan.json)\n\nP has exactly these keys: \(keys)\n"
                if !code.isEmpty {
                    prompt += "\nYour previous script:\n\(code)\n\nWhat needs fixing:\n\(feedback)\n\nReply with the complete corrected script."
                }
                let reply: String
                do {
                    reply = try await ollama.chat(model: settings.codeModel, system: Prompts.coder, user: prompt,
                                                  think: settings.codeThink, maxTokens: settings.codeMaxTokens,
                                                  timeout: settings.codeTimeoutSeconds)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // An empty reply usually means the model spent all its tokens thinking: ask again without thinking.
                    if settings.codeThink != false, let quick = try? await ollama.chat(
                        model: settings.codeModel, system: Prompts.coder, user: prompt, think: false,
                        maxTokens: settings.codeMaxTokens, timeout: settings.codeTimeoutSeconds) {
                        say("It ran out of room thinking, so it answered again without thinking.")
                        reply = quick
                    } else {
                        // A stuck or runaway reply costs this attempt, not the whole run.
                        say("No usable script this time (\(error.localizedDescription)); trying again.")
                        continue
                    }
                }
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

                // Look at it: does it resemble what was asked for?
                var looksRight = true
                var lookProblems: [String] = []
                if settings.visualReview, let preview = report["preview"] as? String,
                   let png = try? Data(contentsOf: URL(fileURLWithPath: preview)) {
                    status = "Checking it looks right…"
                    say("Checking the look with \(settings.visionModel)")
                    var review = "What was asked for:\n\(text.isEmpty ? "(see the sketch)" : text)\n\n"
                    review += "The plan: \(plan.summary)\n\nThe first image shows the model from four directions, all round."
                    if images.count > 0 { review += " The second image is the sketch it was made from." }
                    if let verdict = try? await ollama.chat(model: settings.visionModel, system: Prompts.reviewer,
                                                            user: review, images: [png] + images, json: true,
                                                            think: settings.visionThink),
                       let start = verdict.firstIndex(of: "{"), let end = verdict.lastIndex(of: "}"),
                       let obj = (try? JSONSerialization.jsonObject(with: Data(verdict[start...end].utf8))) as? [String: Any] {
                        lookProblems = (obj["problems"] as? [String] ?? []).filter { !$0.isEmpty }
                        looksRight = (obj["matches"] as? Bool ?? true) || lookProblems.isEmpty
                        say(looksRight ? "It looks right." : "It doesn't look right yet: " + lookProblems.joined(separator: " "))
                    } else {
                        say("Couldn't get a verdict on the look, so carrying on.")
                    }
                }

                let previousPct = best?.report["overhang_percent"] as? Double ?? .infinity
                if best == nil || (looksRight && !bestLooksRight) || (looksRight == bestLooksRight && pct <= previousPct) {
                    best = (attemptDir, report)
                    bestLooksRight = looksRight
                }

                if !looksRight, reviewsUsed < settings.maxLookFixes, attempt < settings.maxAttempts {
                    reviewsUsed += 1
                    feedback = "It builds, but the rendered views don't match what was asked for:\n"
                        + lookProblems.map { "- \($0)" }.joined(separator: "\n")
                        + "\nFix these, using the helpers (profile_solid, spiral_solid, union, vessel). Keep the plan's dimensions."
                    continue
                }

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
            for file in ["model.py", "report.json", "preview.png"] {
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
        if let up = plan.inUseUp {
            try "{\"up\": \"\(up)\"}\n".write(to: attemptDir.appendingPathComponent("use.json"), atomically: true, encoding: .utf8)
        }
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
        let launcher = "exec(compile(open(r'\(path)', encoding='utf-8').read(), r'\(path)', 'exec'), {'__name__': '__sketchcad__'})"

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
    @discardableResult
    private func showInFreeCAD(_ file: URL, settings: Settings, quiet: Bool = false) async -> Bool {
        guard let url = URL(string: settings.freecadBridgeURL) else { return false }
        do {
            let b = FreeCADBridge(url: url)
            try await b.connect()
            let code = """
                p = r'\(file.path)'
                d = next((x for x in App.listDocuments().values() if x.FileName == p), None) or App.openDocument(p)
                App.setActiveDocument(d.Name)
                try:
                    import FreeCADGui
                    FreeCADGui.ActiveDocument.ActiveView.viewIsometric()
                    FreeCADGui.SendMsgToActiveView('ViewFit')
                except Exception:
                    pass
                """
            _ = try await b.run(code: code, timeout: 20)
            if !quiet { say("Opened in FreeCAD.") }
            return true
        } catch {
            if !quiet { say("Saved, but couldn't open it in FreeCAD (is the MCP Bridge on?). Use Open in FreeCAD.") }
            return false
        }
    }

    /// The Open in FreeCAD button: into the FreeCAD that's already running when its bridge answers,
    /// so a second copy of FreeCAD isn't started (two copies fight over the bridge's port).
    func openInFreeCAD(_ file: URL) {
        Task {
            let settings = Settings.load(from: Paths.settings)
            if await showInFreeCAD(file, settings: settings, quiet: true) { return }
            NSWorkspace.shared.open(file)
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

/// Draws a round part's planned cross-section, mirrored about its axis, so the plan can be checked by eye.
func drawProfile(_ pts: [(Double, Double)], to url: URL) {
    let W = 900.0, H = 600.0, m = 50.0
    let maxR = max(pts.map { $0.0 }.max() ?? 1, 1)
    let minZ = min(pts.map { $0.1 }.min() ?? 0, 0)
    let maxZ = max(pts.map { $0.1 }.max() ?? 1, minZ + 1)
    let scale = min((W - 2 * m) / (2 * maxR), (H - 2 * m) / (maxZ - minZ))
    guard let ctx = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    func pt(_ r: Double, _ z: Double) -> CGPoint { CGPoint(x: W / 2 + r * scale, y: m + (z - minZ) * scale) }
    ctx.setStrokeColor(CGColor(gray: 0.6, alpha: 1))
    ctx.setLineDash(phase: 0, lengths: [6, 4])
    ctx.move(to: pt(0, minZ - 5)); ctx.addLine(to: pt(0, maxZ + 5)); ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    // The drawn half (right) is what gets spun 360 degrees; the left is only a faint mirror for reading the shape.
    for sign in [-1.0, 1.0] {
        let faint = sign < 0
        ctx.beginPath()
        for (i, p) in pts.enumerated() {
            let q = pt(sign * p.0, p.1)
            if i == 0 { ctx.move(to: q) } else { ctx.addLine(to: q) }
        }
        ctx.closePath()
        ctx.setFillColor(CGColor(red: 0.55, green: 0.68, blue: 0.9, alpha: faint ? 0.25 : 1))
        ctx.setStrokeColor(CGColor(red: 0.1, green: 0.2, blue: 0.4, alpha: faint ? 0.3 : 1))
        ctx.setLineWidth(faint ? 1 : 2)
        ctx.drawPath(using: .fillStroke)
    }
    guard let img = ctx.makeImage(),
          let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { return }
    try? png.write(to: url)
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
    return trimRepeats(block.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Models sometimes get stuck repeating their last few lines hundreds of times. Keep one copy.
func trimRepeats(_ s: String) -> String {
    var lines = s.components(separatedBy: "\n")
    // Without thinking, the model sometimes drifts into tags like "</result>" and starts the script again.
    // No line of Python starts with "<", so the script ends at the first such line.
    if let cut = lines.firstIndex(where: { l in
        let t = l.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("<"), t.count > 1 else { return false }
        let c = t[t.index(after: t.startIndex)]
        return c == "/" || c.isLetter || c == "|"
    }), cut > 0 {
        lines = Array(lines[..<cut])
    }
    // A reply cut off mid-repeat ends with half a line ("result ="): drop it if it starts an earlier line.
    if let last = lines.last?.trimmingCharacters(in: .whitespaces), !last.isEmpty, lines.count > 1,
       lines.dropLast().suffix(8).contains(where: { $0.trimmingCharacters(in: .whitespaces) != last
                                                    && $0.trimmingCharacters(in: .whitespaces).hasPrefix(last) }) {
        lines.removeLast()
    }
    for period in 1...4 {
        while lines.count >= period * 3 {
            let n = lines.count
            let tail = Array(lines[(n - period)...])
            let prev = Array(lines[(n - 2 * period)..<(n - period)])
            guard tail == prev, tail.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { break }
            lines.removeLast(period)
        }
    }
    return lines.joined(separator: "\n")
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
                if let img = p.planImage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(p.planSummary).font(.callout)
                        Text("The planned half cross-section (solid, right of the centre line) is spun 360 degrees around it. The faint left half is only a mirror, to show the whole shape.")
                            .font(.caption).foregroundStyle(.secondary)
                        Image(nsImage: img).resizable().scaledToFit().frame(maxHeight: 320)
                        HStack {
                            Button("Build this") { p.answerPlan(true) }.buttonStyle(.borderedProminent)
                            Button("Try another plan") { p.answerPlan(false) }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
                }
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
                    if let f = p.fcstd { Button("Open in FreeCAD") { p.openInFreeCAD(f) } }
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
