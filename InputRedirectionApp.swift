// Multi-3DS input redirection client for iOS 17+
// Packet format follows TuxSH's InputRedirectionClient-Qt: 20 bytes, UDP port 4950
import SwiftUI
import Combine
import Network
import GameController

struct Console: Identifiable, Codable {
    var id = UUID()
    var ip: String
    var on = true
    var player: UUID?      // nil = driven by every controller
}

// One per controller
struct Player: Identifiable, Codable {
    var id = UUID()
    var mapping: [Int] = defaultMap
    var turbo: [Int] = []
    var rate: Double = 10
}

// What is being pressed right now
struct PadState {
    var out: Int = 0
    var lx: Float = 0, ly: Float = 0, rx: Float = 0, ry: Float = 0
    var touch: UInt32?      // 3DS touch screen word, nil = not touched

    mutating func merge(_ o: PadState) {
        out |= o.out
        if touch == nil { touch = o.touch }
        if lx == 0 && ly == 0 { lx = o.lx; ly = o.ly }
        if rx == 0 && ry == 0 { rx = o.rx; ry = o.ry }
    }
}

// 3DS outputs. A button's position in this list is its bit number
let outputNames: [String] = ["A","B","Select","Start","Right","Left","Up","Down",
                             "R","L","X","Y","ZR","ZL","Home","Power"]

// Controller inputs, named by position, with their default 3DS output
let inputNames: [String] = ["Right face","Bottom face","Top face","Left face","Minus/Select","Plus/Start",
                            "D-pad Right","D-pad Left","D-pad Up","D-pad Down",
                            "R","L","ZR","ZL","L3","R3"]
let defaultMap: [Int] = [0, 1, 10, 11, 2, 3, 4, 5, 6, 7, 8, 9, 12, 13, 14, 15]

struct Shortcut: Identifiable, Codable {
    var id = UUID()
    var name: String
    var mask: Int
    var colour: Int?      // optional so shortcuts saved earlier still load
    var turbo: Bool?
    var hold: Bool?
}

let tileColours: [Color] = [.blue, .red, .green, .orange, .purple, .pink, .teal, .gray]

@MainActor
final class Hub: ObservableObject {
    @Published var consoles: [Console] = Hub.load() {
        didSet { save() }
    }
    @Published var players: [Player] = Hub.loadPlayers() {
        didSet {
            let data: Data? = try? JSONEncoder().encode(players)
            UserDefaults.standard.set(data, forKey: "players")
        }
    }
    @Published var padNames: [UUID: String] = [:]
    @Published var assigning: UUID?
    private var pads: [UUID: GCController] = [:]
    @Published var status: [String: String] = [:]
    private var links: [String: NWConnection] = [:]
    @Published var rawInput = ""
    @Published var sentOutput = ""
    private var testBits: UInt32 = 0
    @Published private(set) var special: UInt32 = 0   // Home = 1, Power = 2, long Power = 4

    @Published var shortcuts: [Shortcut] = Hub.loadShortcuts() {
        didSet {
            let data: Data? = try? JSONEncoder().encode(shortcuts)
            UserDefaults.standard.set(data, forKey: "shortcuts")
        }
    }
    @Published private(set) var activeShortcut: UUID?
    private var shortcutMask: Int = 0

    @Published private(set) var turboShortcut: UUID?
    @Published var held: Set<UUID> = []

    func stopToggles() {
        turboShortcut = nil
        held = []
    }

    private static func loadPlayers() -> [Player] {
        if let data: Data = UserDefaults.standard.data(forKey: "players") {
            let saved: [Player]? = try? JSONDecoder().decode([Player].self, from: data)
            if let saved, !saved.isEmpty { return saved }
        }
        var first = Player()      // carry over settings from the single-controller version
        let map = UserDefaults.standard.array(forKey: "mapping") as? [Int]
        if let map, map.count == defaultMap.count { first.mapping = map }
        first.turbo = UserDefaults.standard.array(forKey: "turboInputs") as? [Int] ?? []
        first.rate = UserDefaults.standard.object(forKey: "turboRate") as? Double ?? 10
        return [first]
    }

    private static func loadShortcuts() -> [Shortcut] {
        // L + R + Start + Select
        let mask: Int = (1 << 9) | (1 << 8) | (1 << 3) | (1 << 2)
        let reset = Shortcut(name: "Soft reset", mask: mask)
        guard let data: Data = UserDefaults.standard.data(forKey: "shortcuts") else { return [reset] }
        let saved: [Shortcut]? = try? JSONDecoder().decode([Shortcut].self, from: data)
        return saved ?? [reset]
    }

    private func turboOn(_ rate: Double) -> Bool {
        let halves = Int(Date().timeIntervalSinceReferenceDate * rate * 2)
        return halves % 2 == 0
    }

    func removePlayer(_ id: UUID) {
        for i in consoles.indices where consoles[i].player == id { consoles[i].player = nil }
        players.removeAll { $0.id == id }
        pads[id] = nil
    }

    private func updatePads() {
        let connected = GCController.controllers()
        pads = pads.filter { entry in connected.contains { $0 === entry.value } }
        // "Assign": the next controller with a button held goes to that player
        if let id = assigning, let pad = connected.first(where: { c in
            c.physicalInputProfile.buttons.values.contains { $0.isPressed } }) {
            pads = pads.filter { $0.value !== pad }
            pads[id] = pad
            assigning = nil
        }
        // Anyone without a controller takes a spare one
        for player in players where pads[player.id] == nil && assigning != player.id {
            pads[player.id] = connected.first { c in !pads.values.contains { $0 === c } }
        }
        let names: [UUID: String] = pads.mapValues { $0.vendorName ?? "Controller" }
        if names != padNames { padNames = names }
    }

    func run(_ shortcut: Shortcut) {
        if shortcut.hold == true {       // tap to hold down, tap again to let go
            if held.remove(shortcut.id) == nil { held.insert(shortcut.id) }
            return
        }
        if shortcut.turbo == true {      // tap to start, tap again to stop
            turboShortcut = turboShortcut == shortcut.id ? nil : shortcut.id
            return
        }
        Task {
            activeShortcut = shortcut.id
            shortcutMask = shortcut.mask
            try? await Task.sleep(for: .milliseconds(400))
            shortcutMask = 0
            activeShortcut = nil
        }
    }

    init() {
        // Swift Playground isn't treated as the front app, so ask for input anyway
        GCController.shouldMonitorBackgroundEvents = true
    }

    private static func load() -> [Console] {
        guard let data: Data = UserDefaults.standard.data(forKey: "consoles") else { return [] }
        let saved: [Console]? = try? JSONDecoder().decode([Console].self, from: data)
        return saved ?? []
    }

    private func save() {
        let data: Data? = try? JSONEncoder().encode(consoles)
        UserDefaults.standard.set(data, forKey: "consoles")
    }

    func tick() {
        updatePads()
        var states: [UUID: PadState] = [:]
        for player in players { states[player.id] = read(pads[player.id]?.extendedGamepad, player) }

        var extra = PadState()      // on-screen shortcuts go to every console
        extra.out = shortcutMask
        if turboOn(players.first?.rate ?? 10),
           let running = shortcuts.first(where: { $0.id == turboShortcut }), running.turbo == true {
            extra.out |= running.mask
        }

        for item in shortcuts where item.hold == true && held.contains(item.id) {
            extra.out |= item.mask
        }

        var sending: [String] = []
        for c in consoles where c.on {
            var state = extra
            for player in players where c.player == nil || c.player == player.id {
                state.merge(states[player.id] ?? PadState())
            }
            send(encode(state), to: c.ip)
            let names: [String] = outputNames.indices.filter { state.out & (1 << $0) != 0 }.map { outputNames[$0] }
            let touched: String = state.touch.map { " touch " + String($0, radix: 16) } ?? ""
            sending.append(c.ip + ": " + names.joined(separator: ", ") + touched)
        }
        report(sending)
    }

    func testA() {
        Task {
            testBits = 1
            try? await Task.sleep(for: .milliseconds(300))
            testBits = 0
        }
    }

    // What each controller reports, and what each console is sent
    private func report(_ sending: [String]) {
        var lines: [String] = []
        for (n, player) in players.enumerated() {
            var pressed: [String] = []
            if let buttons = pads[player.id]?.physicalInputProfile.buttons {
                for (name, button) in buttons where button.isPressed { pressed.append(name) }
            }
            lines.append("Controller \(n + 1) reads: " + pressed.sorted().joined(separator: ", "))
        }
        let raw: String = lines.joined(separator: "\n") + "\nPads found: \(GCController.controllers().count)"
        let out: String = sending.joined(separator: "\n")
        if raw != rawInput { rawInput = raw }
        if out != sentOutput { sentOutput = out }
    }

    func setOn(_ id: UUID, _ on: Bool) {
        guard let i = consoles.firstIndex(where: { $0.id == id }) else { return }
        consoles[i].on = on
        if !on { release(consoles[i].ip) }
    }

    func remove(_ id: UUID) {
        guard let i = consoles.firstIndex(where: { $0.id == id }) else { return }
        release(consoles[i].ip)
        consoles.remove(at: i)
    }

    func pulse(_ bit: UInt32) {
        Task {
            special |= bit
            try? await Task.sleep(for: .milliseconds(300))
            special &= ~bit
        }
    }

    // Send "nothing pressed" so a console is never left with a stuck input
    func release(_ ip: String) {
        let words: [UInt32] = [0xFFF, 0x2000000, 0x7FF7FF, 0x80800081, 0]
        let idle: Data = words.map(\.littleEndian).withUnsafeBufferPointer { Data(buffer: $0) }
        for _ in 0..<3 { send(idle, to: ip) }
    }

    func releaseAll() {
        for c in consoles { release(c.ip) }
    }

    func reconnect() {
        links.values.forEach { $0.cancel() }
        links = [:]
    }

    private func send(_ data: Data, to ip: String) {
        if links[ip] == nil {
            let link = NWConnection(host: NWEndpoint.Host(ip), port: 4950, using: .udp)
            link.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    if case .cancelled = state { return }
                    self?.status[ip] = "\(state)"
                    if case .failed = state { self?.links[ip] = nil }   // retry
                }
            }
            link.start(queue: .main)
            links[ip] = link
        }
        links[ip]?.send(content: data, completion: .idempotent)
    }

    private func read(_ pad: GCExtendedGamepad?, _ player: Player) -> PadState {
        var state = PadState()
        guard let p = pad else { return state }
        let firing: Bool = turboOn(player.rate)
        // Same order as inputNames
        let inputs: [GCControllerButtonInput?] = [
            p.buttonB, p.buttonA, p.buttonY, p.buttonX, p.buttonOptions, p.buttonMenu,
            p.dpad.right, p.dpad.left, p.dpad.up, p.dpad.down,
            p.rightShoulder, p.leftShoulder, p.rightTrigger, p.leftTrigger,
            p.leftThumbstickButton, p.rightThumbstickButton]
        for (i, input) in inputs.enumerated() where input?.isPressed == true {
            let target: Int = player.mapping[i]
            if target >= 0 && (firing || !player.turbo.contains(i)) { state.out |= 1 << target }
        }
        state.touch = touch(p)
        state.lx = dead(p.leftThumbstick.xAxis.value)
        state.ly = dead(p.leftThumbstick.yAxis.value)
        state.rx = dead(p.rightThumbstick.xAxis.value)
        state.ry = dead(p.rightThumbstick.yAxis.value)
        return state
    }

    // Click the touchpad to touch the 3DS screen at the finger's position
    private func touch(_ pad: GCExtendedGamepad) -> UInt32? {
        var surface: GCControllerDirectionPad?
        var click: GCControllerButtonInput?
        if let ds4 = pad as? GCDualShockGamepad {
            surface = ds4.touchpadPrimary
            click = ds4.touchpadButton
        } else if let ds5 = pad as? GCDualSenseGamepad {
            surface = ds5.touchpadPrimary
            click = ds5.touchpadButton
        }
        guard let surface, click?.isPressed == true else { return nil }
        let half: Float = 2047.5
        let x: UInt32 = clamp((surface.xAxis.value + 1) * half, 4095)
        let y: UInt32 = clamp((1 - surface.yAxis.value) * half, 4095)
        return (1 << 24) | (y << 12) | x
    }

    private func encode(_ state: PadState) -> Data {
        var hid: UInt32 = 0xFFF              // buttons are active-low
        var circle: UInt32 = 0x7FF7FF
        var cstick: UInt32 = 0x80800081
        if state.lx != 0 || state.ly != 0 {
            let range: Float = 1488
            let centre: Float = 2048
            let px: UInt32 = clamp(state.lx * range + centre, 4095)
            let py: UInt32 = clamp(state.ly * range + centre, 4095)
            circle = (py << 12) | px
        }
        hid &= ~UInt32(state.out & 0xFFF)
        hid &= ~testBits
        let ir: UInt32 = UInt32((state.out >> 12) & 3) << 1     // ZR = 2, ZL = 4
        if state.rx != 0 || state.ry != 0 || ir != 0 {
            let k: Float = 89.8                  // C-stick is rotated 45 degrees
            let centre: Float = 128
            let px: UInt32 = clamp((state.rx + state.ry) * k + centre, 255)
            let py: UInt32 = clamp((state.ry - state.rx) * k + centre, 255)
            let high: UInt32 = (py << 24) | (px << 16)
            let low: UInt32 = (ir << 8) | 0x81
            cstick = high | low
        }
        let extra: UInt32 = special | UInt32((state.out >> 14) & 3)   // Home, Power
        let words: [UInt32] = [hid, state.touch ?? 0x2000000, circle, cstick, extra]
        return words.map(\.littleEndian).withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func dead(_ v: Float) -> Float { abs(v) < 0.12 ? 0 : v }
    private func clamp(_ v: Float, _ top: Float) -> UInt32 { UInt32(min(max(v, 0), top)) }
}

// Pop-up number pad, also driven by a Bluetooth keyboard
struct Keypad: View {
    @Binding var text: String
    let add: () -> Void
    private let rows: [[String]] = [["1","2","3"], ["4","5","6"], ["7","8","9"], [".","0","⌫"]]

    var body: some View {
        VStack {
            Text(text.isEmpty ? "Enter IP address" : text).font(.title2.monospacedDigit())
            ForEach(rows, id: \.self) { row in
                HStack {
                    ForEach(row, id: \.self) { key in button(key) }
                }
            }
            Button(action: add) { Text("Add").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(width: 280)
    }

    private func button(_ key: String) -> some View {
        Button { press(key) } label: {
            Text(key).font(.title2).frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.bordered)
    }

    private func press(_ key: String) {
        if key != "⌫" { text += key }
        else if !text.isEmpty { text.removeLast() }
    }
}

// Fills the button while pressed, and while the input is being sent
struct LitButton: ButtonStyle {
    let lit: Bool

    func makeBody(configuration: Configuration) -> some View {
        let on: Bool = lit || configuration.isPressed
        return configuration.label
            .frame(maxWidth: .infinity, minHeight: 36)
            .foregroundStyle(on ? Color.white : Color.accentColor)
            .background(on ? Color.accentColor : Color.accentColor.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 10))
    }
}

// Stream deck style key: shrinks and gets a border while pressed or sending
struct TileStyle: ButtonStyle {
    let colour: Color
    let lit: Bool

    func makeBody(configuration: Configuration) -> some View {
        let on: Bool = lit || configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: 14)
        return configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.6)
            .foregroundStyle(.white)
            .padding(6)
            .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 90)
            .background(colour, in: shape)
            .brightness(on ? 0.2 : 0)
            .overlay(shape.strokeBorder(Color.primary, lineWidth: on ? 4 : 0))
            .scaleEffect(on ? 0.93 : 1)
    }
}

// Send gamepad presses to GameController, not to SwiftUI's buttons and menus
struct ClaimGamepad: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.handlesGameControllerEvents(matching: .gamepad)
        } else {
            content
        }
    }
}

struct RemapView: View {
    @ObservedObject var hub: Hub
    let id: UUID
    private var n: Int { hub.players.firstIndex { $0.id == id } ?? 0 }

    var body: some View {
        List {
            ForEach(inputNames.indices, id: \.self) { i in
                Picker(inputNames[i], selection: $hub.players[n].mapping[i]) {
                    Text("Nothing").tag(-1)
                    ForEach(outputNames.indices, id: \.self) { o in Text(outputNames[o]).tag(o) }
                }
            }
            Button("Reset to defaults") { hub.players[n].mapping = defaultMap }
        }
        .navigationTitle("Remap: controller \(n + 1)")
    }
}

struct TurboView: View {
    @ObservedObject var hub: Hub
    let id: UUID
    private var n: Int { hub.players.firstIndex { $0.id == id } ?? 0 }

    var body: some View {
        List {
            Section("Fire rate") {
                Text("\(Int(hub.players[n].rate)) presses per second")
                Slider(value: $hub.players[n].rate, in: 4...12, step: 1)
            }
            Section("Repeat while held") {
                ForEach(inputNames.indices, id: \.self) { i in
                    Toggle(inputNames[i], isOn: Binding(
                        get: { hub.players[n].turbo.contains(i) },
                        set: { on in
                            hub.players[n].turbo.removeAll { $0 == i }
                            if on { hub.players[n].turbo.append(i) }
                        }))
                }
            }
            Button("Turn all turbo off") { hub.players[n].turbo = [] }
        }
        .navigationTitle("Turbo: controller \(n + 1)")
    }
}

struct NewShortcutView: View {
    @ObservedObject var hub: Hub
    @Environment(\.dismiss) private var dismiss
    let existing: Shortcut?
    @State private var name: String
    @State private var mask: Int
    @State private var colour: Int
    @State private var mode: Int      // 0 tap, 1 turbo, 2 hold

    init(hub: Hub, existing: Shortcut? = nil) {
        self.hub = hub
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _mask = State(initialValue: existing?.mask ?? 0)
        _colour = State(initialValue: existing?.colour ?? 0)
        _mode = State(initialValue: existing?.hold == true ? 2 : (existing?.turbo == true ? 1 : 0))
    }

    var body: some View {
        NavigationStack {
            List {
                TextField("Name (optional)", text: $name)
                Picker("Mode", selection: $mode) {
                    Text("Tap").tag(0)
                    Text("Turbo").tag(1)
                    Text("Hold").tag(2)
                }
                .pickerStyle(.segmented)
                HStack {
                    ForEach(tileColours.indices, id: \.self) { i in
                        Button { colour = i } label: {
                            Circle().fill(tileColours[i]).frame(height: 32)
                                .overlay {
                                    if colour == i { Image(systemName: "checkmark").foregroundStyle(.white) }
                                }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                ForEach(outputNames.indices, id: \.self) { i in
                    Toggle(outputNames[i], isOn: Binding(
                        get: { mask & (1 << i) != 0 },
                        set: { on in if on { mask |= 1 << i } else { mask &= ~(1 << i) } }))
                }
            }
            .navigationTitle(existing == nil ? "New shortcut" : "Edit shortcut")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(mask == 0)
                }
            }
        }
    }

    private func save() {
        let picked: [String] = outputNames.indices.filter { mask & (1 << $0) != 0 }.map { outputNames[$0] }
        let title: String = name.isEmpty ? picked.joined(separator: " + ") : name
        if let i = hub.shortcuts.firstIndex(where: { $0.id == existing?.id }) {
            hub.shortcuts[i].name = title
            hub.shortcuts[i].mask = mask
            hub.shortcuts[i].colour = colour
            hub.shortcuts[i].turbo = mode == 1
            hub.shortcuts[i].hold = mode == 2
            hub.held.remove(hub.shortcuts[i].id)
        } else {
            hub.shortcuts.append(Shortcut(name: title, mask: mask, colour: colour, turbo: mode == 1, hold: mode == 2))
        }
        dismiss()
    }
}

struct ContentView: View {
    @StateObject private var hub = Hub()
    @State private var newIP = ""
    @State private var showKeypad = false
    @State private var showNewShortcut = false
    @State private var editing: Shortcut?
    @State private var showTurbo = false
    @State private var showRemap = false
    @State private var selected = UUID()
    @State private var width: CGFloat = 0
    @Environment(\.scenePhase) private var phase
    private let timer = Timer.publish(every: 0.02, on: .main, in: .common).autoconnect()

    private func addConsole() {
        // Some regions' decimal pads type a comma
        newIP = newIP.replacingOccurrences(of: ",", with: ".")
        guard IPv4Address(newIP) != nil,
              !hub.consoles.contains(where: { $0.ip == newIP }) else { return }
        hub.consoles.append(Console(ip: newIP))
        newIP = ""
        showKeypad = false
    }

    // Separate from body so the compiler can type-check it quickly
    private func controllerSection(_ n: Int, _ player: Player) -> some View {
                    Section("Controller \(n + 1)") {
                        HStack {
                            Text(hub.padNames[player.id] ?? "No controller")
                            Spacer()
                            Button(hub.assigning == player.id ? "Press a button on it…" : "Assign") {
                                hub.assigning = player.id
                            }
                            if hub.players.count > 1 {
                                Button("Remove") { hub.removePlayer(player.id) }.foregroundStyle(.red)
                            }
                        }
                        HStack(spacing: 14) {
                            Button { selected = player.id; showTurbo = true } label: {
                                Text("Turbo").frame(maxWidth: .infinity)
                            }
                            Button { selected = player.id; showRemap = true } label: {
                                Text("Remap buttons").frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
    }

    private var columns: [GridItem] {
        let fits: Int = max(2, min(6, Int(width / 130)))
        let count: Int = UIDevice.current.userInterfaceIdiom == .pad ? fits : 2
        return Array(repeating: GridItem(.flexible(), spacing: 14), count: count)
    }

    private func consoleTile(_ c: Console) -> some View {
        VStack(spacing: 8) {
            Text(c.ip)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(hub.status[c.ip] ?? "not started")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Toggle("On", isOn: Binding(get: { c.on }, set: { hub.setOn(c.id, $0) }))
                .labelsHidden()
            Picker("Controller", selection: Binding(get: { c.player }, set: { value in
                if let i = hub.consoles.firstIndex(where: { $0.id == c.id }) { hub.consoles[i].player = value }
            })) {
                Text("All pads").tag(UUID?.none)
                ForEach(Array(hub.players.enumerated()), id: \.element.id) { n, player in
                    Text("Pad \(n + 1)").tag(Optional(player.id))
                }
            }
            .labelsHidden()
            Button { hub.remove(c.id) } label: {
                Text("Delete").foregroundStyle(.red).frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
    }

    private func tile(_ item: Shortcut) -> some View {
        let index: Int = item.colour ?? 0
        return VStack {
            Button(item.hold == true ? item.name + " 🔒" : (item.turbo == true ? item.name + " ⚡" : item.name)) { hub.run(item) }
                .buttonStyle(TileStyle(colour: tileColours[index], lit: hub.activeShortcut == item.id || hub.turboShortcut == item.id || hub.held.contains(item.id)))
            HStack(spacing: 24) {
                Button { editing = item } label: {
                    Image(systemName: "pencil").frame(width: 32, height: 32)
                }
                Button { hub.shortcuts.removeAll { $0.id == item.id } } label: {
                    Image(systemName: "trash").foregroundStyle(.red).frame(width: 32, height: 32)
                }
            }
            .buttonStyle(.borderless)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(hub.players.enumerated()), id: \.element.id) { n, player in
                    controllerSection(n, player)
                }
                if hub.players.count < 4 {
                    Button("Add controller") { hub.players.append(Player()) }
                }
                Section("Consoles") {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(hub.consoles) { c in consoleTile(c) }
                    }
                    .padding(.vertical, 6)
                    HStack {
                        TextField("192.168.1.50", text: $newIP)
                            .keyboardType(.decimalPad)
                            .onSubmit { addConsole() }
                        Button { showKeypad = true } label: { Image(systemName: "circle.grid.3x3.fill") }
                            .popover(isPresented: $showKeypad) {
                                Keypad(text: $newIP, add: addConsole)
                                    .presentationCompactAdaptation(.popover)
                            }
                        Button("Add") { addConsole() }
                    }
                }
                Section("Debug") {
                    Text(hub.rawInput)
                    Text(hub.sentOutput).font(.caption.monospaced())
                    Button("Test: send A") { hub.testA() }
                }
                Section("Shortcuts") {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(hub.shortcuts) { item in tile(item) }
                    }
                    .padding(.vertical, 6)
                    Button("Add shortcut") { showNewShortcut = true }
                }
                Section("All enabled consoles") {
                    Button("Home") { hub.pulse(1) }
                        .buttonStyle(LitButton(lit: hub.special & 1 != 0))
                    Button("Power") { hub.pulse(2) }
                        .buttonStyle(LitButton(lit: hub.special & 2 != 0))
                    Button("Power (long)") { hub.pulse(4) }
                        .buttonStyle(LitButton(lit: hub.special & 4 != 0))
                }
            }
            .buttonStyle(.borderless)
            .navigationTitle("3DS Redirect")
            .navigationDestination(isPresented: $showTurbo) { TurboView(hub: hub, id: selected) }
            .navigationDestination(isPresented: $showRemap) { RemapView(hub: hub, id: selected) }
            .sheet(isPresented: $showNewShortcut) { NewShortcutView(hub: hub) }
            .sheet(item: $editing) { NewShortcutView(hub: hub, existing: $0) }
        }
        .modifier(ClaimGamepad())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onReceive(timer) { _ in
            if phase != .background { hub.tick() }
        }
        .onChange(of: phase) { _, new in
            if new == .active { hub.reconnect() } else { hub.releaseAll() }
            if new == .background { hub.stopToggles() }
            UIApplication.shared.isIdleTimerDisabled = new == .active
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }
}

@main
struct InputRedirectionApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
