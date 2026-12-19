// Music Island: una isla dinámica a la derecha del notch del Mac con lo que
// suena en Spotify o en Música. Recogida es una píldora con la carátula y unas
// barras que bailan; al pasar el ratón se abre el reproductor completo.
//
// Convive con Claude Island: Claude Island anuncia su tamaño por una
// notificación distribuida y esta isla se coloca siempre a su derecha.

import AppKit
import CoreImage
import ServiceManagement
import SwiftUI

// MARK: - Reproductores

enum Player: String {
    case spotify, music

    var bundleID: String {
        switch self {
        case .spotify: return "com.spotify.client"
        case .music: return "com.apple.Music"
        }
    }

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Devuelve {estado, id, título, artista, álbum, duración en s, posición en s, url carátula}.
    var stateScript: String {
        switch self {
        case .spotify:
            return """
            tell application id "com.spotify.client"
                if player state is stopped then return {"stopped"}
                set s to "paused"
                if player state is playing then set s to "playing"
                set t to current track
                return {s, id of t, name of t, artist of t, album of t, (duration of t) / 1000, player position, artwork url of t}
            end tell
            """
        case .music:
            return """
            tell application id "com.apple.Music"
                if player state is stopped then return {"stopped"}
                set s to "paused"
                if player state is playing then set s to "playing"
                set t to current track
                return {s, persistent ID of t, name of t, artist of t, album of t, duration of t, player position, ""}
            end tell
            """
        }
    }

    func command(_ verb: String) -> String {
        "tell application id \"\(bundleID)\" to \(verb)"
    }
}

struct Track: Equatable {
    var player: Player
    var id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var artworkURL: String
}

// MARK: - Estado

final class NowPlaying: ObservableObject {
    @Published private(set) var track: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var artwork: NSImage?
    @Published private(set) var accent = Color.white
    @Published private(set) var lastPlayedAt = Date.distantPast
    private(set) var position: Double = 0
    private(set) var positionAt = Date()

    @Published var isHovering = false
    @Published private(set) var peekUntil: Date?
    @Published private(set) var claudeWidth: CGFloat = 0
    @Published var now = Date()

    @Published var peekOnChange = pref("peekOnChange", true) { didSet { save("peekOnChange", peekOnChange) } }
    @Published var hideInFullscreen = pref("hideInFullscreen", true) { didSet { save("hideInFullscreen", hideInFullscreen) } }

    /// AppleScript siempre desde la misma cola: NSAppleScript no admite dos a la vez.
    private let queue = DispatchQueue(label: "music-island.applescript")
    private var pollTimer: Timer?
    private var artworkFor = ""

    var isVisible: Bool {
        guard track != nil else { return false }
        return isPlaying || now.timeIntervalSince(lastPlayedAt) < 600
    }

    var isExpanded: Bool {
        guard isVisible else { return false }
        if isHovering { return true }
        if let p = peekUntil, p > now { return true }
        return false
    }

    func position(at date: Date) -> Double {
        guard let t = track else { return 0 }
        let p = isPlaying ? position + date.timeIntervalSince(positionAt) : position
        return min(max(0, p), max(t.duration, 0))
    }

    // MARK: Sondeo

    func start() {
        poll()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.now = Date()
            self.poll()
            // Si Claude Island se cierra de golpe, deja su hueco libre.
            if self.claudeWidth > 0,
               NSRunningApplication.runningApplications(withBundleIdentifier: "local.claude-island").isEmpty {
                self.claudeWidth = 0
            }
        }
        // Avisos al instante cuando cambia la canción o se pausa.
        let dnc = DistributedNotificationCenter.default()
        for name in ["com.spotify.client.PlaybackStateChanged", "com.apple.Music.playerInfo"] {
            dnc.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in self?.poll() }
        }
        // Claude Island dice cuánto ocupa; se le pregunta al arrancar.
        dnc.addObserver(forName: .init("local.claude-island.geometry"), object: nil, queue: .main) { [weak self] n in
            let w = (n.userInfo?["width"] as? NSNumber)?.doubleValue ?? 0
            self?.claudeWidth = CGFloat(w)
        }
        dnc.postNotificationName(.init("local.claude-island.ping"), object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func poll() {
        // Nunca se abre un reproductor que no esté ya abierto.
        let players = [Player.spotify, .music].filter(\.isRunning)
        queue.async { [weak self] in
            var results: [(Player, NSAppleEventDescriptor)] = []
            for p in players {
                var err: NSDictionary?
                if let d = NSAppleScript(source: p.stateScript)?.executeAndReturnError(&err), err == nil {
                    results.append((p, d))
                }
            }
            DispatchQueue.main.async { self?.apply(results) }
        }
    }

    private func apply(_ results: [(Player, NSAppleEventDescriptor)]) {
        func parse(_ p: Player, _ d: NSAppleEventDescriptor) -> (Track, Bool, Double)? {
            guard d.numberOfItems >= 8, let state = d.atIndex(1)?.stringValue, state != "stopped" else { return nil }
            let t = Track(
                player: p,
                id: d.atIndex(2)?.stringValue ?? "",
                title: d.atIndex(3)?.stringValue ?? "",
                artist: d.atIndex(4)?.stringValue ?? "",
                album: d.atIndex(5)?.stringValue ?? "",
                duration: d.atIndex(6)?.doubleValue ?? 0,
                artworkURL: d.atIndex(8)?.stringValue ?? ""
            )
            return (t, state == "playing", d.atIndex(7)?.doubleValue ?? 0)
        }
        let parsed = results.compactMap { parse($0.0, $0.1) }
        // Manda el que suena; si ninguno suena, el que ya se mostraba.
        let pick = parsed.first(where: { $0.1 })
            ?? parsed.first(where: { $0.0.player == track?.player })
            ?? parsed.first

        guard let (t, playing, pos) = pick else {
            if track != nil { track = nil; isPlaying = false; artwork = nil }
            return
        }
        let changed = t.id != track?.id || t.player != track?.player
        if changed && track != nil && peekOnChange && playing { peek() }
        if t != track { track = t }
        if playing != isPlaying { isPlaying = playing }
        if playing { lastPlayedAt = Date() }
        // Solo se corrige la posición si se desvía (evita saltitos en la barra).
        if changed || !playing || abs(position(at: Date()) - pos) > 1.5 {
            position = pos
            positionAt = Date()
            objectWillChange.send()
        }
        if artworkFor != "\(t.player.rawValue):\(t.id)" {
            artworkFor = "\(t.player.rawValue):\(t.id)"
            loadArtwork(for: t)
        }
    }

    private func peek() {
        let until = Date().addingTimeInterval(3.5)
        peekUntil = until
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.6) { [weak self] in
            self?.now = Date()
            if self?.peekUntil == until { self?.peekUntil = nil }
        }
    }

    private func loadArtwork(for t: Track) {
        let key = artworkFor
        let done: (NSImage?) -> Void = { [weak self] img in
            DispatchQueue.main.async {
                guard let self, self.artworkFor == key else { return }
                self.artwork = img
                self.accent = img.flatMap(Self.accentColor) ?? .white
            }
        }
        switch t.player {
        case .spotify:
            guard let url = URL(string: t.artworkURL), !t.artworkURL.isEmpty else { return done(nil) }
            URLSession.shared.dataTask(with: url) { data, _, _ in done(data.flatMap(NSImage.init(data:))) }.resume()
        case .music:
            queue.async {
                let src = """
                tell application id "com.apple.Music"
                    try
                        return raw data of artwork 1 of current track
                    on error
                        return data of artwork 1 of current track
                    end try
                end tell
                """
                var err: NSDictionary?
                let d = NSAppleScript(source: src)?.executeAndReturnError(&err)
                done(d.flatMap { NSImage(data: $0.data) })
            }
        }
    }

    /// El color medio de la carátula, avivado para que luzca sobre negro.
    private static func accentColor(_ image: NSImage) -> Color? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let ci = CIImage(cgImage: cg)
        guard let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent),
        ]), let out = filter.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        CIContext(options: [.workingColorSpace: NSNull()]).render(
            out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8, colorSpace: nil
        )
        let ns = NSColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.usingColorSpace(.deviceRGB)?.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // Carátulas casi grises: blanco suave, como en el iPhone.
        if s < 0.12 { return Color(white: 0.92) }
        return Color(hue: h, saturation: min(1, s * 1.25), brightness: max(0.78, b))
    }

    // MARK: Controles

    func send(_ verb: String) {
        guard let p = track?.player else { return }
        let src = p.command(verb)
        queue.async { [weak self] in
            var err: NSDictionary?
            NSAppleScript(source: src)?.executeAndReturnError(&err)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self?.poll() }
        }
    }

    func togglePlay() {
        // Respuesta inmediata en la isla; el sondeo lo confirma enseguida.
        position = position(at: Date())
        positionAt = Date()
        isPlaying.toggle()
        if isPlaying { lastPlayedAt = Date() }
        send("playpause")
    }

    func seek(to seconds: Double) {
        position = seconds
        positionAt = Date()
        objectWillChange.send()
        send("set player position to \(String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), seconds))")
    }

    func openPlayer() {
        guard let p = track?.player,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: p.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    private static func pref(_ key: String, _ def: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? def
    }
    private func save(_ key: String, _ v: Bool) { UserDefaults.standard.set(v, forKey: key) }
}

// MARK: - Medidas

/// Dónde va la isla, en coordenadas de la pantalla.
struct Layout {
    var notchRight: CGFloat   // borde derecho del notch
    var notchHeight: CGFloat
    var screenTop: CGFloat
    var screenRight: CGFloat
    var center: CGFloat

    static let gap: CGFloat = 8
    static let top: CGFloat = 3
    var pill: CGSize { CGSize(width: 86, height: notchHeight - Layout.top * 2) }
    static let card = CGSize(width: 312, height: 134)

    /// Borde izquierdo: tras el notch o tras Claude Island, lo que quede más a la derecha.
    func islandX(claudeWidth: CGFloat) -> CGFloat {
        max(notchRight, center + claudeWidth / 2) + Layout.gap
    }
}

// MARK: - Vistas

struct Bars: View {
    let playing: Bool
    let color: Color
    var height: CGFloat = 14
    var barWidth: CGFloat = 3

    private let speeds: [Double] = [5.1, 7.3, 4.2, 6.6]
    private let phases: [Double] = [0, 1.3, 2.4, 0.7]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !playing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: barWidth * 0.75) {
                ForEach(0..<4, id: \.self) { i in
                    let v = playing
                        ? 0.3 + 0.7 * abs(sin(t * speeds[i] + phases[i]) * 0.65 + sin(t * speeds[i] * 0.37 + phases[i] * 2) * 0.35)
                        : 0.22
                    Capsule()
                        .fill(color)
                        .frame(width: barWidth, height: max(barWidth, height * v))
                }
            }
            .frame(height: height)
        }
    }
}

struct Artwork: View {
    let image: NSImage?
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color(white: 0.18)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.45, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

struct ProgressRow: View {
    @ObservedObject var np: NowPlaying
    @State private var dragging: Double?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let dur = max(np.track?.duration ?? 0, 0.01)
            let pos = dragging ?? np.position(at: ctx.date)
            HStack(spacing: 8) {
                Text(Self.time(pos)).frame(width: 34, alignment: .leading)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.18))
                        Capsule().fill(.white.opacity(0.85))
                            .frame(width: max(4, g.size.width * pos / dur))
                    }
                    .frame(height: dragging == nil ? 4 : 6)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in dragging = min(max(0, v.location.x / g.size.width), 1) * dur }
                        .onEnded { _ in
                            if let d = dragging { np.seek(to: d) }
                            dragging = nil
                        })
                }
                .frame(height: 12)
                .animation(.easeOut(duration: 0.15), value: dragging == nil)
                Text("-" + Self.time(max(0, dur - pos))).frame(width: 38, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
    }

    static func time(_ s: Double) -> String {
        let t = Int(s.rounded(.down))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

struct ControlButton: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size * 2.2, height: size * 1.8)
                .background(Circle().fill(.white.opacity(hover ? 0.12 : 0)).frame(width: size * 2, height: size * 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .onHover { hover = $0 }
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

struct IslandView: View {
    @ObservedObject var np: NowPlaying
    let layout: Layout
    /// Borde izquierdo del panel en la pantalla.
    let panelX: CGFloat

    private var size: CGSize { np.isExpanded ? Layout.card : layout.pill }
    private var radius: CGFloat { np.isExpanded ? 26 : layout.pill.height / 2 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if np.isVisible {
                island
                    .offset(x: layout.islandX(claudeWidth: np.claudeWidth) - panelX, y: Layout.top)
                    .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .leading)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: np.isExpanded)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: np.claudeWidth)
        .animation(.easeInOut(duration: 0.3), value: np.isVisible)
    }

    private var island: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.black)
            if np.isExpanded {
                expanded.transition(.asymmetric(
                    insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.08)),
                    removal: .opacity.animation(.easeIn(duration: 0.1))
                ))
            } else {
                compact.transition(.opacity.animation(.easeInOut(duration: 0.15)))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .shadow(color: .black.opacity(np.isExpanded ? 0.45 : 0), radius: 16, y: 6)
        .contextMenu {
            Toggle("Asomarse al cambiar de canción", isOn: $np.peekOnChange)
            Toggle("Ocultar en pantalla completa", isOn: $np.hideInFullscreen)
            Divider()
            Toggle("Abrir al iniciar sesión", isOn: Binding(
                get: { SMAppService.mainApp.status == .enabled },
                set: { on in try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
            ))
            Divider()
            Button("Salir de Music Island") { NSApp.terminate(nil) }
        }
    }

    /// Recogida: carátula a la izquierda y barras a la derecha.
    private var compact: some View {
        let h = layout.pill.height
        return HStack(spacing: 0) {
            Artwork(image: np.artwork, size: h - 8, radius: (h - 8) * 0.28)
            Spacer(minLength: 0)
            Bars(playing: np.isPlaying, color: np.accent, height: h * 0.5, barWidth: 2.5)
        }
        .padding(.horizontal, 5)
        .padding(.trailing, 5)
        .frame(width: layout.pill.width, height: h)
    }

    /// Abierta: el reproductor completo.
    private var expanded: some View {
        let t = np.track
        return VStack(spacing: 10) {
            HStack(spacing: 12) {
                Artwork(image: np.artwork, size: 46, radius: 10)
                    .onTapGesture { np.openPlayer() }
                VStack(alignment: .leading, spacing: 2) {
                    Text(t?.title ?? "")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(t?.artist ?? "")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { np.openPlayer() }
                Bars(playing: np.isPlaying, color: np.accent, height: 16, barWidth: 3)
            }
            ProgressRow(np: np)
            HStack(spacing: 26) {
                ControlButton(symbol: "backward.fill", size: 15) { np.send("previous track") }
                ControlButton(symbol: np.isPlaying ? "pause.fill" : "play.fill", size: 21) { np.togglePlay() }
                    .contentTransition(.symbolEffect(.replace))
                ControlButton(symbol: "forward.fill", size: 15) { np.send("next track") }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .frame(width: Layout.card.width, height: Layout.card.height, alignment: .top)
    }
}

// MARK: - Ventana

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let np = NowPlaying()
    private var panel: IslandPanel!
    private var layout: Layout!
    private var timer: Timer?
    private var enteredAt: Date?
    private var leftAt: Date?
    private var hiddenForFullscreen = false
    private var lastFullscreenCheck = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !UserDefaults.standard.bool(forKey: "loginItemOffered") {
            try? SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "loginItemOffered")
        }
        panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Justo por debajo de Claude Island (+3): si algún día se tocan, manda Claude.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        place()
        panel.orderFrontRegardless()

        np.start()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.place() }
    }

    private func targetScreen() -> NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func place() {
        let s = targetScreen()
        let f = s.frame
        var notchRight = f.midX + 95
        var notchH = NSStatusBar.system.thickness
        if s.safeAreaInsets.top > 0, let right = s.auxiliaryTopRightArea {
            notchRight = f.maxX - right.width
            notchH = s.safeAreaInsets.top
        }
        layout = Layout(notchRight: notchRight, notchHeight: notchH, screenTop: f.maxY, screenRight: f.maxX, center: f.midX)
        // Panel transparente desde el notch hasta el borde: la isla se mueve dentro.
        let rect = NSRect(x: notchRight, y: f.maxY - 240, width: f.maxX - notchRight, height: 240)
        panel.setFrame(rect, display: true)
        panel.contentView = NSHostingView(rootView: IslandView(np: np, layout: layout, panelX: rect.minX))
    }

    /// Lo que la isla ocupa ahora en la pantalla, o nada si está escondida.
    private var islandRect: NSRect? {
        guard np.isVisible, !hiddenForFullscreen else { return nil }
        let size = np.isExpanded ? Layout.card : layout.pill
        let x = layout.islandX(claudeWidth: np.claudeWidth)
        return NSRect(x: x, y: layout.screenTop - Layout.top - size.height, width: size.width, height: size.height)
    }

    private func tick() {
        if Date().timeIntervalSince(lastFullscreenCheck) > 1 {
            lastFullscreenCheck = Date()
            let hide = np.hideInFullscreen && isFullscreenAppInFront()
            if hide != hiddenForFullscreen {
                hiddenForFullscreen = hide
                NSAnimationContext.runAnimationGroup { $0.duration = 0.25; panel.animator().alphaValue = hide ? 0 : 1 }
            }
        }
        guard let rect = islandRect?.insetBy(dx: -2, dy: -2) else {
            panel.ignoresMouseEvents = true
            if np.isHovering { np.isHovering = false }
            return
        }
        let inside = rect.contains(NSEvent.mouseLocation)
        panel.ignoresMouseEvents = !inside
        if inside {
            leftAt = nil
            // Un instante de espera para no abrirse al cruzar la barra de menús.
            if enteredAt == nil { enteredAt = Date() }
            if !np.isHovering, Date().timeIntervalSince(enteredAt!) > 0.12 { np.isHovering = true }
        } else {
            enteredAt = nil
            if np.isHovering {
                if leftAt == nil { leftAt = Date() }
                if Date().timeIntervalSince(leftAt!) > 0.3 { np.isHovering = false; leftAt = nil }
            }
        }
    }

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
}

@main
enum MusicIslandApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
