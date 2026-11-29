import Observation
import SwiftUI
import UIKit

/// Sticky modifiers ("Hold Keys"): tap = armed for the next key, tap again = locked until
/// tapped once more. Every combination sends real key-down/up events in order.
@Observable
final class ModifierState {
    static let shared = ModifierState()
    private(set) var armed: Modifiers = []
    private(set) var locked: Modifiers = []
    var active: Modifiers { armed.union(locked) }

    func tap(_ m: Modifiers) {
        if locked.contains(m) {
            locked.remove(m)
        } else if armed.contains(m) {
            armed.remove(m)
            locked.insert(m)  // second tap locks
        } else {
            armed.insert(m)
        }
        Haptics.tap()
    }

    /// Called after a key is sent: one-shot modifiers are released.
    func consume() { armed = [] }
    func releaseAll() {
        armed = []
        locked = []
        InputSender.shared.releaseAll()
    }

    var preview: String {
        var p: [String] = []
        if active.contains(.ctrl) { p.append("Ctrl") }
        if active.contains(.alt) { p.append("Alt") }
        if active.contains(.shift) { p.append("Shift") }
        if active.contains(.win) { p.append("Win") }
        return p.isEmpty ? "" : p.joined(separator: " + ") + " + …"
    }
}

/// Invisible first responder that brings up the native iOS keyboard (any language, IME,
/// dictation) and turns its input into Windows key events / Unicode text.
final class KeyInputView: UIView, UIKeyInput {
    var hasText: Bool { true }  // so Backspace always reaches us
    override var canBecomeFirstResponder: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default

    func insertText(_ text: String) {
        let mods = ModifierState.shared.active
        if text == "\n" {
            InputSender.shared.combo(VK.enter, modifiers: mods)
        } else if text == "\t" {
            InputSender.shared.combo(VK.tab, modifiers: mods)
        } else if !mods.subtracting(.shift).isEmpty, text.count == 1, let ch = text.first, let vk = VK.letter(ch) {
            // A shortcut (e.g. Ctrl+C): send the key, never the character.
            InputSender.shared.combo(vk, modifiers: mods)
        } else if mods == .shift, text.count == 1, let ch = text.first, let vk = VK.letter(ch) {
            InputSender.shared.combo(vk, modifiers: .shift)
        } else {
            InputSender.shared.text(text)
        }
        ModifierState.shared.consume()
    }

    func deleteBackward() {
        InputSender.shared.combo(VK.back, modifiers: ModifierState.shared.active)
        ModifierState.shared.consume()
    }

    // Hardware keyboard (e.g. Magic Keyboard on iPhone): arrows/Esc/function keys.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for p in presses {
            guard let key = p.key, let vk = KeyInputView.hidToVK[key.keyCode.rawValue] else { continue }
            var m = Modifiers()
            if key.modifierFlags.contains(.control) { m.insert(.ctrl) }
            if key.modifierFlags.contains(.alternate) { m.insert(.alt) }
            if key.modifierFlags.contains(.shift) { m.insert(.shift) }
            if key.modifierFlags.contains(.command) { m.insert(.win) }
            InputSender.shared.combo(vk, modifiers: m)
            handled = true
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    static let hidToVK: [Int: UInt8] = {
        var m: [Int: UInt8] = [0x29: VK.escape, 0x4F: VK.right, 0x50: VK.left, 0x51: VK.down, 0x52: VK.up,
                               0x4A: VK.home, 0x4D: VK.end, 0x4B: VK.pageUp, 0x4E: VK.pageDown, 0x4C: VK.delete, 0x49: VK.insert]
        for i in 0..<12 { m[0x3A + i] = VK.f(i + 1) }
        return m
    }()
}

struct KeyInputRepresentable: UIViewRepresentable {
    @Binding var focused: Bool
    func makeUIView(context: Context) -> KeyInputView { KeyInputView() }
    func updateUIView(_ v: KeyInputView, context: Context) {
        DispatchQueue.main.async {
            if focused, !v.isFirstResponder { v.becomeFirstResponder() }
            if !focused, v.isFirstResponder { v.resignFirstResponder() }
        }
    }
}

struct KeyboardPanel: View {
    @State private var mods = ModifierState.shared
    @State private var page = 0
    @State private var typing = true

    private struct K: Identifiable {
        let id = UUID()
        let label: String
        var icon: String? = nil
        let vk: UInt8
    }

    private var pages: [[K]] {
        [
            [K(label: "Esc", vk: VK.escape), K(label: "Tab", icon: "arrow.right.to.line", vk: VK.tab),
             K(label: "←", icon: "arrow.left", vk: VK.left), K(label: "↑", icon: "arrow.up", vk: VK.up),
             K(label: "↓", icon: "arrow.down", vk: VK.down), K(label: "→", icon: "arrow.right", vk: VK.right),
             K(label: "Del", icon: "delete.right", vk: VK.delete), K(label: "Enter", icon: "return", vk: VK.enter)],
            (1...12).map { K(label: "F\($0)", vk: VK.f($0)) },
            [K(label: "Home", vk: VK.home), K(label: "End", vk: VK.end), K(label: "PgUp", vk: VK.pageUp),
             K(label: "PgDn", vk: VK.pageDown), K(label: "Ins", vk: VK.insert), K(label: "PrtSc", vk: VK.printScreen),
             K(label: "Menu", icon: "contextualmenu.and.cursorarrow", vk: VK.apps)],
        ]
    }

    var body: some View {
        VStack(spacing: 8) {
            // Modifier row with Hold Keys behaviour + explicit release.
            HStack(spacing: 6) {
                modKey("Ctrl", .ctrl)
                modKey("Alt", .alt)
                modKey("Shift", .shift)
                modKey("Win", .win, icon: "square.grid.2x2")
                Button { mods.releaseAll() } label: {
                    Label("Release", systemImage: "lock.open").labelStyle(.iconOnly).frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Release all keys")
            }
            Text(mods.preview.isEmpty ? "Tap a modifier for the next key · tap twice to lock it" : mods.preview)
                .font(.caption).foregroundStyle(mods.preview.isEmpty ? Theme.muted : Theme.accent)
                .frame(height: 16)

            Picker("Keys", selection: $page) {
                Text("Keys").tag(0)
                Text("F1–F12").tag(1)
                Text("Nav").tag(2)
            }
            .pickerStyle(.segmented)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: page == 1 ? 6 : 4), spacing: 6) {
                ForEach(pages[page]) { k in
                    Button {
                        InputSender.shared.combo(k.vk, modifiers: mods.active)
                        mods.consume()
                        Haptics.tap()
                    } label: {
                        Group {
                            if let i = k.icon { Image(systemName: i) } else { Text(k.label) }
                        }
                        .font(.system(size: 16, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Theme.text)
                        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(k.label)
                }
            }

            Button {
                typing.toggle()
            } label: {
                Label(typing ? "Hide keyboard" : "Show keyboard", systemImage: typing ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.subheadline).frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.bordered)

            KeyInputRepresentable(focused: $typing).frame(width: 1, height: 1).opacity(0.01)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .onDisappear {
            typing = false
            mods.releaseAll()
        }
    }

    private func modKey(_ title: String, _ m: Modifiers, icon: String? = nil) -> some View {
        let locked = mods.locked.contains(m), armed = mods.armed.contains(m)
        return Button { mods.tap(m) } label: {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon) }
                Text(title)
                if locked { Image(systemName: "lock.fill").font(.caption2) }
            }
            .font(.system(size: 15, weight: .semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(armed || locked ? Color.white : Theme.text)
            .background(armed || locked ? Theme.accent : Theme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(locked ? "locked" : (armed ? "armed" : "off"))
    }
}
