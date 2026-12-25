import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Font sizes for the Settings screen — the app's base sizes scaled up 50%
// (rounded to whole points) since this is a focused, full-screen surface.
private enum SettingsType {
    static let title: CGFloat = 48
    static let sectionHeader: CGFloat = 18
    static let body: CGFloat = 14
    static let small: CGFloat = 14
}

// On-disk shape of an export. JSON keyed by font family name, so it imports
// cleanly on a Mac with a different font set — entries whose font is missing
// are simply kept and ignored until that font appears. `version` lets the
// format evolve without breaking older/newer files.
struct ExportData: Codable {
    var format: String = "08fose-export"
    var version: Int = 1
    var exportedAt: Date = Date()
    var pins: [String]
    var memos: [String: String]
    // Added in later versions; optional so older backups still decode.
    var samples: [String: String]?
    var muted: [String]?
    var glyphs: [CopiedGlyph]?

    init(pins: [String], memos: [String: String],
         samples: [String: String]? = nil, muted: [String]? = nil,
         glyphs: [CopiedGlyph]? = nil) {
        self.pins = pins
        self.memos = memos
        self.samples = samples
        self.muted = muted
        self.glyphs = glyphs
    }

    private enum CodingKeys: String, CodingKey {
        case format, version, exportedAt, pins, memos, samples, muted, glyphs
        // Pre-rename backups stored the pinned list under "favorites".
        case legacyPins = "favorites"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        version = try c.decode(Int.self, forKey: .version)
        exportedAt = try c.decode(Date.self, forKey: .exportedAt)
        if let pins = try c.decodeIfPresent([String].self, forKey: .pins) {
            self.pins = pins
        } else {
            pins = try c.decode([String].self, forKey: .legacyPins)
        }
        memos = try c.decode([String: String].self, forKey: .memos)
        samples = try c.decodeIfPresent([String: String].self, forKey: .samples)
        muted = try c.decodeIfPresent([String].self, forKey: .muted)
        glyphs = try c.decodeIfPresent([CopiedGlyph].self, forKey: .glyphs)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(format, forKey: .format)
        try c.encode(version, forKey: .version)
        try c.encode(exportedAt, forKey: .exportedAt)
        try c.encode(pins, forKey: .pins)
        try c.encode(memos, forKey: .memos)
        try c.encodeIfPresent(samples, forKey: .samples)
        try c.encodeIfPresent(muted, forKey: .muted)
        try c.encodeIfPresent(glyphs, forKey: .glyphs)
    }
}

// Full-window Settings overlay: a blurred backdrop over the whole app with the
// settings laid directly on top (no separate card/window), confined to the
// center panel column. Driven by vm.showSettings. Dismissed by the close
// button (aligned to the content column's right edge) or ESC. Theme/wallpaper
// shortcuts stay live underneath so they can be previewed. Content is
// scrollable so future settings can be appended freely.
struct SettingsOverlay: View {
    @Environment(\.accentColors) private var accent
    // Width of the left / right panels (plus their 1pt dividers), so the
    // content and close button can be confined to the center panel column
    // while the blur stays full-window.
    let leftInset: CGFloat
    let rightInset: CGFloat

    @EnvironmentObject var vm: AppViewModel
    @EnvironmentObject var pins: PinsStore
    @EnvironmentObject var memos: MemoStore
    @EnvironmentObject var samples: SampleStore
    @EnvironmentObject var muted: MutedStore
    @EnvironmentObject var glyphs: GlyphsStore
    @EnvironmentObject var toasts: ToastCenter
    @EnvironmentObject var access: AccessController
    @State private var confirmLogOut = false
    @State private var confirmDeleteAccount = false
    @State private var deletingAccount = false
    @State private var accountError: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("previewText") private var previewText: String =
        "The quick brown fox jumps over lazy dog"
    private static let defaultPreviewText = "The quick brown fox jumps over lazy dog"

    // Equal gap from the top and right edges of the window for the close button.
    private static let closeInset: CGFloat = 40

    // Floor on the gap between a row's description and its control. A plain
    // Spacer lets a long description run right up to the button, which read as
    // crowded; this keeps them apart however the text wraps.
    private static let rowControlGap: CGFloat = 32

    // The single most recent user-facing change, pinned to the version that
    // actually shipped it rather than tracking appVersion — a patch with
    // nothing user-facing would otherwise relabel someone else's note as its
    // own.
    //
    // Kept as a list, and read as one, even while only one entry is in it: the
    // shape is what lets a release ADD a note instead of overwriting the last
    // one. That matters — a single overwritten line is how the Motion setting
    // came to ship unannounced. History is trimmed here deliberately, because
    // About had grown into a changelog: keep only the latest 4 entries, dropping
    // the oldest whenever a release adds one, rather than collapsing this to a
    // lone string.
    private static let releaseNotes: [(version: String, note: String)] = [
        ("0.9.6",
         "Each account now has its own pins, notes and settings on this Mac."),
        ("0.9.5",
         "You can now log out, under Account in Settings. Your pins and notes stay on this Mac."),
        ("0.9.4",
         "Sign-up holds steady when your connection drops right after you enter the code, and asking for too many codes now tells you when to try again."),
        ("0.9.3",
         "We no longer keep your email address. It's deleted as soon as your code is sent, and sign-up now has a clear privacy notice."),
    ]

    var body: some View {
        ZStack {
            // Blur everything behind. Light mode uses the brightest material
            // (.underPageBackground) to avoid a dark-grey cast; dark mode uses
            // .hudWindow which naturally sits darker.
            VisualEffectBlur(
                material: colorScheme == .dark ? .hudWindow : .underPageBackground,
                blendingMode: .withinWindow
            )
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { close() }

            // Everything below lives inside the center panel column only.
            centerRegion
                .padding(.leading, leftInset)
                .padding(.trailing, rightInset)

            // Merge/Replace choice for a decoded backup, stacked above the
            // settings content. Driven by vm.pendingImport so the ESC cascade
            // in RootView can dismiss it without closing Settings.
            if let payload = vm.pendingImport {
                ImportChoicePopup(
                    payload: payload,
                    onCancel: { vm.pendingImport = nil },
                    onMerge: { applyImport(payload, replace: false) },
                    onReplace: { applyImport(payload, replace: true) }
                )
                .transition(.opacity)
            }

            // Manual update-check result, same modal treatment.
            if let status = vm.updateStatus {
                UpdateResultPopup(status: status) { vm.updateStatus = nil }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: vm.pendingImport == nil)
        .animation(.easeOut(duration: 0.15), value: vm.updateStatus == nil)
        // Close button anchored to the top-right corner. ignoresSafeArea is
        // applied AFTER the overlay so the button (like the blur) ignores the
        // transparent title-bar inset too — otherwise the title bar would be
        // added to the top gap only, making it larger than the right gap.
        .overlay(alignment: .topTrailing) {
            CloseButton { close() }
                .padding(.top, Self.closeInset)
                .padding(.trailing, Self.closeInset)
        }
        .ignoresSafeArea()
    }

    private var centerRegion: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                Text("Settings")
                    .font(.system(size: SettingsType.title, weight: .semibold))
                    .foregroundStyle(accent.text)
                    // Optical alignment: large bold glyphs have more apparent
                    // left side-bearing, so nudge just the title left by 2pt
                    // to sit flush with the section labels below.
                    .offset(x: -2)
                dataSection
                    .padding(.bottom, 6)
                viewSettingsSection
                    .padding(.bottom, 6)
                updatesSection
                    .padding(.bottom, 6)
                aboutSection
                    .padding(.bottom, 6)
                shortcutsSection
                licensesSection
                accountSection
                panoptMark
            }
            // Fixed 480pt content column (shrinks if the center panel is
            // narrower), centered within the center region.
            .frame(maxWidth: 480, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.top, 72)
            .padding(.bottom, 48)
        }
        .scrollContentBackground(.hidden)
        // Hide the scroll bar in the focused Settings modal for a cleaner look;
        // scrolling (wheel/trackpad) still works. Scoped to this ScrollView only.
        .scrollIndicators(.hidden)
    }

    // MARK: - Sections

    private var dataSection: some View {
        SettingsSection("Data") {
            VStack(spacing: 18) {
                // Read-only counts, label over number, three across. Clearing an
                // individual bucket was removed — Reset everything (below) is the
                // single destructive path now.
                // Read-only counts in a bordered box, four across, split by thin
                // vertical slits. Clearing an individual bucket was removed —
                // Reset everything (below) is the single destructive path now.
                HStack(spacing: 0) {
                    dataMetric(title: "Pins", count: pins.ordered.count)
                    metricSlit
                    dataMetric(title: "Notes", count: memos.notes.count)
                    metricSlit
                    dataMetric(title: "Specimens", count: samples.samples.count)
                    metricSlit
                    dataMetric(title: "Tags", count: memos.tagCounts.count)
                }
                .background(
                    RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .fill(Color.white.opacity(0.2))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .stroke(Theme.border, lineWidth: 1)
                )

                // Export / import pins + memos + specimens (tags live inside memos).
                backupRow(
                    title: "Export",
                    detail: "Back up your current app data. Saved as a JSON file.",
                    button: "Export",
                    action: exportData
                )
                backupRow(
                    title: "Import",
                    detail: "Upload a backup JSON file to replace your current app data. This cannot be undone.",
                    button: "Import",
                    action: importData
                )

                // The onboarding guide, on its own (no sign-up band).
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("User guide")
                            .font(.system(size: SettingsType.body))
                            .foregroundStyle(.primary)
                        Text("See what 08FOSE can do and how to use it.")
                            .font(.system(size: SettingsType.small))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Self.rowControlGap)
                    SettingsButton(label: "Open") { vm.showGuide = true }
                        .offset(y: 6)
                }

                // Reset lives inside Data now (its own section is gone).
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reset everything")
                            .font(.system(size: SettingsType.body))
                            .foregroundStyle(.primary)
                        Text("Clears pins, notes, theme, wallpaper and window size, back to a fresh install.")
                            .font(.system(size: SettingsType.small))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Self.rowControlGap)
                    SettingsButton(label: "Reset") { vm.confirmReset = true }
                        .offset(y: 6)
                        .confirmationDialog(
                            "Reset everything to a fresh install?",
                            isPresented: $vm.confirmReset,
                            titleVisibility: .visible
                        ) {
                            Button("Reset Everything", role: .destructive) { resetEverything() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This clears this account's data and restarts 08FOSE. Other accounts on this Mac keep theirs.")
                        }
                }
            }
        }
    }

    // One count tile inside the counts box: label above, number below, both
    // left-aligned. Equal width so the four fill the box evenly.
    private func dataMetric(title: String, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: SettingsType.small))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(.primary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    // Thin vertical divider between count tiles, inset top and bottom so it
    // reads as a slit rather than a full-height rule.
    private var metricSlit: some View {
        Rectangle()
            .fill(Theme.border)
            .frame(width: 1)
            .padding(.vertical, 12)
    }

    // Rendering choices that don't belong in the left panel: neither filters
    // nor anything reached for often enough to earn a permanent chip there.
    private var viewSettingsSection: some View {
        SettingsSection("View Settings") {
            VStack(spacing: 18) {
                choiceRow(
                    title: "Motion",
                    detail: "Animates the major transitions: opening a card, sliding panels, fading Settings in. Smaller changes animate either way."
                ) {
                    SettingsChoiceButton(label: "On", isOn: vm.useMotion) {
                        vm.useMotion = true
                    }
                    SettingsChoiceButton(label: "Off", isOn: !vm.useMotion) {
                        vm.useMotion = false
                    }
                }
                choiceRow(
                    title: "Match system appearance",
                    detail: "Switches between Light and Dark when macOS does. Each mode keeps the wallpaper you chose for it."
                ) {
                    SettingsChoiceButton(label: "On", isOn: vm.followSystemAppearance) {
                        vm.followSystemAppearance = true
                    }
                    SettingsChoiceButton(label: "Off", isOn: !vm.followSystemAppearance) {
                        vm.followSystemAppearance = false
                    }
                }
                choiceRow(
                    title: "Index",
                    detail: "Letters, Hangul and numbers beside the list, like a phone book. Roll over one to jump there. Only as many show as fit the window."
                ) {
                    SettingsChoiceButton(label: "On", isOn: vm.showFontIndex) {
                        vm.showFontIndex = true
                    }
                    SettingsChoiceButton(label: "Off", isOn: !vm.showFontIndex) {
                        vm.showFontIndex = false
                    }
                }
            }
        }
    }

    // Same shape as backupRow, with a row of exclusive choices where its
    // single action button would be.
    private func choiceRow<Content: View>(
        title: String,
        detail: String,
        @ViewBuilder choices: () -> Content
    ) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: SettingsType.body))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: SettingsType.small))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Self.rowControlGap)
            HStack(spacing: 6) { choices() }
                .offset(y: 6)
        }
    }

    private func backupRow(
        title: String,
        detail: String,
        button: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: SettingsType.body))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: SettingsType.small))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Self.rowControlGap)
            SettingsButton(label: button, action: action)
                .offset(y: 6)
        }
    }

    private var updatesSection: some View {
        SettingsSection("Updates") {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check for updates")
                        .font(.system(size: SettingsType.body))
                        .foregroundStyle(.primary)
                    Text("You're on v \(Theme.appVersion). Checks GitHub for a newer release.")
                        .font(.system(size: SettingsType.small))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Self.rowControlGap)
                SettingsButton(label: "Check") {
                    Task { vm.updateStatus = await UpdateCheck.fetchStatus() }
                }
                .offset(y: 6)
            }
        }
    }

    private var aboutSection: some View {
        SettingsSection("About") {
            VStack(alignment: .leading, spacing: 6) {
                (
                    Text("08FOSE © pa_st")
                        .font(.system(size: SettingsType.body, weight: .semibold))
                        .foregroundColor(.primary)
                    + Text(" An Application for browsing and managing the fonts installed on your Mac.")
                        .font(.system(size: SettingsType.body))
                        .foregroundColor(.secondary)
                )
                .fixedSize(horizontal: false, vertical: true)

                ForEach(Self.releaseNotes, id: \.version) { entry in
                    Text("v \(entry.version) : \(entry.note)")
                        .font(.system(size: SettingsType.small))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                }
            }
        }
    }

    private var shortcutsSection: some View {
        SettingsSection("Shortcuts") {
            VStack(alignment: .leading, spacing: 8) {
                shortcutRow("⌘ ,", "Open / close Settings")
                shortcutRow("⌘ F", "Focus search")
                shortcutRow("T", "Toggle dark / light theme")
                shortcutRow("P", "Pinned filter")
                shortcutRow("N", "Notes filter")
                shortcutRow("0–4", "Wallpaper (0 = none)")
                shortcutRow("K J L O", "Toggle script bucket")
                shortcutRow("U", "Show / hide muted")
                shortcutRow("I", "Only muted")
                shortcutRow("X", "Show / hide index")
                shortcutRow("Space", "Hold over a glyph: zoom, solid")
                shortcutRow("⌥", "Hold over a glyph: zoom, contour")
                shortcutRow("[ ]", "Collapse / expand left · right panel")
                shortcutRow("⌘ ↑ ↓", "Font size")
                shortcutRow("⌘ ← →", "Columns")
                shortcutRow("Esc", "Close overlay / detail")
            }
        }
    }

    private func shortcutRow(_ keys: String, _ description: String) -> some View {
        HStack(spacing: 12) {
            Text(description)
                .font(.system(size: SettingsType.small))
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            // Right-aligned key cap, lining up with the Clear All buttons.
            Text(keys)
                .font(.system(size: SettingsType.small, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: Theme.pillRadius).fill(Theme.surfaceFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.pillRadius).stroke(Theme.border, lineWidth: 1)
                )
        }
    }

    // A small panopt logo at the very end of the screen, sitting like a
    // superscript signature. Links out to the homepage in the default browser.
    private var panoptMark: some View {
        HStack {
            Spacer()
            PanoptLink()
        }
        .padding(.top, 4)
    }

    // Resting: the logo in its own faint grey (subtle, easy to miss on
    // purpose). Hover: template-tinted to the secondary colour so it comes
    // forward. The "P" is a transparent cut-out, preserved in both modes.
    private struct PanoptLink: View {
        @State private var hovering = false

        var body: some View {
            Link(destination: URL(string: "https://www.panopt.net")!) {
                Group {
                    if hovering {
                        Image("PNPT", bundle: AppResources.bundle)
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(.secondary)
                    } else {
                        Image("PNPT", bundle: AppResources.bundle)
                            .resizable()
                            .scaledToFit()
                            .opacity(0.75)
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("panopt.net")
            .onHover { hovering = $0 }
            .animation(.easeInOut(duration: 0.15), value: hovering)
        }
    }

    private var licensesSection: some View {
        SettingsSection("Licenses") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Fonts shown in 08FOSE are installed on your Mac and remain the property of their respective owners. Each font's own license governs how it may be used. 08FOSE includes no fonts; it previews the ones you have and can save the text you type as an image.")
                    .font(.system(size: SettingsType.small))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Built with Apple system frameworks (SwiftUI, AppKit). No third-party code is bundled.")
                    .font(.system(size: SettingsType.small))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // Bottom of Settings: leave 08FOSE's sign-up list. The sheet drops the Mac
    // IDs at once and the rest of the row after a year (Code.gs).
    private var accountSection: some View {
        SettingsSection("Account") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Log out")
                            .font(.system(size: SettingsType.body))
                            .foregroundStyle(.primary)
                        Text("Logs \(access.verifiedEmail ?? "your email") out on this Mac only. The account stays open.")
                            .font(.system(size: SettingsType.small))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Self.rowControlGap)
                    SettingsButton(label: "Log Out") { confirmLogOut = true }
                        .disabled(deletingAccount)
                        .offset(y: 6)
                        .confirmationDialog(
                            "Log out of 08FOSE?",
                            isPresented: $confirmLogOut,
                            titleVisibility: .visible
                        ) {
                            Button("Log Out") {
                                access.logOut()
                                vm.showSettings = false
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Your pins, notes and settings are kept on this Mac and come back when you log in with the same email. Another email starts with its own.")
                        }
                }
                .padding(.bottom, 12)
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Delete account")
                            .font(.system(size: SettingsType.body))
                            .foregroundStyle(.primary)
                        Text("Closes the account for \(access.verifiedEmail ?? "your email"). To use the app again, you'll need to verify an email.")
                            .font(.system(size: SettingsType.small))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Self.rowControlGap)
                    SettingsButton(label: deletingAccount ? "Deleting…" : "Delete") {
                        accountError = nil
                        confirmDeleteAccount = true
                    }
                    .disabled(deletingAccount)
                    .offset(y: 6)
                    .confirmationDialog(
                        "Delete your 08FOSE account?",
                        isPresented: $confirmDeleteAccount,
                        titleVisibility: .visible
                    ) {
                        Button("Delete Account", role: .destructive) { deleteAccount() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Your Macs are removed from the account. Pins, notes and settings are kept on this Mac, and come back only if you sign up here again with the same email.")
                    }
                }
                Link("Privacy Policy", destination: AccessTerms.policyURL)
                    .font(.system(size: SettingsType.small))
                    .foregroundStyle(.secondary)
                    .underline()
                if let accountError {
                    Text(accountError)
                        .font(.system(size: SettingsType.small))
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func deleteAccount() {
        deletingAccount = true
        Task {
            let ok = await access.withdraw()
            deletingAccount = false
            if ok {
                vm.showSettings = false
            } else {
                accountError = "Couldn't reach the server. Check your connection and try again."
            }
        }
    }

    // MARK: - Actions

    private func close() {
        withAnimation(vm.useMotion ? .easeOut(duration: 0.18) : nil) { vm.showSettings = false }
    }

    // MARK: - Export / Import

    // e.g. 08FOSE_260604_142530 (YYMMDD_HHMMSS, local time).
    private static func backupFileStem() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMdd_HHmmss"
        return "08FOSE_\(formatter.string(from: Date()))"
    }

    private func exportData() {
        let payload = ExportData(
            pins: pins.exportList,
            memos: memos.exportMap,
            samples: samples.exportMap,
            muted: muted.exportList,
            glyphs: glyphs.exportList
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload) else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(Self.backupFileStem()).json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url)
            toasts.show(Toast(
                style: .success,
                title: "Backup exported",
                detail: url.lastPathComponent,
                icon: "square.and.arrow.up",
                actionLabel: "Show in Finder",
                action: { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            ))
        } catch {
            toasts.show(Toast(
                style: .error,
                title: "Export failed",
                detail: "Couldn't write to \(url.lastPathComponent). Try a different folder."
            ))
        }
    }

    private func importData() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard let data = try? Data(contentsOf: url) else {
            toasts.show(Toast(style: .error, title: "Import failed",
                              detail: "The file could not be read."))
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(ExportData.self, from: data) else {
            toasts.show(Toast(style: .error, title: "Import failed",
                              detail: "This doesn't look like an 08FOSE backup file."))
            return
        }

        // If the app already holds user data, ask whether to merge the backup
        // into it or replace it wholesale (ImportChoicePopup, above Settings).
        // With nothing to lose, just load.
        let hasExistingData = !pins.exportList.isEmpty
            || !memos.exportMap.isEmpty
            || !samples.exportMap.isEmpty
            || !muted.exportList.isEmpty
        if hasExistingData {
            vm.pendingImport = payload
        } else {
            applyImport(payload, replace: false)
        }
    }

    // Land the decoded backup: optionally wipe first (Replace), then merge.
    // Entries for fonts not installed here are kept and simply stay hidden —
    // the toast calls that out so a partial-looking result reads as intended.
    private func applyImport(_ payload: ExportData, replace: Bool) {
        vm.pendingImport = nil
        if replace {
            pins.clearAll()
            memos.clearAll()
            samples.clearAll()
            muted.clearAll()
            glyphs.clearAll()
        }
        pins.merge(payload.pins)
        memos.merge(payload.memos)
        samples.merge(payload.samples ?? [:])
        muted.merge(payload.muted ?? [])
        glyphs.merge(payload.glyphs ?? [])

        var parts: [String] = []
        func add(_ count: Int, _ singular: String, _ plural: String) {
            guard count > 0 else { return }
            parts.append("\(count) \(count == 1 ? singular : plural)")
        }
        add(payload.pins.count, "pin", "pins")
        add(payload.memos.count, "note", "notes")
        add((payload.samples ?? [:]).count, "specimen", "specimens")
        add((payload.muted ?? []).count, "muted", "muted")
        add((payload.glyphs ?? []).count, "glyph", "glyphs")
        var detail = parts.isEmpty ? "The backup was empty." : parts.joined(separator: " · ")

        // Names in the backup that aren't installed on this Mac — their
        // entries persist invisibly until the font appears.
        let installed = Set(vm.library.families.map(\.name))
        var incoming = Set(payload.pins)
        incoming.formUnion(payload.memos.keys)
        incoming.formUnion((payload.samples ?? [:]).keys)
        incoming.formUnion(payload.muted ?? [])
        let missing = incoming.subtracting(installed).count
        if missing > 0 {
            detail += " (\(missing) not installed)"
        }

        toasts.show(Toast(
            style: .success,
            title: replace ? "Backup imported (replaced)" : "Backup imported",
            detail: detail,
            emphasis: .detail
        ))
    }

    // MARK: - Reset

    private func resetEverything() {
        pins.clearAll()
        memos.clearAll()
        samples.clearAll()
        muted.clearAll()
        glyphs.clearAll()
        previewText = Self.defaultPreviewText
        let signUp = AccessController.savedState()   // not app data: survives the reset
        let accounts = AccountData.savedState()      // other accounts' data does too
        vm.resetToDefaults()                  // removePersistentDomain + live defaults
        AccessController.restore(signUp)
        AccountData.restore(accounts)
        UserDefaults.standard.synchronize()   // flush before the new instance reads
        relaunch()                            // restart into a clean first-launch state
    }

    // Quit and relaunch. A detached shell waits for THIS process to fully exit,
    // then `open`s the app fresh — avoiding the race of launching a new instance
    // while the old one is still alive. The new process reads the now-cleared
    // defaults, so window size, panels, theme, etc. return to first-launch state.
    // (Under Xcode/`swift run` the bundle lives in DerivedData under the
    // debugger, so relaunch may fail there; it works for the installed .app.)
    private func relaunch() {
        let path = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait for THIS process to fully exit, give LaunchServices a moment to
        // clear the old registration, then force a brand-new instance with -n.
        // Without -n (and without the grace delay) `open` can race the just-quit
        // app — finding it still briefly registered — and no-op, so nothing
        // relaunches.
        task.arguments = ["-c",
            "while /bin/kill -0 \(pid) >/dev/null 2>&1; do /bin/sleep 0.1; done; /bin/sleep 0.5; /usr/bin/open -n \"\(path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Building blocks

private struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title.uppercased())
                .font(.system(size: SettingsType.sectionHeader, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsButton: View {
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: SettingsType.small, weight: .medium))
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .fill(hovering ? Theme.surfaceFillHover : Theme.surfaceFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .stroke(Theme.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
    }
}

// One of a set of exclusive choices. SettingsButton's metrics with the left
// panel's chip colours, so a selected option reads the same here as there.
private struct SettingsChoiceButton: View {
    @Environment(\.accentColors) private var accent
    let label: String
    let isOn: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: SettingsType.small, weight: isOn ? .medium : .regular))
                .foregroundStyle(isOn ? accent.text : Color.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .fill(isOn ? accent.fill.opacity(hovering ? 0.24 : 0.15)
                                   : (hovering ? Theme.surfaceFillHover : Theme.surfaceFill))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .stroke(isOn ? Color.clear : Theme.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
    }
}

// Mirrors the font detail view's close button: secondary xmark glyph on a
// surfaceFill circle that densifies on hover.
private struct CloseButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .offset(y: -0.5)
                .frame(width: 32, height: 32)
                .liquidGlass(in: Circle(), interactive: true) { v in
                    v.background(Circle().fill(hovering ? Theme.surfaceFillHover : Theme.surfaceFill))
                }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .accessibilityLabel("Close settings")
        .help("Close (Esc)")
    }
}
