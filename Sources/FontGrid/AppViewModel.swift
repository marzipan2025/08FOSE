import AppKit
import Combine
import SwiftUI

// How the blown-up glyph is drawn while a key is held over the grid. Not a
// stored preference — the key chosen picks the style, space for one and ⌥ for
// the other, since in practice both get reached for constantly.
//
// `.solid` is the plain ink of the appearance — black on light, white on dark.
// `.contour` inverts that fill, traces the outline in the accent colour at
// 1pt (white on light, black on dark, which would otherwise sink into the
// card), and marks every on-curve node the way a type editor would. Bitmap
// colour glyphs (emoji) have no outline to trace and nothing meaningful to
// invert, so they stay solid under either.
enum GlyphZoomStyle {
    case solid, contour
}

// One weight-count bucket for the grid filter. Buckets are selected as a set;
// an empty set means no weight filtering.
// - .exactly(n): families with exactly n weights
// - .range(lo, hi): families with lo…hi weights (inclusive)
// - .atLeast(n): families with n or more weights
enum WeightFilter: Hashable {
    case exactly(Int)
    case range(Int, Int)
    case atLeast(Int)

    func matches(_ weightCount: Int) -> Bool {
        switch self {
        case .exactly(let n): return weightCount == n
        case .range(let lo, let hi): return weightCount >= lo && weightCount <= hi
        case .atLeast(let n): return weightCount >= n
        }
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    let library: FontLibrary

    // Persisted left-panel state — restored across launches so the user lands
    // in the same filter/search context they left in. Keys are read at init
    // and rewritten on every change via didSet.
    private static let searchQueryKey = "searchQuery"
    private static let weightFiltersKey = "weightFilters"
    private static let pinnedOnlyKey = "pinnedOnly"
    private static let memoOnlyKey = "memoOnly"
    private static let variablesOnlyKey = "variablesOnly"
    private static let scriptFilterKey = "scriptFilter"
    private static let faceWeightKey = "faceWeight"
    private static let faceSlantKey = "faceSlant"
    private static let activeTagsKey = "activeTags"
    // Pre-multi-select key: a single tag string. Read once to carry an old
    // selection over, then never written again.
    private static let legacyActiveTagKey = "activeTag"
    private static let columnCountKey = "columnCount"
    private static let previewSizeOffsetKey = "previewSizeOffset"
    private static let useMotionKey = "useMotion"
    private static let showFontIndexKey = "showFontIndex"

    @Published var searchQuery: String = UserDefaults.standard.string(forKey: AppViewModel.searchQueryKey) ?? "" {
        didSet { UserDefaults.standard.set(searchQuery, forKey: Self.searchQueryKey) }
    }
    // The weight-count chips and the Variable Fonts chip are one group, combined
    // as a union: a family shows if it lands in any selected bucket. Empty set
    // (with Variable off) means no weight filtering.
    @Published var weightFilters: Set<WeightFilter> = AppViewModel.loadWeightFilters() {
        didSet {
            UserDefaults.standard.set(weightFilters.map(Self.encodeWeightFilter), forKey: Self.weightFiltersKey)
        }
    }
    @Published var pinnedOnly: Bool = UserDefaults.standard.bool(forKey: AppViewModel.pinnedOnlyKey) {
        didSet { UserDefaults.standard.set(pinnedOnly, forKey: Self.pinnedOnlyKey) }
    }
    @Published var memoOnly: Bool = UserDefaults.standard.bool(forKey: AppViewModel.memoOnlyKey) {
        didSet { UserDefaults.standard.set(memoOnly, forKey: Self.memoOnlyKey) }
    }
    // Include variable fonts. Unions with weightFilters (see above).
    @Published var variablesOnly: Bool = UserDefaults.standard.bool(forKey: AppViewModel.variablesOnlyKey) {
        didSet { UserDefaults.standard.set(variablesOnly, forKey: Self.variablesOnlyKey) }
    }
    // The Face filter: which cut of each family to keep, and to draw with. Unlike
    // every other control in the left panel this one reaches INTO the cell —
    // it filters the grid AND changes the face each surviving cell renders — so
    // it lives in its own collapsible box rather than among the plain chips.
    //
    // Single-select: nil is "Any Weight", the pull-down's resting state.
    @Published var faceWeight: FaceWeight? = AppViewModel.loadFaceWeight() {
        didSet { UserDefaults.standard.set(faceWeight?.rawValue ?? "", forKey: Self.faceWeightKey) }
    }
    // Italic and Oblique are mutually exclusive (no family on record ships both),
    // and combine with faceWeight as an intersection.
    @Published var faceSlant: FaceSlant? = AppViewModel.loadFaceSlant() {
        didSet { UserDefaults.standard.set(faceSlant?.rawValue ?? "", forKey: Self.faceSlantKey) }
    }

    // True once the Face box holds anything — drives its clear button and the
    // extra segments on the center panel's stats line.
    var hasFaceSelection: Bool { faceWeight != nil || faceSlant != nil }

    func clearFaceSelection() {
        faceWeight = nil
        faceSlant = nil
    }

    /// A family passes the Face filter when it ships every part that is asked
    /// for. Weight and slant are checked INDEPENDENTLY — a family with a Light
    /// and a separate Regular Italic passes "Light + Italic" — because the two
    /// controls are separate axes, not a single compound face name.
    func matchesFace(_ family: FontFamily) -> Bool {
        if let faceWeight, !family.has(faceWeight) { return false }
        if let faceSlant, !family.has(faceSlant) { return false }
        return true
    }
    // Whether to use animations for major transitions (opening detail, sliding panels).
    @Published var useMotion: Bool = UserDefaults.standard.object(forKey: AppViewModel.useMotionKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(useMotion, forKey: Self.useMotionKey) }
    }

    // The phone-book index strip beside the grid (Settings → View Settings).
    @Published var showFontIndex: Bool = UserDefaults.standard.object(forKey: AppViewModel.showFontIndexKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showFontIndex, forKey: Self.showFontIndexKey) }
    }

    // Selected script buckets. Empty = no script filter (show all). Multiple
    // may be on at once (union); combined AND with the other filters.
    @Published var scriptFilter: Set<ScriptCategory> = AppViewModel.loadScriptFilter() {
        didSet {
            UserDefaults.standard.set(scriptFilter.map { $0.rawValue }, forKey: Self.scriptFilterKey)
        }
    }

    // How muted (not-wanted) fonts are treated in the grid:
    //  .shown  → visible but dimmed (default)
    //  .hidden → excluded from the grid
    enum MutedFilter: String { case shown, hidden }
    private static let mutedFilterKey = "mutedFilter"
    @Published var mutedFilter: MutedFilter =
        MutedFilter(rawValue: UserDefaults.standard.string(forKey: AppViewModel.mutedFilterKey) ?? "") ?? .shown {
        didSet { UserDefaults.standard.set(mutedFilter.rawValue, forKey: Self.mutedFilterKey) }
    }

    // Toggle the muted filter: shown ↔ hidden.
    func cycleMutedFilter() {
        mutedFilter = (mutedFilter == .shown) ? .hidden : .shown
    }

    // Show only muted fonts (mirrors pinnedOnly / memoOnly). Takes precedence
    // over mutedFilter when on.
    private static let mutedOnlyKey = "mutedOnly"
    @Published var mutedOnly: Bool = UserDefaults.standard.bool(forKey: AppViewModel.mutedOnlyKey) {
        didSet { UserDefaults.standard.set(mutedOnly, forKey: Self.mutedOnlyKey) }
    }

    func toggleScript(_ category: ScriptCategory) {
        if scriptFilter.contains(category) { scriptFilter.remove(category) }
        else { scriptFilter.insert(category) }
    }

    // The Weights filter chips (1 / 2+ / 5+ / 10+). The chips are buckets, not
    // cumulative thresholds — each "+" runs up to the next chip (2+ is 2–4, 5+
    // is 5–9) — so together they partition every family exactly once, with no
    // weight count left unreachable.
    static let weightFilterOptions: [WeightFilter] = [.exactly(1), .range(2, 4), .range(5, 9), .atLeast(10)]

    func toggleWeightFilter(_ option: WeightFilter) {
        if weightFilters.contains(option) { weightFilters.remove(option) }
        else { weightFilters.insert(option) }
    }

    // A family passes the Weights group when it lands in any selected bucket.
    // Weight-count chips describe families by how many discrete faces they ship,
    // so variable fonts are held out of them — their member count is just how
    // many named instances the file happens to declare, which would otherwise
    // pile them into the high buckets. The Variable Fonts chip reaches them.
    func matchesWeightGroup(_ family: FontFamily) -> Bool {
        if weightFilters.isEmpty && !variablesOnly { return true }
        if family.isVariable { return variablesOnly }
        return weightFilters.contains { $0.matches(family.weightCount) }
    }

    // Active note tags (lowercased, without '#'). Empty = no tag filter.
    // Multi-select: tapping a tag toggles it, and the grid shows only fonts
    // carrying EVERY selected tag (intersection).
    @Published var activeTags: Set<String> = AppViewModel.loadActiveTags() {
        didSet { UserDefaults.standard.set(Array(activeTags), forKey: Self.activeTagsKey) }
    }

    // Tag whose rename popup is open (the tag's current name). nil = closed.
    // Not persisted — a transient UI state, unlike activeTags above.
    @Published var renamingTag: String? = nil

    // The weight-row export menu that's open (drawn by RootView under the
    // wallpaper). nil = closed. Clicking the same ▶︎ again closes it.
    @Published var exportMenu: ExportMenuRequest? = nil

    func toggleExportMenu(_ request: ExportMenuRequest) {
        if let open = exportMenu, open.buttonFrame == request.buttonFrame {
            exportMenu = nil
        } else {
            exportMenu = request
        }
    }

    @Published var columnCount: Int = AppViewModel.loadColumnCount() {
        didSet { UserDefaults.standard.set(columnCount, forKey: Self.columnCountKey) }
    }
    @Published var maxColumns: Int = 6

    // Sidebar widths. Persisted here (not via @AppStorage) so they save reliably
    // and so resetToDefaults can restore them live, matching the rest of the
    // persisted UI state.
    private static let leftPanelWidthKey = "leftPanelWidth"
    private static let rightPanelWidthKey = "rightPanelWidth"
    static let defaultLeftPanelWidth = Double(Theme.panelDefaultWidth)
    static let defaultRightPanelWidth: Double = 256

    @Published var leftPanelWidth: Double = AppViewModel.loadWidth(AppViewModel.leftPanelWidthKey, AppViewModel.defaultLeftPanelWidth) {
        didSet { UserDefaults.standard.set(leftPanelWidth, forKey: Self.leftPanelWidthKey) }
    }
    @Published var rightPanelWidth: Double = AppViewModel.loadWidth(AppViewModel.rightPanelWidthKey, AppViewModel.defaultRightPanelWidth) {
        didSet { UserDefaults.standard.set(rightPanelWidth, forKey: Self.rightPanelWidthKey) }
    }

    // Distinguish "never set" (use default) from a stored 0, which would
    // otherwise collapse a panel to zero width on first launch.
    private static func loadWidth(_ key: String, _ fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.double(forKey: key)
    }
    @Published var previewSizeOffset: Double = UserDefaults.standard.double(forKey: AppViewModel.previewSizeOffsetKey) {
        didSet { UserDefaults.standard.set(previewSizeOffset, forKey: Self.previewSizeOffsetKey) }
    }

    // Drives the full-window Settings overlay (see SettingsView).
    @Published var showSettings: Bool = false
    // Settings › User guide: the onboarding guide on its own.
    @Published var showGuide: Bool = false
    // Settings → Data "Reset everything" confirmation dialog. Kept here (not in
    // the view) so the ESC key cascade can tell when it's open and let ESC
    // dismiss only the dialog instead of closing the whole Settings modal.
    @Published var confirmReset: Bool = false
    var isPresentingConfirm: Bool { confirmReset }

    // Decoded backup waiting on the Merge / Replace choice (ImportChoicePopup,
    // shown above Settings). Kept here so the ESC cascade can dismiss just the
    // popup instead of the whole Settings modal. nil = closed.
    @Published var pendingImport: ExportData? = nil

    // Result of a manual update check (UpdateResultPopup, shown above
    // Settings). Same ESC-cascade contract as pendingImport. nil = closed.
    @Published var updateStatus: UpdateStatus? = nil

    // A newer release found by the launch check. While set, RootView shows the
    // update card over everything and swallows shortcuts. ESC / ✕ clear it —
    // unless the release requires this update (status.isRequired): then it is
    // never cleared, and the app either installs and relaunches, or quits.
    @Published var launchUpdate: UpdateStatus? = nil

    // Wallpaper "skins" — bundled under Resources/Wallpapers/. The picker writes
    // a logical name (e.g. "Wallpaper02"); WallpaperOverlay resolves the actual
    // file based on the current appearance (Wallpaper02.webp dark vs
    // L_Wallpaper02.webp light).
    // "" = none.
    static let wallpapers = ["Wallpaper01", "Wallpaper02", "Wallpaper03", "Wallpaper04"]
    // Independent per-mode selections so dark and light each remember their
    // own choice; toggling theme restores the corresponding wallpaper.
    private static let darkWallpaperKey = "selectedWallpaperDark"
    private static let lightWallpaperKey = "selectedWallpaperLight"
    // Legacy key kept only for first-launch migration on existing installs.
    private static let legacyWallpaperKey = "selectedWallpaper"

    @Published var darkWallpaper: String = AppViewModel.loadInitialWallpaper(for: darkWallpaperKey, fallback: "") {
        didSet { UserDefaults.standard.set(darkWallpaper, forKey: Self.darkWallpaperKey) }
    }
    // A fresh install opens in light mode on wallpaper 3. Only a fresh one:
    // an existing install that never touched these settings keeps the old
    // defaults (dark, no wallpaper) rather than changing under the user.
    static let defaultLightWallpaper = "Wallpaper03"
    static let isFreshInstall: Bool = {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        return UserDefaults.standard.persistentDomain(forName: id)?.isEmpty ?? true
    }()
    @Published var lightWallpaper: String = AppViewModel.loadInitialWallpaper(
        for: lightWallpaperKey, fallback: isFreshInstall ? defaultLightWallpaper : "") {
        didSet { UserDefaults.standard.set(lightWallpaper, forKey: Self.lightWallpaperKey) }
    }

    // Mode-aware accessor. Call sites that read `vm.wallpaper` (LeftPanel
    // picker, WallpaperOverlay) keep working unchanged, but reads/writes are
    // routed to the per-mode storage.
    var wallpaper: String {
        get { isLightMode ? lightWallpaper : darkWallpaper }
        set {
            if isLightMode { lightWallpaper = newValue }
            else { darkWallpaper = newValue }
        }
    }

    /// Resolve the initial value for a per-mode wallpaper key. Falls back to
    /// the legacy single-key value the first time this build runs on an
    /// existing install, so neither mode loses its previously-set choice.
    private static func loadInitialWallpaper(for key: String, fallback: String) -> String {
        let defaults = UserDefaults.standard
        if let v = defaults.string(forKey: key) { return v }
        return defaults.string(forKey: legacyWallpaperKey) ?? fallback
    }

    // WeightFilter is an enum with associated values, so it has no Codable
    // synthesis for free — round-trip through a short string instead.
    private static func encodeWeightFilter(_ w: WeightFilter) -> String {
        switch w {
        case .exactly(let n): return "exactly:\(n)"
        case .range(let lo, let hi): return "range:\(lo)-\(hi)"
        case .atLeast(let n): return "atLeast:\(n)"
        }
    }

    private static func decodeWeightFilter(_ s: String) -> WeightFilter? {
        let parts = s.split(separator: ":")
        guard parts.count == 2 else { return nil }
        let arg = String(parts[1])
        switch parts[0] {
        case "exactly": return Int(arg).map { .exactly($0) }
        case "atLeast": return Int(arg).map { .atLeast($0) }
        case "range":
            let r = arg.split(separator: "-")
            guard r.count == 2, let lo = Int(r[0]), let hi = Int(r[1]) else { return nil }
            return .range(lo, hi)
        default: return nil
        }
    }

    private static func loadWeightFilters() -> Set<WeightFilter> {
        let raw = (UserDefaults.standard.array(forKey: weightFiltersKey) as? [String]) ?? []
        // Normalize: only keep values that map to a current chip; stale ones
        // (e.g. the old 3+/5+) are dropped so no orphaned filter sticks.
        return Set(raw.compactMap(decodeWeightFilter).filter { weightFilterOptions.contains($0) })
    }

    // Defaults to .normal: it's the only setting that resolves the same way for
    // variable and static families, so the grid reads consistently out of the box.
    private static func loadFaceWeight() -> FaceWeight? {
        FaceWeight(rawValue: UserDefaults.standard.string(forKey: faceWeightKey) ?? "")
    }

    private static func loadFaceSlant() -> FaceSlant? {
        FaceSlant(rawValue: UserDefaults.standard.string(forKey: faceSlantKey) ?? "")
    }

    private static func loadScriptFilter() -> Set<ScriptCategory> {
        let raw = (UserDefaults.standard.array(forKey: scriptFilterKey) as? [String]) ?? []
        return Set(raw.compactMap { ScriptCategory(rawValue: $0) })
    }

    private static func loadActiveTags() -> Set<String> {
        let d = UserDefaults.standard
        if let raw = d.array(forKey: activeTagsKey) as? [String] { return Set(raw) }
        let old = d.string(forKey: legacyActiveTagKey) ?? ""
        d.removeObject(forKey: legacyActiveTagKey)
        return old.isEmpty ? [] : [old]
    }

    // columnCount has a non-zero default (4) so we can't use the plain
    // integer(forKey:) sentinel — distinguish "never set" from "set to 0".
    private static func loadColumnCount() -> Int {
        if UserDefaults.standard.object(forKey: columnCountKey) == nil { return 4 }
        return max(1, UserDefaults.standard.integer(forKey: columnCountKey))
    }

    // Pins list order: false = alphabetical (가나다), true = most recent first.
    // Default to Recent (most-recent-first) when unset; distinguish "never set"
    // from a stored false.
    @Published var pinsByRecent: Bool =
        UserDefaults.standard.object(forKey: "pinsByRecent") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pinsByRecent, forKey: "pinsByRecent") }
    }

    // Appearance: false = dark (default), true = light. Persisted.
    @Published var isLightMode: Bool = UserDefaults.standard.object(forKey: "isLightMode") as? Bool
        ?? AppViewModel.isFreshInstall {
        didSet { UserDefaults.standard.set(isLightMode, forKey: "isLightMode") }
    }

    // Settings › Match system appearance. Off by default: the app keeps its own
    // Light/Dark. On: Light/Dark follows macOS (now and whenever it changes).
    // Only the mode changes; each mode keeps its own wallpaper (lightWallpaper /
    // darkWallpaper), so the user sees the wallpaper they last chose for it.
    // Picking Light/Dark by hand (left panel, T key) turns this off, so the
    // hand-picked mode sticks — see chooseLightMode.
    private static let followSystemAppearanceKey = "followSystemAppearance"
    @Published var followSystemAppearance: Bool =
        UserDefaults.standard.object(forKey: AppViewModel.followSystemAppearanceKey) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(followSystemAppearance, forKey: Self.followSystemAppearanceKey)
            syncAppearanceToSystem()
        }
    }
    private var systemAppearanceObserver: NSObjectProtocol?

    // macOS's own setting, read from the global defaults rather than
    // NSApp.effectiveAppearance (which this app overrides with its own mode).
    // In Auto, macOS keeps AppleInterfaceStyle in step with the time of day.
    private static var systemIsDark: Bool {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString,
                                              kCFPreferencesAnyApplication) as? String
        return style == "Dark"
    }

    /// A hand-picked Light/Dark. Stops following macOS so the choice sticks.
    func chooseLightMode(_ light: Bool) {
        followSystemAppearance = false
        isLightMode = light
    }

    func syncAppearanceToSystem() {
        guard followSystemAppearance else { return }
        let light = !Self.systemIsDark
        if isLightMode != light { isLightMode = light }
    }

    private func observeSystemAppearance() {
        systemAppearanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            // The global default can land a beat after the notification.
            self?.syncAppearanceToSystem()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.syncAppearanceToSystem() }
        }
    }

    static let gridBaseFontSize: Double = 28
    static let weightRowBaseFontSize: Double = 40
    static let previewOffsetRange: ClosedRange<Double> = -10...30

    var gridFontSize: Double { Self.gridBaseFontSize + previewSizeOffset }

    // Height of the grid viewport, reported by CenterPanel's GeometryReader.
    // Not @Published on purpose: no view renders from it, and republishing on
    // every frame of a window drag would invalidate the tree for nothing. It is
    // read once, at the moment a card opens, to size that card's travel.
    var gridViewportHeight: CGFloat = 0
    // Same, for width. The detail card's sample column is derived from it, so
    // the samples can be laid out at their FINAL width from the first frame of
    // the open instead of being re-wrapped as the card widens.
    var gridViewportWidth: CGFloat = 0
    var weightRowFontSize: Double { Self.weightRowBaseFontSize + previewSizeOffset }

    /// A glyph the saved-glyph list asked to be taken to. The detail card picks
    /// it up, switches to the face it was copied in, scrolls its grid there and
    /// clears it. Carries an id so asking for the SAME glyph twice is two
    /// requests — otherwise a second long press on a card already in view would
    /// look like nothing happened.
    struct GlyphFocus: Equatable {
        let id = UUID()
        let familyName: String
        let psName: String
        let character: String
    }
    @Published var glyphFocus: GlyphFocus? = nil

    @Published var selectedFamily: FontFamily? = nil

    // Gates the heavy Glyphs grid: false during the open/close motion, true once
    // the detail has settled open. Keeps the expand/collapse animation smooth.
    @Published var detailGlyphsVisible: Bool = false

    // True for the duration of a close. The card's CONTENTS fade out late in the
    // collapse (see FontDetailView.collapseContentOpacity) so the box arrives
    // back at its cell as an empty cell-shaped card rather than shrinking a
    // full-detail layout down to thumbnail size.
    @Published var detailCollapsing: Bool = false

    // How many weight rows have had their sample text turned on. The rows read
    // it by index, so raising it one at a time walks the samples in.
    //
    // They arrive in sequence rather than together because drawing them is the
    // expensive part: an 18-weight family would otherwise rasterise eighteen
    // lines of large type on one frame, right after the card has finished
    // moving. Spreading them costs a little total time and buys back the frame.
    @Published var revealedSampleRows: Int = 0

    static let sampleRevealInterval: TimeInterval = 0.025
    private var sampleRevealTask: Task<Void, Never>?

    // Where in the close the contents start going: the card is at roughly a
    // quarter of its size by here, small enough that its detail has stopped
    // being readable anyway.
    static let collapseFadeStart = 0.65
    static let collapseFadeSpan = 0.35

    // Where the open detail view was launched from — decides which ordered list
    // the left/right arrow keys step through.
    enum DetailSource { case grid, pins }
    @Published var detailSource: DetailSource = .grid

    // Forwards the library's change notifications as this object's own.
    //
    // SwiftUI observes exactly the object a view declares, and never the
    // ObservableObjects nested inside it. Every view here declares AppViewModel
    // and reads the font list through `vm.library.families`, so when the library
    // published a new list its objectWillChange fired into an empty room: no
    // view had subscribed to it, this object's own publisher stayed silent, and
    // nothing was re-evaluated.
    //
    // That gap was harmless for as long as reload() ran synchronously inside
    // this initialiser — the list was already complete before any body ran, so
    // there was never a change to miss. Loading off the first frame turned it
    // into the visible bug: the grid stayed empty until some unrelated tap on a
    // filter published a change and forced the redraw that read the list.
    //
    // Relaying here rather than injecting FontLibrary separately keeps all
    // seven `vm.library.…` call sites as they are. The library changes twice in
    // a session — once on load, and again if fonts are installed or removed —
    // so the extra invalidations cost nothing.
    private var libraryRelay: AnyCancellable?

    init() {
        let library = FontLibrary()
        self.library = library
        libraryRelay = library.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // The fallbacks for these depend on whether this copy was a fresh
        // install. Written down, they come back the same when the account's
        // data is put away and brought back.
        let d = UserDefaults.standard
        if d.object(forKey: "isLightMode") == nil { d.set(isLightMode, forKey: "isLightMode") }
        if d.object(forKey: Self.lightWallpaperKey) == nil { d.set(lightWallpaper, forKey: Self.lightWallpaperKey) }
        if d.object(forKey: Self.darkWallpaperKey) == nil { d.set(darkWallpaper, forKey: Self.darkWallpaperKey) }
        observeSystemAppearance()
        syncAppearanceToSystem()
        #if DEBUG
        // Preview the update card without publishing a release:
        // FOSE_PREVIEW_UPDATE=<version> [FOSE_PREVIEW_NOTES=<text>] [FOSE_PREVIEW_IMAGE=<560×236 png>]
        let env = ProcessInfo.processInfo.environment
        if let v = env["FOSE_PREVIEW_UPDATE"] {
            launchUpdate = .available(latest: v, current: Theme.appVersion, dmgURL: nil,
                                      notes: env["FOSE_PREVIEW_NOTES"],
                                      thumbnail: env["FOSE_PREVIEW_IMAGE"].flatMap { NSImage(contentsOfFile: $0) },
                                      required: false)
        }
        #endif
    }

    // Quicker than the 0.42 / 0.38 this card used to open and close with, which
    // is what lets the glyph reveal wait for a settled card without the wait
    // being felt: a spring settles at roughly 1.5–2x its response, so cutting
    // response to 0.32 pulls the settled point from ~0.63–0.84s back to
    // ~0.48–0.64s. The card arrives sooner AND there is finally room to put the
    // grid after it. 0.25 was tried first and read as hurried — the gain is in
    // clearing the overlap, not in being as fast as possible. Close stays a
    // touch quicker than open, the proportion it has always had.
    //
    // dampingFraction is 1.0 — critically damped, so the card stops AT its size
    // instead of sailing past and easing back. The old 0.80/0.82 always
    // overshot; at response 0.42 the rebound was spread thin enough to pass for
    // liveliness, but the same overshoot compressed into a 0.32 response reads
    // as the card being yanked back, which is a defect, not a flourish.
    // A timing curve, not a spring.
    //
    // A critically damped spring's velocity is w^2*t*e^(-wt): it peaks at
    // response/2pi — about four frames in — at roughly 3.9x its own average, then
    // decelerates for the rest of the run. Holding the AVERAGE speed constant
    // across window sizes did nothing about that peak, so a large card still
    // jumped ~70pt on an early frame and stuttered getting started.
    //
    // easeInOut peaks at about 1.95x average instead, so the worst frame asks
    // for half the movement. It also has an exact end: `duration` IS when it
    // arrives, where a spring only ever approaches, which is what let the glyph
    // gate drift out of step three times over.
    private static func detailCurve(duration: Double) -> Animation {
        Animation.easeInOut(duration: duration)
    }

    // Close stays a touch quicker than open, the proportion it has always had
    // (it was 0.38 against 0.42, then 0.29 against 0.32).
    private static let closeRatio = 0.9

    // A fixed response means a fixed DURATION, so the card's speed rose with the
    // window: the same 0.32s had to cover a 430pt climb in a small window and a
    // 1200pt one maximised, and the wider the gap the more ground each frame had
    // to cover — which is what turns a dropped frame into a visible lurch.
    //
    // So the response is derived from the distance instead, holding points-per-
    // second constant: the card moves at the same rate whatever the window size,
    // and only takes longer when it genuinely has further to go.
    //
    // referenceTravel is the distance that keeps the old 0.32 — a mid-sized
    // window — so this changes the feel at the extremes, not everywhere.
    private static let referenceTravel: CGFloat = 640
    private static let referenceDuration = 0.32
    // Clamped at both ends: a card opening into a short window should not snap
    // instantly, and a full-height 5K one should not crawl for two thirds of a
    // second. Constant speed is the rule; these are the guardrails on it.
    private static let durationRange = 0.22...0.46

    // Vertical travel from cell to card: the card fills the grid viewport minus
    // its own padding, and starts at one cell's height.
    // Exposed so the detail's removal transition can hold the card opaque for
    // exactly as long as the close takes, then cut it.
    var detailCloseDuration: Double { openDuration * Self.closeRatio }

    private var openDuration: Double {
        let cardHeight = gridViewportHeight - Theme.gridPadding - 67
        let travel = cardHeight - Theme.cellHeight(fontSize: gridFontSize)
        guard travel > 0, gridViewportHeight > 0 else { return Self.referenceDuration }
        let scaled = Self.referenceDuration * Double(travel / Self.referenceTravel)
        return min(max(scaled, Self.durationRange.lowerBound), Self.durationRange.upperBound)
    }

    // How long the Glyphs grid is held back after the card opens — derived from
    // the response above, never a constant.
    //
    // It has to outlast the motion because the grid cell drops its
    // matchedGeometryEffect partner at this instant (CenterPanel keys the cell
    // on detailGlyphsVisible), and a card that has not arrived yet snaps the
    // rest of the way in one frame. A critically damped spring is at 99.95% by
    // 1.6x its response, which is under a pixel of a full-height travel.
    //
    // This is the third time this value has drifted out of agreement with the
    // motion (0.45 against a 0.42 response, then 0.35 against the same, then 0.5
    // against a response that had become variable). Deriving it removes the
    // chance of a fourth.
    //
    // This has to clear the spring's SETTLE, not its response — the two are not
    // the same number, and conflating them is exactly how this drifted. v0.4.6
    // introduced the gate at 0.45s against a 0.42s response and said "shown only
    // after the open animation settles"; v0.8.10.2 cut it to 0.35s while keeping
    // that sentence, which put the glyph build back inside the expand and is
    // what made the card judder. 0.5 sits past the point the faster spring above
    // has visibly arrived (~0.48s at the outside), so the comment and the value
    // agree again, with margin to spare rather than margin to the millisecond.
    //
    // With motion off there is no spring to protect — but the card should still
    // paint before the grid lands on it, and a tenth of a second buys that
    // without reading as a stall.
    // A timing curve is finished at `duration`, full stop — so this is that plus
    // a beat, rather than a guess at where a spring's asymptote stops being
    // visible. One frame of daylight between arriving and being filled.
    private static let glyphsRevealMargin: TimeInterval = 0.08
    private var glyphsRevealDelay: TimeInterval {
        openDuration + Self.glyphsRevealMargin
    }
    private static let glyphsRevealDelayInstant: TimeInterval = 0.1

    // Bumped on every open/close so a pending reveal can be identified as stale.
    private var detailOpenToken = 0

    // Open the detail for `family`; the glyph grid is shown only after the open
    // animation settles so the expand stays smooth.
    func openDetail(_ family: FontFamily, source: DetailSource) {
        detailSource = source
        detailGlyphsVisible = false
        detailCollapsing = false
        detailOpenToken += 1
        let token = detailOpenToken
        if selectedFamily == nil {
            // Blank the samples BEFORE the card exists, not when it arrives.
            // Left until the arrival callback, this kept whatever count the last
            // open finished on — so the samples were already showing through the
            // whole expansion (the exact per-frame cost this is meant to avoid),
            // and then blinked out and faded back in once the card settled.
            sampleRevealTask?.cancel()
            revealedSampleRows = 0
            if useMotion {
                withAnimation(Self.detailCurve(duration: openDuration)) { selectedFamily = family }
            } else {
                selectedFamily = family
            }
            // Hold the heavy glyphs section back until the card has settled.
            // The token matters: closing and reopening inside the delay window
            // would otherwise let the first open's timer fire into the second
            // one's animation — the exact stutter this delay exists to prevent.
            let delay = useMotion ? glyphsRevealDelay : Self.glyphsRevealDelayInstant
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, token == self.detailOpenToken else { return }
                guard self.selectedFamily != nil else { return }
                self.detailGlyphsVisible = true
                self.startSampleReveal(rowCount: family.memberFontNames.count + 1, token: token)
            }
        } else {
            // Already open (← / → or list switch): keep glyphs, just swap. No
            // expansion is happening, so there is no frame to protect.
            selectedFamily = family
            detailGlyphsVisible = true
            revealAllSamples()
        }
    }

    private func startSampleReveal(rowCount: Int, token: Int) {
        sampleRevealTask?.cancel()
        guard useMotion else { revealAllSamples(); return }
        sampleRevealTask = Task { @MainActor [weak self] in
            for row in 1...max(1, rowCount) {
                guard let self, token == self.detailOpenToken else { return }
                self.revealedSampleRows = row
                try? await Task.sleep(nanoseconds: UInt64(Self.sampleRevealInterval * 1_000_000_000))
                if Task.isCancelled { return }
            }
        }
    }

    private func revealAllSamples() {
        sampleRevealTask?.cancel()
        revealedSampleRows = .max
    }

    // Close synchronously so the X / ESC always lands. Removing the glyph grid
    // (detailGlyphsVisible) and clearing selectedFamily in one transaction means
    // the grid isn't dragged through the collapse, while staying responsive.
    func closeDetail() {
        // The samples are NOT hidden here: they fade out with the rest of the
        // contents, and blanking them at the first frame of the collapse would
        // be the "contents snap before the box follows" problem again.
        sampleRevealTask?.cancel()
        detailGlyphsVisible = false
        detailCollapsing = true
        // Retire any reveal still in flight, so it can't land after the close.
        detailOpenToken += 1
        if useMotion {
            withAnimation(Self.detailCurve(duration: detailCloseDuration)) { selectedFamily = nil }
        } else {
            selectedFamily = nil
        }
    }

    /// Bumped by reloadForAccount, so the grid is rebuilt at that account's
    /// own scroll position.
    @Published private(set) var accountGeneration = 0

    // Read every per-account setting again after another account's data took
    // the live keys (AccountData). What that account never set gets the
    // first-launch default. Anything open belongs to the account that left.
    func reloadForAccount() {
        let d = UserDefaults.standard
        sampleRevealTask?.cancel()
        detailOpenToken += 1
        detailCollapsing = false
        detailGlyphsVisible = false
        selectedFamily = nil
        detailSource = .grid
        exportMenu = nil
        renamingTag = nil
        pendingImport = nil
        confirmReset = false
        showSettings = false

        searchQuery = d.string(forKey: Self.searchQueryKey) ?? ""
        weightFilters = Self.loadWeightFilters()
        pinnedOnly = d.bool(forKey: Self.pinnedOnlyKey)
        memoOnly = d.bool(forKey: Self.memoOnlyKey)
        variablesOnly = d.bool(forKey: Self.variablesOnlyKey)
        scriptFilter = Self.loadScriptFilter()
        faceWeight = Self.loadFaceWeight()
        faceSlant = Self.loadFaceSlant()
        activeTags = Self.loadActiveTags()
        mutedFilter = MutedFilter(rawValue: d.string(forKey: Self.mutedFilterKey) ?? "") ?? .shown
        mutedOnly = d.bool(forKey: Self.mutedOnlyKey)
        pinsByRecent = d.object(forKey: "pinsByRecent") as? Bool ?? true
        columnCount = Self.loadColumnCount()
        previewSizeOffset = d.double(forKey: Self.previewSizeOffsetKey)
        leftPanelWidth = Self.loadWidth(Self.leftPanelWidthKey, Self.defaultLeftPanelWidth)
        rightPanelWidth = Self.loadWidth(Self.rightPanelWidthKey, Self.defaultRightPanelWidth)
        useMotion = d.object(forKey: Self.useMotionKey) as? Bool ?? true
        showFontIndex = d.object(forKey: Self.showFontIndexKey) as? Bool ?? true
        darkWallpaper = d.string(forKey: Self.darkWallpaperKey) ?? ""
        lightWallpaper = d.string(forKey: Self.lightWallpaperKey) ?? Self.defaultLightWallpaper
        isLightMode = d.object(forKey: "isLightMode") as? Bool ?? true
        // Last: when on, its didSet takes Light/Dark from macOS.
        followSystemAppearance = d.object(forKey: Self.followSystemAppearanceKey) as? Bool ?? false
        accountGeneration += 1
    }

    // Wipe ALL persisted state and return every in-memory setting to its
    // first-launch default. Pins/memos are cleared by their own stores
    // (see SettingsView.resetEverything); this handles the view-model's own
    // persisted keys (wallpaper, theme, sort order) and live UI state.
    func resetToDefaults() {
        // Remove the entire app defaults domain (wallpaper, theme, sort order,
        // preview text, pins/memos keys, the saved window frame, …).
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        // Restore live published state to defaults so the UI updates without a
        // relaunch. The didSet observers re-write these default values.
        darkWallpaper = ""
        lightWallpaper = Self.defaultLightWallpaper
        followSystemAppearance = false
        isLightMode = true
        pinsByRecent = true
        columnCount = 4
        maxColumns = 6
        leftPanelWidth = Self.defaultLeftPanelWidth
        rightPanelWidth = Self.defaultRightPanelWidth
        previewSizeOffset = 0
        activeTags = []
        weightFilters = []
        pinnedOnly = false
        memoOnly = false
        variablesOnly = false
        scriptFilter = []
        faceWeight = nil
        faceSlant = nil
        mutedFilter = .shown
        mutedOnly = false
        searchQuery = ""
        selectedFamily = nil
        detailGlyphsVisible = false
        detailSource = .grid
        useMotion = true
        showFontIndex = true
    }
}
