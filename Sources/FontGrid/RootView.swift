import SwiftUI
import AppKit

struct RootView: View {
    @StateObject private var vm = AppViewModel()
    @StateObject private var pins = PinsStore()
    @StateObject private var memos = MemoStore()
    @StateObject private var samples = SampleStore()
    @StateObject private var muted = MutedStore()
    @StateObject private var glyphs = GlyphsStore()
    @StateObject private var clipboard = ClipboardWatcher()
    @StateObject private var inputSource = InputSourceManager()
    @StateObject private var toasts = ToastCenter()
    @StateObject private var access = AccessController()

    @State private var leftDragStart: Double? = nil
    @State private var rightDragStart: Double? = nil
    // Session-only panel collapse state (not persisted; both open on launch).
    @State private var leftPanelOpen = true
    @State private var rightPanelOpen = true

    // Floating collapse/expand button geometry.
    private static let toggleSize: CGFloat = 26
    private static let toggleEdgeInset: CGFloat = 12
    private static let toggleBottomInset: CGFloat = 9

    // Cards that own the whole window: the launch update card and the
    // sign-up / block gate. Shortcuts and tooltips go inert under them.
    private var hardModal: Bool { vm.launchUpdate != nil || access.isLocked || vm.showGuide }

    private var accentColors: AccentColors {
        Theme.accentColors(lightWallpaper: vm.lightWallpaper,
                           darkWallpaper: vm.darkWallpaper)
    }

    var body: some View {
        HStack(spacing: 0) {
            if leftPanelOpen {
                LeftPanel()
                    .frame(width: vm.leftPanelWidth)
                    .transition(vm.useMotion ? .move(edge: .leading) : .identity)
                ResizableVDivider(
                    width: $vm.leftPanelWidth,
                    dragStartWidth: $leftDragStart,
                    minWidth: Double(Theme.panelMinWidth),
                    maxWidth: Double(Theme.panelMaxWidth),
                    edge: .left
                )
            }
            CenterPanel(leftCollapsed: !leftPanelOpen)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if rightPanelOpen {
                ResizableVDivider(
                    width: $vm.rightPanelWidth,
                    dragStartWidth: $rightDragStart,
                    minWidth: Double(Theme.panelMinWidth),
                    maxWidth: Double(Theme.panelMaxWidth),
                    edge: .right
                )
                RightPanel()
                    .frame(width: vm.rightPanelWidth)
                    .transition(vm.useMotion ? .move(edge: .trailing) : .identity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Rename-tag popup: a full-window modal that dims the side panels too.
        // Placed UNDER the wallpaper overlay so the card and dim pick up the
        // wallpaper tint like every other surface (the panel toggle buttons
        // above it go inert while it's open). Identity keyed to the tag so
        // reopening for another tag resets the field.
        .overlay {
            if let tag = vm.renamingTag {
                RenameTagPopup(
                    tag: tag,
                    count: memos.tagCounts.first { $0.tag == tag }?.count ?? 0,
                    onCancel: { vm.renamingTag = nil },
                    onCommit: { newName in
                        let count = memos.tagCounts.first { $0.tag == tag }?.count ?? 0
                        memos.renameTag(tag, to: newName)
                        if vm.activeTags.remove(tag) != nil { vm.activeTags.insert(newName) }
                        vm.renamingTag = nil
                        toasts.show(Toast(
                            style: .success,
                            title: "Tag renamed",
                            detail: "#\(tag) → #\(newName) · \(count) font\(count == 1 ? "" : "s")",
                            emphasis: .detail
                        ))
                    },
                    onDelete: {
                        let count = memos.tagCounts.first { $0.tag == tag }?.count ?? 0
                        memos.deleteTag(tag)
                        vm.activeTags.remove(tag)
                        vm.renamingTag = nil
                        toasts.show(Toast(
                            style: .success,
                            title: "Tag deleted",
                            detail: "#\(tag) removed from \(count) font\(count == 1 ? "" : "s")",
                            icon: "tag.slash",
                            emphasis: .detail
                        ))
                    }
                )
                .id(tag)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: vm.renamingTag)
        // Weight-row export menu (Save / Copy as PNG / SVG). Under the wallpaper
        // like the detail card it pops out of, so it takes the same tint.
        .overlay {
            if let request = vm.exportMenu {
                ExportMenuPopup(
                    request: request,
                    onPick: { action in
                        vm.exportMenu = nil
                        WeightArtwork.perform(action, request, white: !vm.isLightMode, toasts: toasts)
                    },
                    onDismiss: { vm.exportMenu = nil }
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: vm.exportMenu)
        .onChange(of: vm.selectedFamily == nil) { closed in
            if closed { vm.exportMenu = nil }
        }
        // Wallpaper overlay: same mechanism in both dark and light mode, driven
        // by vm.wallpaper. Image, blend mode and opacity are all picked inside
        // WallpaperOverlay based on the current colorScheme.
        .overlay { WallpaperOverlay(name: vm.wallpaper) }
        // The blown-up glyph, drawn ABOVE the wallpaper on purpose. The
        // wallpaper is a window-wide blended layer over the whole app, so a
        // glyph beneath it picks up the tint — and this one has to read as flat
        // black or white. It's positioned from the card's own bounds, published
        // by FontDetailView, so it lands exactly where it did when it was drawn
        // inside the card. Only ever present once the card has settled open
        // (detailGlyphsVisible gates it), so it never has to chase the open
        // animation.
        .overlayPreferenceValue(GlyphZoomKey.self) { zoom in
            GeometryReader { proxy in
                if let zoom {
                    let rect = proxy[zoom.anchor]
                    GlyphZoomView(payload: zoom.payload)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            .allowsHitTesting(false)
        }
        // Floating panel collapse/expand buttons. When a panel is open the
        // button sits at that panel's bottom-inner corner showing "−"; when
        // collapsed it docks at the screen's bottom-outer corner showing "+".
        // Layered above the wallpaper (and so above the rename popup) — inert
        // while the popup modal is open.
        .overlay(alignment: .bottomLeading) {
            PanelToggleButton(open: leftPanelOpen) {
                withAnimation(vm.useMotion ? .easeInOut(duration: 0.22) : nil) { leftPanelOpen.toggle() }
            }
            .offset(x: leftToggleX, y: -Self.toggleBottomInset)
            .allowsHitTesting(vm.renamingTag == nil)
        }
        .overlay(alignment: .bottomTrailing) {
            PanelToggleButton(open: rightPanelOpen) {
                withAnimation(vm.useMotion ? .easeInOut(duration: 0.22) : nil) { rightPanelOpen.toggle() }
            }
            .offset(x: rightToggleX, y: -Self.toggleBottomInset)
            .allowsHitTesting(vm.renamingTag == nil)
        }
        // Full-window Settings modal, above everything including the wallpaper.
        .overlay {
            if vm.showSettings {
                // Blur is full-window, but the settings content + close button
                // are confined to the center panel column (dividers are 1pt).
                SettingsOverlay(leftInset: vm.leftPanelWidth + 1, rightInset: vm.rightPanelWidth + 1)
                    .transition(.opacity)
            }
        }
        .animation(vm.useMotion ? .easeOut(duration: 0.18) : nil, value: vm.showSettings)
        // Settings › User guide, above the Settings modal it was opened from.
        .overlay {
            if vm.showGuide {
                GuidePopup { vm.showGuide = false }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: vm.showGuide)
        // Silence the tooltips of everything the modals cover — the glyph grid,
        // the font cells, the pin rows. Their tracking rects survive underneath,
        // so without this the pointer pops them over the modal.
        .environment(\.tooltipsSuppressed, vm.showSettings || vm.renamingTag != nil || hardModal)
        // Email sign-up / block gate (AccessGate.swift): above everything
        // but the update card and the toasts. While it is up, clicks stop at its backdrop and the
        // shortcut handlers below go inert.
        .overlay {
            if access.isLocked {
                AccessGateView(access: access)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: access.isLocked)
        // The update card, above Settings, every panel and the sign-up gate:
        // if sign-up itself is what broke, the fix must still be reachable.
        // Locked (centred, no way out but install or Quit) when the release
        // requires this update; otherwise it closes like any popup.
        .overlay {
            if let status = vm.launchUpdate {
                UpdateResultPopup(status: status, locked: status.isRequired) {
                    vm.launchUpdate = nil
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: vm.launchUpdate == nil)
        // Toast layer: topmost (above the wallpaper tint, the Settings
        // overlay and the sign-up gate, whose guide copies the contact email — import/export toasts fire while Settings is open). Aligned
        // to the center panel column's top edge, sliding in from above.
        // Deliberately NOT under the wallpaper: its blend modes (plusLighter /
        // multiply / …) would tint the toast's semantic colors — the red error
        // hairline and gold check need to read identically on every wallpaper.
        .overlay(alignment: .top) {
            if let toast = toasts.toast {
                ToastView(
                    toast: toast,
                    onDismiss: { toasts.dismiss(toast.id) },
                    onHover: { hovering in
                        if hovering { toasts.pauseAutoDismiss(toast.id) }
                        else { toasts.resumeAutoDismiss(toast.id) }
                    }
                )
                .padding(.top, 12)
                .padding(.leading, (leftPanelOpen ? vm.leftPanelWidth + 1 : 0) + 24)
                .padding(.trailing, (rightPanelOpen ? vm.rightPanelWidth + 1 : 0) + 24)
                .transition(.move(edge: .top).combined(with: .opacity))
                .id(toast.id)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: toasts.toast)
        .background(Theme.panelBackground.ignoresSafeArea())
        .background(InitialFocusClearer())
        .background(GlobalShortcutHandler(
            onKey: handleShortcut,
            onCloseDetail: closeDetailIfOpen,
            onCloseSettings: closeSettingsIfOpen,
            onToggleSettings: toggleSettings,
            onFocusSearch: focusSearch,
            onCommandArrow: handleCommandArrow
        ))
        .environmentObject(vm)
        .environmentObject(pins)
        .environmentObject(memos)
        .environmentObject(samples)
        .environmentObject(muted)
        .environmentObject(glyphs)
        .environmentObject(clipboard)
        .environmentObject(inputSource)
        .environmentObject(toasts)
        .environmentObject(access)
        // The accent follows the wallpaper chosen for each mode; see
        // Theme.accentColors. Applied here, outside every overlay, so popups,
        // the glyph zoom and the panel buttons read it too.
        .environment(\.accentColors, accentColors)
        // System controls (sliders, the text cursor, focus rings) take the
        // same accent instead of the macOS one, so they don't stay blue on a
        // green or yellow wallpaper.
        .tint(accentColors.fill)
        .preferredColorScheme(vm.isLightMode ? .light : .dark)
        // Confirm a just-completed self-update (if the installer relaunched us),
        // then run one update check per launch; the check is silent unless a
        // newer release exists.
        .task {
            // A required update closes what the user may have opened during
            // the check, so the locked card is the only thing on screen.
            let raise: (UpdateStatus) -> Void = { status in
                if status.isRequired {
                    vm.showSettings = false
                    vm.renamingTag = nil
                }
                vm.launchUpdate = status
            }
            // Daily: on the access check's triggers, for a copy left open.
            access.onCheckTrigger = {
                guard vm.launchUpdate == nil else { return }
                UpdateCheck.checkDaily(onAvailable: raise)
            }
            // Another account took over, or this one logged out. An edit in
            // progress ends first, so it is saved with its own account. The
            // view model goes before the notes: tags no note carries are
            // dropped from the filter as the notes change.
            access.onAccountWillChange = { NSApp.windows.forEach { $0.makeFirstResponder(nil) } }
            access.onAccountChanged = {
                vm.reloadForAccount()
                pins.reload()
                memos.reload()
                samples.reload()
                muted.reload()
                glyphs.reload()
                if let toast = toasts.toast { toasts.dismiss(toast.id) }
            }
            access.start()
            UpdateCheck.showPostUpdateToastIfNeeded(toasts: toasts)
            UpdateCheck.checkOnLaunch(onAvailable: raise)
        }
        // Fonts were installed or removed while the app was running. The grid
        // itself needs no help — it is keyed by family name, so the replaced
        // array leaves the viewport where it was. What does need help is a
        // detail card left standing on a font that is gone: it would keep
        // drawing from the struct it captured, and every glyph in it would
        // quietly fall back to the system face under the original font's name.
        // So it closes, and the toast says why.
        .onReceive(vm.library.$lastChange) { change in
            guard let change, !change.isEmpty else { return }
            if let open = vm.selectedFamily, change.removed.contains(open.name) {
                vm.closeDetail()
            }
            toasts.show(fontChangeToast(change))
        }
        // A selected tag whose last #token was edited out of the memos has no
        // chip left to untoggle, yet it would keep the intersection at zero.
        // Drop it from the selection. Uses the published value itself — the
        // publisher fires before `notes` is assigned.
        .onReceive(memos.$notes) { notes in
            guard !vm.activeTags.isEmpty else { return }
            let live = notes.values.reduce(into: Set<String>()) { $0.formUnion(MemoStore.parseTags($1)) }
            if !vm.activeTags.isSubset(of: live) { vm.activeTags.formIntersection(live) }
        }
    }

    // "Gotham added" reads better than "1 font added" when it is a single
    // font, because the name is the useful part; past one, the count is.
    private func fontChangeToast(_ change: FontLibrary.Change) -> Toast {
        func phrase(_ names: [String], _ verb: String) -> String? {
            switch names.count {
            case 0:  return nil
            case 1:  return "\(names[0]) \(verb)"
            default: return "\(names.count) fonts \(verb)"
            }
        }
        let parts = [phrase(change.added, "added"),
                     phrase(change.removed.sorted(), "removed")].compactMap { $0 }
        return Toast(
            style: .info,
            title: "Font library updated",
            detail: parts.joined(separator: " · "),
            icon: "textformat",
            // The font's name is the news here, not the fact that something
            // changed — so it gets the weight.
            emphasis: .detail
        )
    }

    // Horizontal offset for the left toggle (anchored bottom-leading):
    // open → bottom-inner corner of the left panel (near the divider);
    // closed → docked at the left screen edge.
    private var leftToggleX: CGFloat {
        leftPanelOpen
            ? CGFloat(vm.leftPanelWidth) - Self.toggleEdgeInset - Self.toggleSize + 3  // 3px further inward
            : Self.toggleEdgeInset - 3                                                 // tucked toward the corner
    }

    // Horizontal offset for the right toggle (anchored bottom-trailing):
    // open → bottom-inner corner of the right panel; closed → right screen edge.
    private var rightToggleX: CGFloat {
        rightPanelOpen
            ? -(CGFloat(vm.rightPanelWidth) - Self.toggleEdgeInset - Self.toggleSize) - 3  // 3px further inward
            : -(Self.toggleEdgeInset - 3)                                                  // tucked toward the corner
    }

    // App-wide single-key shortcuts (no modifiers, not while editing text):
    //   0–4 → wallpaper (0 = none, 1–4 = Wallpaper01–04)
    //   t   → toggle dark / light theme
    //   p/m → pinned / memo filter
    //   k/j/c/l/s/o → toggle script bucket
    //   (korean / japanese / chinese / latin / symbol / other)
    // Returns true when the key was handled (and should be consumed).
    private func handleShortcut(_ key: String) -> Bool {
        // While the Settings modal is open, only theme (t) and wallpaper (0–4)
        // stay live so they can be previewed; other shortcuts are swallowed so
        // they don't silently mutate filters behind the blur. ESC is handled
        // separately in the key cascade.
        if vm.showSettings && !["t", "0", "1", "2", "3", "4"].contains(key) {
            return false
        }
        // While the rename-tag popup is open, swallow every single-key
        // shortcut (they'd mutate filters/theme behind the modal — e.g. after
        // ESC dropped the text-field focus but before the popup closed).
        if vm.renamingTag != nil || hardModal { return true }
        // Same for the import Merge/Replace and update-result popups — they're
        // modal cards, so even the theme/wallpaper preview keys go inert.
        if vm.pendingImport != nil || vm.updateStatus != nil { return true }
        switch key {
        case "0":
            vm.wallpaper = ""
            return true
        case "1", "2", "3", "4":
            let index = Int(key)! - 1
            if index < AppViewModel.wallpapers.count {
                vm.wallpaper = AppViewModel.wallpapers[index]
            }
            return true
        case "t":
            vm.chooseLightMode(!vm.isLightMode)
            return true
        case "p":
            vm.pinnedOnly.toggle()
            return true
        case "n":   // Notes filter (was M before memos were renamed notes)
            vm.memoOnly.toggle()
            return true
        case "k", "j", "l", "o":
            // Chinese/Symbol are folded into Other, so only the filterable
            // buckets have live shortcuts.
            if let category = ScriptCategory.filterable.first(where: { $0.shortcutKey == key }) {
                vm.toggleScript(category)
            }
            return true
        case "[":
            withAnimation(vm.useMotion ? .easeInOut(duration: 0.22) : nil) { leftPanelOpen.toggle() }
            return true
        case "]":
            withAnimation(vm.useMotion ? .easeInOut(duration: 0.22) : nil) { rightPanelOpen.toggle() }
            return true
        case "u":
            vm.cycleMutedFilter()
            return true
        case "i":
            vm.mutedOnly.toggle()
            return true
        case "x":
            vm.showFontIndex.toggle()
            return true
        default:
            return false
        }
    }

    // ⌘ + arrows: ↑/↓ adjust Font Size, →/← adjust Columns (→ increases).
    // Returns true when handled.
    private func handleCommandArrow(_ keyCode: Int) -> Bool {
        if hardModal { return true }
        if vm.showSettings { return false }
        switch keyCode {
        case 126: adjustFontSize(+1); return true   // up
        case 125: adjustFontSize(-1); return true   // down
        case 124: adjustColumns(+1); return true    // right
        case 123: adjustColumns(-1); return true    // left
        default: return false
        }
    }

    private func adjustFontSize(_ delta: Double) {
        let range = AppViewModel.previewOffsetRange
        vm.previewSizeOffset = min(max(range.lowerBound, vm.previewSizeOffset + delta), range.upperBound)
    }

    private func adjustColumns(_ delta: Int) {
        let maxC = max(1, vm.maxColumns)
        vm.columnCount = min(max(1, vm.columnCount + delta), maxC)
    }

    // ESC cascade step: close the detail overlay if it's open. Returns true when
    // it actually closed something (so the key is consumed for that press).
    private func closeDetailIfOpen() -> Bool {
        guard vm.selectedFamily != nil else { return false }
        vm.closeDetail()
        return true
    }

    // ESC cascade step: close the Settings modal if it's open. Returns true
    // when it actually closed something.
    private func closeSettingsIfOpen() -> Bool {
        // The update card sits above everything, so it heads the ESC
        // cascade. Locked (required), ESC is eaten and nothing behind closes.
        if let status = vm.launchUpdate {
            if !status.isRequired { vm.launchUpdate = nil }
            return true
        }
        // The sign-up gate has no way out but verifying (or Quit).
        if access.isLocked { return true }
        if vm.showGuide { vm.showGuide = false; return true }
        // The export menu is the smallest, most transient layer — close it first.
        if vm.exportMenu != nil {
            vm.exportMenu = nil
            return true
        }
        // The rename-tag popup sits above everything, so it closes first —
        // this is the head of the ESC cascade.
        if vm.renamingTag != nil {
            vm.renamingTag = nil
            return true
        }
        // The import Merge/Replace and update-result popups stack above
        // Settings — ESC closes just the popup, keeping Settings open.
        if vm.pendingImport != nil {
            vm.pendingImport = nil
            return true
        }
        if vm.updateStatus != nil {
            vm.updateStatus = nil
            return true
        }
        guard vm.showSettings else { return false }
        // A Clear All confirmation is open: let ESC fall through so it dismisses
        // only the dialog, keeping Settings open.
        if vm.isPresentingConfirm { return false }
        withAnimation(vm.useMotion ? .easeOut(duration: 0.18) : nil) { vm.showSettings = false }
        return true
    }

    // ⌘, toggles the Settings modal (the standard macOS settings shortcut).
    // Inert while the rename-tag popup is open — Settings would stack above
    // the modal and tangle the ESC cascade.
    private func toggleSettings() -> Bool {
        if vm.renamingTag != nil || hardModal { return true }
        withAnimation(vm.useMotion ? .easeOut(duration: 0.18) : nil) { vm.showSettings.toggle() }
        return true
    }

    // ⌘F focuses the search field (standard macOS Find shortcut), opening the
    // left panel first if it's collapsed. Works even while another text field
    // (memo, preview bar) is focused, like ⌘, does for Settings. Inert behind
    // the Settings modal or the rename-tag popup, same as other shortcuts.
    //
    // Focus is claimed via AppKit (makeFirstResponder on the field itself):
    // driving @FocusState programmatically proved unreliable here — with the
    // panel freshly inserted and still sliding, the request silently fails
    // and AppKit leaves focus wherever it was (e.g. the preview bar). The
    // FocusState binding syncs from the responder change, so the accent
    // highlight still follows.
    private func focusSearch() -> Bool {
        if vm.showSettings || vm.renamingTag != nil || hardModal { return true }
        if leftPanelOpen {
            Self.makeSearchFieldFirstResponder()
        } else {
            withAnimation(vm.useMotion ? .easeInOut(duration: 0.22) : nil) { leftPanelOpen = true }
            // Wait out the 0.22s slide: claiming focus mid-animation fails. With
            // motion off nothing slides, but the panel still has to be laid out
            // before its field exists to focus, so a short hop stands in.
            let delay = vm.useMotion ? 0.3 : 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                Self.makeSearchFieldFirstResponder()
            }
        }
        return true
    }

    // Locate the left panel's search NSTextField (SwiftUI's TextField backs
    // onto one, identified by its placeholder) and hand it key focus.
    private static func makeSearchFieldFirstResponder() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        if let field = findTextField(in: window.contentView, placeholder: "Search") {
            window.makeFirstResponder(field)
        }
    }

    private static func findTextField(in view: NSView?, placeholder: String) -> NSTextField? {
        guard let view else { return nil }
        if let tf = view as? NSTextField, tf.placeholderString == placeholder { return tf }
        for sub in view.subviews {
            if let found = findTextField(in: sub, placeholder: placeholder) { return found }
        }
        return nil
    }
}

// App-wide key monitor.
//
// ESC runs a one-step-per-press cascade (independent of text-editing state):
//   1. a text field is being edited → blur it
//   2. the Settings modal is open    → close it (via onCloseSettings)
//   3. the detail overlay is open    → close it (via onCloseDetail)
//   4. the window is fullscreen      → exit fullscreen
//
// Plain letter/number keys (no ⌘/⌥/⌃) are routed to `onKey`, but only when no
// text field is being edited so search / memo / preview keep normal typing.
// Both callbacks return true to consume the event.
private struct GlobalShortcutHandler: NSViewRepresentable {
    let onKey: (String) -> Bool
    let onCloseDetail: () -> Bool
    let onCloseSettings: () -> Bool
    let onToggleSettings: () -> Bool
    let onFocusSearch: () -> Bool
    let onCommandArrow: (Int) -> Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onKey = onKey
        context.coordinator.onCloseDetail = onCloseDetail
        context.coordinator.onCloseSettings = onCloseSettings
        context.coordinator.onToggleSettings = onToggleSettings
        context.coordinator.onFocusSearch = onFocusSearch
        context.coordinator.onCommandArrow = onCommandArrow
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onKey: onKey,
                    onCloseDetail: onCloseDetail,
                    onCloseSettings: onCloseSettings,
                    onToggleSettings: onToggleSettings,
                    onFocusSearch: onFocusSearch,
                    onCommandArrow: onCommandArrow)
    }

    final class Coordinator {
        var onKey: (String) -> Bool
        var onCloseDetail: () -> Bool
        var onCloseSettings: () -> Bool
        var onToggleSettings: () -> Bool
        var onFocusSearch: () -> Bool
        var onCommandArrow: (Int) -> Bool
        private var monitor: Any?

        init(onKey: @escaping (String) -> Bool,
             onCloseDetail: @escaping () -> Bool,
             onCloseSettings: @escaping () -> Bool,
             onToggleSettings: @escaping () -> Bool,
             onFocusSearch: @escaping () -> Bool,
             onCommandArrow: @escaping (Int) -> Bool) {
            self.onKey = onKey
            self.onCloseDetail = onCloseDetail
            self.onCloseSettings = onCloseSettings
            self.onToggleSettings = onToggleSettings
            self.onFocusSearch = onFocusSearch
            self.onCommandArrow = onCommandArrow
        }

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }

                // A modal panel (Save/Open) owns the keyboard while it's up — let
                // every key (incl. ESC to cancel and ⌘-combos) reach the panel
                // instead of driving the app's shortcuts behind it.
                if NSApp.modalWindow != nil { return event }

                // ESC cascade.
                if event.keyCode == 53 {
                    if let window = event.window, window.firstResponder is NSText {
                        window.makeFirstResponder(nil)
                        return nil
                    }
                    if self.onCloseSettings() { return nil }
                    if self.onCloseDetail() { return nil }
                    if let window = event.window, window.styleMask.contains(.fullScreen) {
                        window.toggleFullScreen(nil)
                        return nil
                    }
                    return event
                }

                let mods = event.modifierFlags.intersection([.command, .option, .control])

                // ⌘ + key combos.
                if mods == [.command] {
                    // ⌘, toggles Settings (standard macOS shortcut). Works even
                    // while editing text, like the system Settings shortcut.
                    if event.charactersIgnoringModifiers == "," {
                        if self.onToggleSettings() { return nil }
                    }
                    // ⌘F focuses the search field (standard macOS Find
                    // shortcut). Also works while editing text, so it can
                    // steal focus away from the memo/preview field. Like the
                    // plain-key path below, the Korean input source reports
                    // the key as its jamo (ㄹ), so map it back first.
                    if let raw = event.charactersIgnoringModifiers?.lowercased(),
                       Self.latinForHangul(raw) == "f" {
                        if self.onFocusSearch() { return nil }
                    }
                    // ⌘ + arrows: Font Size (↑/↓) and Columns (←/→). Skipped
                    // while editing text so ⌘-arrow keeps its navigation meaning.
                    if event.window?.firstResponder is NSText { return event }
                    if self.onCommandArrow(Int(event.keyCode)) { return nil }
                    return event
                }

                // The user guide owns plain ←/→ while it is up.
                if (event.keyCode == 123 || event.keyCode == 124), GuideArrowKeys.isActive {
                    return event
                }

                // Plain letter/number shortcuts. While a Korean input source is
                // active, a letter key reports its Hangul jamo, so map it back to
                // the Latin letter on the same physical key first.
                if event.window?.firstResponder is NSText { return event }
                if !mods.isEmpty { return event }
                guard let raw = event.charactersIgnoringModifiers?.lowercased() else { return event }
                let key = Self.latinForHangul(raw)
                guard self.onKey(key) else { return event }
                return nil
            }
        }

        // Korean 2-set (두벌식) layout: each key produces a jamo. Map those jamo
        // back to the Latin letter on the same physical key so single-key
        // shortcuts (t, w, p, m, k, j, c, l, s, o, …) still fire while the input
        // source is Korean.
        private static let hangulToLatin: [Character: String] = [
            "ㅂ": "q", "ㅃ": "q", "ㅈ": "w", "ㅉ": "w", "ㄷ": "e", "ㄸ": "e",
            "ㄱ": "r", "ㄲ": "r", "ㅅ": "t", "ㅆ": "t", "ㅛ": "y", "ㅕ": "u",
            "ㅑ": "i", "ㅐ": "o", "ㅒ": "o", "ㅔ": "p", "ㅖ": "p",
            "ㅁ": "a", "ㄴ": "s", "ㅇ": "d", "ㄹ": "f", "ㅎ": "g", "ㅗ": "h",
            "ㅓ": "j", "ㅏ": "k", "ㅣ": "l",
            "ㅋ": "z", "ㅌ": "x", "ㅊ": "c", "ㅍ": "v", "ㅠ": "b", "ㅜ": "n", "ㅡ": "m"
        ]

        private static func latinForHangul(_ s: String) -> String {
            guard s.count == 1, let ch = s.first, let latin = hangulToLatin[ch] else { return s }
            return latin
        }

        func uninstall() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit { uninstall() }
    }
}

// Floating rounded-square button that collapses ("−") or expands ("+") a side
// panel. Uses the left panel's button rounding while open; when collapsed and
// docked in a window corner it drops to a tiny radius so its corner nests
// concentrically inside the window's rounded corner.
private struct PanelToggleButton: View {
    @Environment(\.accentColors) private var accent
    let open: Bool
    let action: () -> Void
    @State private var hovering = false

    // Open: same rounding as the left-panel filter buttons. Collapsed: small,
    // for concentricity with the window corner.
    private var radius: CGFloat { open ? Theme.pillRadius + 2 : 8 }

    var body: some View {
        Button(action: action) {
            Image(systemName: open ? "minus" : "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovering ? accent.text : Color.secondary)
                .frame(width: 26, height: 26)
                .liquidGlass(in: RoundedRectangle(cornerRadius: radius, style: .continuous), interactive: true) { v in
                    v.background(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(hovering ? Theme.surfaceFillHover : Theme.surfaceFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .stroke(Theme.border, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(open ? "Collapse panel" : "Expand panel")
    }
}

private struct InitialFocusClearer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            view.window?.makeFirstResponder(nil)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// Window-wide wallpaper drawn as the top layer over the whole app at low
// opacity. Sits at the root, so filling the window needs no clipping or
// per-panel safe-area handling, and it never affects layout.
struct WallpaperOverlay: View {
    let name: String
    @Environment(\.colorScheme) private var colorScheme

    // Per-wallpaper blend mode for DARK mode. Unknown / "" falls back to
    // .normal, preserving the no-wallpaper path.
    private static let darkBlendModes: [String: BlendMode] = [
        "Wallpaper01": .softLight,
        "Wallpaper02": .plusLighter,
        "Wallpaper03": .screen,
        "Wallpaper04": .softLight
    ]

    // Per-wallpaper blend mode for LIGHT mode. Defaults to .multiply for any
    // wallpaper not listed (additive/lighten modes blow out against a bright
    // background, so .multiply is the sane default).
    private static let lightBlendModes: [String: BlendMode] = [
        "Wallpaper01": .exclusion,
        "Wallpaper02": .multiply,
        "Wallpaper03": .overlay,
        "Wallpaper04": .color
    ]

    // Per-mode opacity. Dark stays at 0.24 (subtle texture over the dark base);
    // light goes fully opaque because the L_ assets are designed to read at
    // full strength under .multiply.
    private static let darkOpacity: Double = 0.24
    private static let lightOpacity: Double = 0.5

    // Per-wallpaper light-mode opacity override. Falls back to lightOpacity.
    private static let lightOpacityOverrides: [String: Double] = [
        "Wallpaper01": 0.12,
        "Wallpaper03": 0.4,
        "Wallpaper04": 0.15
    ]

    // Per-wallpaper dark-mode opacity override. Falls back to darkOpacity.
    private static let darkOpacityOverrides: [String: Double] = [
        "Wallpaper04": 0.75
    ]

    private var resolvedImageName: String {
        // "" stays empty so the no-wallpaper branch below short-circuits.
        guard !name.isEmpty else { return "" }
        return colorScheme == .light ? "L_\(name)" : name
    }

    // All wallpapers ship as .webp now (≈25 KB – 1.5 MB vs 1–13 MB PNG).
    // NSImage decodes webp natively since macOS 11 via ImageIO.
    private static let imageExtension = "webp"

    private var resolvedBlendMode: BlendMode {
        if colorScheme == .light {
            return Self.lightBlendModes[name] ?? .multiply
        }
        return Self.darkBlendModes[name] ?? .normal
    }

    private var resolvedOpacity: Double {
        if colorScheme == .light {
            return Self.lightOpacityOverrides[name] ?? Self.lightOpacity
        }
        return Self.darkOpacityOverrides[name] ?? Self.darkOpacity
    }

    // Per-wallpaper light-mode color tint, multiplied onto the source image
    // before blending. Lets us warm/shift a flat solid color (e.g. nudge
    // Wallpaper04 toward a forsythia gold) without re-exporting the webp.
    // .white is a no-op, so unlisted wallpapers are unaffected.
    private static let lightTintOverrides: [String: Color] = [
        // 골드를 흰색에 50% 섞어 은은하게 곱한다 (gold ≈ 1.0,0.84,0.0)
        "Wallpaper01": Color(red: 1.0, green: 0.922, blue: 0.5),
        // 핑크를 흰색에 50% 섞어 은은하게 곱한다 (pink ≈ 1.0,0.753,0.796)
        "Wallpaper02": Color(red: 1.0, green: 0.877, blue: 0.898)
    ]

    private var resolvedTint: Color {
        guard colorScheme == .light else { return .white }
        return Self.lightTintOverrides[name] ?? .white
    }

    // One composited pass of the wallpaper image: a blend mode plus the opacity
    // it contributes at. Most wallpapers use a single layer (see resolvedLayers),
    // but a few stack passes to mix two blend modes of the same image.
    private struct BlendLayer {
        let mode: BlendMode
        let opacity: Double
    }

    // Per-wallpaper light-mode multi-layer overrides. When present, these stack
    // (bottom-to-top) instead of the single resolvedBlendMode/resolvedOpacity.
    // Empty for now; the mechanism stays for wallpapers that want it.
    private static let lightLayerOverrides: [String: [BlendLayer]] = [:]

    private var resolvedLayers: [BlendLayer] {
        if colorScheme == .light, let layers = Self.lightLayerOverrides[name] {
            return layers
        }
        return [BlendLayer(mode: resolvedBlendMode, opacity: resolvedOpacity)]
    }

    // A separate image composited on top of the base wallpaper layers, unlike
    // resolvedLayers which restacks the same wallpaper image. Used to lay a
    // shared "shine" highlight sheet over a wallpaper without baking it in.
    private struct Overlay {
        let imageName: String
        let mode: BlendMode
        let opacity: Double
    }

    // Per-wallpaper light-mode top overlay. Empty for now; the mechanism stays
    // for wallpapers that want it.
    private static let lightOverlays: [String: Overlay] = [:]

    private var resolvedOverlay: Overlay? {
        guard colorScheme == .light else { return nil }
        return Self.lightOverlays[name]
    }

    var body: some View {
        let imageName = resolvedImageName
        if !imageName.isEmpty, let img = Self.image(named: imageName, ext: Self.imageExtension) {
            ZStack {
                ForEach(Array(resolvedLayers.enumerated()), id: \.offset) { _, layer in
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(img.size.width / img.size.height, contentMode: .fill)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .clipped()
                        .colorMultiply(resolvedTint)
                        .compositingGroup()
                        .blendMode(layer.mode)
                        .opacity(layer.opacity)
                }
                if let overlay = resolvedOverlay,
                   let shine = Self.overlayImage(named: overlay.imageName, ext: Self.imageExtension) {
                    Image(nsImage: shine)
                        .resizable()
                        .aspectRatio(shine.size.width / shine.size.height, contentMode: .fill)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .clipped()
                        .compositingGroup()
                        .blendMode(overlay.mode)
                        .opacity(overlay.opacity)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        } else {
            Color.clear
        }
    }

    // Only one wallpaper is ever on screen, so cache a single decoded image
    // rather than an unbounded dictionary. Source art is ~3456×2234 (≈29 MB
    // decoded each); since the wallpaper is just a low-opacity, blended,
    // window-filling background, full resolution is wasted memory. We downscale
    // to maxWallpaperPixel on load, which drops each cached image to a few MB
    // and bounds total wallpaper memory to one image instead of growing every
    // time the wallpaper or theme changes.
    private static let maxWallpaperPixel = 2048
    private static var cachedKey: String?
    private static var cachedImage: NSImage?

    private static func image(named name: String, ext: String) -> NSImage? {
        // Key includes the extension to disambiguate variants under one logical
        // name (e.g. Wallpaper01 vs L_Wallpaper01).
        let key = "\(name).\(ext)"
        if key == cachedKey, let cached = cachedImage { return cached }
        guard let url = AppResources.bundle.url(
            forResource: name,
            withExtension: ext,
            subdirectory: "Wallpapers"
        ),
              let raw = NSImage(contentsOf: url)
        else { return nil }
        let image = downscaled(raw, maxPixel: maxWallpaperPixel)
        cachedKey = key
        cachedImage = image
        return image
    }

    // Overlay images get their own single slot so they don't thrash the base
    // wallpaper cache (both are on screen at once); total stays bounded to two.
    private static var cachedOverlayKey: String?
    private static var cachedOverlayImage: NSImage?

    private static func overlayImage(named name: String, ext: String) -> NSImage? {
        let key = "\(name).\(ext)"
        if key == cachedOverlayKey, let cached = cachedOverlayImage { return cached }
        guard let url = AppResources.bundle.url(
            forResource: name,
            withExtension: ext,
            subdirectory: "Wallpapers"
        ),
              let raw = NSImage(contentsOf: url)
        else { return nil }
        let image = downscaled(raw, maxPixel: maxWallpaperPixel)
        cachedOverlayKey = key
        cachedOverlayImage = image
        return image
    }

    /// Downscale so the longest side is at most `maxPixel`, preserving aspect.
    /// Renders into an explicit sRGB bitmap for a deterministic pixel size
    /// (NSImage.lockFocus would otherwise multiply by the screen backing scale).
    /// Images already within the limit are returned unchanged.
    private static func downscaled(_ image: NSImage, maxPixel: Int) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let longest = max(cg.width, cg.height)
        guard longest > maxPixel else { return image }
        let scale = Double(maxPixel) / Double(longest)
        let tw = max(1, Int((Double(cg.width) * scale).rounded()))
        let th = max(1, Int((Double(cg.height) * scale).rounded()))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let out = ctx.makeImage() else { return image }
        return NSImage(cgImage: out, size: NSSize(width: tw, height: th))
    }
}
