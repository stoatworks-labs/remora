import StoatworksPermissions

/// Asks macOS for a permission Remora lacks. The work is in Sources/StoatworksPermissions, a verbatim
/// copy of the fleet's shared code: it returns at once, asks from a thread of its own, and does
/// nothing outside an app bundle (`swift run`, the tests).
public enum Permissions {
    /// For the menu-bar app's start: without Local Network there is no link to any desk. macOS has no
    /// way to ask for it but to use it, so this sends one byte to the mDNS multicast group on the
    /// discard port. Nothing goes to the desk itself.
    public static func askForLocalNetwork() {
        ask(SWP_LOCAL_NETWORK, "Without it, Remora cannot connect to your console or read its selected channel.")
    }

    /// For the plug-in window options, once per run however often the settings change.
    static func askForAccessibility() { _ = accessibility }

    private static let accessibility: Void = ask(
        SWP_ACCESSIBILITY, "Without it, Remora cannot close, place or hide SuperRack's plug-in windows.")

    private static func ask(_ kind: Int, _ why: String) {
        why.withCString { why in
            var request = swp_request(kind: Int32(kind), why: why, target: nil, target_name: nil)
            swp_check_at_launch(&request, 1)
        }
    }
}
