import WatchKit

/// One place for wrist taps, so they can be turned off (Session page).
enum Haptics {
    static let key = "haptics"     // "on" (default) / "off"
    static var on: Bool { UserDefaults.standard.string(forKey: key) != "off" }
    static func tap(_ type: WKHapticType) {
        if on { WKInterfaceDevice.current().play(type) }
    }
}
