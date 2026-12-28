// SPDX-License-Identifier: BSD-2-Clause-Patent
// Called only for devices advertising a keyboard HID collection.
func isExternalKeyboard(transport: String, product: String, vendor: Int, device: Int) -> Bool {
    // The touch injector itself advertises a USB keyboard.
    if (vendor == 0x1af4 && device == 0x4b42) || product == "Elden Virtual Keyboard" { return false }
    if vendor == 0x22d9 && device == 0x3869 { return true } // detachable cover
    let bus = transport.lowercased()
    return bus.hasPrefix("bluetooth") || bus == "usb" || bus == "ble"
}

// Auto-opened windows follow focus. A manually opened keyboard stays pinned,
// and a dismissed one stays down until focus moves to a different control.
struct FocusPolicy<Element: Equatable> {
    enum Action { case show, hide, none }
    private var current: Element?
    private var dismissed: Element?
    private var automatic = false
    private var missed = 0
    private var timeouts = 0

    // A fallback shown before permission is granted must never become pinned.
    mutating func launch(auto: Bool, trusted: Bool, arguments: [String]) -> Action {
        if arguments.contains("--background") { return .none }
        if !auto || arguments.contains("--show") { return .show }
        if trusted { return .none }
        automatic = true
        return .show
    }

    mutating func manualHide() {
        dismissed = current
        automatic = false
    }
    mutating func reset() -> Action {
        let close = automatic
        self = Self()
        return close ? .hide : .none
    }
    // A slow app is not evidence that the user left a dismissed editor.
    mutating func unavailable() -> Action {
        timeouts += 1
        guard timeouts >= 4, automatic else { return .none }
        automatic = false
        return .hide
    }
    mutating func update(_ field: Element?, visible: Bool) -> Action {
        timeouts = 0
        guard let field else {
            // Debounce closing a visible panel, not re-entering a dismissed field.
            dismissed = nil
            current = nil
            missed += 1
            return missed >= 2 ? reset() : .none
        }
        missed = 0
        if current != field { dismissed = nil }
        current = field
        guard !visible, dismissed != field else { return .none }
        automatic = true
        return .show
    }
}
