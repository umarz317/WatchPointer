import AppKit
import ServiceManagement
import SwiftUI

/// The pieces that live as long as the app.
@MainActor
final class Core {
    static let shared = Core()
    let live = Live()
    lazy var receiver = Receiver(live: live)
    var notch: NotchController?
    private var accessibilityTimer: Timer?

    func start() {
        _ = receiver
        notch = NotchController(live: live)
        // Ask once, by name: the permission belongs to this app, not to Terminal.
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        live.accessibilityTrusted = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        // Notice when it's granted (or revoked) in System Settings.
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { Core.shared.refreshAccessibility() }
        }
    }

    private func refreshAccessibility() {
        let trusted = AXIsProcessTrusted()
        if live.accessibilityTrusted != trusted { live.accessibilityTrusted = trusted }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { Core.shared.start() }
    }
}

@main
struct WatchPointerMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var live = Core.shared.live

    var body: some Scene {
        MenuBarExtra {
            MenuContent(live: live)
        } label: {
            Image(systemName: menuSymbol)
        }

        Window("Pair a Watch", id: "pair") {
            PairView(live: live)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        Window("Speed", id: "scroll") {
            ScrollSpeedView()
        }
        .windowResizability(.contentSize)
    }

    private var menuSymbol: String {
        if !live.enabled { return "applewatch.slash" }
        return live.connectedName != nil ? "applewatch.radiowaves.left.and.right" : "applewatch"
    }
}

// MARK: Menu

struct MenuContent: View {
    @ObservedObject var live: Live
    @Environment(\.openWindow) private var openWindow
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Toggle("WatchPointer On", isOn: Binding(get: { live.enabled }, set: { on in
            live.enabled = on
            Core.shared.receiver.setEnabled(on)
        }))

        Divider()

        Text(status)
        if let refusal = live.lastRefusal { Text(refusal) }
        if !live.accessibilityTrusted {
            Button("Allow Accessibility (to move the pointer)…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
        }
        if live.bluetooth == .unauthorized {
            Button("Allow Bluetooth…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")!)
            }
        }

        Divider()

        Button("Pair New Watch…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "pair")
        }
        .disabled(!live.enabled || live.bluetooth != .on)
        Button(live.pairedName.map { "Forget “\($0)”…" } ?? "Forget Watch") { forget() }
            .disabled(live.pairedName == nil)

        Divider()

        Button("Pointer & Scroll Speed…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "scroll")
        }

        Divider()

        Toggle("Launch at Login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))

        Divider()

        Button("Quit WatchPointer") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var status: String {
        guard live.enabled else { return "Off" }
        switch live.bluetooth {
        case .off: return "Bluetooth is off"
        case .unauthorized: return "Bluetooth access needed"
        case .unsupported: return "Bluetooth not available"
        case .starting: return "Starting…"
        case .on: break
        }
        if let name = live.connectedName { return "Connected: \(name)" }
        if let name = live.pairedName { return "Waiting for \(name)…" }
        return "No watch paired"
    }

    private func forget() {
        guard let name = live.pairedName else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Forget “\(name)”?"
        alert.informativeText = "It stops working with this Mac right away. To use it again, choose Pair New Watch…"
        alert.addButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn { Core.shared.receiver.forget() }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

// MARK: Scroll speed window

/// Two sliders from 1 to 10; changes apply immediately.
struct ScrollSpeedView: View {
    @AppStorage(PointerSpeed.key) private var pointer = PointerSpeed.defaultLevel
    @AppStorage(ScrollSpeed.key) private var scroll = ScrollSpeed.defaultLevel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            slider("Pointer speed", $pointer, PointerSpeed.range,
                   "Lower = more precise: the cursor moves less for each turn of your wrist. Good for menus and small buttons.")
            slider("Scroll speed (Digital Crown)", $scroll, ScrollSpeed.range,
                   "1 is slowest. Turn the Crown over a web page to try it.")
            Text("Leave this window open while you try them.").font(.callout).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 360)
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            HStack {
                Image(systemName: "tortoise").foregroundStyle(.secondary)
                Slider(value: value, in: range, step: 1)
                Image(systemName: "hare").foregroundStyle(.secondary)
                Text("\(Int(value.wrappedValue))").monospacedDigit().frame(width: 24, alignment: .trailing)
            }
            Text(help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: Pairing window

struct PairView: View {
    @ObservedObject var live: Live
    @Environment(\.dismiss) private var dismiss
    @State private var clickedPair = false

    private let macName = Host.current().localizedName ?? "this Mac"

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
                .frame(height: 48)
            content
        }
        .padding(28)
        .frame(width: 380)
        .onAppear {
            clickedPair = false
            Core.shared.receiver.openPairing()
        }
        .onDisappear {
            if case .done = live.pairing {} else { Core.shared.receiver.cancelPairing() }
            live.pairing = .closed
        }
    }

    private var symbol: String {
        switch live.pairing {
        case .done: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        default: "applewatch"
        }
    }

    @ViewBuilder private var content: some View {
        switch live.pairing {
        case .closed, .waiting:
            Text("Pair a Watch").font(.title2.bold())
            Text("Open WatchPointer on your Apple Watch and tap **Pair** next to “\(macName)”.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            ProgressView().controlSize(.small)
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)

        case .code(let code, let watchName, let watchConfirmed):
            Text("Pairing code").font(.headline).foregroundStyle(.secondary)
            Text(code)
                .font(.system(size: 44, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .textSelection(.disabled)
            Text("Check that **\(watchName)** shows the same code. Tap **Confirm** on the watch, then click **Pair** here. If the codes differ, click Cancel.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label(watchConfirmed ? "Confirmed on the watch" : "Waiting for Confirm on the watch",
                  systemImage: watchConfirmed ? "checkmark.circle.fill" : "circle.dotted")
                .foregroundStyle(watchConfirmed ? .green : .secondary)
                .font(.callout)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(clickedPair ? "Waiting for watch…" : "Pair") {
                    clickedPair = true
                    Core.shared.receiver.confirmPairing()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(clickedPair)
            }

        case .done(let name):
            Text("Paired with \(name)").font(.title2.bold()).multilineTextAlignment(.center)
            Text("Only this watch can control the pointer now.").foregroundStyle(.secondary)
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)

        case .failed(let text):
            Text("Not paired").font(.title2.bold())
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary)
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Try Again") {
                    clickedPair = false
                    Core.shared.receiver.openPairing()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}
