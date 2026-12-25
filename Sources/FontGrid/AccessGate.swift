import SwiftUI
import AppKit
import IOKit
import CryptoKit

// Email sign-up, one account per email.
//
// The app has no server of its own. Two Google pieces stand in for one:
//   - A Google Form takes (Email, Device ID, Code). A script
//     (Packaging/AccessSheet/Code.gs) mails the code, keeps a Members tab
//     keyed by a secret-key hash, and deletes the submission: no address is
//     stored.
//   - One tab of that sheet, published as CSV, lists the accounts as
//     (-, status, device IDs). The app finds its own by this Mac's ID. The
//     first column holds an email hash while 0.9.2 and older are supported;
//     this version ignores it. The list also carries
//     "QUOTA_FULL,yyyy-MM-dd" (Seoul date) once the day's mail is used up.
//
// Statuses: Pending, Active, Rejoined (= Active), Inactive (blocked by the
// owner), Withdrawn (left from Settings). An account holds up to five Macs;
// a Mac belongs to one account at a time.
//
// This is a soft gate for ordinary users, not DRM: the code is generated
// here, and an offline Mac is never stopped.
enum AccessConfig {
    static let formURL = URL(string: "https://docs.google.com/forms/d/e/1FAIpQLSdnhMuwSaEhEdR1j_KovSQSUymzKhtOVK-iLd7_l7Z4GAkpvQ/formResponse")!
    static let emailEntry = "entry.1208547884"
    static let deviceEntry = "entry.426223974"
    static let codeEntry = "entry.1027996907"
    static let directoryURL = URL(string: "https://docs.google.com/spreadsheets/d/e/2PACX-1vT8p8rYH0bIDdlN39XZGrR1T4XIlPzYNE0LBaWxrjPJ4RgVN9tqHhatcyGFcYamqifFQQgqf7a_QagR/pub?gid=1101103727&single=true&output=csv")!

    // Six characters from 30: digits and capitals without the look-alikes
    // O/0, I/1 and S/5.
    static let codeAlphabet = Array("2346789ABCDEFGHJKLMNPQRTUVWXYZ")
    static let codeLength = 6

    // The published list lags a few minutes behind the sheet. Right after
    // verifying, a missing row means "not published yet", not "removed".
    static let publishGrace: TimeInterval = 60 * 60

    // First line of the published list (written by Code.gs). A response
    // without it — an empty sheet mid-rewrite, a Google error page served
    // with 200 — is not the list, and must never read as "account removed".
    static let directoryMarker = "08FOSE_DIRECTORY"

    // How long a mailed code can be entered. The script takes the VERIFIED
    // that follows for 7 days after the request, so a Mac that was offline at
    // that moment can still deliver it later.
    static let codeLifetime: TimeInterval = 5 * 60 * 60

    // The script mails one address at most 5 times an hour and drops the
    // rest without a word. The app keeps the same count so it can say so
    // instead of showing "sent" for a mail that never goes out.
    static let mailsPerHour = 5
}

@MainActor
final class AccessController: ObservableObject {
    enum Phase: Equatable {
        case email
        case code(email: String)
        case verified
        case blocked
    }

    @Published private(set) var phase: Phase
    @Published private(set) var busy = false
    // One line in the band: an error, or the "sent" confirmation.
    @Published var message: Message? = nil

    struct Message: Equatable {
        let text: String
        let isError: Bool
    }

    var isLocked: Bool { phase != .verified }

    /// The Terms checkbox on the popup. Required before a code is sent.
    @Published var termsAgreed: Bool = UserDefaults.standard.bool(forKey: Key.termsAgreed) {
        didSet {
            defaults.set(termsAgreed, forKey: Key.termsAgreed)
            if termsAgreed, privacyAgreed, message?.text == Self.agreeFirst { message = nil }
        }
    }
    /// The Privacy checkbox next to it. Separate consent, also required.
    @Published var privacyAgreed: Bool = UserDefaults.standard.bool(forKey: Key.privacyAgreed) {
        didSet {
            defaults.set(privacyAgreed, forKey: Key.privacyAgreed)
            if termsAgreed, privacyAgreed, message?.text == Self.agreeFirst { message = nil }
        }
    }
    static let agreeFirst = "Check both boxes to continue."

    /// The address this Mac was verified with, for the Account row in Settings.
    var verifiedEmail: String? { defaults.string(forKey: Key.verifiedEmail) }
    /// The same, before there is a controller (app launch).
    static var savedEmail: String? { UserDefaults.standard.string(forKey: Key.verifiedEmail) }

    /// Around every change of the live data (AccountData): just before, to end
    /// edits in progress, and just after, to reload the stores.
    var onAccountWillChange: (() -> Void)?
    var onAccountChanged: (() -> Void)?

    private let defaults = UserDefaults.standard
    private enum Key {
        static let verifiedEmail = "access.verifiedEmail"
        static let verifiedAt = "access.verifiedAt"
        static let noticePending = "access.verifiedNoticePending"
        static let pendingEmail = "access.pendingEmail"
        static let pendingCode = "access.pendingCode"
        static let pendingAt = "access.pendingAt"
        static let blocked = "access.blocked"
        static let lastCheckDay = "access.lastCheckDay"
        static let termsAgreed = "access.termsAgreed"
        static let privacyAgreed = "access.privacyAgreed"
        static let sendLog = "access.sendLog"
        static let all = [verifiedEmail, verifiedAt, noticePending, pendingEmail,
                          pendingCode, pendingAt, blocked, lastCheckDay, termsAgreed, privacyAgreed,
                          sendLog]
    }

    let deviceID = AccessController.makeDeviceID()
    private var observers: [NSObjectProtocol] = []
    // A VERIFIED notice on its way, so overlapping triggers send it once.
    private var noticeInFlight = false

    init() {
        let d = UserDefaults.standard
        if d.bool(forKey: Key.blocked) {
            phase = .blocked
        } else if d.string(forKey: Key.verifiedEmail) != nil {
            phase = .verified
        } else if let email = d.string(forKey: Key.pendingEmail),
                  d.string(forKey: Key.pendingCode) != nil {
            // Quit while waiting for the mail: pick up at the code screen.
            phase = .code(email: email)
        } else {
            phase = .email
        }
    }

    // MARK: - Lifecycle

    /// Called once from RootView. Checks now if today hasn't been checked,
    /// then again whenever the day changes: at midnight, after sleep, or when
    /// the app comes back to the front on a new day.
    /// Run on each of the triggers below (day change, wake, activation), so
    /// other once-a-day work — the update check — can ride along. Not on
    /// start(): the launch has its own update check.
    var onCheckTrigger: (() -> Void)?

    func start() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkIfNewDay(); self?.onCheckTrigger?() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkIfNewDay(); self?.onCheckTrigger?() }
        })
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkIfNewDay(); self?.onCheckTrigger?() }
        })
        // A blocked Mac asks on every launch, so lifting the block in the
        // sheet frees it the next time it opens.
        if phase == .blocked { Task { await checkAccount() } } else { checkIfNewDay() }
    }

    private func checkIfNewDay() {
        guard phase == .verified || phase == .blocked else { return }
        // A verification the sheet hasn't heard about can't wait for the daily
        // check: the script takes it only for a while after the code request.
        // Every trigger (launch, activation, wake) tries again until it lands;
        // the daily check sends it first itself.
        if defaults.string(forKey: Key.lastCheckDay) != Self.localDay() {
            Task { await checkAccount() }
        } else if defaults.bool(forKey: Key.noticePending) {
            Task { await sendPendingNotice() }
        }
    }

    /// Tells the sheet this Mac verified, if it hasn't heard yet. False while
    /// the notice is still owed (offline, or already being sent).
    @discardableResult
    private func sendPendingNotice() async -> Bool {
        guard defaults.bool(forKey: Key.noticePending) else { return true }
        guard let email = verifiedEmail, !noticeInFlight else { return false }
        noticeInFlight = true
        defer { noticeInFlight = false }
        guard await Self.submit(email: email, device: deviceID, code: Self.verifiedMarker) else { return false }
        // Logged out (or on to another address) while it was on its way.
        guard verifiedEmail == email else { return false }
        defaults.set(false, forKey: Key.noticePending)
        defaults.set(Date(), forKey: Key.verifiedAt)   // restart the grace
        return true
    }

    /// Silent: no spinner, no message unless something changes. Offline or
    /// any failure leaves things as they are and the next trigger tries again.
    private func checkAccount() async {
        guard let email = verifiedEmail else { return }
        // The sheet never heard about this Mac's verification: tell it first.
        guard await sendPendingNotice() else { return }
        guard let dir = await Self.fetchDirectory() else { return }
        // Logged out while the list was loading: nothing left to check.
        guard verifiedEmail == email else { return }
        defaults.set(Self.localDay(), forKey: Key.lastCheckDay)

        let mine = dir.accounts.filter { $0.devices.contains(deviceID) }
        let verifiedAt = defaults.object(forKey: Key.verifiedAt) as? Date ?? .distantPast
        let settled = Date().timeIntervalSince(verifiedAt) > AccessConfig.publishGrace
        if !mine.isEmpty, mine.allSatisfy({ $0.status == "Inactive" }) {
            // Just verified with another address: the list may still show this
            // Mac on the blocked account it left.
            guard settled || phase == .blocked else { return }
            defaults.set(true, forKey: Key.blocked)
            phase = .blocked
            return
        }
        if mine.isEmpty && settled {
            // Withdrawn elsewhere, removed from the sheet, or this Mac taken
            // off the account: sign in again.
            signOut()
            message = Message(text: "Please verify your email again.", isError: false)
            return
        }
        if phase == .blocked {
            defaults.set(false, forKey: Key.blocked)
            phase = .verified
        }
    }

    /// Forgets the sign-up on this Mac and puts the account's data away, so
    /// the next account doesn't see it.
    private func signOut() {
        switchData { AccountData.shelve() }
        for key in Key.all { defaults.removeObject(forKey: key) }
        termsAgreed = false
        privacyAgreed = false
        phase = .email
    }

    private func switchData(_ change: () -> Void) {
        onAccountWillChange?()
        change()
        onAccountChanged?()
    }

    // MARK: - Sign-up

    static func isValidEmail(_ s: String) -> Bool {
        s.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
    }

    func sendCode(to rawEmail: String) {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidEmail(email) else {
            message = Message(text: "Enter a valid email address.", isError: true)
            return
        }
        guard termsAgreed, privacyAgreed else {
            message = Message(text: Self.agreeFirst, isError: true)
            return
        }
        guard !busy else { return }
        let resending = phase == .code(email: email)
        let sent = recentSends(to: email)
        if sent.count >= AccessConfig.mailsPerHour, let oldest = sent.min() {
            let minutes = max(1, Int((oldest.addingTimeInterval(3600).timeIntervalSinceNow / 60).rounded(.up)))
            message = Message(text: "Too many codes for this address. Try again in \(minutes) min.", isError: true)
            return
        }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            // A blocked address, or one already on five Macs, can't be told
            // apart here: the script answers by mail instead of a code.
            if let dir = await Self.fetchDirectory(), dir.quotaFullToday {
                message = Message(text: "Too many sign-ups today. Please try again tomorrow.", isError: true)
                return
            }
            let code = Self.makeCode()
            guard await Self.submit(email: email, device: deviceID, code: code) else {
                message = Message(text: "Couldn't send the code. Check your connection and try again.", isError: true)
                return
            }
            recordSend(to: email)
            defaults.set(email, forKey: Key.pendingEmail)
            defaults.set(code, forKey: Key.pendingCode)
            defaults.set(Date(), forKey: Key.pendingAt)
            phase = .code(email: email)
            message = resending ? Message(text: "We sent a new code.", isError: false) : nil
        }
    }

    func verify(_ input: String) {
        guard case .code(let email) = phase,
              let expected = defaults.string(forKey: Key.pendingCode) else { return }
        guard !pendingCodeExpired else {
            message = Message(text: "That code has expired. Press Resend Code for a new one.", isError: true)
            return
        }
        guard Self.normalizeCode(input) == expected else {
            message = Message(text: "That code doesn't match.", isError: true)
            return
        }
        defaults.set(email, forKey: Key.verifiedEmail)
        defaults.set(Date(), forKey: Key.verifiedAt)
        defaults.set(true, forKey: Key.noticePending)
        defaults.set(false, forKey: Key.blocked)
        // Checked just now, in effect: the next look is tomorrow.
        defaults.set(Self.localDay(), forKey: Key.lastCheckDay)
        defaults.removeObject(forKey: Key.pendingEmail)
        defaults.removeObject(forKey: Key.pendingCode)
        defaults.removeObject(forKey: Key.pendingAt)
        message = nil
        switchData { AccountData.activate(email) }
        phase = .verified
        // Tell the sheet now. A dropped connection is retried here a few
        // times, then on every launch, activation and wake (checkIfNewDay)
        // until it lands; the script takes it for 7 days.
        Task {
            for delay: UInt64 in [0, 10, 60, 300] {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                if await sendPendingNotice() || !defaults.bool(forKey: Key.noticePending) { return }
            }
        }
    }

    /// When this Mac asked the script to mail `email` within the last hour.
    private func recentSends(to email: String) -> [Date] {
        let log = defaults.dictionary(forKey: Key.sendLog) as? [String: [Double]] ?? [:]
        let hourAgo = Date().timeIntervalSince1970 - 3600
        return (log[email.lowercased()] ?? []).filter { $0 > hourAgo }.map { Date(timeIntervalSince1970: $0) }
    }

    private func recordSend(to email: String) {
        let hourAgo = Date().timeIntervalSince1970 - 3600
        var log = (defaults.dictionary(forKey: Key.sendLog) as? [String: [Double]] ?? [:])
            .compactMapValues { times -> [Double]? in
                let kept = times.filter { $0 > hourAgo }
                return kept.isEmpty ? nil : kept
            }
        log[email.lowercased(), default: []].append(Date().timeIntervalSince1970)
        defaults.set(log, forKey: Key.sendLog)
    }

    /// A mailed code is good for `codeLifetime`. No timestamp (never happens)
    /// counts as old.
    private var pendingCodeExpired: Bool {
        let at = defaults.object(forKey: Key.pendingAt) as? Date ?? .distantPast
        return Date().timeIntervalSince(at) > AccessConfig.codeLifetime
    }

    func changeEmail() {
        defaults.removeObject(forKey: Key.pendingEmail)
        defaults.removeObject(forKey: Key.pendingCode)
        defaults.removeObject(forKey: Key.pendingAt)
        message = nil
        phase = .email
    }

    /// From the blocked screen: leave the blocked account and sign up with
    /// a different address.
    func useAnotherEmail() {
        signOut()
        message = nil
    }

    /// Log Out. Only this Mac forgets its sign-up; the account and its other
    /// Macs are untouched, so it needs no connection. The account's data waits
    /// on this Mac for its next log-in (AccountData). The sheet keeps this
    /// Mac's place: verifying the same address again reuses it, and another
    /// address moves the Mac over.
    func logOut() {
        // The script still counts the mails it sent this hour, so the app
        // has to as well (see mailsPerHour).
        let sendLog = defaults.object(forKey: Key.sendLog)
        signOut()
        if let sendLog { defaults.set(sendLog, forKey: Key.sendLog) }
        message = nil
    }

    /// Delete Account. The sheet drops the Mac IDs and marks the row Withdrawn; this
    /// Mac forgets its sign-up and returns to the email screen. Returns false
    /// (and changes nothing) when offline.
    func withdraw() async -> Bool {
        guard let email = verifiedEmail else { return false }
        guard await Self.submit(email: email, device: deviceID, code: Self.withdrawMarker) else { return false }
        signOut()
        message = nil
        return true
    }

    static let verifiedMarker = "VERIFIED"
    static let withdrawMarker = "WITHDRAW"

    /// Reset everything wipes the app's whole defaults domain. Sign-up state
    /// isn't app data, so Settings carries it across the reset with these.
    static func savedState() -> [String: Any] {
        var kept: [String: Any] = [:]
        for key in Key.all { if let v = UserDefaults.standard.object(forKey: key) { kept[key] = v } }
        return kept
    }

    static func restore(_ kept: [String: Any]) {
        for (key, value) in kept { UserDefaults.standard.set(value, forKey: key) }
    }

    /// Keeps only code characters, upper-cased, at most six.
    static func normalizeCode(_ s: String) -> String {
        let allowed = Set(AccessConfig.codeAlphabet)
        return String(s.uppercased().filter { allowed.contains($0) }.prefix(AccessConfig.codeLength))
    }

    // MARK: - Network

    private struct Account {
        let status: String
        let devices: Set<String>
    }

    private struct Directory {
        let accounts: [Account]
        let quotaFullToday: Bool
    }

    private static func fetchDirectory() async -> Directory? {
        // Google serves the published CSV with a 5-minute cache per URL, so
        // a throwaway parameter makes every request a fresh one.
        var components = URLComponents(url: AccessConfig.directoryURL, resolvingAgainstBaseURL: false)!
        components.queryItems = (components.queryItems ?? []) +
            [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
        let request = URLRequest(url: components.url ?? AccessConfig.directoryURL,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 10)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { return nil }
        var accounts: [Account] = []
        var quotaFull = false
        var marked = false
        let today = seoulDay()
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
            guard fields.count >= 2, !fields[0].isEmpty else { continue }
            if fields[0] == AccessConfig.directoryMarker { marked = true; continue }
            if fields[0] == "QUOTA_FULL" {
                if fields[1] == today { quotaFull = true }
                continue
            }
            let devices = fields.count > 2
                ? Set(fields[2].split(separator: " ").map(String.init)) : []
            accounts.append(Account(status: fields[1], devices: devices))
        }
        guard marked else { return nil }
        return Directory(accounts: accounts, quotaFullToday: quotaFull)
    }

    private static func submit(email: String, device: String, code: String) async -> Bool {
        var request = URLRequest(url: AccessConfig.formURL, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let fields = [(AccessConfig.emailEntry, email),
                      (AccessConfig.deviceEntry, device),
                      (AccessConfig.codeEntry, code)]
        request.httpBody = fields
            .map { "\($0.0)=\(formEncode($0.1))" }
            .joined(separator: "&")
            .data(using: .utf8)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: - Helpers

    private static func makeCode() -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<AccessConfig.codeLength).map { _ in
            AccessConfig.codeAlphabet.randomElement(using: &rng)!
        })
    }

    /// The Mac's hardware UUID, hashed so the sheet never holds the raw value.
    /// Survives reinstalls and wiping the app's settings.
    private static func makeDeviceID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOPlatformExpertDevice"))
        defer { if service != 0 { IOObjectRelease(service) } }
        var raw = "unknown"
        if service != 0,
           let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString,
                                                       kCFAllocatorDefault, 0)?
               .takeRetainedValue() as? String {
            raw = value
        }
        let digest = SHA256.hash(data: Data(("08FOSE:" + raw).utf8))
        return digest.prefix(8).map { String(format: "%02X", $0) }.joined()
    }

    private static func localDay() -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    // The script stamps QUOTA_FULL with the Seoul date.
    private static func seoulDay() -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Seoul")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}

// MARK: - Onboarding popup

/// A 640×480 card over the dimmed window until this Mac is verified, or for
/// good once its account is blocked. The top 380pt are left empty for
/// onboarding art; every control lives in the 100pt band at the bottom.
/// Clicks behind it are swallowed; RootView swallows shortcuts.
struct AccessGateView: View {
    @ObservedObject var access: AccessController
    @Environment(\.accentColors) private var accent
    @Environment(\.colorScheme) private var colorScheme

    static let size = CGSize(width: 640, height: 480)
    static let bandHeight: CGFloat = 100
    static let neutralFill = Color.primary.opacity(0.06)

    @State private var email = ""
    @State private var code = ""
    @FocusState private var focused: Bool
    @State private var primaryHovering = false
    @State private var secondaryHovering = false
    @State private var resendHovering = false
    @State private var changeHovering = false
    @State private var showing: AccessDocument? = nil
    // The app is in English; these two texts also come in Korean.
    @State private var korean = Locale.preferredLanguages.first?.hasPrefix("ko") ?? false
    @State private var languageHovering = false
    @State private var closeHovering = false

    var body: some View {
        ZStack {
            Color.black.opacity(colorScheme == .light ? 0.25 : 0.45)
                .contentShape(Rectangle())
                .onTapGesture { }
            card
        }
        .ignoresSafeArea()
        .onAppear { focusSoon() }
        .onChange(of: access.phase) { _ in
            code = ""
            focusSoon()
        }
    }

    private var card: some View {
        VStack(spacing: 0) {
            topArea
            band
                .frame(height: Self.bandHeight)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // Hairline 99pt above the bottom edge, just over the control band,
        // across the full width, in the grey buttons' fill.
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Self.neutralFill)
                .frame(height: 1)
                .padding(.bottom, 99)
        }
        .background(Theme.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Theme.panelBackground)
                .shadow(color: .black.opacity(0.4), radius: 24, x: 0, y: 12)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(colorScheme == .light ? Color(white: 0.56) : Color.white.opacity(0.8),
                        lineWidth: 1)
        )
    }

    // Everything above the control band. The upper part is reserved for
    // onboarding art and feature notes; the Terms or Privacy panel covers it when open.
    // The agreement row sits at its foot, under the panel too.
    // The guide area (the artwork's frame, scaled to the popup's width) and,
    // right under it, the agreement row. The guide or the Terms panel sits
    // on the artwork (the guide steps aside while Terms is open).
    private var topArea: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                GuideBackdrop()
                if let showing {
                    documentPanel(showing)
                        .transition(.opacity)
                } else if access.phase != .blocked {
                    GuideView()
                        .transition(.opacity)
                }
            }
            .frame(width: GuideView.width, height: GuideView.height)
            Group {
                if access.phase != .blocked {
                    agreeRow
                        .padding(.horizontal, 24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.easeOut(duration: 0.15), value: showing)
    }

    // Title at the top; the text starts 120pt below the popup's top edge and
    // scrolls inside the rest of the area.
    private func documentPanel(_ document: AccessDocument) -> some View {
        ZStack(alignment: .topLeading) {
            HStack(alignment: .top) {
                Text(document.title(korean: korean))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button { korean.toggle() } label: {
                    Text(korean ? "English" : "한국어")
                        .font(.system(size: Theme.bodySize, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(Capsule().fill(languageHovering
                                                   ? Color.primary.opacity(0.12) : Self.neutralFill))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { languageHovering = $0 }
                Button { showing = nil } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(closeHovering
                                                  ? Color.primary.opacity(0.12) : Self.neutralFill))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { closeHovering = $0 }
                .help("Close")
            }
            .padding(.top, 24)
            .padding(.horizontal, 24)
            // Columns run edge to edge so they scroll out under the sides;
            // the first one starts at the usual 24pt inset.
            TermsColumns(text: document.attributed(korean: korean), inset: 24)
                .id("\(document) \(korean)")
                .frame(height: AccessTerms.blockHeight)
                .padding(.top, AccessTerms.bodyTop)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Transparent: the backdrop artwork shows through behind the text.
        .contentShape(Rectangle())
    }

    // Two separate consents, each a checkbox and a line whose last part is a
    // link that opens the text above.
    private var agreeRow: some View {
        HStack(spacing: 24) {
            AgreeCheck(isOn: $access.termsAgreed, lead: "I\u{2019}m 14 or older and agree to the ",
                       link: "Terms of Service") { showing = .terms }
            AgreeCheck(isOn: $access.privacyAgreed, lead: "I agree to the ",
                       link: "Privacy Notice") { showing = .privacy }
        }
    }

    private struct AgreeCheck: View {
        @Binding var isOn: Bool
        let lead: String
        let link: String
        let open: () -> Void
        @Environment(\.accentColors) private var accent
        @State private var hovering = false

        var body: some View {
            HStack(spacing: 10) {
                Button { isOn.toggle() } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(isOn ? accent.fill : AccessGateView.neutralFill)
                        if isOn {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel(lead + link)
                .accessibilityValue(isOn ? "On" : "Off")
                HStack(spacing: 0) {
                    Text(lead)
                        .foregroundStyle(.secondary)
                        .onTapGesture { isOn.toggle() }
                    Button(action: open) {
                        Text(link)
                            .foregroundStyle(accent.text)
                            .underline(true, color: hovering ? accent.text : accent.text.opacity(0.4))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { hovering = $0 }
                }
                .font(.system(size: Theme.bodySize))
                .fixedSize()
            }
        }
    }

    // Prompt, then field + action, then message (+ links). 16 + 8 + 30 + 8 + 14
    // inside 12pt top and bottom padding.
    private var band: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch access.phase {
            case .email:            emailStep
            case .code(let email):  codeStep(email)
            case .blocked:          blockedStep
            case .verified:         EmptyView()
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Steps

    @ViewBuilder private var emailStep: some View {
        prompt("Enter your email to use 08FOSE.")
        HStack(spacing: 8) {
            field("Email", text: $email, monospaced: false)
                .onSubmit { access.sendCode(to: email) }
            primaryButton(access.busy ? "Sending…" : "Send Code") {
                access.sendCode(to: email)
            }
            .disabled(access.busy)
        }
        messageLine
    }

    @ViewBuilder private func codeStep(_ address: String) -> some View {
        prompt("We sent a code to \(address).")
        HStack(spacing: 8) {
            field("6 characters", text: $code, monospaced: true)
                .frame(width: 200)
                .onChange(of: code) { new in
                    let clean = AccessController.normalizeCode(new)
                    if clean != new { code = clean }
                    if access.message?.isError == true { access.message = nil }
                }
                .onSubmit { access.verify(code) }
            primaryButton("Verify") { access.verify(code) }
                .disabled(code.count < AccessConfig.codeLength)
            Spacer(minLength: 8)
            neutralButton(access.busy ? "Sending…" : "Resend Code", hovering: $resendHovering) {
                access.sendCode(to: address)
            }
            .disabled(access.busy)
            neutralButton("Change Email", hovering: $changeHovering) {
                email = address
                access.changeEmail()
            }
        }
        messageLine
    }

    @ViewBuilder private var blockedStep: some View {
        Text("This account has been blocked.")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(height: 16)
        HStack(spacing: 8) {
            primaryButton("Use Another Email") { access.useAnotherEmail() }
            secondaryButton("Quit") { NSApp.terminate(nil) }
            Spacer(minLength: 0)
        }
        Color.clear.frame(height: 14)
    }

    // MARK: Parts

    private func prompt(_ s: String) -> some View {
        Text(s)
            .font(.system(size: Theme.bodySize))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(height: 16)
    }

    private func field(_ placeholder: String, text: Binding<String>, monospaced: Bool) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(monospaced ? .system(size: 15, design: .monospaced) : .system(size: 13))
            .tracking(monospaced ? 3 : 0)
            .autocorrectionDisabled()
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: Theme.pillRadius).fill(Theme.surfaceFill))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.pillRadius)
                    .stroke(focused ? accent.fill.opacity(0.5) : Theme.border, lineWidth: 1)
            )
            .focused($focused)
    }

    private var messageText: some View {
        Text(access.message?.text ?? " ")
            .font(.system(size: Theme.smallSize))
            .foregroundStyle(access.message?.isError == true ? Color.red : Color.secondary)
            .lineLimit(1)
    }

    // Fixed slot so the band doesn't jump when a message appears.
    private var messageLine: some View {
        messageText.frame(height: 14)
    }

    private func focusSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focused = true }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: Theme.bodySize, weight: .medium))
                .foregroundStyle(accent.text)
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .fill(accent.fill.opacity(primaryHovering ? 0.24 : 0.15))
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { primaryHovering = $0 }
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: Theme.bodySize, weight: .medium))
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .fill(secondaryHovering ? Theme.surfaceFillHover : Theme.surfaceFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .stroke(Theme.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { secondaryHovering = $0 }
    }

    // Verify's shape and size, in grey instead of the accent.
    private func neutralButton(_ title: String, hovering: Binding<Bool>,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: Theme.bodySize, weight: .medium))
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: Theme.pillRadius)
                        .fill(hovering.wrappedValue ? Color.primary.opacity(0.12) : Self.neutralFill)
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering.wrappedValue = $0 }
    }
}

// MARK: - Guide

/// The artwork behind the guide: the 729×380 design frame scaled to the
/// popup's width, top-centre, never cropped.
struct GuideBackdrop: View {
    var body: some View {
        Image("OnboardingBackground", bundle: AppResources.bundle)
            .resizable()
            .scaledToFit()
            .frame(width: GuideView.width, height: GuideView.height, alignment: .top)
            .opacity(0.3)   // 30% of the PNG's own strength, so the guide reads first
            .accessibilityHidden(true)
    }
}

/// The onboarding / user guide. Pages are laid out in the 729×380 design
/// frame (Figma "image", node 5721:399) and scaled to the popup's width;
/// text uses the app's own sizes. Shown in the sign-up popup's top area and
/// on its own from Settings › User guide. More pages (images, Lottie,
/// video) slot into `page(_:)`.
struct GuideView: View {
    @Environment(\.accentColors) private var accent
    @EnvironmentObject private var toasts: ToastCenter
    @State private var index = 0
    @State private var buttonHovering = false
    @State private var prevHovering = false
    @State private var nextHovering = false

    /// Settings › User guide: ←/→ page from the start. In the sign-up popup
    /// they only take over once Take a Tour is pressed, so until then the
    /// arrows stay with the email field.
    var alwaysArmed = false
    @State private var armed = false

    static let designSize = CGSize(width: 729, height: 380)
    static let width: CGFloat = 640
    static var scale: CGFloat { width / designSize.width }
    static var height: CGFloat { (designSize.height * scale).rounded() }
    static var pageCount: Int { 1 + sections.count }   // welcome, then each section
    // The design's 11px text, scaled with the frame like everything else
    // (10pt: the app's section-header size).
    static let textSize: CGFloat = Theme.sectionHeaderSize

    var body: some View {
        page(index)
            .frame(width: Self.width, height: Self.height, alignment: .topLeading)
            .clipped()
            .background(
                GuideArrowKeys(enabled: alwaysArmed || armed) { step in
                    if step > 0 { next() } else { previous() }
                }
            )
    }

    private func takeTour() {
        armed = true
        // Leave the email field so ←/→ reach the guide instead of its cursor.
        NSApp.keyWindow?.makeFirstResponder(nil)
        next()
    }

    private var hasNext: Bool { index < Self.pageCount - 1 }

    // On the last page Next is disabled; the guide then stays until the
    // popup closes (Settings) or the user signs in below (first run).
    private func next() {
        if hasNext { index += 1 }
    }

    private func previous() {
        if index > 0 { index -= 1 }
    }

    /// Design-frame units to points.
    private func d(_ v: CGFloat) -> CGFloat { v * Self.scale }

    @ViewBuilder private func page(_ i: Int) -> some View {
        switch i {
        case 0:  welcome
        default: sectionPage(Self.sections[i - 1])
        }
    }

    private var welcome: some View {
        ZStack(alignment: .topLeading) {
            Image("GuideLogo", bundle: AppResources.bundle)
                .resizable()
                .interpolation(.high)
                .frame(width: d(371), height: d(371))
                .offset(x: 16, y: d(5) - 4)  // 16pt right of, 4pt above the Figma position
                .accessibilityHidden(true)

            Image("GuideTitle", bundle: AppResources.bundle)
                .renderingMode(.template)
                .resizable()
                .foregroundStyle(.primary)
                .frame(width: d(142), height: d(44))
                .offset(x: d(390), y: d(51))
                .accessibilityLabel("08FOSE User Guide")

            Text("Version \(Theme.appVersion)")
                .font(.system(size: Self.textSize))
                .foregroundStyle(accent.text)
                .offset(x: d(392), y: d(124))

            Text("Fonts shown in 08FOSE are installed on your Mac and remain the property of their respective owners. Each font's own license governs how it may be used. 08FOSE includes no fonts; it previews the ones you have and can save the text you type as an image. Built with Apple system frameworks (SwiftUI, AppKit). No third-party code is bundled.")
                .font(.system(size: Self.textSize))
                .foregroundStyle(.primary)
                .lineSpacing(1.5)
                .frame(width: d(290), alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .offset(x: d(392), y: d(166))

            Button(action: takeTour) {
                Image("GuideTakeATour", bundle: AppResources.bundle)
                    .renderingMode(.template)
                    .resizable()
                    .foregroundStyle(.primary)
                    // The SVG's 137×13 glyphs, centred in the Figma text
                    // node's 140×23 box.
                    .frame(width: d(137), height: d(13))
                    .frame(width: d(140), height: d(23))
                    .opacity(buttonHovering ? 0.6 : 1)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { buttonHovering = $0 }
            .accessibilityLabel("Take a Tour")
            .offset(x: d(390), y: d(314))
        }
    }
}

extension GuideView {
    /// One guide section: a numbered diagram on the left, number and title,
    /// a text that names each numbered part (bold) and explains it (light).
    struct Section {
        let number: String
        let title: String
        let image: String
        let parts: [(name: String, text: String)]
        /// A closing page's plain text instead of numbered parts. An
        /// `email` inside it becomes a link that copies the address.
        var closing: (text: String, email: String)? = nil
    }

    static let contactEmail = "emile@kakao.com"

    // Text stays within 10 lines of the 290-unit column.
    static let sections: [Section] = [
        Section(number: "01", title: "The Window", image: "GuideLayout", parts: [
            ("1 Filters", "Narrow the list by weight count, script, pins, notes or muted fonts. Below them, set columns, font size, theme and wallpaper."),
            ("2 Grid", "Every installed font, set in your own sample text. Click a cell to see its weights, details and glyphs; the index at its side jumps to a letter."),
            ("3 Library", "The fonts you've pinned, the tags from your notes and the glyphs you've copied, side by side."),
            ("4 Sample bar", "Type here to change what every cell shows.")
        ]),
        Section(number: "02", title: "Sample Text", image: "GuideSection2", parts: [
            ("1 Input source", "The key shows which keyboard you are typing in. Click it to switch, say from English to Korean, without leaving the app."),
            ("2 Sample bar", "Type a word or a whole sentence here and every font in the grid sets it at once, so you can compare them as you write.")
        ]),
        Section(number: "03", title: "Font Cells", image: "GuideSection3", parts: [
            ("1 Name", "The font's family name."),
            ("2 Weights", "How many weights the family has; VF marks a variable font. Hover over a cell to see its weights right away."),
            ("3 Note", "This dot means the font has a note, and its cell gets an outline. Words written with # in a note work as tags too."),
            ("4 Pin", "Shows the font is pinned. Click it to pin or unpin; your pinned fonts are listed at the top right of the app.")
        ]),
        Section(number: "04", title: "Font Details", image: "GuideSection4", parts: [
            ("1 Header", "The font's name and weights, with buttons to pin it, copy its name, show it in Finder or mute it."),
            ("2 Samples", "Your text in each weight. Type over it to try your own, or export the sample."),
            ("3 Glyphs", "Every glyph in the font. Click one to copy it to the clipboard."),
            ("4 Info", "Technical details: format, file size, scripts, features, copyright and more."),
            ("5 Note", "Fix a sample text for this font, or write #words to tag it.")
        ]),
        Section(number: "04-1", title: "Font Header", image: "GuideSection5", parts: [
            ("1 Pin", "Adds the font to your pinned list at the top right of the app. Click again to unpin."),
            ("2 Copy name", "Copies the family name to the clipboard, ready to paste into a design app."),
            ("3 Show in Finder", "Opens the folder that holds the font file, with the file selected."),
            ("4 Mute", "Puts a font you rarely use to sleep. With Hide muted on it leaves the grid; the Muted filter lists only muted fonts.")
        ]),
        Section(number: "04-2", title: "Font Samples", image: "GuideSection6", parts: [
            ("1 Try it out", "Click a sample to type your own text in that weight. Each row keeps its own words; they aren't saved, and they clear when you open another font."),
            ("2 Export", "Opens a menu to save the row as PNG or SVG straight to Downloads, or to copy it and paste into Figma and other design apps as editable vectors. The artwork is white in dark mode and black in light mode.")
        ]),
        Section(number: "04-3", title: "Glyphs", image: "GuideSection7", parts: [
            ("1 Weight", "Choose which weight's glyphs to show."),
            ("2 Copy", "Click a glyph to copy it. It's also kept in the Glyphs list at the bottom right, ready to copy again."),
            ("3 No character", "An outlined cell is a glyph with no character of its own, so it can't be copied."),
            ("4 Add", "⌘\u{2011}click a glyph to add it to the end of every sample above. This works for outlined glyphs too, so you can export them as PNG or SVG."),
            ("5 Inspect", "Roll over a glyph and hold Space to blow it up across the card, or ⌥ Option to see it as outlines.")
        ]),
        Section(number: "04-4", title: "Note & Specimen", image: "GuideSection8", parts: [
            ("1 Note", "Write anything about the font. A font with a note gets a round dot and an outline in the grid."),
            ("2 Tags", "Words written with # become tags. They gather in the Tags list at the right, where picking one shows only the fonts that carry it."),
            ("3 Specimen", "Text set here replaces the sample for this font only, in the grid and in every weight above. Its dot in the grid turns square.")
        ]),
        Section(number: "05", title: "Go Explore!", image: "GuideSection9", parts: [],
                closing: ("That's the tour, but not the whole story! 08FOSE is full of little touches we haven't mentioned, and a few easter eggs are hiding in there too. Click around, try things and see what turns up. Got an idea, a wish or a question? Drop a line to \(contactEmail). I'd love to hear from you!", contactEmail))
    ]

    // Figma node 5721:486.
    func sectionPage(_ section: Section) -> some View {
        ZStack(alignment: .topLeading) {
            Image(section.image, bundle: AppResources.bundle)
                .resizable()
                .interpolation(.high)
                .frame(width: d(362), height: d(380))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(section.number)
                    .font(.system(size: Self.sectionSize, weight: .ultraLight, design: .monospaced))
                Text(section.title)
                    .font(.system(size: Self.sectionSize, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(.primary)
            .offset(x: d(390), y: d(51))

            bodyText(section)
            .font(.system(size: Self.textSize))
            .foregroundStyle(.primary)
            .lineSpacing(1.5)
            .frame(width: d(290), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .offset(x: d(392), y: d(123))
            .environment(\.openURL, OpenURLAction(handler: copyEmail))

            navButton("GuidePrev", label: "Previous", hovering: $prevHovering, action: previous)
                .offset(x: d(392), y: d(314))
            navButton("GuideNext", label: "Next", enabled: hasNext,
                      hovering: $nextHovering, action: next)
                .offset(x: d(624), y: d(314))
        }
    }

    static let sectionSize: CGFloat = 15

    func bodyText(_ section: Section) -> Text {
        if let closing = section.closing {
            var text = AttributedString(closing.text)
            if let range = text.range(of: closing.email) {
                text[range].link = URL(string: "mailto:\(closing.email)")
                text[range].foregroundColor = Self.partNameColor
                text[range].underlineStyle = .single
            }
            return Text(text).fontWeight(.light)
        }
        return section.parts.reduce(Text("")) { text, part in
            // No-break space keeps a number on the same line as its name.
            text + Text(part.name.replacingOccurrences(of: " ", with: "\u{00A0}") + " ")
                .fontWeight(.bold)
                .foregroundColor(Self.partNameColor)
                 + Text(part.text + " ").fontWeight(.light)
        }
    }

    /// The closing page's email link: copy the address instead of opening Mail.
    func copyEmail(_ url: URL) -> OpenURLAction.Result {
        guard url.scheme == "mailto" else { return .systemAction }
        let address = String(url.absoluteString.dropFirst("mailto:".count))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
        toasts.show(Toast(style: .success, title: "Email copied", detail: address))
        return .handled
    }
    /// #EA5009, the orange of the diagrams' numbered badges.
    static let partNameColor = Color(red: 0xEA / 255, green: 0x50 / 255, blue: 0x09 / 255)

    // The SVG's 64×13 glyphs centred in the Figma text node's 65×23 box,
    // on the same line as Take a Tour.
    func navButton(_ asset: String, label: String, enabled: Bool = true,
                   hovering: Binding<Bool>,
                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(asset, bundle: AppResources.bundle)
                .renderingMode(.template)
                .resizable()
                .foregroundStyle(.primary)
                .frame(width: d(64), height: d(13))
                .frame(width: d(65), height: d(23))
                .opacity(enabled ? (hovering.wrappedValue ? 0.6 : 1) : 0.4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!enabled)
        .onHover { hovering.wrappedValue = enabled && $0 }
        .accessibilityLabel(label)
    }
}

/// ←/→ turn the guide's pages while it holds the keyboard. Arrows still go
/// to a focused text field (the email or code field), and ⌘/⌥/⌃/⇧ combos
/// are left alone. While this is armed, the app's other arrow handlers (the
/// detail view's font stepping, the shortcut monitor) let the keys through.
struct GuideArrowKeys: NSViewRepresentable {
    var enabled: Bool
    var onStep: (Int) -> Void

    @MainActor static var isActive: Bool { Coordinator.current?.enabled == true }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.install()
        return NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.enabled = enabled
        context.coordinator.onStep = onStep
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(enabled: enabled, onStep: onStep)
    }

    @MainActor final class Coordinator {
        static weak var current: Coordinator?
        var enabled: Bool
        var onStep: (Int) -> Void
        private var monitor: Any?

        init(enabled: Bool, onStep: @escaping (Int) -> Void) {
            self.enabled = enabled
            self.onStep = onStep
        }

        func install() {
            guard monitor == nil else { return }
            Coordinator.current = self
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.enabled,
                      event.keyCode == 123 || event.keyCode == 124 else { return event }
                if NSApp.modalWindow != nil { return event }
                if event.window?.firstResponder is NSText { return event }
                if !event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                    return event
                }
                self.onStep(event.keyCode == 124 ? 1 : -1)
                return nil
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if Coordinator.current === self { Coordinator.current = nil }
        }
    }
}

/// Settings › User guide: the guide on its own, without the sign-up band.
struct GuidePopup: View {
    let onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var closeHovering = false

    var body: some View {
        ZStack {
            Color.black.opacity(colorScheme == .light ? 0.25 : 0.45)
                .contentShape(Rectangle())
                .onTapGesture { onClose() }
            card
        }
        .ignoresSafeArea()
    }

    private var card: some View {
        ZStack(alignment: .topLeading) {
            GuideBackdrop()
            GuideView(alwaysArmed: true)
        }
        .frame(width: GuideView.width, height: GuideView.height)
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.primary.opacity(closeHovering ? 0.12 : 0.06)))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { closeHovering = $0 }
            .help("Close")
            .padding(.top, 18)
            .padding(.trailing, 18)
        }
        .background(Theme.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Theme.panelBackground)
                .shadow(color: .black.opacity(0.4), radius: 24, x: 0, y: 12)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(colorScheme == .light ? Color(white: 0.56) : Color.white.opacity(0.8),
                        lineWidth: 1)
        )
    }
}

// MARK: - Terms text

/// Shown in the popup's Terms panel: one running text, each section's title
/// in bold, the rest light, set in 400pt columns of 12 lines that continue
/// to the right. DRAFT wording, to be reviewed by the owner.
enum AccessTerms {
    static let bodyTop: CGFloat = 100   // from the popup's top edge
    static let fontSize: CGFloat = 12
    static let lineHeight: CGFloat = 18
    static let linesPerColumn = 12
    static let columnWidth: CGFloat = 400
    static let columnGap: CGFloat = 30
    static var blockHeight: CGFloat { lineHeight * CGFloat(linesPerColumn) }

    static let contactEmail = "emile@kakao.com"
    static let policyURL = URL(string: "https://08fose.vercel.app/privacy")!
}

/// The two texts behind the sign-up checkboxes. The full privacy policy is on
/// the website (website/privacy.html): change what is collected or how long it
/// is kept in both places.
enum AccessDocument {
    case terms, privacy

    func title(korean: Bool) -> String {
        switch self {
        case .terms:   return korean ? "이용약관" : "Terms of Service"
        case .privacy: return korean ? "개인정보 수집·이용 동의" : "Privacy Notice"
        }
    }

    private typealias Part = (title: String, text: String)

    private func parts(korean: Bool) -> [Part] {
        switch (self, korean) {
        case (.terms, false): return [
            ("", "08FOSE is a free app for browsing the fonts installed on your Mac. By checking the box, you agree to the terms below."),
            ("Who can sign up.", "Anyone aged 14 or older. One account can be used on up to 5 Macs."),
            ("Blocking.", "The developer may block an account that misuses the app. A blocked account can no longer use 08FOSE."),
            ("Leaving.", "You can delete your account at any time in Settings › Account."),
            ("The app itself.", "08FOSE is provided as is, without warranty. Do not redistribute the app without the developer's written permission."),
            ("Fonts.", "Fonts shown in 08FOSE belong to their owners and are governed by their own licenses."),
            ("Contact.", "Write to")]
        case (.terms, true): return [
            ("", "08FOSE는 Mac에 설치된 서체를 살펴보는 무료 앱입니다. 체크하면 아래 약관에 동의하게 됩니다."),
            ("가입 대상.", "만 14세 이상이면 가입할 수 있습니다. 한 계정으로 Mac을 5대까지 쓸 수 있습니다."),
            ("이용 차단.", "앱을 부정하게 이용하는 계정은 개발자가 차단할 수 있으며, 차단된 계정으로는 08FOSE를 쓸 수 없습니다."),
            ("탈퇴.", "설정(Settings) › Account에서 언제든 계정을 삭제할 수 있습니다."),
            ("앱.", "08FOSE는 있는 그대로 제공되며 별도의 보증을 하지 않습니다. 개발자의 서면 허가 없이 앱을 재배포할 수 없습니다."),
            ("서체.", "앱에 표시되는 서체의 권리는 각 권리자에게 있으며, 사용에는 각 서체의 라이선스가 적용됩니다."),
            ("문의.", "")]
        case (.privacy, false): return [
            ("What we collect.", "Your email address, and an ID for your Mac made by a one-way conversion of its hardware number."),
            ("Why.", "To send your verification code, and to manage access: up to 5 Macs per account, blocking misuse and recognizing a returning member. No newsletters or ads."),
            ("How long.", "Your email address is deleted from our records right after the mail is sent; the sent mail itself is deleted within about 31 days. What stays is a code made from your address with a secret key, your Mac IDs and sign-up dates, until you delete your account. After that the code and dates are kept for 1 year to recognize you if you return. Sign-ups not verified are deleted after 7 days."),
            ("Your choice.", "You may decline, but 08FOSE can't be used without signing up."),
            ("Where.", "On Google's servers, which may be outside your country. A list of Mac IDs and account status, without email addresses, is readable online so the app can check itself."),
            ("Full policy.", "08fose.vercel.app/privacy"),
            ("Contact.", "Write to")]
        case (.privacy, true): return [
            ("수집 항목.", "이메일 주소, Mac ID(하드웨어 번호를 되돌릴 수 없게 변환한 값)"),
            ("이용 목적.", "인증 코드 발송과 이용 관리(계정당 Mac 5대 제한, 부정 이용 차단, 재가입 확인). 소식지나 광고는 보내지 않습니다."),
            ("보유 기간.", "이메일 주소는 메일을 보낸 직후 기록에서 삭제하고, 보낸 메일은 약 31일 안에 삭제합니다. 이메일을 비밀 키로 변환한 값, Mac ID, 가입 일시는 탈퇴할 때까지 보관합니다. 탈퇴 후에는 재가입 확인을 위해 변환값과 일시만 1년간 보관합니다. 인증하지 않은 가입은 7일 뒤 삭제합니다."),
            ("거부할 권리.", "동의하지 않을 수 있으며, 이 경우 가입할 수 없어 08FOSE를 사용할 수 없습니다."),
            ("보관 장소.", "해외에 있을 수 있는 Google 서버에 보관합니다. 앱이 이용 상태를 확인할 수 있도록 Mac ID와 계정 상태 목록은 이메일 없이 인터넷에서 읽을 수 있습니다."),
            ("전체 처리방침.", "08fose.vercel.app/privacy"),
            ("문의.", "")]
        }
    }

    func attributed(korean: Bool) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = AccessTerms.lineHeight
        para.maximumLineHeight = AccessTerms.lineHeight
        para.lineBreakStrategy = .hangulWordPriority
        func run(_ s: String, _ weight: NSFont.Weight) -> NSAttributedString {
            NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: AccessTerms.fontSize, weight: weight),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: para
            ])
        }
        func link(_ s: String, _ url: URL?) -> NSAttributedString {
            let out = NSMutableAttributedString(attributedString: run(s, .light))
            if let url {
                out.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue],
                                  range: NSRange(location: 0, length: out.length))
            }
            return out
        }
        let out = NSMutableAttributedString()
        let policy = "08fose.vercel.app/privacy"
        for part in parts(korean: korean) {
            if !part.title.isEmpty { out.append(run(part.title + " ", .bold)) }
            if part.text == policy {
                out.append(link(policy, AccessTerms.policyURL))
                out.append(run(" ", .light))
            } else if !part.text.isEmpty {
                out.append(run(part.text + " ", .light))
            }
        }
        // Ends the text, underlined and linked to a new mail.
        let mail = link(AccessTerms.contactEmail, URL(string: "mailto:" + AccessTerms.contactEmail))
        out.append(mail)
        return out
    }
}

/// One text flowing through fixed-size columns, left to right, inside a
/// sideways scroll view with no scroller. A vertical wheel or swipe scrolls
/// sideways too. TextKit does the flow: one layout manager, one text
/// container per column.
struct TermsColumns: NSViewRepresentable {
    let text: NSAttributedString
    var inset: CGFloat = 24

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = SidewaysScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .allowed

        let width = AccessTerms.columnWidth
        let height = AccessTerms.blockHeight
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)

        let doc = FlippedView()
        var x = inset
        for _ in 0..<50 {
            let container = NSTextContainer(size: NSSize(width: width, height: height))
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let view = NSTextView(frame: NSRect(x: x, y: 0, width: width, height: height),
                                  textContainer: container)
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = .zero
            view.isVerticallyResizable = false
            view.isHorizontallyResizable = false
            // Links keep the text colour, underlined, rather than system blue.
            view.linkTextAttributes = [.foregroundColor: NSColor.labelColor,
                                       .underlineStyle: NSUnderlineStyle.single.rawValue,
                                       .cursor: NSCursor.pointingHand]
            doc.addSubview(view)
            x += width + AccessTerms.columnGap
            if NSMaxRange(layout.glyphRange(for: container)) >= layout.numberOfGlyphs { break }
        }
        doc.frame = NSRect(x: 0, y: 0, width: x - AccessTerms.columnGap + inset, height: height)
        scroll.documentView = doc
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    private final class SidewaysScrollView: NSScrollView {
        override func scrollWheel(with event: NSEvent) {
            guard event.scrollingDeltaX == 0, event.scrollingDeltaY != 0 else {
                super.scrollWheel(with: event)
                return
            }
            let clip = contentView
            let step = event.hasPreciseScrollingDeltas ? 1 : 10
            let maxX = max(0, (documentView?.frame.width ?? 0) - clip.bounds.width)
            var origin = clip.bounds.origin
            origin.x = min(max(0, origin.x - event.scrollingDeltaY * CGFloat(step)), maxX)
            clip.scroll(to: origin)
            reflectScrolledClipView(clip)
        }
    }
}
