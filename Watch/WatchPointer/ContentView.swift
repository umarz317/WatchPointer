import SwiftUI

/// Mac scroll distance, in pixels, per unit of Crown turn. Higher = faster scrolling.
private let crownPixels = 100.0

/// A remote you use without looking: one big pad, three buttons in fixed places, haptics for feedback.
struct ContentView: View {
    @StateObject private var pointer = Pointer()
    @State private var crown = 0.0
    @FocusState private var crownFocused: Bool
    @State private var clicks = 0
    @State private var centers = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            remote // no unpair button here: stray taps near the clock kept opening it. Unpair from the Mac menu.
        }
    }

    private var remote: some View {
        Group {
            if pointer.connected {
                VStack(spacing: 6) {
                    ClickPad(paused: pointer.paused, clicks: $clicks, pointer: pointer)
                        .frame(maxHeight: .infinity)
                    HStack(spacing: 6) {
                        PadButton(symbol: "contextualmenu.and.cursorarrow") {
                            clicks += 1
                            // Buttons fire on release; a press lasts about this long, so this is roughly touch-down.
                            pointer.send(.rightClick, at: ProcessInfo.processInfo.systemUptime - 0.12)
                        }
                        PadButton(symbol: "scope") {
                            centers += 1
                            pointer.center()
                        }
                        PadButton(symbol: pointer.paused ? "play.fill" : "pause.fill", tint: pointer.paused ? .orange : .white) {
                            pointer.togglePause()
                        }
                    }
                    .frame(height: 42)
                    HStack(spacing: 6) {
                        // Delete repeats while held, like the keyboard's key (the Mac does the repeating).
                        HoldButton(symbol: "delete.left") { down in
                            if down { clicks += 1 }
                            pointer.send(.shortcut, Shortcut.delete.rawValue, down ? 1 : 0)
                        }
                        HoldButton(symbol: "return") { down in
                            if down { clicks += 1 }
                            pointer.send(.shortcut, Shortcut.returnKey.rawValue, down ? 1 : 0)
                        }
                        HoldButton(symbol: "record.circle", tint: .red) { down in // each touch = one Fn press on the Mac (Granola)
                            if down { clicks += 1 }
                            pointer.send(.shortcut, Shortcut.record.rawValue, down ? 1 : 0)
                        }
                    }
                    .frame(height: 42)
                }
                .padding(.horizontal, 4)
                .transition(.opacity)
            } else if let problem = pointer.problem {
                ProblemView(problem: problem, retry: pointer.retry, forget: pointer.forget)
                    .transition(.opacity)
            } else if let mac = pointer.pairingWith {
                PairingCode(mac: mac, code: pointer.pairingCode, confirmed: pointer.confirmedCode,
                            confirm: pointer.confirmCode, cancel: pointer.cancelPairing)
                    .transition(.opacity)
            } else if let name = pointer.pairedName {
                WaitingForMac(name: name) { pointer.forget() }
                    .transition(.opacity)
            } else {
                PairList(found: pointer.found) { pointer.pair($0) }
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .animation(.smooth(duration: 0.3), value: pointer.connected)
        // The Crown only reaches the focused view, so keep focus here rather than on a button.
        .focusable()
        .focused($crownFocused)
        .digitalCrownRotation($crown)
        .onChange(of: crown) { old, new in pointer.scroll(by: (new - old) * crownPixels) }
        .onAppear { crownFocused = true }
        .onChange(of: pointer.connected) { crownFocused = true }
        .onChange(of: scenePhase) { if scenePhase == .active { pointer.keepAwake() } } // after an hour's session expires
        .sensoryFeedback(.impact(weight: .light), trigger: clicks)
        .sensoryFeedback(.success, trigger: centers)
        .sensoryFeedback(.selection, trigger: pointer.paused)
        .sensoryFeedback(trigger: pointer.connected) { _, now in now ? .start : .stop }
    }
}

/// Not paired yet: every Mac running the receiver nearby, each with a Pair button.
private struct PairList: View {
    let found: [FoundMac]
    let pair: (FoundMac) -> Void

    var body: some View {
        if found.isEmpty {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
                .symbolEffect(.pulse)
        } else {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(found) { mac in
                        Button { pair(mac) } label: {
                            HStack(spacing: 8) {
                                Text(mac.name)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text("Pair")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(.white, in: Capsule())
                            }
                            .font(.system(size: 15, weight: .medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 52)
                            .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(PressStyle())
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }
}

/// Pairing: show the code to compare with the Mac's, and confirm it.
private struct PairingCode: View {
    let mac: String
    let code: String?
    let confirmed: Bool
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let code {
                Text(confirmed ? "Now click Pair on the Mac" : "Same code on the Mac?")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(white: 0.6))
                    .multilineTextAlignment(.center)
                Text(code)
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Button(action: cancel) { WideLabel(text: "Cancel") }
                        .buttonStyle(PressStyle())
                    if !confirmed {
                        Button(action: confirm) { WideLabel(text: "Confirm", prominent: true) }
                            .buttonStyle(PressStyle())
                    }
                }
            } else {
                Spacer()
                ProgressView()
                Text(mac)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color(white: 0.6))
                    .lineLimit(1)
                Spacer()
                Button(action: cancel) { WideLabel(text: "Cancel") }
                    .buttonStyle(PressStyle())
            }
        }
        .padding(.horizontal, 4)
    }
}

/// Something went wrong or needs doing on the Mac first.
private struct ProblemView: View {
    let problem: Problem
    let retry: () -> Void
    let forget: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 24))
                    .foregroundStyle(.orange)
                Text(problem.text)
                    .font(.system(size: 14))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if problem.needsRepair {
                    Button(action: forget) { WideLabel(text: "Pair Again", prominent: true) }
                        .buttonStyle(PressStyle())
                } else {
                    Button(action: retry) { WideLabel(text: "Try Again", prominent: true) }
                        .buttonStyle(PressStyle())
                }
            }
            .padding(.horizontal, 4)
        }
    }
}

private struct WideLabel: View {
    let text: String
    var prominent = false

    var body: some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(prominent ? .black : .white)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(prominent ? Color.white : Color(white: 0.16),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Paired, but that Mac isn't connected right now (receiver closed or out of range). Connects by itself when it's back.
private struct WaitingForMac: View {
    let name: String
    let forget: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "laptopcomputer")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
                .symbolEffect(.pulse)
            Text(name)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color(white: 0.6))
                .lineLimit(1)
            Spacer()
            Button(action: forget) {
                Text("Forget")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(PressStyle())
        }
        .padding(.horizontal, 4)
    }
}

/// Tap = click. Swipe = switch desktops (left/right, like four fingers), all windows (up), this app's windows (down).
/// Press and keep the thumb still = grab (mouse down); point to move; lift to drop.
private struct ClickPad: View {
    let paused: Bool
    @Binding var clicks: Int
    let pointer: Pointer

    /// A thumb that travels this far (points) before lifting swiped; less is a tap or a hold.
    private let swipeDistance: CGFloat = 22

    @State private var pressing = false
    @State private var dragging = false
    @State private var swiping = false
    @State private var holdTimer: Timer?
    @State private var touchDown: TimeInterval = 0
    @State private var swipes = 0

    private var fill: Color {
        if dragging { return .white }
        if paused { return Color.orange.opacity(0.25) }
        return Color(white: pressing ? 0.28 : 0.16)
    }

    private var symbol: String { dragging ? "hand.raised.fill" : paused ? "pause.fill" : "cursorarrow.click" }

    var body: some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(fill)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(dragging ? .black : paused ? .orange : Color(white: 0.55))
                    .contentTransition(.symbolEffect(.replace))
            }
            .overlay { if !dragging { hints } }
            .scaleEffect(pressing && !dragging ? 0.98 : 1)
            .animation(.smooth(duration: 0.15), value: pressing)
            .animation(.smooth(duration: 0.2), value: dragging)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !pressing {
                            pressing = true
                            swiping = false
                            touchDown = ProcessInfo.processInfo.systemUptime // same clock as the motion samples
                            holdTimer = Timer.scheduledTimer(withTimeInterval: holdToDrag, repeats: false) { _ in
                                dragging = true
                                pointer.send(.drag, 1, at: touchDown)
                            }
                        }
                        // The thumb is sliding: it's a swipe, so it must not turn into a grab.
                        if !dragging, !swiping, hypot(value.translation.width, value.translation.height) > swipeDistance {
                            swiping = true
                            holdTimer?.invalidate()
                        }
                    }
                    .onEnded { value in
                        holdTimer?.invalidate()
                        pressing = false
                        if dragging {
                            dragging = false
                            pointer.send(.drag, 0, at: ProcessInfo.processInfo.systemUptime - 0.05) // just before the lift
                        } else if swiping {
                            swiping = false
                            let t = value.translation
                            let swipe: Swipe = abs(t.width) > abs(t.height) ? (t.width < 0 ? .left : .right)
                                                                            : (t.height < 0 ? .up : .down)
                            swipes += 1
                            pointer.send(.swipe, swipe.rawValue)
                        } else {
                            clicks += 1
                            pointer.send(.leftClick, at: touchDown)
                        }
                    }
            )
            .sensoryFeedback(trigger: dragging) { _, now in .impact(weight: now ? .heavy : .light) }
            .sensoryFeedback(.impact(weight: .medium), trigger: swipes)
    }

    /// Faint reminders of the swipes, at the edge each one points to.
    private var hints: some View {
        let style = Color(white: paused ? 0.3 : 0.38)
        return ZStack {
            Image(systemName: "rectangle.3.group").frame(maxHeight: .infinity, alignment: .top)       // up: Mission Control
            Image(systemName: "square.stack").frame(maxHeight: .infinity, alignment: .bottom)         // down: app's windows
            Image(systemName: "chevron.left").frame(maxWidth: .infinity, alignment: .leading)         // left/right: desktops
            Image(systemName: "chevron.right").frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(style)
        .padding(7)
        .allowsHitTesting(false)
    }
}

private struct PadButton: View {
    let symbol: String
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(white: 0.16))
                .overlay {
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(tint)
                        .contentTransition(.symbolEffect(.replace))
                }
        }
        .buttonStyle(PressStyle())
    }
}

/// Like PadButton, but reports touch-down and lift, so the Mac can hold a key for exactly as long as the thumb stays.
private struct HoldButton: View {
    let symbol: String
    var tint: Color = .white
    let changed: (_ down: Bool) -> Void
    @State private var pressing = false

    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(white: pressing ? 0.3 : 0.16))
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(tint)
            }
            .scaleEffect(pressing ? 0.96 : 1)
            .animation(.smooth(duration: 0.12), value: pressing)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressing else { return }
                        pressing = true
                        changed(true)
                    }
                    .onEnded { _ in
                        pressing = false
                        changed(false)
                    }
            )
    }
}

private struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.smooth(duration: 0.12), value: configuration.isPressed)
    }
}
