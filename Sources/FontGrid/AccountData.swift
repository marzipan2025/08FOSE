import CryptoKit
import Foundation

/// Keeps each account's data apart on this Mac.
///
/// The stores and the view model read and write one fixed set of UserDefaults
/// keys: the live data, which belongs to whoever is logged in. Logging out
/// moves it to a shelf under that account; logging in brings the account's
/// shelf back, or starts blank when the account is new to this Mac. Nothing
/// here leaves the Mac, so an account used on another Mac starts blank too.
///
/// Fonts and the caches built from them are the Mac's, not the account's, and
/// stay out of this. So do the window frame and the update-check dates.
enum AccountData {
    /// Whose the live data is. Absent while logged out, and on a copy updated
    /// from 0.9.5 or older, where the first account seen takes over what is
    /// already there.
    private static let ownerKey = "accountData.owner"
    /// [account: [key: value]] for every account but the live one.
    private static let shelvesKey = "accountData.shelves"

    /// Everything that belongs to an account. A new stored setting belongs
    /// here too, unless it is about the Mac rather than the person.
    private static let keys = [
        "FontGrid.pins", "FontGrid.memos", "FontGrid.samples", "FontGrid.muted",
        "FontGrid.copiedGlyphs", "previewText",
        "searchQuery", "weightFilters", "pinnedOnly", "memoOnly", "variablesOnly",
        "scriptFilter", "faceWeight", "faceSlant", "activeTags", "mutedFilter",
        "mutedOnly", "pinsByRecent",
        "columnCount", "previewSizeOffset", "leftPanelWidth", "rightPanelWidth",
        "selectedWallpaperDark", "selectedWallpaperLight", "isLightMode",
        "followSystemAppearance", "useMotion", "showFontIndex", "centerGridScrollY",
    ]

    private static var defaults: UserDefaults { .standard }

    /// Makes `email`'s data the live data. The caller reloads the stores.
    static func activate(_ email: String) {
        let account = accountID(email)
        let owner = defaults.string(forKey: ownerKey)
        guard owner != account else { return }
        if owner != nil { shelve() }
        var shelves = savedShelves
        if let saved = shelves.removeValue(forKey: account) {
            clearLive()
            for (key, value) in saved { defaults.set(value, forKey: key) }
            defaults.set(shelves, forKey: shelvesKey)
        }
        defaults.set(account, forKey: ownerKey)
    }

    /// Puts the live data away under its owner and leaves the live keys blank.
    /// The caller reloads the stores.
    static func shelve() {
        guard let owner = defaults.string(forKey: ownerKey) else { return }
        var live: [String: Any] = [:]
        for key in keys { if let value = defaults.object(forKey: key) { live[key] = value } }
        var shelves = savedShelves
        shelves[owner] = live
        defaults.set(shelves, forKey: shelvesKey)
        clearLive()
        defaults.removeObject(forKey: ownerKey)
    }

    /// Reset everything wipes the whole defaults domain but is about the
    /// account that is logged in: Settings carries the others across with these.
    static func savedState() -> [String: Any] {
        var kept: [String: Any] = [:]
        for key in [ownerKey, shelvesKey] { if let v = defaults.object(forKey: key) { kept[key] = v } }
        return kept
    }

    static func restore(_ kept: [String: Any]) {
        for (key, value) in kept { defaults.set(value, forKey: key) }
    }

    private static var savedShelves: [String: [String: Any]] {
        defaults.dictionary(forKey: shelvesKey) as? [String: [String: Any]] ?? [:]
    }

    private static func clearLive() {
        for key in keys { defaults.removeObject(forKey: key) }
    }

    /// Hashed, so the addresses of people who logged out aren't left in the
    /// app's settings.
    private static func accountID(_ email: String) -> String {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(("08FOSE-data:" + address).utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
