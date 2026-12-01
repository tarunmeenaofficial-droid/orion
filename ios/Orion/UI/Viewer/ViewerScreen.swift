import SwiftUI

/// Streaming screen. Touch mode = full-screen landscape desktop with only a small bottom handle.
/// Mousepad/Keyboard = portrait with the same live desktop on top.
struct ViewerScreen: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        @Bindable var s = session
        Group {
            if session.controlMode == .touch {
                LandscapeViewer()
            } else {
                PortraitControls()
            }
        }
        .sheet(item: $s.sheet) { kind in
            SheetRouter(kind: kind).presentationDetents(kind == .settings || kind == .transfer ? [.large] : [.medium, .large])
        }
        .onDisappear { InputSender.shared.releaseAll() }
    }
}

struct LandscapeViewer: View {
    @Environment(SessionModel.self) private var session
    @State private var dragUp: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            StreamViewHost(touchInput: !session.drawerOpen)
                .ignoresSafeArea()
                .accessibilityAddTraits(.allowsDirectInteraction)

            if AppSettings.shared.showStats && session.state == .streaming {
                StatsOverlay()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, 10).padding(.leading, 14)
            }

            if case .reconnecting = session.state {
                ReconnectBanner().frame(maxHeight: .infinity, alignment: .top).padding(.top, 12)
            } else if session.adjustingQuality {
                ReconnectBanner().frame(maxHeight: .infinity, alignment: .top).padding(.top, 12)
            }

            if session.drawerOpen {
                Color.black.opacity(0.001).ignoresSafeArea()  // tap outside closes
                    .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { session.drawerOpen = false } }
                ControlDrawer()
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .gesture(DragGesture(minimumDistance: 12).onEnded { v in
                        if v.translation.height > 30 { withAnimation(.easeOut(duration: 0.18)) { session.drawerOpen = false } }
                    })
            } else {
                // The only persistent element: a thin handle with a generous invisible hit area.
                Capsule().fill(Color.white.opacity(0.55)).frame(width: 40, height: 4)
                    .frame(width: 160, height: 34)
                    .contentShape(Rectangle())
                    .padding(.bottom, 2)
                    .onTapGesture { openDrawer() }
                    .gesture(DragGesture(minimumDistance: 6).onEnded { v in if v.translation.height < -12 { openDrawer() } })
                    .accessibilityLabel("Show controls")
                    .accessibilityAddTraits(.isButton)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .bottom)
        .onAppear { Orientation.request(.landscape) }
    }

    private func openDrawer() {
        Haptics.tap()
        InputSender.shared.releaseAll()
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: 0.2)) { session.drawerOpen = true }
    }
}

struct ReconnectBanner: View {
    @Environment(SessionModel.self) private var session
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().tint(.white).scaleEffect(0.8)
            Text(session.statusText).font(.footnote).foregroundStyle(.white)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.black.opacity(0.7), in: Capsule())
    }
}

/// Compact overlay of actions. Two rows so every target stays ≥ 44 pt.
struct ControlDrawer: View {
    @Environment(SessionModel.self) private var session

    struct Item: Identifiable {
        let id: String, title: String, icon: String
        let action: () -> Void
        var selected = false
    }

    var items: [Item] {
        [
            Item(id: "touch", title: "Touch", icon: "hand.point.up.left", action: { session.setMode(.touch) }, selected: session.controlMode == .touch),
            Item(id: "pad", title: "Mousepad", icon: "rectangle.and.hand.point.up.left", action: { session.setMode(.mousepad) }),
            Item(id: "kbd", title: "Keyboard", icon: "keyboard", action: { session.setMode(.keyboard) }),
            Item(id: "sc", title: "Shortcuts", icon: "command", action: { open(.shortcuts) }),
            Item(id: "disp", title: "Display", icon: "display.2", action: { open(.display) }),
            Item(id: "pow", title: "Power", icon: "power", action: { open(.power) }),
            Item(id: "aud", title: "Audio", icon: "speaker.wave.2", action: { open(.audio) }),
            Item(id: "xfer", title: "Transfer", icon: "arrow.up.arrow.down", action: { open(.transfer) }),
            Item(id: "priv", title: "Privacy", icon: "eye.slash", action: { open(.privacy) }, selected: session.privacy.active),
            Item(id: "stats", title: "Stats", icon: "chart.bar.xaxis", action: { toggleStats() }, selected: AppSettings.shared.showStats),
            Item(id: "set", title: "Settings", icon: "gearshape", action: { open(.settings) }),
        ]
    }

    private func toggleStats() {
        AppSettings.shared.showStats.toggle()
        withAnimation(.easeOut(duration: 0.18)) { session.drawerOpen = false }
    }

    private func open(_ k: SheetKind) {
        session.drawerOpen = false
        session.sheet = k
    }

    var body: some View {
        VStack(spacing: 10) {
            Capsule().fill(Color.white.opacity(0.35)).frame(width: 36, height: 4)
            HStack(spacing: 10) {
                Image(systemName: "circle.fill").font(.system(size: 8))
                    .foregroundStyle(session.poorConnection ? Color.orange : Theme.green)
                Text(session.hostName).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                Text(session.diagnostics).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                Spacer()
                Button(role: .destructive) { Task { await session.disconnect() } } label: {
                    Label("Disconnect", systemImage: "xmark.circle").font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered).controlSize(.small)
            }
            let all = items
            let rows = stride(from: 0, to: all.count, by: 6).map { Array(all[$0..<min($0 + 6, all.count)]) }
            ForEach(rows.indices, id: \.self) { r in
                HStack(spacing: 6) {
                    ForEach(rows[r]) { item in
                        Button(action: item.action) {
                            VStack(spacing: 4) {
                                Image(systemName: item.icon).font(.system(size: 20))
                                Text(item.title).font(.caption2)
                            }
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .foregroundStyle(item.selected ? Theme.accent : Theme.text)
                            .background(item.selected ? Theme.accent.opacity(0.15) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                        .accessibilityAddTraits(item.selected ? .isSelected : [])
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: 640)
        .background(Theme.surface.opacity(0.96), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// Portrait layout: header, live 16:9 desktop, mode switcher, then mousepad or keyboard.
struct PortraitControls: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "laptopcomputer").foregroundStyle(Theme.text)
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.hostName).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                    HStack(spacing: 5) {
                        Circle().fill(session.state == .streaming ? Theme.green : Color.orange).frame(width: 7, height: 7)
                        Text(session.state == .streaming ? "Connected · \(session.route?.kind == .internet ? "Internet" : "LAN")" : "Reconnecting…")
                            .font(.caption).foregroundStyle(session.state == .streaming ? Theme.green : Color.orange)
                    }
                }
                Spacer()
                Menu {
                    Button { session.sheet = .shortcuts } label: { Label("Shortcuts", systemImage: "command") }
                    Button { session.sheet = .display } label: { Label("Display & projector", systemImage: "display.2") }
                    Button { session.sheet = .power } label: { Label("Power", systemImage: "power") }
                    Button { session.sheet = .audio } label: { Label("Audio", systemImage: "speaker.wave.2") }
                    Button { session.sheet = .transfer } label: { Label("File transfer", systemImage: "arrow.up.arrow.down") }
                    Button { session.sheet = .privacy } label: { Label("Privacy mode", systemImage: "eye.slash") }
                    Button { session.sheet = .settings } label: { Label("Settings", systemImage: "gearshape") }
                    Button { AppSettings.shared.showStats.toggle() } label: {
                        Label(AppSettings.shared.showStats ? "Hide stats" : "Show stats", systemImage: "chart.bar.xaxis")
                    }
                    Divider()
                    Button(role: .destructive) { Task { await session.disconnect() } } label: { Label("Disconnect", systemImage: "xmark.circle") }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title2).frame(width: 44, height: 44)
                }
                .accessibilityLabel("More controls")
                Button { session.setMode(.touch) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.title3).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Full screen")
            }
            .padding(.horizontal, 12)

            // Live desktop: full width, exact 16:9, never replaced by a static image.
            StreamViewHost(touchInput: true)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topLeading) {
                    if AppSettings.shared.showStats && session.state == .streaming { StatsOverlay().scaleEffect(0.85, anchor: .topLeading).padding(6) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 4)

            Picker("Mode", selection: Binding(get: { session.controlMode }, set: { session.setMode($0) })) {
                Label("Touch", systemImage: "hand.point.up.left").tag(ControlMode.touch)
                Label("Mousepad", systemImage: "rectangle.and.hand.point.up.left").tag(ControlMode.mousepad)
                Label("Keyboard", systemImage: "keyboard").tag(ControlMode.keyboard)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)

            if session.controlMode == .keyboard {
                KeyboardPanel()
            } else {
                MousepadPanel()
            }
        }
        .padding(.top, 4)
        .background(Theme.background.ignoresSafeArea())
        .onAppear { Orientation.request(.portrait) }
    }
}
