import SwiftUI

/// What the notch shows. Written by the Receiver, read by the notch views.
final class Live: ObservableObject {
    enum Phase { case waiting, live, paused, idle }
    enum Toast { case connected, lost, centered, paused, resumed }

    @Published var phase = Phase.waiting
    @Published var toast: Toast?
    @Published var hovered = false
    @Published var pointer = CGPoint(x: 0.5, y: 0.5) // 0...1 across the display the pointer is on
    @Published var aimLeft = 0.0                     // degrees
    @Published var aimUp = 0.0
    @Published var rate = 0                          // samples per second from the watch
    @Published var clicks = 0
    @Published var watch: WatchInfo?
    /// Keep the panel open without hovering. Remembered between runs.
    @Published var pinned = UserDefaults.standard.bool(forKey: "pinned") {
        didSet { UserDefaults.standard.set(pinned, forKey: "pinned") }
    }

    // Menu bar state.
    enum Bluetooth { case starting, on, off, unauthorized, unsupported }
    enum Pairing: Equatable {
        case closed
        case waiting                                           // window open, no watch yet
        case code(String, watchName: String, watchConfirmed: Bool)
        case done(String)
        case failed(String)
    }

    static var initiallyEnabled: Bool { UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true }

    /// On/Off from the menu. Remembered between runs.
    @Published var enabled = Live.initiallyEnabled {
        didSet { UserDefaults.standard.set(enabled, forKey: "enabled") }
    }
    @Published var bluetooth = Bluetooth.starting
    @Published var pairedName: String?     // the one watch this Mac accepts
    @Published var connectedName: String?  // set while that watch is connected and authenticated
    @Published var pairing = Pairing.closed
    @Published var lastRefusal: String?
    @Published var accessibilityTrusted = false

    private var clearToast: DispatchWorkItem?

    func show(_ toast: Toast) {
        self.toast = toast
        clearToast?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        clearToast = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }
}
