import SwiftUI

struct SheetRouter: View {
    let kind: SheetKind
    var body: some View {
        NavigationStack {
            Group {
                switch kind {
                case .shortcuts: ShortcutsView()
                case .power: PowerView()
                case .display: DisplayView()
                case .audio: AudioView()
                case .transfer: TransferView()
                case .privacy: PrivacyView()
                case .settings: SettingsView(embedded: true)
                case .help: GestureHelpView()
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
        }
    }
}

/// Inline error presentation for sheet actions.
struct ActionError: ViewModifier {
    @Binding var message: String?
    func body(content: Content) -> some View {
        content.alert("Couldn't complete", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message ?? "") }
    }
}
extension View {
    func actionError(_ m: Binding<String?>) -> some View { modifier(ActionError(message: m)) }
}

// MARK: - Shortcuts

struct Shortcut: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var icon: String
    var modifiers: Modifiers
    var key: UInt8
    var keyLabel: String
}

enum ShortcutStore {
    static let builtIn: [Shortcut] = [
        Shortcut(name: "Copy", icon: "doc.on.doc", modifiers: .ctrl, key: VK.letter("C")!, keyLabel: "C"),
        Shortcut(name: "Paste", icon: "doc.on.clipboard", modifiers: .ctrl, key: VK.letter("V")!, keyLabel: "V"),
        Shortcut(name: "Undo", icon: "arrow.uturn.backward", modifiers: .ctrl, key: VK.letter("Z")!, keyLabel: "Z"),
        Shortcut(name: "Switch apps", icon: "square.stack", modifiers: .alt, key: VK.tab, keyLabel: "Tab"),
        Shortcut(name: "Close window", icon: "xmark.square", modifiers: .alt, key: VK.f(4), keyLabel: "F4"),
        Shortcut(name: "Show desktop", icon: "desktopcomputer", modifiers: .win, key: VK.letter("D")!, keyLabel: "D"),
        Shortcut(name: "File Explorer", icon: "folder", modifiers: .win, key: VK.letter("E")!, keyLabel: "E"),
        Shortcut(name: "Run", icon: "terminal", modifiers: .win, key: VK.letter("R")!, keyLabel: "R"),
        Shortcut(name: "Task Manager", icon: "chart.bar.doc.horizontal", modifiers: [.ctrl, .shift], key: VK.escape, keyLabel: "Esc"),
        Shortcut(name: "Screenshot (Snip)", icon: "camera.viewfinder", modifiers: [.win, .shift], key: VK.letter("S")!, keyLabel: "S"),
        Shortcut(name: "Project (Win+P)", icon: "display.2", modifiers: .win, key: VK.letter("P")!, keyLabel: "P"),
        Shortcut(name: "Cast (Win+K)", icon: "airplayvideo", modifiers: .win, key: VK.letter("K")!, keyLabel: "K"),
        Shortcut(name: "Lock (Win+L)", icon: "lock", modifiers: .win, key: VK.letter("L")!, keyLabel: "L"),
        Shortcut(name: "Full screen", icon: "arrow.up.left.and.arrow.down.right", modifiers: [], key: VK.f(11), keyLabel: "F11"),
    ]

    static var custom: [Shortcut] {
        get { (UserDefaults.standard.data(forKey: "shortcuts.custom")).flatMap { try? JSONDecoder().decode([Shortcut].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "shortcuts.custom") }
    }
}

struct KeyChip: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(Theme.text)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

struct ShortcutsView: View {
    @Environment(SessionModel.self) private var session
    @State private var custom = ShortcutStore.custom
    @State private var adding = false
    @State private var clipStatus: String?
    @State private var clipBusy = false

    var body: some View {
        List {
            Section {
                clipButton("Paste iPhone text on PC", icon: "doc.on.clipboard") {
                    let n = try await session.sendClipboardToPC(paste: true)
                    return "\(n) characters pasted on the PC"
                }
                clipButton("Copy iPhone clipboard to PC", icon: "arrow.up.doc.on.clipboard") {
                    let n = try await session.sendClipboardToPC(paste: false)
                    return "\(n) characters copied to the PC"
                }
                clipButton("Copy PC clipboard to iPhone", icon: "arrow.down.doc.on.clipboard") {
                    let n = try await session.copyClipboardFromPC()
                    return "\(n) characters copied to the iPhone"
                }
            } header: { Text("Clipboard") } footer: {
                Text(clipStatus ?? "Text only, up to 1 MB. To copy on the PC first, use Copy (Ctrl+C) below.")
            }
            Section("Windows shortcuts") {
                ForEach(ShortcutStore.builtIn) { row($0) }
            }
            Section("Custom") {
                ForEach(custom) { row($0) }
                    .onDelete { custom.remove(atOffsets: $0); ShortcutStore.custom = custom }
                Button { adding = true } label: { Label("Add shortcut", systemImage: "plus") }
            }
            Section {
                Label("Ctrl+Alt+Delete is protected by Windows and can't be sent remotely. Use Task Manager (Ctrl+Shift+Esc) or Lock instead.",
                      systemImage: "info.circle").font(.footnote).foregroundStyle(Theme.muted)
            }
        }
        .navigationTitle("Shortcuts")
        .sheet(isPresented: $adding) { AddShortcutView { s in custom.append(s); ShortcutStore.custom = custom } }
    }

    private func clipButton(_ title: String, icon: String, _ action: @escaping () async throws -> String) -> some View {
        Button {
            clipBusy = true
            Task {
                do {
                    let done = try await action()
                    clipStatus = "✓ " + done
                    Haptics.success()
                } catch {
                    clipStatus = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                clipBusy = false
            }
        } label: {
            Label(title, systemImage: icon).foregroundStyle(Theme.text)
        }
        .disabled(clipBusy || session.agent == nil)
        .listRowBackground(Theme.surface)
    }

    private func row(_ s: Shortcut) -> some View {
        Button {
            InputSender.shared.combo(s.key, modifiers: s.modifiers)
            Haptics.tap()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: s.icon).frame(width: 26).foregroundStyle(Theme.text)
                Text(s.name).foregroundStyle(Theme.text)
                Spacer()
                HStack(spacing: 4) {
                    ForEach(chips(s), id: \.self) { KeyChip(text: $0) }
                }
            }
            .frame(minHeight: 36)
        }
        .listRowBackground(Theme.surface)
        .accessibilityLabel("\(s.name), \(chips(s).joined(separator: " plus "))")
    }

    private func chips(_ s: Shortcut) -> [String] {
        var c: [String] = []
        if s.modifiers.contains(.ctrl) { c.append("Ctrl") }
        if s.modifiers.contains(.alt) { c.append("Alt") }
        if s.modifiers.contains(.shift) { c.append("Shift") }
        if s.modifiers.contains(.win) { c.append("Win") }
        c.append(s.keyLabel)
        return c
    }
}

struct AddShortcutView: View {
    var onSave: (Shortcut) -> Void
    init(onSave: @escaping (Shortcut) -> Void) { self.onSave = onSave }
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var ctrl = false
    @State private var alt = false
    @State private var shift = false
    @State private var win = false
    @State private var key = "A"
    private let keys: [(String, UInt8)] = {
        var k: [(String, UInt8)] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".map { (String($0), VK.letter($0)!) }
        k += (1...12).map { ("F\($0)", VK.f($0)) }
        k += [("Esc", VK.escape), ("Tab", VK.tab), ("Enter", VK.enter), ("Space", VK.space), ("Delete", VK.delete),
              ("Backspace", VK.back), ("Left", VK.left), ("Right", VK.right), ("Up", VK.up), ("Down", VK.down),
              ("Home", VK.home), ("End", VK.end), ("PrtSc", VK.printScreen)]
        return k
    }()

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                Section("Modifiers") {
                    Toggle("Ctrl", isOn: $ctrl)
                    Toggle("Alt", isOn: $alt)
                    Toggle("Shift", isOn: $shift)
                    Toggle("Win", isOn: $win)
                }
                Picker("Key", selection: $key) { ForEach(keys, id: \.0) { Text($0.0).tag($0.0) } }
            }
            .navigationTitle("Add shortcut")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var m = Modifiers()
                        if ctrl { m.insert(.ctrl) }
                        if alt { m.insert(.alt) }
                        if shift { m.insert(.shift) }
                        if win { m.insert(.win) }
                        let vk = keys.first { $0.0 == key }?.1 ?? VK.letter("A")!
                        onSave(Shortcut(name: name.isEmpty ? key : name, icon: "keyboard", modifiers: m, key: vk, keyLabel: key))
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Power

struct PowerView: View {
    @Environment(SessionModel.self) private var session
    @State private var confirm: String?
    @State private var busy = false
    @State private var error: String?
    @State private var acknowledged: String?

    var body: some View {
        List {
            Section {
                row("Lock", "lock", "lock")
                row("Sleep", "moon", "sleep")
                row("Restart", "arrow.clockwise", "restart")
                row("Shut down", "power", "shutdown", destructive: true)
            } footer: {
                Text("Restart and shut down ask first and end this session. Windows may stop if apps have unsaved work - nothing is force-closed. Sleep pauses the PC; open apps stay as they are.")
            }
            if let acknowledged {
                Section { Label("\(acknowledged) sent - the PC acknowledged it.", systemImage: "checkmark.circle").foregroundStyle(Theme.green) }
            }
        }
        .navigationTitle("Power")
        .disabled(busy)
        .confirmationDialog(confirm == "shutdown" ? "Shut down \(session.hostName)?" : "Restart \(session.hostName)?",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            Button(confirm == "shutdown" ? "Shut down" : "Restart", role: .destructive) { if let c = confirm { run(c) } }
        } message: {
            Text("This ends the remote session. Save your work first.")
        }
        .actionError($error)
    }

    private func row(_ title: String, _ icon: String, _ action: String, destructive: Bool = false) -> some View {
        Button {
            if action == "restart" || action == "shutdown" { confirm = action } else { run(action) }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).frame(width: 26)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Theme.muted)
            }
            .foregroundStyle(destructive ? Theme.red : Theme.text)
            .frame(minHeight: 40)
        }
        .listRowBackground(Theme.surface)
    }

    private func run(_ action: String) {
        busy = true
        Task {
            do {
                try await session.power(action)
                acknowledged = action.capitalized
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

// MARK: - Privacy

struct PrivacyView: View {
    @Environment(SessionModel.self) private var session
    @State private var busy = false
    @State private var error: String?
    @AppStorage("privacyMethod") private var method = "auto"

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { session.privacy.active }, set: { v in toggle(v) })) {
                    Label("Privacy mode", systemImage: "eye.slash")
                }
                .disabled(busy || !session.privacy.supported)
                Picker("Laptop screen", selection: Binding(get: { method }, set: { m in
                    method = m
                    if session.privacy.active { toggle(true) }  // switch method right away
                })) {
                    Text("Automatic").tag("auto")
                    if session.privacy.canTurnOff { Text("Turn off").tag("off") }
                    if session.privacy.canBlack { Text("Black screen").tag("black") }
                }
                .disabled(busy)
            } footer: {
                Text("The laptop shows nothing while your iPhone keeps the live desktop, mouse, keyboard and sound. \"Turn off\" switches the laptop panel off (uses Orion's virtual display); \"Black screen\" keeps the panel on but black at lowest brightness and is invisible to the stream, with no display switching. Automatic picks Turn off when available. Restores itself if this iPhone disconnects for 20 s, if Orion closes, or with Ctrl+Alt+Shift+F12 on the PC.")
            }
            Section {
                LabeledContent("Laptop display", value: session.privacy.active ? (session.privacy.method == "black" ? "Black (hidden)" : "Off") : "On")
                LabeledContent("Remote stream") {
                    HStack(spacing: 6) {
                        Circle().fill(session.state == .streaming ? Theme.green : Theme.muted).frame(width: 8, height: 8)
                        Text(session.state == .streaming ? "Active" : "Not streaming")
                    }
                }
            }
            if let n = session.privacy.note {
                Section { Label(n, systemImage: "info.circle").font(.footnote).foregroundStyle(Theme.muted) }
            }
            if !session.privacy.supported, let r = session.privacy.reason {
                Section { Label(r, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(Theme.muted) }
            }
        }
        .navigationTitle("Privacy mode")
        .task { await session.refreshPrivacy() }
        .actionError($error)
    }

    private func toggle(_ on: Bool) {
        busy = true
        Task {
            do { try await session.setPrivacy(on, method: method) } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

// MARK: - Display & projector

struct DisplayView: View {
    @Environment(SessionModel.self) private var session
    @State private var busy: String?
    @State private var error: String?

    private let modes: [(id: String, title: String, sub: String, icon: String)] = [
        ("internal", "PC screen only", "Use the laptop display", "laptopcomputer"),
        ("clone", "Duplicate", "Mirror on both displays", "rectangle.on.rectangle"),
        ("extend", "Extend", "Use both displays as one desktop", "rectangle.split.2x1"),
        ("external", "Second screen only", "Use only the projector / external display", "videoprojector"),
    ]

    var body: some View {
        List {
            Section {
                ForEach(modes, id: \.id) { m in
                    Button { apply(m.id) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: m.icon).frame(width: 30).font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.title).foregroundStyle(Theme.text)
                                Text(m.sub).font(.footnote).foregroundStyle(Theme.muted)
                            }
                            Spacer()
                            if busy == m.id { ProgressView() } else if session.display.mode == m.id {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                        .frame(minHeight: 48)
                    }
                    .disabled(busy != nil || (m.id != "internal" && session.display.externalCount == 0))
                    .listRowBackground(Theme.surface)
                    .accessibilityAddTraits(session.display.mode == m.id ? .isSelected : [])
                }
            } footer: {
                Text(session.display.externalCount == 0 ? "No projector or second display is connected."
                     : "If the stream doesn't come back within 15 seconds, Windows reverts automatically.")
            }
            if session.display.loaded {
                Section("Connected displays") {
                    ForEach(session.display.displays) { d in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: d.isInternal ? "laptopcomputer" : (d.isVirtual ? "rectangle.dashed" : "display"))
                                Text(d.name).foregroundStyle(Theme.text)
                                Spacer()
                                Text(d.active ? "Active" : "Off").font(.footnote).foregroundStyle(d.active ? Theme.green : Theme.muted)
                            }
                            if d.active, d.width > 0 {
                                Text("\(d.width) × \(d.height) · \(d.refreshHz) Hz\(d.isPrimary ? " · streamed" : "")")
                                    .font(.footnote).foregroundStyle(Theme.muted)
                            }
                            if d.active && !d.isVirtual {
                                HStack(spacing: 10) {
                                    if !d.modes.isEmpty {
                                        Menu {
                                            ForEach(d.modes, id: \.self) { m in
                                                Button("\(m.w) × \(m.h) · \(m.hz) Hz") { run("res-\(d.id)") { try await session.setDisplayResolution(d.id, m) } }
                                            }
                                        } label: { Label("Resolution", systemImage: "aspectratio") }
                                    }
                                    if !d.isPrimary {
                                        Button { run("primary-\(d.id)") { try await session.streamDisplay(d.id) } } label: {
                                            Label("Stream this display", systemImage: "dot.radiowaves.left.and.right")
                                        }
                                    }
                                }
                                .font(.footnote)
                                .buttonStyle(.borderless)
                            }
                        }
                        .listRowBackground(Theme.surface)
                    }
                }
            }
            Section {
                Button { InputSender.shared.tap(VK.f(11)) } label: { Label("Full screen app (F11)", systemImage: "arrow.up.left.and.arrow.down.right") }
                Button { InputSender.shared.combo(VK.up, modifiers: .win) } label: { Label("Maximize window (Win+↑)", systemImage: "macwindow") }
                Button { InputSender.shared.combo(VK.right, modifiers: [.win, .shift]) } label: {
                    Label("Move window to the other screen (Win+Shift+→)", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .disabled(session.display.externalCount == 0)
                Button { InputSender.shared.combo(VK.letter("P")!, modifiers: .win) } label: { Label("Windows Project menu (Win+P)", systemImage: "display.2") }
            } header: { Text("Window") }
            if session.display.canRestore {
                Section {
                    Button(role: .destructive) { run("restore") { try await session.restoreDisplayLayout() } } label: {
                        Label("Restore original display layout", systemImage: "arrow.uturn.backward")
                    }
                } footer: { Text("Goes back to the layout the PC had before Orion changed anything.") }
            }
        }
        .navigationTitle("Display & projector")
        .task { await session.refreshDisplay() }
        .actionError($error)
    }

    private func apply(_ mode: String) {
        run(mode) { try await session.setDisplayMode(mode) }
    }

    private func run(_ id: String, _ action: @escaping () async throws -> Void) {
        busy = id
        Task {
            do { try await action() } catch { self.error = error.localizedDescription }
            busy = nil
            await session.refreshDisplay()
        }
    }
}

// MARK: - Audio

struct AudioView: View {
    @Environment(SessionModel.self) private var session
    @State private var settings = AppSettings.shared
    @State private var volume = 0.0
    @State private var editing = false

    var body: some View {
        List {
            Section("Play sound on") {
                Picker("Output", selection: Binding(get: { settings.audioOutput }, set: { o in Task { await session.applyAudioOutput(o) } })) {
                    ForEach(AudioOutput.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section {
                Button {
                    session.sheet = nil  // close this sheet; the dark speaker screen takes over
                    Task { await session.setSpeakerMode(true) }
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "hifispeaker.fill").font(.title2).frame(width: 34).foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Audio-only mode").foregroundStyle(Theme.text)
                            Text("Use the iPhone as the PC's speaker; screen goes dark").font(.footnote).foregroundStyle(Theme.muted)
                        }
                    }
                    .frame(minHeight: 48)
                }
                .disabled(session.state != .streaming)
            } footer: {
                Text("The PC switches to a tiny 360p/10 fps picture that the iPhone doesn't even decode, so encoding, Wi-Fi and battery use drop to almost nothing while the sound stays full quality. The screen turns black at lowest brightness (iOS doesn't let apps switch it off); lock the iPhone any time and the sound keeps playing. \"Show screen\" brings the full picture back in about a second. Sound moves to the iPhone if it was set to Laptop.")
            }
            Section {
                HStack {
                    Image(systemName: "speaker.fill").foregroundStyle(Theme.muted)
                    Slider(value: $volume, in: 0...1, onEditingChanged: { e in
                        editing = e
                        if !e { Task { await session.setAudio(volume: volume) } }
                    })
                    .accessibilityLabel("PC volume")
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(Theme.muted)
                    Text("\(Int(volume * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                Toggle("Mute PC", isOn: Binding(get: { session.audio.muted }, set: { m in Task { await session.setAudio(muted: m) } }))
                LabeledContent("PC output device", value: session.audio.device.isEmpty ? "—" : session.audio.device)
            } header: { Text("Windows volume") } footer: {
                Text("iPhone playback uses Sunshine's virtual speaker so the laptop stays silent. Stream audio: Opus 48 kHz stereo as negotiated with the PC.")
            }
        }
        .navigationTitle("Audio")
        .task {
            await session.refreshAudio()
            volume = session.audio.volume
        }
        .onChange(of: session.audio.volume) { _, v in if !editing { volume = v } }
    }
}

// MARK: - Help

struct GestureHelpView: View {
    var body: some View {
        List {
            Section("Touch (full screen)") {
                Label("Tap: left click · tap twice: double-click", systemImage: "hand.tap")
                Label("Touch and hold: right click", systemImage: "hand.point.up.left")
                Label("Hold, then drag: drag and select", systemImage: "hand.draw")
                Label("Slide one finger: move the pointer", systemImage: "cursorarrow.motionlines")
                Label("Two fingers: scroll · pinch: zoom", systemImage: "arrow.up.and.down")
                Label("Two-finger tap: right click", systemImage: "hand.tap.fill")
                Label("Swipe up from the bottom handle: controls", systemImage: "chevron.up")
            }
            Section("Mousepad") {
                Label("Slide: move · tap: click · two-finger tap: right click", systemImage: "rectangle.and.hand.point.up.left")
                Label("Tap, then slide: drag · or hold Left click while sliding", systemImage: "hand.draw")
            }
        }
        .navigationTitle("Gestures")
    }
}
