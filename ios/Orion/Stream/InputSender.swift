import Foundation

/// Windows virtual-key codes used by the keyboard and shortcuts.
enum VK {
    static let back: UInt8 = 0x08, tab: UInt8 = 0x09, enter: UInt8 = 0x0D, shift: UInt8 = 0x10, control: UInt8 = 0x11
    static let alt: UInt8 = 0x12, escape: UInt8 = 0x1B, space: UInt8 = 0x20, pageUp: UInt8 = 0x21, pageDown: UInt8 = 0x22
    static let end: UInt8 = 0x23, home: UInt8 = 0x24, left: UInt8 = 0x25, up: UInt8 = 0x26, right: UInt8 = 0x27, down: UInt8 = 0x28
    static let printScreen: UInt8 = 0x2C, insert: UInt8 = 0x2D, delete: UInt8 = 0x2E, win: UInt8 = 0x5B, apps: UInt8 = 0x5D
    static func f(_ n: Int) -> UInt8 { UInt8(0x70 + n - 1) }  // F1...F24
    static func letter(_ c: Character) -> UInt8? {
        guard let a = c.uppercased().unicodeScalars.first?.value else { return nil }
        if (65...90).contains(a) || (48...57).contains(a) { return UInt8(a) }
        return nil
    }
}

struct Modifiers: OptionSet, Hashable, Codable {
    let rawValue: UInt8
    static let shift = Modifiers(rawValue: UInt8(MODIFIER_SHIFT))
    static let ctrl = Modifiers(rawValue: UInt8(MODIFIER_CTRL))
    static let alt = Modifiers(rawValue: UInt8(MODIFIER_ALT))
    static let win = Modifiers(rawValue: UInt8(MODIFIER_META))

    var keys: [(Modifiers, UInt8)] {
        [(.ctrl, VK.control), (.alt, VK.alt), (.shift, VK.shift), (.win, VK.win)].filter { contains($0.0) }
    }
}

enum MouseButton: Int32 {
    case left = 1, middle = 2, right = 3
}

/// Sends input through moonlight-common-c (encrypted, ordered control channel; the library
/// coalesces mouse motion). Tracks everything held so it can be released on any interruption.
/// Must be used from the main thread.
final class InputSender {
    static let shared = InputSender()
    var enabled = false
    private var heldKeys = Set<UInt8>()
    private var heldButtons = Set<Int32>()
    private var fracX = 0.0, fracY = 0.0, fracScroll = 0.0, fracHScroll = 0.0

    // MARK: Pointer

    func moveRelative(dx: Double, dy: Double) {
        guard enabled else { return }
        fracX += dx
        fracY += dy
        let ix = fracX.rounded(.towardZero), iy = fracY.rounded(.towardZero)
        fracX -= ix
        fracY -= iy
        if ix != 0 || iy != 0 {
            LiSendMouseMoveEvent(Int16(clamping: Int(ix)), Int16(clamping: Int(iy)))
        }
    }

    /// nx, ny in 0...1 over the streamed desktop; reference size = stream resolution.
    func moveAbsolute(nx: Double, ny: Double, refWidth: Int, refHeight: Int) {
        guard enabled else { return }
        let x = Int16(clamping: Int((min(max(nx, 0), 1) * Double(refWidth - 1)).rounded()))
        let y = Int16(clamping: Int((min(max(ny, 0), 1) * Double(refHeight - 1)).rounded()))
        LiSendMousePositionEvent(x, y, Int16(clamping: refWidth), Int16(clamping: refHeight))
    }

    func button(_ b: MouseButton, down: Bool) {
        guard enabled else { return }
        if down {
            guard !heldButtons.contains(b.rawValue) else { return }
            heldButtons.insert(b.rawValue)
        } else {
            guard heldButtons.remove(b.rawValue) != nil else { return }
        }
        LiSendMouseButtonEvent(CChar(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), b.rawValue)
    }

    func click(_ b: MouseButton = .left, count: Int = 1) {
        for _ in 0..<count {
            button(b, down: true)
            button(b, down: false)
        }
        Haptics.click()
    }

    /// Positive dy scrolls up (content moves down), matching Windows wheel direction.
    func scroll(dy: Double, dx: Double = 0) {
        guard enabled else { return }
        fracScroll += dy
        fracHScroll += dx
        let v = fracScroll.rounded(.towardZero), h = fracHScroll.rounded(.towardZero)
        fracScroll -= v
        fracHScroll -= h
        if v != 0 { LiSendHighResScrollEvent(Int16(clamping: Int(v))) }
        if h != 0 { LiSendHighResHScrollEvent(Int16(clamping: Int(h))) }
    }

    // MARK: Keyboard

    func key(_ vk: UInt8, down: Bool, modifiers: Modifiers = []) {
        guard enabled else { return }
        if down { heldKeys.insert(vk) } else { heldKeys.remove(vk) }
        // 0x8000 marks a normalized Windows virtual-key code (Sunshine uses the low byte).
        LiSendKeyboardEvent(Int16(bitPattern: 0x8000 | UInt16(vk)), CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), CChar(bitPattern: modifiers.rawValue))
    }

    /// Presses modifiers, taps the key, releases in reverse order (real key-down/up events).
    func combo(_ vk: UInt8, modifiers: Modifiers) {
        var active = Modifiers()
        for (m, mvk) in modifiers.keys {
            active.insert(m)
            key(mvk, down: true, modifiers: active)
        }
        key(vk, down: true, modifiers: active)
        key(vk, down: false, modifiers: active)
        for (m, mvk) in modifiers.keys.reversed() {
            active.remove(m)
            key(mvk, down: false, modifiers: active)
        }
    }

    func tap(_ vk: UInt8) { combo(vk, modifiers: []) }

    /// Ordinary typing goes through the Unicode path so any language/IME works.
    func text(_ s: String) {
        guard enabled, !s.isEmpty else { return }
        var utf8 = Array(s.utf8)
        _ = utf8.withUnsafeMutableBufferPointer { p in
            p.baseAddress!.withMemoryRebound(to: CChar.self, capacity: p.count) { LiSendUtf8TextEvent($0, UInt32(p.count)) }
        }
    }

    /// Releases every held key and mouse button (session loss, mode change, app background).
    func releaseAll() {
        guard enabled else {
            heldKeys.removeAll()
            heldButtons.removeAll()
            return
        }
        for b in heldButtons { LiSendMouseButtonEvent(CChar(BUTTON_ACTION_RELEASE), b) }
        for k in heldKeys { LiSendKeyboardEvent(Int16(bitPattern: 0x8000 | UInt16(k)), CChar(KEY_ACTION_UP), 0) }
        heldButtons.removeAll()
        heldKeys.removeAll()
    }
}
