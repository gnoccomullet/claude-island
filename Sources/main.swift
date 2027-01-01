// Claude Island: una isla dinámica alrededor del notch del Mac que muestra
// el estado de las sesiones de Claude Code.
//
// El mismo ejecutable tiene dos modos:
//   ClaudeIsland hook   lee un evento de hook de Claude Code por stdin y
//                       actualiza el estado de esa sesión en disco; sale al instante.
//   ClaudeIsland        la app: lee esos estados y dibuja la isla.

import AppKit
import Compression
import CryptoKit
import ImageIO
import ServiceManagement
import SwiftUI

// MARK: - Rutas compartidas

enum Paths {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ClaudeIsland", isDirectory: true)
    static let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    static let usage = root.appendingPathComponent("usage.json")
}

/// Fecha y tamaño de un archivo. `attributesOfItem` lee además los atributos
/// extendidos, que aquí no hacen falta y se consultan varias veces por segundo.
func fileInfo(_ path: String) -> (modified: Date, size: Int64)? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    let t = st.st_mtimespec
    return (Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1e9), Int64(st.st_size))
}

// MARK: - Modo línea de estado
//
// Claude Code pasa a la línea de estado el uso de los límites del plan
// (`rate_limits`: ventana de 5 horas y semanal). Se guarda para la isla y se
// imprime una línea corta para la terminal.

func runStatusline() -> Never {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let event = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
    var line = "Claude"

    if let limits = event["rate_limits"] as? [String: Any] {
        var usage: [String: Any] = ["updatedAt": Date().timeIntervalSince1970]
        var parts: [String] = []
        for (key, label) in [("five_hour", "5 h"), ("seven_day", "semana")] {
            guard let window = limits[key] as? [String: Any],
                  let used = (window["used_percentage"] as? NSNumber)?.doubleValue
            else { continue }
            var entry: [String: Any] = ["usedPercentage": used, "measuredAt": Date().timeIntervalSince1970]
            if let reset = parseReset(window["resets_at"]) { entry["resetsAt"] = reset }
            usage[key] = entry
            parts.append("\(label) \(Int(used.rounded())) %")
        }
        if !parts.isEmpty {
            try? FileManager.default.createDirectory(at: Paths.root, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: usage) {
                try? data.write(to: Paths.usage, options: .atomic)
            }
            line = "Uso · " + parts.joined(separator: " · ")
        }
    }
    print(line)
    exit(0)
}

func parseReset(_ value: Any?) -> Double? {
    if let n = value as? NSNumber {
        let v = n.doubleValue
        return v > 1e12 ? v / 1000 : v
    }
    if let s = value as? String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d.timeIntervalSince1970 }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)?.timeIntervalSince1970
    }
    return nil
}

// MARK: - Modo hook

func runHook() -> Never {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard
        let event = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
        let sessionId = event["session_id"] as? String,
        let name = event["hook_event_name"] as? String,
        !sessionId.contains("/")
    else { exit(0) }

    let fm = FileManager.default
    try? fm.createDirectory(at: Paths.sessions, withIntermediateDirectories: true)
    let file = Paths.sessions.appendingPathComponent("\(sessionId).json")

    if name == "SessionEnd" {
        try? fm.removeItem(at: file)
        exit(0)
    }

    var state = (try? Data(contentsOf: file))
        .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    let now = Date().timeIntervalSince1970

    state["sessionId"] = sessionId
    state["updatedAt"] = now
    if let cwd = event["cwd"] as? String { state["cwd"] = cwd }
    if let path = event["transcript_path"] as? String { state["transcriptPath"] = path }

    switch name {
    case "SessionStart":
        if state["phase"] == nil { state["phase"] = "idle" }
        state["greetedAt"] = now

    case "UserPromptSubmit":
        state["phase"] = "working"
        state["turnStartedAt"] = now
        state["activity"] = "thinking"
        state["endedAt"] = nil
        state["summary"] = nil
        state["waitingMessage"] = nil
        // Los tokens de este turno se cuentan desde este punto del transcript.
        var offset: Int64 = 0
        if let path = state["transcriptPath"] as? String,
           let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber {
            offset = size.int64Value
        }
        state["turnOffset"] = offset

    case "PermissionRequest":
        state["phase"] = "waiting"
        let tool = event["tool_name"] as? String ?? ""
        state["waitingMessage"] = "Quiere usar \(friendlyTool(tool))"
        let requestId = UUID().uuidString
        state["permissionRequest"] = [
            "id": requestId,
            "tool": friendlyTool(tool),
            "detail": permissionDetail(event["tool_input"] as? [String: Any] ?? [:]),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: state) {
            try? data.write(to: file, options: .atomic)
        }
        awaitIslandDecision(requestId: requestId, file: file)

    case "Notification":
        let type = event["notification_type"] as? String ?? ""
        if type == "permission_prompt" || type == "elicitation_dialog" {
            state["phase"] = "waiting"
            if state["waitingMessage"] == nil, let message = event["message"] as? String {
                state["waitingMessage"] = message
            }
        }

    case "PreToolUse":
        state["activity"] = activity(forTool: event["tool_name"] as? String ?? "")

    case "StopFailure":
        state["phase"] = "stopped"
        state["endedAt"] = now
        state["errorAt"] = now
        state["waitingMessage"] = nil

    case "PostToolUse", "PostToolUseFailure":
        state["activity"] = "thinking"
        state["permissionRequest"] = nil
        if name == "PostToolUseFailure" { state["errorAt"] = now }
        if state["phase"] as? String == "waiting" {
            state["phase"] = "working"
            state["waitingMessage"] = nil
        }

    case "Stop":
        state["permissionRequest"] = nil
        state["phase"] = "done"
        state["endedAt"] = now
        state["waitingMessage"] = nil
        if let message = event["last_assistant_message"] as? String, !message.isEmpty {
            state["summary"] = String(message.prefix(2000)) // la isla enseña dos líneas
        }

    default:
        break
    }

    if let data = try? JSONSerialization.data(withJSONObject: state) {
        try? data.write(to: file, options: .atomic)
    }
    exit(0)
}

/// Lo que la isla enseña antes de aprobar: el comando, el archivo o la web.
func permissionDetail(_ input: [String: Any]) -> String {
    for key in ["command", "file_path", "notebook_path", "url", "pattern", "query", "path", "description", "prompt"] {
        if let v = input[key] as? String, !v.isEmpty { return String(v.prefix(400)) }
    }
    if let data = try? JSONSerialization.data(withJSONObject: input),
       let text = String(data: data, encoding: .utf8) { return String(text.prefix(400)) }
    return ""
}

/// Espera a que respondas desde la isla. Nunca decide sola: si la isla está
/// cerrada, si tienes Claude delante o si pasan 110 s, devuelve la pregunta
/// a Claude sin decidir nada.
func awaitIslandDecision(requestId: String, file: URL) -> Never {
    let responses = Paths.root.appendingPathComponent("responses", isDirectory: true)
    let answer = responses.appendingPathComponent("\(requestId).json")
    let enabled = UserDefaults.standard.object(forKey: "approveFromIsland") as? Bool ?? true
    var decision: String?
    let deadline = Date().addingTimeInterval(110)

    func islandRunning() -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: "local.claude-island")
            .contains { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    }
    func claudeInFront() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ChatWatcher.bundleId
    }

    if enabled {
        while Date() < deadline, islandRunning(), !claudeInFront() {
            if let data = try? Data(contentsOf: answer),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let behavior = obj["behavior"] as? String, behavior == "allow" || behavior == "deny" {
                decision = behavior
                break
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
    try? FileManager.default.removeItem(at: answer)

    // Quita la pregunta de la isla (vuelve a leer: otros hooks pueden haber escrito).
    var state = (try? Data(contentsOf: file))
        .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    if (state["permissionRequest"] as? [String: Any])?["id"] as? String == requestId {
        state["permissionRequest"] = nil
        if decision != nil {
            state["phase"] = "working"
            state["waitingMessage"] = nil
        }
        if let data = try? JSONSerialization.data(withJSONObject: state) {
            try? data.write(to: file, options: .atomic)
        }
    }

    if let decision {
        var body: [String: Any] = ["behavior": decision]
        if decision == "deny" { body["message"] = "Denegado desde Claude Island" }
        let out: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": body]]
        if let data = try? JSONSerialization.data(withJSONObject: out) {
            FileHandle.standardOutput.write(data)
        }
    }
    exit(0)
}

/// Qué hace Claude según la herramienta: leer, escribir o pensar.
func activity(forTool tool: String) -> String {
    let commands: Set = ["Bash", "BashOutput", "KillShell", "PowerShell"]
    if commands.contains(tool) { return "commanding" }
    let reading: Set = ["Read", "Grep", "Glob", "LS", "WebFetch", "WebSearch", "NotebookRead"]
    let writing: Set = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    if reading.contains(tool) || tool.contains("read") || tool.contains("search") || tool.contains("fetch") { return "reading" }
    if writing.contains(tool) || tool.contains("write") || tool.contains("edit") || tool.contains("create") { return "writing" }
    return "thinking"
}

func friendlyTool(_ tool: String) -> String {
    if tool.hasPrefix("mcp__") {
        return tool.split(separator: "__").last.map(String.init) ?? tool
    }
    return tool
}

// MARK: - Modelo

/// Lo hecho hoy: tareas terminadas, tokens y tiempo de trabajo.
struct DayStats: Equatable {
    var day = ""
    var tasks = 0
    var tokens = 0
    var seconds: Double = 0

    static func key(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func load() -> DayStats {
        let day = key(Date())
        let d = UserDefaults.standard.dictionary(forKey: "stats-\(day)") ?? [:]
        return DayStats(day: day, tasks: d["tasks"] as? Int ?? 0, tokens: d["tokens"] as? Int ?? 0, seconds: d["seconds"] as? Double ?? 0)
    }

    static func add(tasks: Int, tokens: Int, seconds: Double) -> DayStats {
        var s = load()
        s.tasks += tasks
        s.tokens += tokens
        s.seconds += seconds
        UserDefaults.standard.set(["tasks": s.tasks, "tokens": s.tokens, "seconds": s.seconds], forKey: "stats-\(s.day)")
        return s
    }
}

struct PermissionAsk: Equatable {
    var id: String
    var tool: String
    var detail: String
}

enum Phase: String {
    case idle, working, waiting, done, stopped
}

struct Session: Identifiable, Equatable {
    let id: String
    var name: String
    var phase: Phase
    var turnStartedAt: Date?
    var endedAt: Date?
    var summary: String?
    var waitingMessage: String?
    var inputTokens = 0
    var outputTokens = 0
    /// Un chat de Claude Desktop: sin hooks ni tokens, visto en su ventana.
    var isChat = false
    /// El navegador donde está el chat, si no es la app de Claude.
    var browser: String?
    /// Lo que hace ahora: "reading", "writing" o "thinking".
    var activity: String?
    /// Una petición de permiso que puedes responder desde la isla.
    var permission: PermissionAsk?
    /// Contexto usado y tamaño de la ventana, si se conocen.
    var contextTokens: Int?
    var contextWindow: Int?

    var contextPercent: Int? {
        guard let used = contextTokens, let window = contextWindow, window > 0 else { return nil }
        return min(100, Int((Double(used) / Double(window) * 100).rounded()))
    }

    var greetedAt: Date?
    var errorAt: Date?

    /// Qué hace la mascota por esta sesión en este momento.
    /// La tarea acabó por un error (StopFailure), no por una herramienta que
    /// falló a mitad y de la que Claude se recupera solo.
    var endedWithError: Bool {
        guard isFinished, let e = errorAt, let end = endedAt else { return false }
        return abs(end.timeIntervalSince(e)) < 1
    }

    /// Qué hace la mascota por esta sesión. El tick y el error de una tarea
    /// terminada se quedan hasta que la revisas (`isReviewed`).
    func mascot(now: Date, isReviewed: Bool = false) -> MascotState {
        if isFinished {
            if isReviewed { return .idle }
            return endedWithError ? .error : (phase == .done ? .done : .idle)
        }
        if let e = errorAt, now.timeIntervalSince(e) < 4 { return .error }
        switch phase {
        case .working:
            if isChat { return .writing }
            switch activity {
            case "reading": return .reading
            case "writing": return .writing
            case "commanding": return .commanding
            default: return .thinking
            }
        case .waiting: return .asking
        case .idle:
            if let g = greetedAt, now.timeIntervalSince(g) < 5 { return .waving }
            return .idle
        default: return .idle
        }
    }

    var turnKey: String { "\(id)#\(turnStartedAt?.timeIntervalSince1970 ?? 0)" }

    func elapsed(now: Date) -> TimeInterval {
        guard let start = turnStartedAt else { return 0 }
        let end = (phase == .done || phase == .stopped) ? (endedAt ?? now) : now
        return max(0, end.timeIntervalSince(start))
    }

    var isFinished: Bool { phase == .done || phase == .stopped }
}

/// Lee el transcript de una sesión de forma incremental desde el inicio del
/// turno y suma los tokens de cada respuesta (sin contar dos veces un mismo
/// mensaje, que el transcript repite por bloque).
final class TranscriptTracker {
    let path: String
    let turnKey: String
    private var offset: Int64
    private var pending = Data()
    private var usage: [String: (input: Int, output: Int)] = [:]
    private(set) var lastText: String?
    /// Tokens de contexto de la última respuesta (lo que el modelo tenía delante).
    private(set) var lastContext: Int?
    private(set) var isInterrupted = false
    private(set) var lastModified: Date?

    private static let assistantMarker = Data("\"assistant\"".utf8)
    private static let interruptMarker = Data("[Request interrupted by user".utf8)

    init(path: String, turnKey: String, offset: Int64) {
        self.path = path
        self.turnKey = turnKey
        self.offset = offset
    }

    var inputTokens: Int { usage.values.reduce(0) { $0 + $1.input } }
    var outputTokens: Int { usage.values.reduce(0) { $0 + $1.output } }

    func poll() {
        guard let info = fileInfo(path) else { return }
        lastModified = info.modified
        let end = info.size
        if end < offset { offset = 0; pending = Data() }
        guard end > offset, let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(offset))
        // A trozos: un transcript puede pesar decenas de MB.
        var more = true
        while more, offset < end {
            autoreleasepool {
                let chunk = handle.readData(ofLength: min(Int(end - offset), 1 << 20))
                more = !chunk.isEmpty
                offset += Int64(chunk.count)
                pending.append(chunk)
                guard let lastNewline = pending.lastIndex(of: 0x0A) else { return }
                for line in pending[pending.startIndex..<lastNewline].split(separator: 0x0A) { parse(Data(line)) }
                pending = Data(pending[(lastNewline + 1)...])
            }
        }
    }

    private func parse(_ line: Data) {
        let isAssistant = line.range(of: Self.assistantMarker) != nil
        let isInterrupt = line.range(of: Self.interruptMarker) != nil
        guard isAssistant || isInterrupt,
              let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              obj["isSidechain"] as? Bool != true
        else { return }

        let type = obj["type"] as? String
        if type == "user", isInterrupt {
            isInterrupted = true
            return
        }
        guard type == "assistant", let message = obj["message"] as? [String: Any] else { return }
        isInterrupted = false

        if let id = message["id"] as? String, let u = message["usage"] as? [String: Any] {
            let int = { (key: String) in (u[key] as? NSNumber)?.intValue ?? 0 }
            usage[id] = (
                int("input_tokens") + int("cache_creation_input_tokens") + int("cache_read_input_tokens"),
                int("output_tokens")
            )
            lastContext = int("input_tokens") + int("cache_creation_input_tokens") + int("cache_read_input_tokens") + int("output_tokens")
        }
        if let blocks = message["content"] as? [[String: Any]] {
            let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { lastText = text }
        }
    }
}

/// Vigila los chats de Claude Desktop, que no lanzan hooks: lee la ventana de
/// la app con la API de Accesibilidad. Mientras Claude responde, la vista del
/// chat muestra un botón para detener la respuesta.
final class ChatWatcher {
    struct Snapshot: Equatable {
        var isTrusted = false
        var isRunning = false
        /// Chats que están respondiendo, por ruta (`/chat/<id>`) y su título.
        var active: [String: String] = [:]
        /// Chats que se ven (abiertos o en la barra lateral) y no responden. Los
        /// que no están ni aquí ni en `active` no se ven: no se sabe nada de ellos.
        var idle: Set<String> = []
        /// Navegadores abiertos.
        var browsers: Set<String> = []
        /// Para un chat abierto en un navegador, cuál (para volver a él).
        var sources: [String: String] = [:]
        /// El uso leído en la página de uso de Ajustes, si está abierta.
        var usage: Usage?
        /// El contexto de la sesión de Code que se ve: «Contexto 306.5 k / 400 k (77%)».
        var context: SeenContext?
    }

    struct SeenContext: Equatable {
        var localId: String
        var used: Int
        var window: Int
    }

    /// «Contexto 306.5 k / 400 k (77%)» → (306 500, 400 000).
    static func parseContextLabel(_ label: String) -> (used: Int, window: Int)? {
        guard let r = label.range(of: #"([\d.,]+)\s*([kKmM])?\s*/\s*([\d.,]+)\s*([kKmM])?"#, options: .regularExpression) else { return nil }
        let parts = label[r].components(separatedBy: "/")
        func num(_ s: String) -> Int? {
            let t = s.trimmingCharacters(in: .whitespaces).lowercased()
            let mult: Double = t.hasSuffix("m") ? 1_000_000 : t.hasSuffix("k") ? 1000 : 1
            let digits = t.filter { $0.isNumber || $0 == "." || $0 == "," }.replacingOccurrences(of: ",", with: ".")
            return Double(digits).map { Int($0 * mult) }
        }
        guard parts.count == 2, let u = num(parts[0]), let w = num(parts[1]), w > 0 else { return nil }
        return (u, w)
    }

    private let queue = DispatchQueue(label: "chat-watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var enabledPIDs: Set<pid_t> = []
    var onUpdate: ((Snapshot) -> Void)?

    static let bundleId = "com.anthropic.claudefordesktop"

    func start() {
        // Pide el permiso de Accesibilidad una sola vez; sin él no se ven los chats.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        // Un hilo propio con pila grande: las ventanas web son árboles muy hondos.
        let thread = Thread { [weak self] in
            Thread.sleep(forTimeInterval: 1)
            while let self {
                // Un hilo propio no libera solo los objetos temporales: sin
                // esto, cada pasada dejaba memoria ocupada para siempre.
                autoreleasepool { self.scan() }
                let busy = DispatchQueue.main.sync { self.isBusy() }
                Thread.sleep(forTimeInterval: busy ? 1.5 : 5)
            }
        }
        thread.stackSize = 64 << 20
        thread.qualityOfService = .utility
        thread.name = "chat-watcher"
        thread.start()
    }

    /// Hasta dónde se baja en el árbol de una ventana (evita bucles y cierres).
    static let maxDepth = 150

    /// Cada 1,5 s si hay algo en marcha; cada 5 s si no, para gastar menos.
    var isBusy: () -> Bool = { true }

    /// Navegadores donde también se miran los chats de claude.ai.
    static let browsers = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
        "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser", "org.mozilla.firefox",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
    ]

    private func scan() {
        var snap = Snapshot(isTrusted: AXIsProcessTrusted())
        let claude = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleId).first
        snap.isRunning = claude != nil
        guard snap.isTrusted else {
            report(snap)
            return
        }
        let open = Self.browsers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        snap.browsers = Set(open.compactMap(\.bundleIdentifier))
        let pids = Set((open + (claude.map { [$0] } ?? [])).map(\.processIdentifier))
        known = known.filter { pids.contains($0.key) } // apps que ya se cerraron
        if let claude { scanApp(claude, isClaude: true, into: &snap) }
        for app in open { scanApp(app, isClaude: false, into: &snap) }
        // Si en un sitio se ve respondiendo, es que responde.
        snap.idle.subtract(snap.active.keys)
        report(snap)
    }

    /// Un chat en la barra lateral de Claude. Su enlace dice el título y, detrás,
    /// el estado: «Título del chat En ejecución Incluye un artefacto».
    private struct ChatRow {
        let link: AXUIElement
        let path: String
        let name: String
    }

    private static let runningWords = ["en ejecución", "running"]

    /// ¿Dice la fila que ese chat está respondiendo? El título se quita antes:
    /// podría contener esas mismas palabras.
    static func isRunningRow(label: String, name: String) -> Bool {
        let state = (label.hasPrefix(name) ? String(label.dropFirst(name.count)) : label).lowercased()
        return runningWords.contains { state.contains($0) }
    }

    /// Una página web abierta en una ventana y lo último que se leyó de ella.
    private struct Page {
        let area: AXUIElement
        var url: URL?
        /// «Contexto 306.5 k / 400 k (77%)»
        var contextLabel: String?
        /// «Uso: 88% del límite de 5 horas y Se restablece a las 8:20 p.m.»
        var usageLabel: String?
        var chatRows: [ChatRow] = []
    }

    /// Lo que se recuerda de cada app entre pasadas.
    private struct Known {
        var windows: [AXUIElement] = []
        var pages: [Page] = []
        var urls: Set<String> = []
        var readAt = Date.distantPast
        var urlsChangedAt = Date.distantPast
    }
    private var known: [pid_t: Known] = [:]

    /// Recorrer una página entera es caro (también para Claude, que responde a
    /// cada consulta), y el contexto y el uso cambian despacio.
    private static let readInterval: TimeInterval = 8
    /// Tras cambiar de página se lee en todas las pasadas durante un momento:
    /// la dirección cambia antes que el contenido.
    private static let settleTime: TimeInterval = 6
    /// Un chat recién abierto tarda un poco en enseñar su botón de detener.
    private static let loadTime: TimeInterval = 3

    private func scanApp(_ app: NSRunningApplication, isClaude: Bool, into snap: inout Snapshot) {
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        if !enabledPIDs.contains(pid) {
            // Electron y Chrome solo construyen su árbol accesible si se lo piden.
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            enabledPIDs.insert(pid)
        }

        var state = known[pid] ?? Known()
        let now = Date()
        let windows = windows(of: root)
        var mustRead = now.timeIntervalSince(state.readAt) >= Self.readInterval
            || now.timeIntervalSince(state.urlsChangedAt) < Self.settleTime

        if isClaude {
            // Las mismas ventanas y las mismas direcciones: valen las páginas de antes.
            if !mustRead {
                mustRead = windows.count != state.windows.count
                    || !zip(windows, state.windows).allSatisfy { CFEqual($0, $1) }
                    || state.pages.contains { page in
                        guard let url = pageURL(page.area) else { return true }
                        return url != page.url
                    }
            }
            if mustRead {
                state.pages = []
                for window in windows {
                    var budget = 20000
                    collectPages(window, into: &state.pages, inside: [], nested: true, budget: &budget)
                }
            }
        } else {
            // En un navegador hay que buscar siempre la pestaña que se ve, pero
            // sin entrar en las páginas: solo interesan las de claude.ai.
            let before = state.pages
            state.pages = []
            for window in windows {
                var budget = 4000
                collectPages(window, into: &state.pages, inside: [], nested: false, budget: &budget)
            }
            state.pages.removeAll { page in
                guard let host = page.url?.host else { return true }
                return !(host == "claude.ai" || host.hasSuffix(".claude.ai"))
            }
            if !mustRead { mustRead = Set(state.pages.compactMap { $0.url?.absoluteString }) != state.urls }
            for i in state.pages.indices {
                if mustRead {
                    var budget = 20000
                    var inner: [Page] = [state.pages[i]]
                    for child in children(state.pages[i].area) { collectPages(child, into: &inner, inside: [0], nested: true, budget: &budget) }
                    state.pages[i] = inner[0]
                } else if let same = before.first(where: { $0.url == state.pages[i].url }) {
                    state.pages[i].usageLabel = same.usageLabel
                    state.pages[i].chatRows = same.chatRows
                }
            }
        }

        state.windows = windows
        if mustRead { state.readAt = now }
        let urls = Set(state.pages.compactMap { $0.url?.absoluteString })
        if urls != state.urls {
            state.urls = urls
            state.urlsChangedAt = now
        }
        known[pid] = state

        for page in state.pages {
            guard let url = page.url else { continue }
            let path = url.path

            // El contexto de la sesión de Code que se ve. Va siempre con la
            // dirección de su página, así que nunca pasa de una sesión a otra.
            if isClaude, path.hasPrefix("/epitaxy/"), let label = page.contextLabel,
               let parsed = Self.parseContextLabel(label) {
                snap.context = SeenContext(localId: String(path.dropFirst("/epitaxy/".count)), used: parsed.used, window: parsed.window)
            }

            // El uso solo cuando se acaba de leer: lleva la hora de la medición.
            if mustRead, let label = page.usageLabel, let usage = Self.parseUsageLabel(label) {
                snap.usage = usage
            }

            // La página de uso de Ajustes: se lee el porcentaje de cada límite.
            if path.contains("usage") {
                if mustRead {
                    var texts: [String] = []
                    var inner = 6000
                    collectTexts(page.area, into: &texts, budget: &inner)
                    if let usage = Self.parseUsage(texts) { snap.usage = usage }
                }
                continue
            }

            // La barra lateral dice cuáles de los otros chats siguen respondiendo.
            for row in page.chatRows {
                guard let label = attr(row.link, kAXTitleAttribute) as? String ?? attr(row.link, kAXDescriptionAttribute) as? String else { continue }
                if Self.isRunningRow(label: label, name: row.name) {
                    guard snap.active[row.path] == nil else { continue }
                    snap.active[row.path] = row.name
                    if !isClaude { snap.sources[row.path] = app.bundleIdentifier }
                } else {
                    snap.idle.insert(row.path)
                }
            }

            // Si el chat está respondiendo se mira en todas las pasadas.
            guard path.hasPrefix("/chat/") || path.hasPrefix("/new") || path.hasPrefix("/project/") else { continue }
            var inner = 30000
            if hasStopButton(page.area, budget: &inner) {
                let title = (attr(page.area, kAXTitleAttribute) as? String)
                    .map { $0.replacingOccurrences(of: " - Claude", with: "") }
                    .flatMap { $0.isEmpty || $0 == "Claude" ? nil : $0 } ?? "Chat"
                snap.active[url.path] = title
                if !isClaude { snap.sources[url.path] = app.bundleIdentifier }
            } else if now.timeIntervalSince(state.urlsChangedAt) >= Self.loadTime {
                snap.idle.insert(url.path)
            }
        }
    }

    private func pageURL(_ area: AXUIElement) -> URL? {
        let value = attr(area, "AXURL")
        return value as? URL ?? (value as? String).flatMap(URL.init(string:))
    }

    /// Un solo recorrido que junta las páginas de una ventana y, de cada una,
    /// los botones de contexto y de uso. `inside` son las páginas que
    /// contienen a este elemento. Sin `nested` no se entra en las páginas.
    private func collectPages(_ e: AXUIElement, into pages: inout [Page], inside: [Int], nested: Bool, budget: inout Int, depth: Int = 0) {
        budget -= 1
        guard budget > 0, depth < Self.maxDepth else { return }
        let (role, kids) = roleAndChildren(e)
        var inside = inside
        switch role {
        case "AXStaticText", "AXImage":
            return
        case "AXButton", "AXPopUpButton":
            guard !inside.isEmpty else { break }
            let label = (attr(e, kAXTitleAttribute) as? String) ?? (attr(e, kAXDescriptionAttribute) as? String) ?? ""
            // El cuadro de escribir está al final de la página: vale el último.
            if Self.isContextLabel(label) { for i in inside { pages[i].contextLabel = label } }
            if Self.isUsageLabel(label) { for i in inside { pages[i].usageLabel = label } }
            return
        case "AXLink":
            guard let page = inside.first, let url = pageURL(e), url.path.hasPrefix("/chat/"),
                  !pages[page].chatRows.contains(where: { CFEqual($0.link, e) }),
                  // Solo las filas de la barra, no un enlace dentro de un mensaje.
                  let parent = attr(e, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID(),
                  (attr(parent as! AXUIElement, "AXDOMClassList") as? [String])?.contains("sb-row") == true,
                  let name = kids.lazy.compactMap({ self.attr($0, kAXValueAttribute) as? String }).first(where: { !$0.isEmpty })
            else { break }
            pages[page].chatRows.append(ChatRow(link: e, path: url.path, name: name))
            return
        case "AXWebArea":
            // La misma página puede colgar de varios sitios del árbol.
            guard !pages.contains(where: { CFEqual($0.area, e) }) else { return }
            pages.append(Page(area: e, url: pageURL(e)))
            if !nested { return }
            inside.append(pages.count - 1)
        default:
            break
        }
        for c in kids { collectPages(c, into: &pages, inside: inside, nested: nested, budget: &budget, depth: depth + 1) }
        // Safari guarda la página en «AXContents» de un grupo opaco, no en sus hijos.
        if role == "AXOpaqueProviderGroup" || role == "AXScrollArea" {
            for c in children(e, attribute: "AXContents") where !kids.contains(where: { CFEqual($0, c) }) {
                collectPages(c, into: &pages, inside: inside, nested: nested, budget: &budget, depth: depth + 1)
            }
        }
    }

    private static func isContextLabel(_ label: String) -> Bool {
        let lower = label.lowercased()
        return lower.hasPrefix("contexto") || lower.hasPrefix("context")
    }

    private static func isUsageLabel(_ label: String) -> Bool {
        guard label.contains("%") else { return false }
        let lower = label.lowercased()
        return lower.hasPrefix("uso") || lower.hasPrefix("usage") || lower.contains("5 horas") || lower.contains("5-hour")
    }

    /// El tipo de un elemento y sus hijos en una sola consulta a la otra app.
    private func roleAndChildren(_ e: AXUIElement) -> (role: String?, children: [AXUIElement]) {
        var values: CFArray?
        let names = [kAXRoleAttribute, kAXChildrenAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 2
        else { return (nil, []) }
        // Lo que no existe llega como un código de error, no como texto o lista.
        return (list[0] as? String, (list[1] as? [AXUIElement]) ?? [])
    }

    private func report(_ snap: Snapshot) {
        DispatchQueue.main.async { [weak self] in self?.onUpdate?(snap) }
    }

    private func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
    }

    /// Las ventanas de una app. «AXWindows» a veces llega vacía (ventana en otro
    /// escritorio o en pantalla completa), así que se juntan tres vías.
    private func windows(of root: AXUIElement) -> [AXUIElement] {
        var all = children(root, attribute: kAXWindowsAttribute)
        all += children(root).filter { attr($0, kAXRoleAttribute) as? String == "AXWindow" }
        for key in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = attr(root, key), CFGetTypeID(w) == AXUIElementGetTypeID() { all.append(w as! AXUIElement) }
        }
        var unique: [AXUIElement] = []
        for w in all where !unique.contains(where: { CFEqual($0, w) }) { unique.append(w) }
        return unique
    }

    private func children(_ e: AXUIElement, attribute: String = kAXChildrenAttribute) -> [AXUIElement] {
        (attr(e, attribute) as? [AXUIElement]) ?? []
    }

    /// Diagnóstico: las páginas que se ven en cada navegador abierto.
    func debugBrowsers() -> String {
        var out = "trusted: \(AXIsProcessTrusted())\n"
        for id in Self.browsers {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                let root = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                func trace(_ e: AXUIElement, _ d: Int) {
                    guard d < 9 else { return }
                    let r = attr(e, kAXRoleAttribute) as? String ?? "?"
                    let c = attr(e, "AXContents") as? [AXUIElement]
                    out += String(repeating: " ", count: d) + r + " kids=\(children(e).count) contents=\(c?.count ?? -1)\n"
                    for k in children(e) + (c ?? []) { trace(k, d + 1) }
                }
                if let w = windows(of: root).first { trace(w, 0) }
                for w in windows(of: root) {
                    var budget = 4000
                    var pages: [Page] = []
                    collectPages(w, into: &pages, inside: [], nested: false, budget: &budget)
                    for page in pages {
                        out += "\(id) \(String(describing: page.url)) gastado=\(4000 - budget)\n"
                    }
                }
            }
        }
        return out
    }

    private static let stopWords = ["stop", "detener", "parar"]

    private func hasStopButton(_ e: AXUIElement, budget: inout Int, depth: Int = 0) -> Bool {
        budget -= 1
        guard budget > 0, depth < Self.maxDepth else { return false }
        let (role, kids) = roleAndChildren(e)
        if role == "AXButton" {
            let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute]
                .compactMap { attr(e, $0) as? String }
                .joined(separator: " ")
                .lowercased()
            return Self.stopWords.contains(where: { label.contains($0) })
        }
        // Las imágenes y el texto no tienen botones dentro.
        if role == "AXStaticText" || role == "AXImage" { return false }
        // El cuadro de escribir (donde está el botón) va al final: se mira primero.
        for c in kids.reversed() where hasStopButton(c, budget: &budget, depth: depth + 1) { return true }
        return false
    }

    /// «Uso: 88% del límite de 5 horas y Se restablece a las 8:20 p.m.» o
    /// «Uso: Semanal · todos los modelos: 39% y Se restablece el mar, 9:00 a.m.»
    /// (Claude enseña el límite que más importa en cada momento).
    static func parseUsageLabel(_ label: String) -> Usage? {
        guard let r = label.range(of: #"(\d{1,3})\s?%"#, options: .regularExpression),
              let used = Double(label[r].filter(\.isNumber))
        else { return nil }
        let lower = label.lowercased()
        let isWeekly = lower.contains("seman") || lower.contains("week")

        var reset: Date?
        if let t = label.range(of: #"(\d{1,2}):(\d{2})\s*([ap])?\.?\s?m?\.?"#, options: [.regularExpression, .caseInsensitive]) {
            let part = label[t].lowercased()
            let nums = part.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if nums.count >= 2 {
                var hour = nums[0] % 12
                if part.contains("p") { hour += 12 } else if !part.contains("a") { hour = nums[0] }
                let cal = Calendar.current
                var comps = cal.dateComponents([.year, .month, .day], from: Date())
                comps.hour = hour; comps.minute = nums[1]
                if var d = cal.date(from: comps) {
                    // «el mar, 9:00»: el próximo martes a esa hora.
                    let days = ["dom": 1, "lun": 2, "mar": 3, "mié": 4, "mie": 4, "jue": 5, "vie": 6, "sáb": 7, "sab": 7,
                                "sun": 1, "mon": 2, "tue": 3, "wed": 4, "thu": 5, "fri": 6, "sat": 7]
                    let before = String(lower[..<t.lowerBound])
                    let words = before.split(whereSeparator: { !$0.isLetter })
                    if let last = words.last.map(String.init), let wd = days[String(last.prefix(3))] {
                        var c = cal.dateComponents([.hour, .minute], from: d)
                        c.weekday = wd
                        d = cal.nextDate(after: Date(), matching: c, matchingPolicy: .nextTime) ?? d
                    } else if d < Date() {
                        d = cal.date(byAdding: .day, value: 1, to: d) ?? d
                    }
                    reset = d
                }
            }
        }
        let window = Usage.Window(used: used, resetsAt: reset, measuredAt: Date())
        return isWeekly
            ? Usage(fiveHour: nil, weekly: window, updatedAt: Date())
            : Usage(fiveHour: window, weekly: nil, updatedAt: Date())
    }

    private func collectTexts(_ e: AXUIElement, into texts: inout [String], budget: inout Int, depth: Int = 0) {
        budget -= 1
        guard budget > 0, depth < Self.maxDepth else { return }
        for n in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let t = attr(e, n) as? String, !t.isEmpty { texts.append(t) }
        }
        for c in children(e) { collectTexts(c, into: &texts, budget: &budget, depth: depth + 1) }
    }

    /// En la página de uso, el primer porcentaje es la sesión actual (5 horas)
    /// y el siguiente, el límite semanal.
    static func parseUsage(_ texts: [String]) -> Usage? {
        let percents = texts.compactMap { t -> Double? in
            guard let r = t.range(of: #"(\d{1,3})\s?%"#, options: .regularExpression) else { return nil }
            return Double(t[r].filter(\.isNumber))
        }
        guard let first = percents.first else { return nil }
        return Usage(
            fiveHour: Usage.Window(used: first, resetsAt: nil),
            weekly: percents.dropFirst().first.map { Usage.Window(used: $0, resetsAt: nil) },
            updatedAt: Date()
        )
    }
}

struct Usage: Equatable {
    struct Window: Equatable {
        var used: Double
        var resetsAt: Date?
        /// Cuándo se midió este límite (la semana se mide menos a menudo).
        var measuredAt: Date?
        /// Si la ventana medida ya se renovó y aún no hay dato de la nueva:
        /// no se sabe cuánto llevas, así que no se enseña un número.
        var renewedAt: Date? = nil
        /// La hora de renovación se dedujo del historial de uso, no la dio Claude.
        var resetIsEstimate = false

        var isKnown: Bool { renewedAt == nil }
    }
    var fiveHour: Window?
    var weekly: Window?
    var updatedAt: Date
}

final class Store: ObservableObject {
    // `sessions`, `now`, `usage`, `chatStatus` y `today` cambian cada poco y casi
    // siempre sin que se note en pantalla: no avisan solos. `publishIfNeeded()`
    // avisa a la vista cuando cambia algo de lo que se está viendo.
    private(set) var sessions: [Session] = []
    var now = Date()
    @Published var isHovering = false
    private(set) var islandSize = CGSize(width: 200, height: 32)
    @Published private var dismissed: Set<String> = []
    /// Tareas terminadas que ya has visto (se guardan entre aperturas).
    @Published private var acknowledged = Set(UserDefaults.standard.stringArray(forKey: "reviewed") ?? [])

    private(set) var usage: Usage?
    private(set) var chatStatus = ChatWatcher.Snapshot()

    private var trackers: [String: TranscriptTracker] = [:]
    private var lastContext: [String: Int] = [:]
    /// Sesión de Claude Code (CLI) → sesión de la app (`local_…`), del registro de Claude.
    private var localIds: [String: String] = [:]
    private var lastLogRead = Date.distantPast
    private var lastUsageRead = Date.distantPast
    private var lastUsageWrite: (at: Date, usage: Usage)?
    /// Los estados ya leídos: solo se releen los archivos que cambian.
    private var stateFiles: [String: (modified: Date, state: [String: Any])] = [:]
    private var previousPhases: [String: Phase] = [:]
    private(set) var today = DayStats()
    private(set) var hoverStartedAt: Date?
    private var tiredUntil: Date?
    private var wasNearLimit = false

    // Ajustes (clic derecho en la isla).
    @Published var approveFromIsland = Store.pref("approveFromIsland", true) { didSet { Store.save("approveFromIsland", approveFromIsland) } }
    @Published var alwaysShowMascot = Store.pref("alwaysShowMascot", false) { didSet { Store.save("alwaysShowMascot", alwaysShowMascot) } }
    @Published var hideInFullscreen = Store.pref("hideInFullscreen2", false) { didSet { Store.save("hideInFullscreen2", hideInFullscreen) } }
    @Published var notifyDone = Store.pref("notifyDone", true) { didSet { Store.save("notifyDone", notifyDone) } }
    @Published var notifyErrors = Store.pref("notifyErrors", true) { didSet { Store.save("notifyErrors", notifyErrors) } }

    static func pref(_ key: String, _ fallback: Bool) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? fallback }
    static func save(_ key: String, _ value: Bool) { UserDefaults.standard.set(value, forKey: key) }

    var knownContextWindow: Int? {
        let v = UserDefaults.standard.integer(forKey: "contextWindow")
        return v > 0 ? v : nil
    }

    /// ¿Hay algo en marcha? Para revisar la ventana de Claude más o menos a menudo.
    var isBusy: Bool {
        sessions.contains { $0.phase == .working || $0.phase == .waiting } || isHovering
    }
    private var chats: [String: Session] = [:]
    /// Cuántas pasadas seguidas lleva un chat en curso sin responder.
    private var chatIdlePasses: [String: Int] = [:]
    /// Cuándo se vio por última vez cada chat en curso.
    private var chatSeenAt: [String: Date] = [:]
    private var timer: Timer?
    private let chatWatcher = ChatWatcher()

    func start() {
        chatWatcher.onUpdate = { [weak self] snap in self?.applyChats(snap) }
        chatWatcher.isBusy = { [weak self] in self?.isBusy ?? false }
        chatWatcher.start()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            // En reposo basta con mirar una vez por segundo.
            if !self.isBusy, Date().timeIntervalSince(self.now) < 0.9 { return }
            self.refresh()
        }
        cleanUp()
    }

    /// Al abrir: borra restos que ya no sirven para que nada crezca con el tiempo.
    private func cleanUp() {
        let fm = FileManager.default, defaults = UserDefaults.standard
        // Escrituras a medias de un hook que se cortó, y respuestas sin recoger.
        for dir in [Paths.sessions, Paths.root.appendingPathComponent("responses")] {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where dir != Paths.sessions || f.pathExtension != "json" {
                let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
                if Date().timeIntervalSince(m) > 3600 { try? fm.removeItem(at: f) }
            }
        }
        // Resúmenes de días pasados: solo se enseña el de hoy.
        let today = "stats-\(DayStats.key(Date()))"
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("stats-") && key != today { defaults.removeObject(forKey: key) }
    }

    /// Datos de ejemplo para `render-island`.
    func loadPreview(permission: Bool) {
        now = Date()
        isHovering = true
        usage = Usage(fiveHour: .init(used: 25, resetsAt: now.addingTimeInterval(2 * 3600)),
                      weekly: .init(used: 78, resetsAt: now.addingTimeInterval(3 * 86400)), updatedAt: now)
        today = DayStats(day: DayStats.key(now), tasks: 6, tokens: 1_840_000, seconds: 5400)
        let start = now.addingTimeInterval(-300)
        var list = [
            Session(id: "a", name: "Claude Island", phase: .working, turnStartedAt: start, inputTokens: 128_000, outputTokens: 9_400, activity: "commanding", contextTokens: 86_000, contextWindow: 200_000),
            Session(id: "b", name: "Ideas para el viaje", phase: .working, turnStartedAt: start, isChat: true),
            Session(id: "c", name: "Plantilla de Excel", phase: .done, turnStartedAt: start, endedAt: now.addingTimeInterval(-60), summary: "La plantilla ya se rellena sola y los gráficos se conservan.", inputTokens: 54_000, outputTokens: 3_100),
        ]
        if permission {
            list[1] = Session(id: "d", name: "Web personal", phase: .waiting, turnStartedAt: start, inputTokens: 31_000, outputTokens: 2_200,
                              permission: PermissionAsk(id: "x", tool: "Bash", detail: "npm install && npm run build"))
        }
        sessions = list
    }

    /// Lo que la isla enseña en este momento.
    private struct Shown: Equatable {
        var compact: MascotState?
        var keys: [String]
        // Solo con la isla abierta:
        var header: MascotState?
        var rows: [Session] = []
        var mascots: [MascotState] = []
        var usage: [Usage.Window?] = []
        var isPast: [Bool] = []
        var today: DayStats?
        var needsTrust = false
        /// Los textos con hora («mañana», «hace 12 min») cambian como mucho cada minuto.
        var minute = 0
    }
    private var shown: Shown?

    private func publishIfNeeded() {
        let visible = self.visible
        var next = Shown(compact: compactMascot, keys: visible.map(\.turnKey))
        if isExpanded {
            next.header = headerMascot
            next.rows = visible
            next.mascots = visible.map { $0.mascot(now: now) }
            next.usage = [usage?.fiveHour, usage?.weekly]
            next.isPast = next.usage.map { ($0?.resetsAt).map { $0 <= now } ?? false }
            next.today = today
            next.needsTrust = chatStatus.isRunning && !chatStatus.isTrusted
            next.minute = Int(now.timeIntervalSinceReferenceDate / 60)
        }
        guard next != shown else { return }
        shown = next
        objectWillChange.send()
    }

    func reportSize(_ size: CGSize) {
        if size != islandSize { islandSize = size }
    }

    /// Sesiones que la isla muestra: en curso, esperando permiso, o terminadas
    /// hace menos de dos horas y no descartadas.
    var visible: [Session] {
        sessions.filter { s in
            switch s.phase {
            case .working, .waiting: return true
            case .done, .stopped:
                guard !dismissed.contains(s.turnKey), let end = s.endedAt else { return false }
                return now.timeIntervalSince(end) < 2 * 3600
            case .idle: return false
            }
        }
        .sorted { rank($0) != rank($1) ? rank($0) < rank($1) : ($0.turnStartedAt ?? .distantPast) > ($1.turnStartedAt ?? .distantPast) }
    }

    private func rank(_ s: Session) -> Int {
        switch s.phase {
        case .waiting: return 0
        case .working: return 1
        case .done, .stopped: return 2
        case .idle: return 3
        }
    }

    /// Lo que la isla recogida muestra a los lados del notch, o nada.
    private let launchedAt = Date()

    /// La mascota de la isla recogida, o nada si la isla se esconde: saluda al
    /// abrir la app o una sesión, y avisa unos segundos de un error.
    func mascot(for s: Session) -> MascotState {
        s.mascot(now: now, isReviewed: acknowledged.contains(s.turnKey))
    }

    private var unreviewed: [Session] {
        visible.filter { s in
            guard s.isFinished, !acknowledged.contains(s.turnKey) else { return false }
            let m = mascot(for: s)
            return (m == .done && notifyDone) || (m == .error && notifyErrors)
        }
    }

    var compactMascot: MascotState? {
        // Un error o una tarea terminada se quedan hasta que pasas el ratón
        // por la isla, aunque otra sesión siga trabajando.
        let pending = unreviewed.map { mascot(for: $0) }
        if notifyErrors, pending.contains(.error) || sessions.contains(where: { !$0.isFinished && mascot(for: $0) == .error }) { return .error }
        if notifyDone, pending.contains(.done) { return .done }
        if let t = tiredUntil, t > now { return .tired }
        if let s = compactSession { return mascot(for: s) }
        if now.timeIntervalSince(launchedAt) < 4 { return .waving }
        if sessions.contains(where: { mascot(for: $0) == .waving }) { return .waving }
        if alwaysShowMascot { return restingMascot }
        return nil
    }

    /// La de la cabecera desplegada: dormida si no ha habido nada en 10 minutos.
    var headerMascot: MascotState {
        if let h = hoverStartedAt, now.timeIntervalSince(h) < 2 { return .waving }
        if let m = compactMascot, m != restingMascot { return m }
        if let f = usage?.fiveHour, f.isKnown, f.used >= 90 { return .tired }
        return restingMascot
    }

    /// Sin nada en marcha: en reposo, o dormida tras 10 minutos.
    private var restingMascot: MascotState {
        let last = sessions.compactMap { $0.endedAt ?? $0.turnStartedAt }.max() ?? .distantPast
        return now.timeIntervalSince(last) > 10 * 60 ? .sleeping : .idle
    }

    var compactSession: Session? {
        if let s = visible.first(where: { $0.phase == .waiting || $0.phase == .working }) { return s }
        return unreviewed.first
    }

    var activeCount: Int { visible.filter { $0.phase == .working || $0.phase == .waiting }.count }

    var isExpanded: Bool {
        isHovering
    }

    /// Tu respuesta a una petición de permiso: la recoge el hook que espera.
    func respond(_ ask: PermissionAsk, allow: Bool) {
        let dir = Paths.root.appendingPathComponent("responses", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = ["behavior": allow ? "allow" : "deny"]
        if let data = try? JSONSerialization.data(withJSONObject: body) {
            try? data.write(to: dir.appendingPathComponent("\(ask.id).json"), options: .atomic)
        }
    }

    /// Abre en Claude justo esa sesión o ese chat.
    func open(_ s: Session) {
        acknowledgeFinished()
        var link: String?
        if s.isChat, let browser = s.browser,
           let url = URL(string: "https://claude.ai" + s.id.dropFirst("chat:".count)),
           let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser) {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        if s.isChat {
            link = "claude://claude.ai" + s.id.dropFirst("chat:".count)
        } else if let local = localIds[s.id] {
            link = "claude://claude.ai/epitaxy/\(local)"
        }
        if let link, let url = URL(string: link), NSWorkspace.shared.open(url) { return }
        openClaude()
    }

    func hoverChanged(_ on: Bool) {
        hoverStartedAt = on ? Date() : nil
    }

    /// Cuenta en el resumen del día cada tarea que acaba.
    private func recordFinished(_ list: [Session]) {
        for s in list {
            let before = previousPhases[s.id]
            if let before, before == .working || before == .waiting, s.isFinished {
                today = DayStats.add(tasks: 1, tokens: s.inputTokens + s.outputTokens, seconds: s.elapsed(now: now))
            }
            previousPhases[s.id] = s.phase
        }
        if today.day != DayStats.key(now) { today = DayStats.load() }
    }

    /// Lee del registro de Claude qué sesión de la app corresponde a cada una
    /// de Claude Code (para abrirla directamente). Cada 20 s, solo el final.
    private func readLocalIds() {
        guard now.timeIntervalSince(lastLogRead) > 20 else { return }
        lastLogRead = now
        // Son hasta 3 MB: en el hilo principal daba tirones en las animaciones.
        logQueue.async { [weak self] in
            guard let self else { return }
            let found = autoreleasepool { self.localIdsFromLog() }
            guard !found.isEmpty else { return }
            DispatchQueue.main.async { self.localIds.merge(found) { $1 } }
        }
    }

    private let logQueue = DispatchQueue(label: "claude-log", qos: .utility)
    /// Hasta dónde se ha leído ya el registro (solo se toca en `logQueue`).
    private var logSize: UInt64 = 0

    private func localIdsFromLog() -> [String: String] {
        var ids: [String: String] = [:]
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Claude/main.log")
        guard let h = try? FileHandle(forReadingFrom: log) else { return ids }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        guard end != logSize else { return ids }
        // La primera vez (o si el registro empieza de nuevo), los últimos 3 MB;
        // después, lo añadido. Se solapan 256 bytes por si una línea quedó a medias.
        let overlap = 256
        let from = logSize == 0 || end < logSize ? (end > 3_000_000 ? end - 3_000_000 : 0) : logSize - min(logSize, UInt64(overlap))
        try? h.seek(toOffset: from)
        logSize = end
        let marker = Data("Mapping internal session ".utf8)
        var tail = Data()
        var more = true
        while more {
            autoreleasepool {
                guard let chunk = try? h.read(upToCount: 256 << 10), !chunk.isEmpty else { more = false; return }
                let data = tail + chunk
                var at = data.startIndex
                while let r = data.range(of: marker, in: at..<data.endIndex) {
                    at = r.upperBound
                    // «local_<uuid> to CLI session <uuid>»
                    let words = String(decoding: data[at..<min(at + 100, data.endIndex)], as: UTF8.self).split(separator: " ")
                    guard words.count >= 5, words[0].hasPrefix("local_"), words[3] == "session" else { continue }
                    let cli = words[4].prefix { $0.isHexDigit || $0 == "-" }
                    if cli.count == 36 { ids[String(cli)] = String(words[0]) }
                }
                tail = Data(data.suffix(overlap))
            }
        }
        return ids
    }

    func dismiss(_ s: Session) {
        dismissed.insert(s.turnKey)
    }

    func acknowledgeFinished() {
        let before = acknowledged.count
        for s in sessions where s.isFinished { acknowledged.insert(s.turnKey) }
        if acknowledged.count != before {
            // La clave acaba en la hora de inicio: las de hace más de un día ya no salen.
            acknowledged = acknowledged.filter { key in
                guard let t = key.split(separator: "#").last.flatMap({ Double($0) }) else { return false }
                return now.timeIntervalSince1970 - t < 86400 || sessions.contains { $0.turnKey == key }
            }
            UserDefaults.standard.set(Array(acknowledged), forKey: "reviewed")
        }
    }

    /// Un chat aparece al empezar a responder y queda «terminado» cuando se ve
    /// que ya no responde, en su página o en la barra lateral.
    private func applyChats(_ snap: ChatWatcher.Snapshot) {
        if snap != chatStatus { chatStatus = snap }
        if let ctx = snap.context, ctx.window != knownContextWindow { UserDefaults.standard.set(ctx.window, forKey: "contextWindow") }
        if let seen = snap.usage, usageNeedsSaving(seen) { saveUsage(seen) }
        let now = Date()
        // Un chat nuevo responde primero en «/new» y enseguida pasa a tener su
        // propia dirección: es el mismo, no uno que termina y otro que empieza.
        var startedAt: Date?
        for (path, chat) in chats where !path.hasPrefix("/chat/") && chat.phase == .working && snap.active[path] == nil && !snap.idle.contains(path) {
            startedAt = chat.turnStartedAt
            chats[path] = nil
        }
        for (path, title) in snap.active {
            chatIdlePasses[path] = nil
            chatSeenAt[path] = now
            if let existing = chats[path], existing.phase == .working {
                chats[path]?.name = title
                chats[path]?.browser = snap.sources[path]
            } else {
                chats[path] = Session(
                    id: "chat:\(path)", name: title, phase: .working,
                    turnStartedAt: startedAt ?? now, endedAt: nil, summary: nil, waitingMessage: nil, isChat: true,
                    browser: snap.sources[path]
                )
                startedAt = nil
            }
        }
        for (path, chat) in chats where chat.phase == .working && snap.active[path] == nil {
            // Si la app se cierra o se pierde el permiso, el chat cuenta como detenido.
            let isOpen = chat.browser.map(snap.browsers.contains) ?? snap.isRunning
            if !isOpen || !snap.isTrusted {
                chats[path]?.phase = .stopped
                chats[path]?.endedAt = now
            } else if snap.idle.contains(path) {
                // Dos pasadas seguidas: el botón puede faltar un instante.
                chatIdlePasses[path, default: 0] += 1
                chatSeenAt[path] = now
                if chatIdlePasses[path, default: 0] >= 2 {
                    chats[path]?.phase = .done
                    chats[path]?.endedAt = now
                }
            } else {
                // No se ve: dejar de verlo no es terminar. Si no vuelve a verse
                // en mucho rato se quita, sin decir que ha terminado.
                chatIdlePasses[path] = nil
                if now.timeIntervalSince(chatSeenAt[path] ?? now) > 30 * 60 { chats[path] = nil }
            }
        }
        chats = chats.filter { _, c in c.phase == .working || now.timeIntervalSince(c.endedAt ?? now) < 2 * 3600 }
        chatIdlePasses = chatIdlePasses.filter { chats[$0.key]?.phase == .working }
        chatSeenAt = chatSeenAt.filter { chats[$0.key]?.phase == .working }
        refresh()
    }

    /// Se lee cada poco, pero al disco va solo si cambia o una vez por minuto.
    private func usageNeedsSaving(_ seen: Usage) -> Bool {
        if let last = lastUsageWrite, seen.updatedAt.timeIntervalSince(last.at) < 60,
           last.usage.fiveHour?.used == seen.fiveHour?.used, last.usage.weekly?.used == seen.weekly?.used,
           last.usage.fiveHour?.resetsAt == seen.fiveHour?.resetsAt, last.usage.weekly?.resetsAt == seen.weekly?.resetsAt { return false }
        lastUsageWrite = (seen.updatedAt, seen)
        return true
    }

    /// Guarda el uso (de la ventana de Claude), con la hora de renovación que
    /// ya se conociera si la página no la da.
    private func saveUsage(_ seen: Usage) {
        let old = readUsage()
        func entry(_ w: Usage.Window?, _ prev: Usage.Window?, measured: Date?) -> [String: Any]? {
            guard let w else { return nil }
            var e: [String: Any] = ["usedPercentage": w.used]
            if let r = w.resetsAt ?? prev?.resetsAt { e["resetsAt"] = r.timeIntervalSince1970 }
            if let m = measured { e["measuredAt"] = m.timeIntervalSince1970 }
            return e
        }
        var obj: [String: Any] = ["updatedAt": seen.updatedAt.timeIntervalSince1970]
        if let five = seen.fiveHour {
            obj["five_hour"] = entry(five, old?.fiveHour, measured: seen.updatedAt)
        } else {
            obj["five_hour"] = entry(old?.fiveHour, old?.fiveHour, measured: old?.fiveHour?.measuredAt ?? old?.updatedAt)
        }
        if let weekly = seen.weekly {
            obj["seven_day"] = entry(weekly, old?.weekly, measured: seen.updatedAt)
        } else {
            obj["seven_day"] = entry(old?.weekly, old?.weekly, measured: old?.weekly?.measuredAt ?? old?.updatedAt)
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: Paths.usage, options: .atomic)
        }
    }

    private func readUsage() -> Usage? {
        guard let data = try? Data(contentsOf: Paths.usage),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        func window(_ key: String) -> Usage.Window? {
            guard let w = obj[key] as? [String: Any], let used = (w["usedPercentage"] as? NSNumber)?.doubleValue
            else { return nil }
            let reset = (w["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            let measured = ((w["measuredAt"] ?? obj["updatedAt"]) as? Double).map(Date.init(timeIntervalSince1970:))
            var win = Usage.Window(used: used, resetsAt: reset, measuredAt: measured)
            // Pasada la renovación empieza una ventana nueva de la que aún no
            // hay dato: mejor «—» que un 0 % que no es verdad.
            if let reset, reset < now { win.renewedAt = reset }
            return win
        }
        var five = window("five_hour")
        var week = window("seven_day")

        // El historial de uso que guarda la propia app de Claude, si es más reciente.
        if let sample = Self.latestPlanSample() {
            if let fh = sample.fiveHour, five.map({ !$0.isKnown || ($0.measuredAt ?? .distantPast) < sample.at }) ?? true {
                // Sin hora de renovación: solo vale si es de las últimas 5 horas.
                if now.timeIntervalSince(sample.at) < 5 * 3600 {
                    five = Usage.Window(used: fh, resetsAt: five?.isKnown == true ? five?.resetsAt : nil, measuredAt: sample.at)
                }
            }
            if let sd = sample.weekly, let w = week, (w.measuredAt ?? .distantPast) < sample.at, w.isKnown {
                week = Usage.Window(used: sd, resetsAt: w.resetsAt, measuredAt: sample.at)
            }
        }
        // La respuesta de uso que Claude guarda en su caché: trae los dos
        // límites con su hora de renovación y se refresca cada minuto o dos.
        if let cached = PlanUsageCache.shared.latest() {
            func pick(_ mine: Usage.Window?, _ theirs: Usage.Window?) -> Usage.Window? {
                guard var t = theirs else { return mine }
                if let m = mine, m.isKnown, (m.measuredAt ?? .distantPast) > cached.at { return m }
                if let r = t.resetsAt, r < now { t.renewedAt = r }
                return t
            }
            five = pick(five, cached.five)
            week = pick(week, cached.week)
        }
        // Sin hora de renovación de las 5 horas: se deduce de cuándo empezó la ventana.
        if var f = five, f.isKnown, f.resetsAt == nil, let reset = Self.estimatedFiveHourReset() {
            if reset > now {
                f.resetsAt = reset
                f.resetIsEstimate = true
            } else if (f.measuredAt ?? .distantPast) < reset {
                f.renewedAt = reset
            }
            five = f
        }
        // Un dato de 5 horas medido hace más de 5 horas ya no es de esta ventana.
        if var f = five, f.isKnown, f.resetsAt == nil, let m = f.measuredAt, now.timeIntervalSince(m) > 5 * 3600 {
            f.renewedAt = m.addingTimeInterval(5 * 3600)
            five = f
        }
        return Usage(fiveHour: five, weekly: week, updatedAt: Date(timeIntervalSince1970: obj["updatedAt"] as? Double ?? 0))
    }

    /// La última muestra de `plan-usage-history.json` de Claude Desktop
    /// (porcentajes de 5 horas y semana). Solo se lee, nunca se escribe.
    static func latestPlanSample() -> (at: Date, fiveHour: Double?, weekly: Double?)? {
        planSamples().last
    }

    /// Todas las muestras de `plan-usage-history.json`, de la más vieja a la más nueva.
    static func planSamples() -> [(at: Date, fiveHour: Double?, weekly: Double?)] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
        let modified = fileInfo(url.path)?.modified
        if let memo = samplesMemo, memo.modified == modified { return memo.samples }
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let samples = obj["samples"] as? [[String: Any]]
        else { return [] }
        let parsed = samples.compactMap { s -> (at: Date, fiveHour: Double?, weekly: Double?)? in
            guard let t = s["t"] as? Double, let u = s["u"] as? [String: Any] else { return nil }
            return (Date(timeIntervalSince1970: t / 1000), (u["fh"] as? NSNumber)?.doubleValue, (u["sd"] as? NSNumber)?.doubleValue)
        }.sorted { $0.at < $1.at }
        samplesMemo = (modified, parsed)
        return parsed
    }
    /// Solo se usa en el hilo principal.
    private static var samplesMemo: (modified: Date?, samples: [(at: Date, fiveHour: Double?, weekly: Double?)])?

    /// Cuándo se renueva la ventana de 5 horas, deducido del historial: la
    /// ventana empieza donde el porcentaje baja (o tras un hueco de más de
    /// 5 horas), en punto, y dura 5 horas. Es una estimación.
    static func estimatedFiveHourReset() -> Date? {
        let samples = planSamples().filter { $0.fiveHour != nil }
        guard let lastSample = samples.last else { return nil }
        var start = samples.first!.at
        for i in samples.indices.dropFirst() {
            let prev = samples[i - 1], cur = samples[i]
            if cur.fiveHour! < prev.fiveHour! || cur.at.timeIntervalSince(prev.at) > 5 * 3600 { start = cur.at }
        }
        // Las muestras anteriores a la primera bajada no dicen cuándo empezó.
        guard start > samples.first!.at || samples.count == 1 else { return nil }
        let hour = Calendar.current.dateInterval(of: .hour, for: start)?.start ?? start
        let reset = hour.addingTimeInterval(5 * 3600)
        // Si la última muestra ya es de después, esa no era la ventana.
        return lastSample.at < reset ? reset : nil
    }

    private func refresh() {
        now = Date()
        readLocalIds()
        // El uso cambia despacio: cada 4 s basta, y cada segundo si se está mirando.
        if now.timeIntervalSince(lastUsageRead) >= (isHovering ? 1 : 4) {
            lastUsageRead = now
            let freshUsage = readUsage()
            if freshUsage != usage { usage = freshUsage }
        }
        // Al pasar del 90 % de las 5 horas, la mascota se cansa un momento.
        let near = usage?.fiveHour.map { $0.isKnown && $0.used >= 90 } ?? false
        if near && !wasNearLimit { tiredUntil = now.addingTimeInterval(6) }
        wasNearLimit = near
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Paths.sessions, includingPropertiesForKeys: nil)) ?? []
        var next: [Session] = []
        var liveTrackers: Set<String> = []

        for file in files where file.pathExtension == "json" {
            let modified = fileInfo(file.path)?.modified ?? .distantPast
            let obj: [String: Any]
            if let known = stateFiles[file.path], known.modified == modified {
                obj = known.state
            } else {
                guard let data = try? Data(contentsOf: file),
                      let fresh = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                else { continue }
                stateFiles[file.path] = (modified, fresh)
                obj = fresh
            }
            guard let id = obj["sessionId"] as? String else { continue }

            let updatedAt = (obj["updatedAt"] as? Double).map(Date.init(timeIntervalSince1970:)) ?? .distantPast
            // Estados viejos (una sesión cerrada sin aviso) se limpian solos.
            if now.timeIntervalSince(updatedAt) > 24 * 3600 {
                try? fm.removeItem(at: file)
                continue
            }

            let cwd = obj["cwd"] as? String ?? ""
            var session = Session(
                id: id,
                name: cwd.isEmpty ? "Claude" : (cwd as NSString).lastPathComponent,
                phase: Phase(rawValue: obj["phase"] as? String ?? "") ?? .idle,
                turnStartedAt: (obj["turnStartedAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                endedAt: (obj["endedAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                summary: obj["summary"] as? String,
                waitingMessage: obj["waitingMessage"] as? String
            )
            session.activity = obj["activity"] as? String
            if let ask = obj["permissionRequest"] as? [String: Any], let rid = ask["id"] as? String {
                session.permission = PermissionAsk(id: rid, tool: ask["tool"] as? String ?? "", detail: ask["detail"] as? String ?? "")
            }
            session.greetedAt = (obj["greetedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            session.errorAt = (obj["errorAt"] as? Double).map(Date.init(timeIntervalSince1970:))

            if session.turnStartedAt != nil, let path = obj["transcriptPath"] as? String {
                let key = session.turnKey
                let tracker: TranscriptTracker
                if let existing = trackers[id], existing.turnKey == key {
                    tracker = existing
                } else {
                    tracker = TranscriptTracker(path: path, turnKey: key, offset: (obj["turnOffset"] as? NSNumber)?.int64Value ?? 0)
                    trackers[id] = tracker
                }
                liveTrackers.insert(id)
                if session.phase != .idle { tracker.poll() }
                session.inputTokens = tracker.inputTokens
                session.outputTokens = tracker.outputTokens
                if session.summary == nil, session.isFinished { session.summary = tracker.lastText }
                if let ctx = tracker.lastContext { lastContext[id] = ctx }

                // Un turno interrumpido (Esc) no lanza Stop: se detecta en el transcript.
                if session.phase == .working || session.phase == .waiting {
                    let quietFor = now.timeIntervalSince(max(tracker.lastModified ?? updatedAt, updatedAt))
                    if tracker.isInterrupted || quietFor > 30 * 60 {
                        session.phase = .stopped
                        session.endedAt = tracker.lastModified ?? now
                    }
                }
            }
            next.append(session)
        }

        trackers = trackers.filter { liveTrackers.contains($0.key) }
        let present = Set(files.map(\.path))
        stateFiles = stateFiles.filter { present.contains($0.key) }

        // Contexto: el que enseña Claude para la sesión que tienes delante, o
        // el de la última respuesta del transcript con el tamaño de ventana visto.
        for i in next.indices {
            let id = next[i].id
            if let local = localIds[id], let seen = chatStatus.context, seen.localId == local {
                next[i].contextTokens = seen.used
                next[i].contextWindow = seen.window
            } else if let ctx = lastContext[id] {
                next[i].contextTokens = ctx
                next[i].contextWindow = knownContextWindow
            }
        }

        next.append(contentsOf: chats.values)
        next.sort { $0.id < $1.id }

        recordFinished(next)

        if next != sessions { sessions = next }
        publishIfNeeded()
    }
}

// MARK: - Formato (es-ES)

func timeString(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f.string(from: d)
}

func formatDuration(_ t: TimeInterval) -> String {
    let m = Int(t / 60)
    if m < 60 { return "\(m) min" }
    return "\(m / 60) h \(String(format: "%02d", m % 60)) min"
}

func formatAge(_ t: TimeInterval) -> String {
    let m = Int(t / 60)
    if m < 60 { return "\(m) min" }
    let h = m / 60
    if h < 24 { return "\(h) h" }
    return "\(h / 24) d"
}

func formatTokens(_ n: Int) -> String {
    func comma(_ v: Double, _ digits: Int) -> String {
        String(format: "%.\(digits)f", v).replacingOccurrences(of: ".", with: ",")
    }
    if n < 1000 { return "\(n)" }
    if n < 1_000_000 { return "\(comma(Double(n) / 1000, n < 10_000 ? 1 : 0)) k" }
    return "\(comma(Double(n) / 1_000_000, 1)) M"
}

func firstSentences(_ text: String, limit: Int = 180) -> String {
    var plain = text
    for pattern in ["```[\\s\\S]*?```", "\\[([^\\]]*)\\]\\([^)]*\\)", "[#>*_`|]+", "\\s+"] {
        let template = pattern.hasPrefix("\\[") ? "$1" : " "
        plain = plain.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }
    plain = plain.trimmingCharacters(in: .whitespacesAndNewlines)
    return plain.count > limit ? String(plain.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : plain
}

// MARK: - Vistas

/// La silueta de la isla: arriba recta y pegada al borde de la pantalla, con
/// dos pequeñas curvas hacia fuera como las del notch, y las esquinas de abajo
/// redondeadas.
struct IslandShape: Shape {
    var bottomRadius: CGFloat
    var ear: CGFloat = 6

    var animatableData: CGFloat {
        get { bottomRadius }
        set { bottomRadius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let r = min(bottomRadius, (w - 2 * ear) / 2, h - ear)
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(to: CGPoint(x: ear, y: ear), control: CGPoint(x: ear, y: 0))
        p.addLine(to: CGPoint(x: ear, y: h - r))
        p.addQuadCurve(to: CGPoint(x: ear + r, y: h), control: CGPoint(x: ear, y: h))
        p.addLine(to: CGPoint(x: w - ear - r, y: h))
        p.addQuadCurve(to: CGPoint(x: w - ear, y: h - r), control: CGPoint(x: w - ear, y: h))
        p.addLine(to: CGPoint(x: w - ear, y: ear))
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - ear, y: 0))
        p.closeSubpath()
        return p
    }
}

enum MascotState: Equatable {
    case idle, thinking, reading, writing
    case commanding, waving, sleeping, error
    case done, asking, tired
}

/// La mascota animada en una capa propia: cada fotograma solo cambia la imagen
/// de la capa, y solo si el dibujo es otro. Con un TimelineView, cada fotograma
/// obligaba a SwiftUI a recolocar la isla entera, cinco veces por segundo.
struct MascotLayer: NSViewRepresentable {
    let state: MascotState
    let pixel: CGFloat

    func makeNSView(context: Context) -> MascotNSView { MascotNSView() }
    func updateNSView(_ view: MascotNSView, context: Context) { view.show(state, pixel: pixel) }
}

final class MascotNSView: NSView {
    private var state = MascotState.idle
    private var pixel: CGFloat = 0
    private var grid: [[Character]] = []
    private let picture = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        picture.anchorPoint = .zero
        picture.contentsScale = 2
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(picture)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// Los clics son de la fila o de la isla, no del dibujo.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { MascotClock.shared.remove(self) } else { MascotClock.shared.add(self) }
    }

    func show(_ state: MascotState, pixel: CGFloat) {
        guard state != self.state || pixel != self.pixel else { return }
        self.state = state
        self.pixel = pixel
        draw(force: true)
    }

    func draw(force: Bool = false) {
        guard pixel > 0 else { return }
        let next = Mascot.sprite(state, frame: Mascot.currentFrame)
        guard force || next != grid else { return }
        grid = next
        let image = Mascot.cachedImage(next, pixel: pixel)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.bounds = CGRect(x: 0, y: 0, width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
        picture.contents = image
        CATransaction.commit()
    }
}

/// Un solo reloj para todas las mascotas a la vista; parado si no hay ninguna.
final class MascotClock {
    static let shared = MascotClock()
    private let views = NSHashTable<MascotNSView>.weakObjects()
    private var timer: Timer?

    func add(_ view: MascotNSView) {
        views.add(view)
        guard timer == nil else { return }
        // En punto con el cambio de fotograma, como antes.
        let next = Double(Mascot.currentFrame + 1) * Mascot.tick
        let t = Timer(fire: Date(timeIntervalSinceReferenceDate: next + 0.002), interval: Mascot.tick, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.01
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func remove(_ view: MascotNSView) {
        views.remove(view)
        if views.count == 0 { timer?.invalidate(); timer = nil }
    }

    private func tick() {
        let all = views.allObjects
        if all.isEmpty { timer?.invalidate(); timer = nil }
        for view in all { view.draw() }
    }
}

/// La mascota de Claude en píxeles (12 × 10), con su animación para cada
/// estado. Colores originales: coral, ojos negros, papel blanco, lápiz amarillo.
struct Mascot: View, Animatable {
    var state: MascotState
    var pixel: CGFloat = 1.75

    /// El tamaño se anima píxel a píxel, sin escalar una imagen.
    var animatableData: CGFloat {
        get { pixel }
        set { pixel = newValue }
    }

    static let cols = 12, rows = 10
    static let tick = 0.18
    static var currentFrame: Int { Int(Date().timeIntervalSinceReferenceDate / tick) }

    @Environment(\.isIslandPreview) private var isPreview

    var body: some View {
        Group {
            if isPreview { // ImageRenderer no dibuja vistas de AppKit
                Image(decorative: Self.image(state, frame: Self.currentFrame, pixel: pixel), scale: 2)
            } else {
                MascotLayer(state: state, pixel: pixel)
            }
        }
        .frame(width: CGFloat(Self.cols) * pixel, height: CGFloat(Self.rows) * pixel, alignment: .topLeading)
        .accessibilityLabel("Claude")
    }

    /// Las imágenes ya dibujadas, por dibujo y tamaño. Solo los tamaños fijos:
    /// al abrir y cerrar `pixel` pasa por muchos que no se repiten.
    private static var cache: [String: CGImage] = [:]
    private static let fixedPixels: Set<CGFloat> = [1.4, 2]

    static func cachedImage(_ grid: [[Character]], pixel: CGFloat) -> CGImage {
        guard fixedPixels.contains(pixel) else { return image(grid, pixel: pixel) }
        let key = "\(pixel) " + String(grid.joined())
        if let known = cache[key] { return known }
        if cache.count >= 150 { cache.removeAll() } // unos 10 KB cada una
        let new = image(grid, pixel: pixel)
        cache[key] = new
        return new
    }

    /// El fotograma como imagen pequeña dibujada en memoria (unos 10 KB). Un
    /// Canvas haría lo mismo, pero carga Metal: decenas de MB para 120 píxeles.
    static func image(_ state: MascotState, frame: Int, pixel: CGFloat) -> CGImage {
        image(sprite(state, frame: frame), pixel: pixel)
    }

    static func image(_ grid: [[Character]], pixel: CGFloat) -> CGImage {
        let w = max(1, Int((CGFloat(cols) * pixel * 2).rounded(.up))), h = max(1, Int((CGFloat(rows) * pixel * 2).rounded(.up)))
        let gc = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        gc.translateBy(x: 0, y: CGFloat(h))
        gc.scaleBy(x: 2, y: -2)
        for (r, row) in grid.enumerated() {
            for (c, ch) in row.enumerated() {
                guard let color = color(ch) else { continue }
                // Un poco de solape para que no se vean juntas entre píxeles.
                var size = CGSize(width: pixel + 0.4, height: pixel + 0.4)
                var origin = CGPoint(x: CGFloat(c) * pixel, y: CGFloat(r) * pixel)
                if ch == "d" || ch == "z" { // puntos y zetas, más pequeños
                    size = CGSize(width: pixel * 0.6, height: pixel * 0.6)
                    origin.x += pixel * 0.2
                    origin.y += pixel * 0.4
                } else if ch == "e" { // ojos cerrados: una raya
                    size = CGSize(width: pixel + 0.4, height: pixel * 0.4)
                    origin.y += pixel * 0.5
                }
                gc.setFillColor(NSColor(color).cgColor)
                gc.fill(CGRect(origin: origin, size: size))
            }
        }
        return gc.makeImage()!
    }

    static func color(_ ch: Character) -> Color? {
        switch ch {
        case "X", "d": return Color(red: 0.851, green: 0.467, blue: 0.341) // coral
        case "L": return Color(red: 0.851, green: 0.467, blue: 0.341)
        case "E", "K", "e": return .black
        case "G": return Color(white: 0.32)          // marco del terminal
        case "T": return Color(white: 0.92)          // texto del terminal
        case "z": return Color(white: 0.85)          // las zetas de dormir
        case "R": return Color(red: 1.0, green: 0.27, blue: 0.23) // rojo del sistema
        case "V": return Color(red: 0.19, green: 0.82, blue: 0.35) // verde del sistema
        case "O": return Color(red: 1.0, green: 0.62, blue: 0.04)  // naranja del sistema
        case "B": return Color(red: 0.39, green: 0.82, blue: 1.0)  // la gota de sudor
        case "W": return Color(red: 0.98, green: 0.97, blue: 0.94)
        case "Y": return Color(red: 0.93, green: 0.66, blue: 0.22)
        default: return nil
        }
    }

    static func sprite(_ state: MascotState, frame f: Int) -> [[Character]] {
        var g = Array(repeating: Array(repeating: Character("."), count: cols), count: rows)
        func set(_ r: Int, _ c: Int, _ ch: Character) {
            guard (0..<rows).contains(r), (0..<cols).contains(c) else { return }
            g[r][c] = ch
        }
        func fill(_ r: ClosedRange<Int>, _ c: ClosedRange<Int>, _ ch: Character) {
            for y in r { for x in c { set(y, x, ch) } }
        }

        // Terminado: celebra con los brazos arriba y un tick verde encima.
        if state == .done {
            fill(3...8, 2...9, "X")
            set(4, 3, "E"); set(4, 8, "E")
            if (f / 2) % 2 == 0 {
                // Brazos en alto, en diagonal.
                set(4, 1, "X"); set(3, 0, "X"); set(2, 0, "X")
                set(4, 10, "X"); set(3, 11, "X"); set(2, 11, "X")
            } else {
                fill(5...6, 0...1, "X"); fill(5...6, 10...11, "X")
            }
            for c in [2, 4, 7, 9] { set(9, c, "X") }
            if f % 8 != 7 || f < 8 {
                set(1, 4, "V"); set(2, 5, "V"); set(1, 6, "V"); set(0, 7, "V")
            }
            return g
        }

        // El cuerpo: 8 de ancho y 6 de alto.
        fill(2...7, 2...9, "X")

        switch state {
        case .idle, .thinking:
            fill(5...6, 0...1, "X")
            fill(5...6, 10...11, "X")
            for c in [2, 4, 7, 9] { fill(8...9, c...c, "X") }

            if state == .idle {
                // Parpadea de vez en cuando.
                if f % 26 != 0 { set(3, 3, "E"); set(3, 8, "E") }
            } else {
                // Mira a un lado y a otro, con los puntos de pensar encima.
                let look = (f / 7) % 2
                set(3, 3 + look, "E"); set(3, 7 + look, "E")
                let dots = (f / 3) % 4
                for i in 0..<dots { set(0, 4 + i * 2, "d") }
            }

        case .commanding:
            // Tecleando en un terminal: el prompt, el comando que crece y el
            // cursor que parpadea; los brazos suben y bajan por turnos.
            set(3, 4, "E"); set(3, 8, "E")
            let up = (f / 2) % 2
            fill((5 + up)...(5 + up), 0...1, "X")
            fill((6 - up)...(6 - up), 10...11, "X")
            fill(5...9, 1...10, "G")
            fill(6...8, 2...9, "K")
            set(6, 2, "L")                     // el prompt
            let typed = min(f % 14, 6)
            if typed > 0 { fill(6...6, 4...(3 + typed), "T") }
            if f % 14 > 8 { fill(7...7, 2...6, "G") }  // la salida del comando
            if (f / 2) % 2 == 0 { set(typed < 6 ? 6 : 8, typed < 6 ? 4 + typed : 2, "T") }

        case .waving:
            // Saluda con el brazo derecho en alto.
            set(3, 3, "E"); set(3, 8, "E")
            fill(5...6, 0...1, "X")
            for c in [2, 4, 7, 9] { fill(8...9, c...c, "X") }
            if (f / 2) % 2 == 0 {
                set(4, 10, "X"); set(3, 11, "X"); set(2, 11, "X")
            } else {
                set(4, 10, "X"); set(3, 10, "X"); set(2, 10, "X"); set(1, 11, "X")
            }

        case .sleeping:
            // Más baja y con los ojos cerrados; las zetas suben.
            fill(2...2, 2...9, ".")
            fill(6...7, 0...1, "X")
            fill(6...7, 10...11, "X")
            for c in [2, 4, 7, 9] { set(8, c, "X") }
            set(4, 3, "e"); set(4, 8, "e")
            let step = (f / 4) % 4
            let zs = [(2, 10), (1, 11), (0, 10)]
            for i in 0..<min(step, 3) { set(zs[i].0, zs[i].1, "z") }

        case .done:
            break

        case .tired:
            // Agotada: ojos entornados, brazos caídos y una gota de sudor.
            set(3, 3, "e"); set(3, 8, "e")
            fill(6...7, 0...1, "X")
            fill(6...7, 10...11, "X")
            for c in [2, 4, 7, 9] { set(8, c, "X"); set(9, c, "X") }
            let drop = (f / 3) % 4
            set(1 + drop, 11, "B")
            if drop == 3 { set(4, 11, ".") }

        case .error, .asking:
            // Ojos abiertos, brazos arriba y una exclamación que parpadea: roja
            // si hay un error, naranja si espera tu permiso.
            set(3, 3, "E"); set(3, 8, "E")
            fill(3...4, 0...1, "X")
            fill(5...6, 10...10, "X")
            for c in [2, 4, 7, 9] { fill(8...9, c...c, "X") }
            let mark: Character = state == .error ? "R" : "O"
            if f % 4 != 3 {
                fill(0...1, 11...11, mark)
                set(3, 11, mark)
            }

        case .reading:
            // Ojos abajo, recorriendo las líneas; el libro abierto delante.
            let look = (f / 5) % 2
            set(3, 3 + look, "E"); set(3, 7 + look, "E")
            fill(6...7, 1...1, "X")
            fill(6...7, 10...10, "X")
            fill(5...9, 2...9, "K")
            fill(6...8, 3...4, "W")
            fill(6...8, 7...8, "W")
            let row = 6 + (f / 6) % 3
            fill(row...row, 3...4, "L")
            fill(row...row, 7...8, "L")

        case .writing:
            // Ojos en el papel; la línea crece y el lápiz la sigue.
            set(3, 4, "E"); set(3, 8, "E")
            fill(6...7, 1...1, "X")
            fill(6...7, 10...10, "X")
            fill(5...9, 2...9, "K")
            fill(6...8, 3...8, "W")
            let p = f % 16
            let first = min(p, 6), second = max(0, min(p - 8, 4))
            if first > 0 { fill(6...6, 3...(2 + first), "L") }
            if second > 0 { fill(8...8, 3...(2 + second), "L") }
            let (pr, pc) = p < 8 ? (6, 3 + first) : (8, 3 + second)
            set(pr, min(pc, 9), "Y")
            set(pr - 1, min(pc + 1, 10), "Y")
        }
        return g
    }
}

struct TokenLabel: View {
    let input: Int
    let output: Int

    var body: some View {
        HStack(spacing: 6) {
            Label(formatTokens(input), systemImage: "arrow.up")
            Label(formatTokens(output), systemImage: "arrow.down")
        }
        .labelStyle(TightLabel())
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 2) {
            configuration.icon.font(.system(size: 9, weight: .bold))
            configuration.title
        }
    }
}

// Las piezas de la isla desplegada, con las medidas de los menús de la barra
// de macOS (Wi-Fi, Bluetooth…): icono en círculo de 26, texto de 13,
// secciones con título gris y líneas finas entre ellas.

struct MenuIcon<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(Circle().fill(.white.opacity(0.15)))
    }
}

struct MenuSeparator: View {
    var body: some View { Rectangle().fill(.white.opacity(0.1)).frame(height: 1) }
}

extension View {
    /// Una tarjeta clara sobre el material, como los módulos del Centro de control.
    func card() -> some View {
        background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.09)))
    }
}

struct MenuSection: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing).font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(0.45))
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 4)
    }
}

/// El fondo: negro como el notch arriba y, al desplegarse, el material
/// translúcido de los menús de macOS por debajo.
struct IslandBackground: View {
    let isExpanded: Bool
    let header: CGFloat
    @Environment(\.isIslandPreview) private var isPreview

    var body: some View {
        ZStack(alignment: .top) {
            if isExpanded {
                ZStack(alignment: .top) {
                    if isPreview { Color(white: 0.13).opacity(0.8) } else { MenuMaterial(); Color.black.opacity(0.28) }
                    LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.45), .init(color: .clear, location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: header * 2)
                }
                // Al cerrar, el material espera a que el negro lo tape.
                .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeIn(duration: 0.12).delay(0.25))))
            }
            Color.black.opacity(isExpanded ? 0 : 1)
        }
    }
}

private struct IslandPreviewKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var isIslandPreview: Bool {
        get { self[IslandPreviewKey.self] }
        set { self[IslandPreviewKey.self] = newValue }
    }
}

/// El desenfoque de lo que hay detrás de la ventana, recortado con la silueta.
struct MenuMaterial: NSViewRepresentable {
    static let bottomRadius: CGFloat = 20

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        v.maskImage = Self.mask
        return v
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}

    private static let mask: NSImage = {
        let size = NSSize(width: 80, height: 80)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let gc = NSGraphicsContext.current?.cgContext else { return false }
            gc.addPath(IslandShape(bottomRadius: bottomRadius).path(in: rect).cgPath)
            gc.setFillColor(.black)
            gc.fillPath()
            return true
        }
        image.capInsets = NSEdgeInsets(top: 32, left: 32, bottom: 32, right: 32)
        image.resizingMode = .stretch
        return image
    }()
}

struct SessionRow: View {
    @ObservedObject var store: Store
    let session: Session

    private var statusText: String {
        switch session.phase {
        case .working: return session.isChat ? "Respondiendo" : "Trabajando"
        case .waiting: return "Necesita tu permiso"
        case .done: return session.isChat ? "Respondido" : "Terminada"
        case .stopped: return "Detenida"
        case .idle: return ""
        }
    }

    private var detail: String? {
        switch session.phase {
        case .waiting: return session.waitingMessage
        case .done, .stopped: return session.summary.map { firstSentences($0) }
        default: return nil
        }
    }

    /// Debajo del nombre: el estado y, según el caso, el resumen o el contexto.
    private var subtitle: String {
        if let detail, !detail.isEmpty, session.permission == nil || !store.approveFromIsland {
            return session.phase == .waiting ? detail : "\(statusText) · \(detail)"
        }
        if session.isChat { return "\(statusText) · \(session.browser == nil ? "Chat" : "Chat web")" }
        if let pct = session.contextPercent { return "\(statusText) · Contexto \(pct) %" }
        return statusText
    }

    private var subtitleColor: Color {
        if session.phase == .waiting { return .orange }
        if !session.isFinished, let pct = session.contextPercent, pct >= 85 { return pct >= 92 ? .red : .orange }
        return .white.opacity(0.55)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                // Sin círculo: la mascota va directa sobre el panel, en el
                // mismo hueco que los iconos para que los textos se alineen.
                Mascot(state: session.mascot(now: store.now), pixel: 2)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.name)
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(subtitleColor)
                        .lineLimit(session.isFinished ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if !session.isChat {
                    TokenLabel(input: session.inputTokens, output: session.outputTokens).fixedSize()
                }
                if session.isFinished {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { store.dismiss(session) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Quitar")
                }
            }
            if let ask = session.permission, store.approveFromIsland {
                PermissionPrompt(store: store, ask: ask).padding(.leading, 34)
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .contentShape(Rectangle())
        .onTapGesture { store.open(session) }
        .help("Abrir en Claude")
    }
}

extension Text {
    /// Un botón en cápsula, como los de las notificaciones de macOS.
    func pill(fill: Color, text: Color) -> some View {
        self.font(.system(size: 12, weight: .semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(Capsule().fill(fill))
            .contentShape(Capsule())
    }
}

/// Aprobar o denegar desde la isla: el comando entero a la vista y dos botones.
struct PermissionPrompt: View {
    @ObservedObject var store: Store
    let ask: PermissionAsk

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(ask.tool)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
            if !ask.detail.isEmpty {
                Text(ask.detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.black.opacity(0.3)))
            }
            HStack(spacing: 8) {
                Spacer()
                Button { store.respond(ask, allow: false) } label: {
                    Text("Denegar").pill(fill: .white.opacity(0.14), text: .white)
                }
                .buttonStyle(.plain)
                Button { store.respond(ask, allow: true) } label: {
                    Text("Permitir").pill(fill: Color(red: 0.851, green: 0.467, blue: 0.341), text: .white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 2)
    }
}

/// Lee la respuesta de `/api/organizations/<org>/usage` que la app de Claude
/// guarda en su caché HTTP (formato «simple cache» de Chromium). Solo lee: ni
/// credenciales ni peticiones propias. Se vuelve a descomprimir solo si cambia.
final class PlanUsageCache {
    static let shared = PlanUsageCache()
    struct Reading { let at: Date; let five: Usage.Window?; let week: Usage.Window? }

    private let lock = NSLock()
    private var org: String?
    private var paths: [String] = []
    private var memo: (path: String, modified: Date, reading: Reading?)?
    private let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/Cache.noindex/Cache_Data")
    private static let queries = ["?via=plan&pace=1", "?via=plan", "", "?skip_spend=1", "?cedar_ember=1&skip_spend=1"]

    func latest() -> Reading? {
        lock.lock(); defer { lock.unlock() }
        if org == nil { org = Self.organization() }
        guard let org else { return nil }
        // Entre las entradas posibles, la más reciente que se pueda leer.
        var candidates: [(String, Date)] = []
        if paths.isEmpty {
            paths = Self.queries.map { dir.appendingPathComponent(Self.fileName("1/0/https://claude.ai/api/organizations/\(org)/usage\($0)")).path }
        }
        for path in paths {
            if let m = fileInfo(path)?.modified { candidates.append((path, m)) }
        }
        for (path, modified) in candidates.sorted(by: { $0.1 > $1.1 }) {
            if let memo, memo.path == path, memo.modified == modified {
                if let r = memo.reading { return r } else { continue }
            }
            let reading = Self.read(path, at: modified)
            memo = (path, modified, reading)
            if let reading { return reading }
        }
        return nil
    }

    /// La organización, de las muestras de uso de Claude.
    private static func organization() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let samples = obj["samples"] as? [[String: Any]]
        else { return nil }
        return samples.reversed().compactMap { $0["org"] as? String }.first
    }

    /// Nombre del archivo: los 8 primeros bytes del SHA-1 de la clave.
    private static func fileName(_ key: String) -> String {
        let digest = Array(Insecure.SHA1.hash(data: Data(key.utf8)))
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(digest[i]) << (8 * UInt64(i)) }
        return String(format: "%016llx_0", v)
    }

    private static func read(_ path: String, at modified: Date) -> Reading? {
        guard let d = FileManager.default.contents(atPath: path), d.count > 24 else { return nil }
        let bytes = d
        let keyLength = Int(bytes[12]) | Int(bytes[13]) << 8 | Int(bytes[14]) << 16 | Int(bytes[15]) << 24
        let start = 24 + keyLength
        let eof: [UInt8] = [0xd8, 0x41, 0x0d, 0x97, 0x45, 0x6f, 0xfa, 0xf4]
        guard start < bytes.count,
              let end = d.range(of: Data(eof), in: (d.startIndex + start)..<d.endIndex)?.lowerBound
        else { return nil }
        let body = Data(d[start..<end])
        let headers = String(decoding: bytes[end...], as: UTF8.self).lowercased()
        let json: Data?
        if headers.contains("content-encoding:zstd") { json = try? Zstd.decompress(body) }
        else if headers.contains("content-encoding:br") { json = brotli(body) }
        else { json = body }
        guard let json, let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        func window(_ key: String) -> Usage.Window? {
            guard let w = obj[key] as? [String: Any], let used = (w["utilization"] as? NSNumber)?.doubleValue else { return nil }
            let reset = (w["resets_at"] as? String).flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) }
            return Usage.Window(used: used, resetsAt: reset, measuredAt: modified)
        }
        let five = window("five_hour"), week = window("seven_day")
        guard five != nil || week != nil else { return nil }
        return Reading(at: modified, five: five, week: week)
    }

    private static func brotli(_ src: Data) -> Data? {
        let capacity = 256 << 10 // la respuesta son unos pocos KB
        var dst = [UInt8](repeating: 0, count: capacity)
        let n = src.withUnsafeBytes { s in
            compression_decode_buffer(&dst, capacity, s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_BROTLI)
        }
        return n > 0 ? Data(dst[0..<n]) : nil
    }
}

/// El uso de los límites del plan: la ventana de 5 horas y la semana.
struct UsageView: View {
    let usage: Usage?
    let now: Date

    var body: some View {
        HStack(spacing: 8) {
            meter(title: "5 horas", icon: "clock", window: usage?.fiveHour)
            meter(title: "Semana", icon: "calendar", window: usage?.weekly)
        }
    }

    private func meter(title: String, icon: String, window raw: Usage.Window?) -> some View {
        let window = raw?.isKnown == true ? raw : nil
        let used = min(max(window?.used ?? 0, 0), 100)
        let isLow = used >= 90
        let tint: Color = isLow ? .red : used >= 70 ? .orange : .green
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                Text(isLow ? "\(title) · queda poco" : title).font(.system(size: 13)).foregroundStyle(.white)
                Spacer(minLength: 4)
                Text(window.map { "\(Int($0.used.rounded())) %" } ?? "—")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(window == nil ? Color.white.opacity(0.55) : tint)
            }
            .frame(height: 16) // los dos iconos no miden lo mismo
            // Barra propia: ProgressView no toma el color en este panel.
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.16))
                    Capsule().fill(tint).frame(width: max(5, g.size.width * used / 100))
                        .opacity(window == nil ? 0 : 1)
                }
            }
            .frame(height: 5)
            Text(caption(raw))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.55))
                .minimumScaleFactor(0.8)
                .frame(height: 14)
        }
        .lineLimit(1)
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .card()
    }

    private func caption(_ window: Usage.Window?) -> String {
        guard let window else { return "Sin datos todavía" }
        if let r = window.renewedAt {
            return "Renovado a las \(timeString(r)) · sin dato nuevo"
        }
        guard let reset = window.resetsAt, reset > now else {
            guard let m = window.measuredAt else { return "Sin hora de renovación" }
            return now.timeIntervalSince(m) > 10 * 60 ? "Medido hace \(formatAge(now.timeIntervalSince(m)))" : "Medido a las \(timeString(m))"
        }
        let cal = Calendar.current
        let at = window.resetIsEstimate ? "hacia las" : "a las"
        if cal.isDate(reset, inSameDayAs: now) { return "Se renueva \(at) \(timeString(reset))" }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(reset, inSameDayAs: tomorrow) {
            return "Se renueva mañana \(at) \(timeString(reset))"
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_ES")
        f.dateFormat = "EEEE"
        return "Se renueva el \(f.string(from: reset)) \(at) \(timeString(reset))"
    }
}

func openClaude() {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}

struct IslandView: View {
    @ObservedObject var store: Store
    let notch: CGSize

    private let side: CGFloat = 30
    private let expandedWidth: CGFloat = 420

    private enum Mode: Equatable { case hidden, compact, expanded }

    private var mode: Mode {
        if store.isExpanded { return .expanded }
        return store.compactMascot == nil ? .hidden : .compact
    }

    var body: some View {
        island
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.colorScheme, .dark)
            .animation(Self.motion, value: mode)
            .animation(Self.motion, value: store.visible.map(\.turnKey))
    }

    private static let motion = Animation.spring(response: 0.38, dampingFraction: 0.9)

    private var island: some View {
        ZStack(alignment: .top) { content }
            .overlay(alignment: .topLeading) { mascot }
            .padding(.horizontal, 6) // las "orejas" de la silueta
            .background(IslandBackground(isExpanded: mode == .expanded, header: notch.height))
            .clipShape(IslandShape(bottomRadius: mode == .expanded ? MenuMaterial.bottomRadius : notch.height / 2.4))
            .overlay {
                // El filo claro de los menús, que se pierde al llegar al notch.
                IslandShape(bottomRadius: mode == .expanded ? MenuMaterial.bottomRadius : notch.height / 2.4)
                    .stroke(LinearGradient(colors: [.clear, .white.opacity(0.22)], startPoint: .top, endPoint: .center), lineWidth: 0.5)
                    .opacity(mode == .expanded ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(mode == .expanded ? 0.35 : 0), radius: mode == .expanded ? 18 : 0, y: 8)
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { store.reportSize(g.size) }
                    .onChange(of: g.size) { _, size in store.reportSize(size) }
            })
            .contextMenu {
                Toggle("Aprobar permisos desde la isla", isOn: $store.approveFromIsland)
                Toggle("Avisar al terminar una tarea", isOn: $store.notifyDone)
                Toggle("Avisar de errores", isOn: $store.notifyErrors)
                Toggle("Mostrar siempre la mascota", isOn: $store.alwaysShowMascot)
                Toggle("Ocultar en pantalla completa", isOn: $store.hideInFullscreen)
                Divider()
                Toggle("Abrir al iniciar sesión", isOn: Binding(
                    get: { LoginAgent.isOn },
                    set: { LoginAgent.set($0) }
                ))
                Divider()
                Button("Salir de Claude Island") { NSApp.terminate(nil) }
            }
    }

    /// Una sola mascota para la isla recogida y la desplegada: al abrir y
    /// cerrar se desliza de un sitio al otro, sin apagarse ni salir dos veces.
    @ViewBuilder
    private var mascot: some View {
        if mode != .hidden {
            let open = mode == .expanded
            let pixel: CGFloat = open ? 1.4 : 2
            let size = CGSize(width: CGFloat(Mascot.cols) * pixel, height: CGFloat(Mascot.rows) * pixel)
            Mascot(state: open ? store.headerMascot : store.compactMascot ?? .idle, pixel: pixel)
                .overlay(alignment: .leading) {
                    // El título va pegado a la mascota: así no se pisan al abrir.
                    Text("Claude")
                        .font(.system(size: 14, weight: .semibold, design: .serif))
                        .foregroundStyle(.white)
                        .fixedSize()
                        .offset(x: size.width + 8)
                        .opacity(open ? 1 : 0)
                        .accessibilityHidden(!open)
                }
                .offset(x: open ? 16 : (side - size.width) / 2, y: (notch.height - size.height) / 2)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .hidden:
            Color.clear.frame(width: notch.width, height: notch.height)
        case .compact:
            compact
        case .expanded:
            expanded
        }
    }

    /// Recogida: solo la mascota, a la izquierda del notch (la pone `mascot`).
    private var compact: some View {
        Color.clear.frame(width: notch.width + 2 * side, height: notch.height)
    }

    private var todaySummary: String? {
        let t = store.today
        guard t.tasks > 0 else { return nil }
        return "Hoy: \(t.tasks) \(t.tasks == 1 ? "tarea" : "tareas") · \(formatTokens(t.tokens)) tokens · \(formatDuration(t.seconds))"
    }

    private var expanded: some View {
        let rows = store.visible
        return VStack(alignment: .leading, spacing: 6) {
            // El sitio de la cabecera: la mascota y el título los pone `mascot`.
            Color.clear.frame(height: notch.height)

            MenuSection(title: "Uso del plan")
            UsageView(usage: store.usage, now: store.now)
                .padding(.bottom, 4)

            if store.chatStatus.isRunning && !store.chatStatus.isTrusted {
                Button {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                } label: {
                    HStack(spacing: 8) {
                        MenuIcon { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
                        Text("Permite Accesibilidad para ver los chats").font(.system(size: 13))
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.55))
                    }
                    .foregroundStyle(.white)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .card()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 4)
            }

            MenuSection(title: "Tareas", trailing: todaySummary)
            VStack(alignment: .leading, spacing: 0) {
                if rows.isEmpty {
                    Text("No hay tareas en curso")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                ForEach(rows.prefix(5)) { s in
                    VStack(spacing: 0) {
                        if s.id != rows.first?.id { MenuSeparator().padding(.leading, 44) }
                        SessionRow(store: store, session: s)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if rows.count > 5 {
                    MenuSeparator().padding(.leading, 44)
                    Text("y \(rows.count - 5) más")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.vertical, 6)
                        .padding(.leading, 44)
                }
            }
            .card()

            Button { openClaude() } label: {
                Text("Abrir Claude…")
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(width: expandedWidth)
        .transition(.opacity)
    }
}

// MARK: - Ventana

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Un «espacio» propio del sistema por encima de todos los escritorios: lo que
/// hay en él no se desliza al cambiar de escritorio con tres dedos (lo mismo
/// que hacen las apps de notch). Usa funciones privadas de macOS, cargadas
/// con cuidado: si no existen, la isla sigue funcionando como antes.
final class FixedSpace {
    static let shared = FixedSpace()

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SpaceCreate = @convention(c) (Int32, Int, CFDictionary?) -> UInt64
    private typealias SetLevel = @convention(c) (Int32, UInt64, Int32) -> Void
    private typealias Spaces = @convention(c) (Int32, CFArray) -> Void
    private typealias AddWindows = @convention(c) (Int32, CFArray, CFArray) -> Void

    private let cid: Int32
    private let space: UInt64
    private let addWindows: AddWindows?

    private init() {
        let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        func fn<T>(_ name: String, _: T.Type) -> T? {
            guard let handle, let sym = dlsym(handle, name) else { return nil }
            return unsafeBitCast(sym, to: T.self)
        }
        guard let main = fn("SLSMainConnectionID", MainConnection.self),
              let create = fn("SLSSpaceCreate", SpaceCreate.self),
              let level = fn("SLSSpaceSetAbsoluteLevel", SetLevel.self),
              let show = fn("SLSShowSpaces", Spaces.self),
              let add = fn("SLSAddWindowsToSpaces", AddWindows.self)
        else { cid = 0; space = 0; addWindows = nil; return }
        cid = main()
        space = create(cid, 1, nil)
        // Con Int32.max, macOS 27 deja el nivel en 0 sin avisar, y las ventanas
        // tapan la isla mientras se abre y se cierra Mission Control. 100 está
        // por encima de los escritorios y por debajo del bloqueo de pantalla.
        level(cid, space, 100)
        show(cid, [NSNumber(value: space)] as CFArray)
        addWindows = add
    }

    func add(_ window: NSWindow) {
        guard let addWindows, space != 0 else { return }
        addWindows(cid, [NSNumber(value: window.windowNumber)] as CFArray, [NSNumber(value: space)] as CFArray)
    }
}

/// El arranque automático: un agente del sistema (launchd) que abre la isla al
/// iniciar sesión y la reabre si se cierra por un fallo.
/// Abre la isla al iniciar sesión y la vuelve a abrir si se cierra por un
/// fallo. Es un LaunchAgent clásico en ~/Library/LaunchAgents que apunta a la
/// app instalada: a diferencia de SMAppService, sigue valiendo después de
/// recompilar la app.
enum LoginAgent {
    static let label = "local.claude-island"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var job: String { "gui/\(getuid())/\(label)" }
    static var isOn: Bool { FileManager.default.fileExists(atPath: plist.path) }
    static var isLoaded: Bool { launchctl(["print", job]).status == 0 }

    @discardableResult
    static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = out
        p.standardError = out
        guard (try? p.run()) != nil else { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "autoStart")
        // Al apagarlo solo se borra el archivo: sacar el trabajo de launchd
        // cerraría esta misma isla si la abrió launchd.
        if on { writePlist(); if !isLoaded { launchctl(["bootstrap", "gui/\(getuid())", plist.path]) } }
        else { try? FileManager.default.removeItem(at: plist) }
    }

    /// Escribe el archivo; dice si ha cambiado.
    @discardableResult
    static func writePlist() -> Bool {
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 10,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else { return false }
        if (try? Data(contentsOf: plist)) == data { return false }
        try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: plist, options: .atomic)
        return true
    }

    /// Al abrir la app: activado por defecto.
    static func migrate() {
        if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        let want = UserDefaults.standard.object(forKey: "autoStart") as? Bool ?? true
        if want && !isOn { set(true) }
    }

    /// Tras instalar (build.sh, con la isla cerrada): quita el agente de
    /// SMAppService de versiones anteriores y carga el nuevo, que abre la isla.
    static func reinstall() {
        launchctl(["bootout", "gui/\(getuid())/local.claude-island.agent"])
        try? SMAppService.agent(plistName: "local.claude-island.agent.plist").unregister()
        if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        guard UserDefaults.standard.object(forKey: "autoStart") as? Bool ?? true else { return }
        writePlist()
        if isLoaded { launchctl(["bootout", job]); Thread.sleep(forTimeInterval: 1) }
        let r = launchctl(["bootstrap", "gui/\(getuid())", plist.path])
        print(r.status == 0 ? "agente cargado" : "error al cargar el agente: \(r.output)")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = Store()
    private var panel: IslandPanel!
    private var hoverTimer: Timer?
    private var leftAt: Date?
    private let panelSize = CGSize(width: 640, height: 620)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // La primera vez, se apunta para abrirse al iniciar sesión (se puede
        // quitar con clic derecho → «Abrir al iniciar sesión»).
        LoginAgent.migrate()
        let screen = targetScreen()
        panel = IslandPanel(
            contentRect: frame(on: screen),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        // Fija en todos los escritorios: al cambiar con tres dedos no se mueve.
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        FixedSpace.shared.add(panel)
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        installContent(on: screen)
        panel.orderFrontRegardless()

        store.start()
        watchPointer(every: 0.1)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.reposition()
        }
        // Al salir del reposo o encender la pantalla, la isla vuelve a su sitio.
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.reposition() }
            }
        }
    }

    private func reposition() {
        let screen = targetScreen()
        panel.setFrame(frame(on: screen), display: true)
        installContent(on: screen)
        FixedSpace.shared.add(panel)
        panel.orderFrontRegardless()
    }

    private func installContent(on screen: NSScreen) {
        panel.contentView = NSHostingView(rootView: IslandView(store: store, notch: notchSize(of: screen)))
    }

    private func targetScreen() -> NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func notchSize(of screen: NSScreen) -> CGSize {
        let top = screen.safeAreaInsets.top
        if top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return CGSize(width: screen.frame.width - left.width - right.width, height: top)
        }
        // Sin notch: una isla del alto de la barra de menús.
        return CGSize(width: 190, height: NSStatusBar.system.thickness)
    }

    private func frame(on screen: NSScreen) -> NSRect {
        NSRect(
            x: screen.frame.midX - panelSize.width / 2,
            y: screen.frame.maxY - panelSize.height,
            width: panelSize.width,
            height: panelSize.height
        )
    }

    /// ¿La app de delante ocupa la pantalla entera (pantalla completa)?
    private func isFullscreenAppInFront() -> Bool {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let screen = targetScreen().frame
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { return false }
            return abs((b["Width"] ?? 0) - screen.width) < 1 && abs((b["Height"] ?? 0) - screen.height) < 1
        }
    }

    /// ¿Está abierta la vista de todas las ventanas (Mission Control)? Mientras
    /// dura, WindowManager pone ventanas a todo el ancho por encima de las apps.
    /// No se mira la ventana del Dock: esa también sale al deslizar entre
    /// escritorios, y ahí la isla tiene que seguir fija.
    private func isWindowOverviewOpen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let width = targetScreen().frame.width
        return list.contains { w in
            guard w[kCGWindowOwnerName as String] as? String == "WindowManager",
                  let layer = w[kCGWindowLayer as String] as? Int, (1...20).contains(layer),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { return false }
            return (b["Width"] ?? 0) >= width - 1
        }
    }

    private var lastFullscreenCheck = Date.distantPast
    private var isHiddenForFullscreen = false
    private var lastOverviewCheck = Date.distantPast
    private var isOverviewOpen = false
    /// Tras cerrar esa vista, la isla no se abre hasta que el cursor salga de
    /// ella: los escritorios se eligen arriba, justo donde está la isla.
    private var waitsForPointerToLeave = false

    /// Con esa vista abierta la mascota sigue a la vista, pero la isla no se
    /// abre ni recibe clics (si estaba abierta, se recoge).
    private func checkOverview() {
        lastOverviewCheck = Date()
        let open = isWindowOverviewOpen()
        guard open != isOverviewOpen else { return }
        isOverviewOpen = open
        if open {
            leftAt = nil
            if store.isHovering {
                store.isHovering = false
                store.hoverChanged(false)
            }
        } else {
            waitsForPointerToLeave = true
        }
    }

    /// Con el cursor lejos se mira 10 veces por segundo; cerca de la isla, 30.
    private func watchPointer(every interval: TimeInterval) {
        guard hoverTimer?.timeInterval != interval else { return }
        hoverTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.trackPointer() }
        timer.tolerance = interval / 5
        hoverTimer = timer
    }

    /// La ventana es transparente y deja pasar el ratón salvo sobre la isla.
    private func trackPointer() {
        let pointer = NSEvent.mouseLocation, area = panel.frame
        let isNear = store.isHovering || (abs(pointer.x - area.midX) < 320 && area.maxY - pointer.y < 220 && area.maxY - pointer.y > -5)
        watchPointer(every: isNear ? 1.0 / 30 : 0.1)
        if Date().timeIntervalSince(lastFullscreenCheck) > 1 {
            lastFullscreenCheck = Date()
            let hide = store.hideInFullscreen && isFullscreenAppInFront()
            if hide != isHiddenForFullscreen {
                isHiddenForFullscreen = hide
                NSAnimationContext.runAnimationGroup { $0.duration = 0.25; panel.animator().alphaValue = hide ? 0 : 1 }
            }
        }
        // Lejos de la isla no importa si está abierto Mission Control.
        if isNear || isOverviewOpen, Date().timeIntervalSince(lastOverviewCheck) > 0.15 { checkOverview() }
        if isHiddenForFullscreen || isOverviewOpen {
            if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            return
        }
        let size = store.islandSize
        let f = panel.frame
        let rect = NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height)
            .insetBy(dx: -2, dy: -2)
        var inside = rect.contains(NSEvent.mouseLocation)
        if waitsForPointerToLeave {
            if inside { inside = false } else { waitsForPointerToLeave = false }
        }
        // Justo antes de abrirse se vuelve a mirar, por si el gesto acaba de empezar.
        if inside && !store.isHovering && !isOverviewOpen {
            checkOverview()
            if isOverviewOpen { inside = false }
        }
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }

        if inside {
            leftAt = nil
            if !store.isHovering {
                store.isHovering = true
                store.hoverChanged(true)
                store.acknowledgeFinished()
            }
        } else if store.isHovering {
            if let leftAt {
                if Date().timeIntervalSince(leftAt) > 0.25 {
                    store.isHovering = false
                    store.hoverChanged(false)
                    self.leftAt = nil
                }
            } else {
                leftAt = Date()
            }
        }
    }
}

// MARK: - Diagnóstico

/// Vuelca el árbol accesible de Claude Desktop a un archivo, para ajustar la
/// detección. Se lanza con `open -n "Claude Island.app" --args debug-ax`.
func runDebugAX() -> Never {
    var out = "trusted: \(AXIsProcessTrusted())\n"
    func attr(_ e: AXUIElement, _ n: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil
    }
    let target = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ChatWatcher.bundleId
    if let app = NSRunningApplication.runningApplications(withBundleIdentifier: target).first {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 1.5)
        var count = 0
        func walk(_ e: AXUIElement, _ depth: Int) {
            count += 1
            guard count < 40000, depth < 80 else { return }
            let role = attr(e, kAXRoleAttribute) as? String ?? "?"
            var bits: [String] = []
            for n in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute, "AXDOMIdentifier", "AXDOMClassList"] {
                if let v = attr(e, n) {
                    let str = (v as? String) ?? (v as? [String])?.joined(separator: ".") ?? ""
                    if !str.isEmpty { bits.append("\(n.replacingOccurrences(of: "AX", with: ""))=\(str.prefix(90))") }
                }
            }
            if let url = attr(e, "AXURL") { bits.append("URL=\(url)") }
            let interesting = role == "AXButton" || role == "AXWebArea" || role == "AXWindow" || role == "AXProgressIndicator"
                || bits.contains { $0.contains("%") || $0.lowercased().contains("stop") || $0.lowercased().contains("detener") }
            if interesting || CommandLine.arguments.contains("all") { out += String(repeating: " ", count: min(depth, 40)) + role + " " + bits.joined(separator: " | ") + "\n" }
            if role == "AXOpaqueProviderGroup" || role == "AXScrollArea" {
                var names: CFArray?
                AXUIElementCopyAttributeNames(e, &names)
                out += "  attrs: \((names as? [String])?.joined(separator: ",") ?? "-")\n"
                for n in ["AXContents", "AXVisibleChildren", "AXChildrenInNavigationOrder"] {
                    let kids = (attr(e, n) as? [AXUIElement]) ?? []
                    out += "  \(n): \(kids.count)\n"
                    for c in kids { walk(c, depth + 1) }
                }
            }
            for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, depth + 1) }
        }
        for n in [kAXWindowsAttribute, kAXChildrenAttribute, kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var v: AnyObject?
            let err = AXUIElementCopyAttributeValue(root, n as CFString, &v)
            out += "\(n): err=\(err.rawValue) count=\((v as? [AXUIElement])?.count ?? (v == nil ? -1 : 1))\n"
        }
        var wins = (attr(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        wins += ((attr(root, kAXChildrenAttribute) as? [AXUIElement]) ?? []).filter { attr($0, kAXRoleAttribute) as? String == "AXWindow" }
        for key in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = attr(root, key), CFGetTypeID(w) == AXUIElementGetTypeID() { wins.append(w as! AXUIElement) }
        }
        var seen: [AXUIElement] = []
        for w in wins where !seen.contains(where: { CFEqual($0, w) }) { seen.append(w); walk(w, 0) }
        out += "nodes: \(count)\n"
    } else {
        out += "Claude no está abierto\n"
    }
    try? out.write(to: Paths.root.appendingPathComponent("debug-ax.txt"), atomically: true, encoding: .utf8)
    exit(0)
}

/// Dibuja la mascota en sus cuatro estados (varios fotogramas) en un PNG.
@MainActor func renderMascot() -> Never {
    let states: [MascotState] = [.done, .asking, .error]
    let frames = [0, 3, 6, 9, 12, 15]
    let view = VStack(spacing: 6) {
        ForEach(0..<states.count, id: \.self) { i in
            HStack(spacing: 6) {
                ForEach(frames, id: \.self) { f in
                    Canvas { gc, _ in
                        for (r, row) in Mascot.sprite(states[i], frame: f).enumerated() {
                            for (c, ch) in row.enumerated() where ch != "." {
                                let color: Color = ["E", "K", "e"].contains(ch) ? .black : ch == "W" || ch == "T" || ch == "z" ? .white : ch == "Y" ? .yellow : ch == "G" ? .gray : ch == "R" ? .red : ch == "V" ? .green : ch == "O" ? .orange : Color(red: 0.851, green: 0.467, blue: 0.341)
                                gc.fill(Path(CGRect(x: c * 6, y: r * 6, width: 6, height: 6)), with: .color(color))
                            }
                        }
                    }
                    .frame(width: 72, height: 60)
                    .background(Color(white: 0.12))
                }
            }
        }
    }.padding(6).background(.black)
    let r = ImageRenderer(content: view)
    r.scale = 2
    if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
    exit(0)
}

/// Dibuja la isla desplegada con datos de ejemplo (el desenfoque es simulado).
@MainActor func renderIsland() -> Never {
    func shot(_ permission: Bool) -> some View {
        let store = Store()
        store.loadPreview(permission: permission)
        let notch = CGSize(width: 185, height: 32)
        return IslandView(store: store, notch: notch)
            .environment(\.isIslandPreview, true)
            .overlay(alignment: .top) {
                IslandShape(bottomRadius: 10, ear: 0).fill(.black).frame(width: notch.width, height: notch.height)
            }
            .frame(width: 500, height: 460, alignment: .top)
    }
    let view = HStack(spacing: 0) { shot(false); shot(true) }
        .background(LinearGradient(colors: [Color(red: 0.25, green: 0.45, blue: 0.75), Color(red: 0.75, green: 0.45, blue: 0.55), Color(red: 0.95, green: 0.7, blue: 0.45)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    let r = ImageRenderer(content: view)
    r.scale = 2
    if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
    exit(0)
}

/// Un GIF animado con todas las animaciones de la mascota, con su nombre.
@MainActor func renderGIF() -> Never {
    let states: [(MascotState, String)] = [
        (.idle, "Reposo"), (.thinking, "Pensando"), (.reading, "Leyendo"), (.writing, "Escribiendo"),
        (.commanding, "Comandos"), (.waving, "Saludando"), (.sleeping, "Dormida"), (.done, "Terminada"),
        (.asking, "Pide permiso"), (.error, "Error"), (.tired, "Agotada"),
    ]
    let px: CGFloat = 7
    func cell(_ state: MascotState, _ name: String, _ f: Int) -> some View {
        VStack(spacing: 10) {
            Canvas { gc, _ in
                for (r, row) in Mascot.sprite(state, frame: f).enumerated() {
                    for (c, ch) in row.enumerated() {
                        guard let color = Mascot.color(ch) else { continue }
                        var rect = CGRect(x: CGFloat(c) * px, y: CGFloat(r) * px, width: px, height: px)
                        if ch == "d" || ch == "z" { rect = rect.insetBy(dx: px * 0.2, dy: px * 0.2).offsetBy(dx: 0, dy: px * 0.2) }
                        if ch == "e" { rect = CGRect(x: rect.minX, y: rect.minY + px * 0.5, width: px, height: px * 0.4) }
                        gc.fill(Path(rect), with: .color(color))
                    }
                }
            }
            .frame(width: 12 * px, height: 10 * px)
            Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
        }
        .frame(width: 130, height: 120)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.09)))
    }
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[2]) as CFURL, "com.compuserve.gif" as CFString, 48, nil)!
    CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    for f in 0..<48 {
        let view = VStack(spacing: 10) {
            HStack(spacing: 10) { ForEach(0..<5, id: \.self) { i in cell(states[i].0, states[i].1, f) } }
            HStack(spacing: 10) { ForEach(5..<10, id: \.self) { i in cell(states[i].0, states[i].1, f) } }
            HStack(spacing: 10) { ForEach(10..<states.count, id: \.self) { i in cell(states[i].0, states[i].1, f) } }
        }
        .padding(14)
        .background(Color.black)
        let r = ImageRenderer(content: view)
        r.scale = 1
        if let img = r.cgImage {
            CGImageDestinationAddImage(dest, img, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.18]] as CFDictionary)
        }
    }
    CGImageDestinationFinalize(dest)
    exit(0)
}

// MARK: - Entrada

@main
struct ClaudeIslandMain {
    static func main() {
        switch CommandLine.arguments.dropFirst().first {
        case "hook": runHook()
        case "statusline": runStatusline()
        case "debug-ax": runDebugAX()
        case "render-mascot": renderMascot()
        case "render-island": renderIsland()
        case "login-refresh":
            LoginAgent.reinstall()
            exit(0)
        case "usage-cache":
            if let r = PlanUsageCache.shared.latest() {
                let f = DateFormatter(); f.dateFormat = "dd HH:mm:ss"
                func show(_ w: Usage.Window?) -> String { w.map { "\(Int($0.used)) %, renueva \($0.resetsAt.map(f.string) ?? "?")" } ?? "—" }
                print("medido \(f.string(from: r.at)) · 5 h: \(show(r.five)) · semana: \(show(r.week))")
            } else { print("sin dato en la caché") }
            exit(0)
        case "login-status":
            print(LoginAgent.isOn ? (LoginAgent.isLoaded ? "enabled" : "file only") : "off")
            exit(0)
        case "debug-browsers":
        let text = ChatWatcher().debugBrowsers()
        try? text.write(to: Paths.root.appendingPathComponent("debug-browsers.txt"), atomically: true, encoding: .utf8)
        exit(0)
    case "render-gif": renderGIF()
        default: break
        }

        // Una sola isla a la vez.
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id)
               .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            exit(0)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
