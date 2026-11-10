import AppKit
import ServiceManagement
import SwiftUI

// Paths shared with Resources/domainguard.sh (the root service does the actual blocking).
let serviceDir = "/Library/Application Support/DomainGuard"
let rulesPath = serviceDir + "/rules.txt"
let statusPath = serviceDir + "/status.txt"
let plistPath = "/Library/LaunchDaemons/com.domainguard.service.plist"

struct Rule: Identifiable {
    let id = UUID()
    var domain: String
    var countries: [String]
}

func countryName(_ code: String) -> String {
    Locale.current.localizedString(forRegionCode: code) ?? code
}

func flag(_ code: String) -> String {
    String(String.UnicodeScalarView(code.unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }))
}

/// Real countries only (2-letter codes that belong to a continent), sorted by name.
let allCountries: [String] = Locale.Region.isoRegions
    .filter { $0.identifier.count == 2 && $0.containingRegion != nil }
    .map(\.identifier)
    .sorted { countryName($0) < countryName($1) }

enum Health {
    case checking
    case ok(String)
    case problem(String)
}

// MARK: - Model

@MainActor
final class Model: ObservableObject {
    @Published var rules: [Rule] = []
    @Published var installed = false
    @Published var status: [String: String] = [:]
    @Published var error: String?
    @Published var health: [String: Health] = [:]
    private var timer: Timer?
    private var lastState = ""

    init() {
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshStatus() }
        }
    }

    var country: String? {
        guard let c = status["country"], c != "unknown" else { return nil }
        return c
    }

    /// Installed and its last check is recent (it checks at least every 60 s).
    var serviceRunning: Bool {
        guard installed, let checked = status["checked"] else { return false }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let date = f.date(from: checked) else { return false }
        return Date().timeIntervalSince(date) < 90
    }

    var blockedNow: Set<String> {
        Set((status["blocked"] ?? "").split(separator: " ").map(String.init))
    }

    var problemCount: Int {
        health.values.filter { if case .problem = $0 { return true } else { return false } }.count
    }

    func reload() {
        rules = Self.readRules()
        refreshStatus()
    }

    func refreshStatus() {
        installed = FileManager.default.fileExists(atPath: plistPath)
        let text = (try? String(contentsOfFile: statusPath, encoding: .utf8)) ?? ""
        var s: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let p = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if p.count == 2 { s[String(p[0])] = String(p[1]) }
        }
        status = s
        // Re-run the health check whenever the country or the blocked list changes.
        let state = "\(s["country"] ?? "")|\(s["blocked"] ?? "")"
        if installed, state != lastState, s["country"] != nil {
            lastState = state
            checkHealth()
        }
    }

    /// Tries to open each domain over HTTPS and compares the result with what the rule expects.
    func checkHealth(only domains: Set<String>? = nil) {
        for rule in rules where domains == nil || domains!.contains(rule.domain) {
            let d = rule.domain
            let shouldBlock = blockedNow.contains(d)
            health[d] = .checking
            Task {
                let opens = await Self.opens(d)
                switch (shouldBlock, opens) {
                case (true, false): health[d] = .ok("Blocked, as expected.")
                case (false, true): health[d] = .ok("Opens, as expected.")
                case (true, true): health[d] = .problem("Should be blocked but still opens. Reinstall the service in Settings, and turn off Secure DNS in your browser.")
                case (false, false): health[d] = .problem("Should open but does not. The site may be down, or the block was not removed yet.")
                }
            }
        }
    }

    static func opens(_ domain: String) async -> Bool {
        guard let url = URL(string: "https://\(domain)/") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "HEAD"
        let session = URLSession(configuration: .ephemeral)  // no cached connections or answers
        defer { session.invalidateAndCancel() }
        do {
            _ = try await session.data(for: request)
            return true  // any HTTP answer means the site is reachable
        } catch {
            return false
        }
    }

    static func readRules() -> [Rule] {
        guard let text = try? String(contentsOfFile: rulesPath, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, !parts[0].hasPrefix("#") else { return nil }
            return Rule(domain: parts[0].lowercased(),
                        countries: parts[1].split(separator: ",").map { $0.uppercased() })
        }
    }

    func save() {
        let text = rules.map { "\($0.domain) \($0.countries.joined(separator: ","))" }
            .joined(separator: "\n") + "\n"
        do {
            // In place, not atomic: the folder is root-owned, only the file is ours.
            try text.write(toFile: rulesPath, atomically: false, encoding: .utf8)
        } catch {
            self.error = "Could not save rules: \(error.localizedDescription)"
        }
    }

    /// Adds a rule, or replaces `original` when editing. Returns an error message for bad input.
    func saveRule(domain rawDomain: String, countries codes: [String], replacing original: String?) -> String? {
        var d = rawDomain.trimmingCharacters(in: .whitespaces).lowercased()
        if let host = URL(string: d)?.host { d = host }  // accept a pasted URL
        if d.hasPrefix("www.") { d.removeFirst(4) }
        guard d.range(of: #"^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$"#,
                      options: .regularExpression) != nil else {
            return "Enter a domain like facebook.com."
        }
        guard !codes.isEmpty else { return "Choose at least one country." }
        if d != original, rules.contains(where: { $0.domain == d }) {
            return "\(d) already has a rule. Edit that rule instead."
        }
        let rule = Rule(domain: d, countries: codes)
        if let i = rules.firstIndex(where: { $0.domain == original }) {
            rules[i] = rule
        } else {
            rules.append(rule)
        }
        save()
        // The service applies the rule within ~2 s; check after that.
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            refreshStatus()
            checkHealth(only: [d])
        }
        return nil
    }

    func remove(_ ids: Set<Rule.ID>) {
        rules.removeAll { ids.contains($0.id) }
        save()
    }

    /// Runs the bundled service script as root. macOS asks for an admin password.
    func runAsAdmin(_ args: [String]) {
        guard let script = Bundle.main.path(forResource: "domainguard", ofType: "sh") else {
            error = "domainguard.sh is missing from the app."
            return
        }
        func quoted(_ s: String) -> String {
            let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "quoted form of \"\(escaped)\""
        }
        let command = (["/bin/bash", script] + args).map(quoted).joined(separator: " & \" \" & ")
        var err: NSDictionary?
        NSAppleScript(source: "do shell script \(command) with administrator privileges")?
            .executeAndReturnError(&err)
        if let err, (err[NSAppleScript.errorNumber] as? Int) != -128 {  // -128 = user cancelled
            error = err[NSAppleScript.errorMessage] as? String ?? "The command failed."
        }
        reload()
    }

    func installService() { runAsAdmin(["install", NSUserName()]) }
    func uninstallService() { runAsAdmin(["uninstall"]) }
}

// MARK: - Main window

struct ContentView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.openWindow) private var openWindow
    @State private var selection = Set<Rule.ID>()
    @State private var editing: RuleDraft?

    var body: some View {
        Group {
            if model.installed {
                VStack(spacing: 0) {
                    StatusHeader()
                    Divider()
                    rulesTable
                }
            } else {
                Onboarding()
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { editing = RuleDraft() } label: { Label("Add Rule", systemImage: "plus") }
                    .help("Add a rule")
                    .disabled(!model.installed)
                Button { model.checkHealth() } label: { Label("Check Health", systemImage: "stethoscope") }
                    .help("Check every domain now")
                    .disabled(!model.installed || model.rules.isEmpty)
                Button { openWindow(id: "info") } label: { Label("How It Works", systemImage: "info.circle") }
                    .help("How Domain Guard works")
            }
        }
        .sheet(item: $editing) { draft in RuleSheet(draft: draft) }
        .alert("Something went wrong",
               isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.error ?? "")
        }
    }

    private var rulesTable: some View {
        Table(model.rules, selection: $selection) {
            TableColumn("Domain") { rule in
                Text(rule.domain).fontWeight(.medium)
            }
            TableColumn("Allowed In") { rule in
                Text(rule.countries.map { "\(flag($0)) \(countryName($0))" }.joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .help(rule.countries.joined(separator: ", "))
            }
            TableColumn("Access") { rule in
                let blocked = model.blockedNow.contains(rule.domain)
                Label(blocked ? "Blocked" : "Allowed", systemImage: blocked ? "lock.fill" : "lock.open.fill")
                    .foregroundStyle(blocked ? Color.red : Color.green)
            }
            .width(min: 90, ideal: 100, max: 120)
            TableColumn("Health") { rule in
                HealthBadge(health: model.health[rule.domain])
            }
            .width(min: 100, ideal: 120, max: 150)
        }
        .contextMenu(forSelectionType: Rule.ID.self) { ids in
            if ids.count == 1, let rule = model.rules.first(where: { ids.contains($0.id) }) {
                Button("Edit Rule…") { editing = RuleDraft(rule) }
            }
            if !ids.isEmpty {
                Button("Check Health") {
                    model.checkHealth(only: Set(model.rules.filter { ids.contains($0.id) }.map(\.domain)))
                }
                Divider()
                Button("Delete", role: .destructive) { model.remove(ids) }
            }
        } primaryAction: { ids in
            if let rule = model.rules.first(where: { ids.contains($0.id) }) { editing = RuleDraft(rule) }
        }
        .onDeleteCommand { model.remove(selection) }
        .overlay {
            if model.rules.isEmpty {
                VStack(spacing: 6) {
                    Text("No Rules").font(.title3).foregroundStyle(.secondary)
                    Text("Click + to choose a domain and the countries it may open from.")
                        .font(.callout).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

struct StatusHeader: View {
    @EnvironmentObject private var model: Model

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let c = model.country {
                    Text(flag(c)).font(.system(size: 34))
                } else {
                    Image(systemName: model.status.isEmpty ? "clock" : "wifi.exclamationmark")
                        .font(.system(size: 26)).foregroundStyle(.orange)
                }
            }
            .frame(width: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if model.problemCount > 0 {
                Label("^[\(model.problemCount) problem](inflect: true)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if !model.rules.isEmpty, !model.health.isEmpty {
                Label("All checks passed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.bar)
    }

    private var title: String {
        if let c = model.country { return "Your connection is in \(countryName(c))" }
        if model.status.isEmpty { return "Waiting for the first check…" }
        return "Country unknown — all rules are blocking"
    }

    private var subtitle: String {
        let blocked = model.rules.filter { model.blockedNow.contains($0.domain) }.count
        let checked = model.status["checked"].map { "Checked \($0)" } ?? "Not checked yet"
        return "\(checked) · \(blocked) blocked, \(model.rules.count - blocked) allowed"
    }
}

struct HealthBadge: View {
    let health: Health?

    var body: some View {
        switch health {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking").foregroundStyle(.secondary)
            }
        case .ok(let message):
            Label("OK", systemImage: "checkmark.circle.fill").foregroundStyle(.green).help(message)
        case .problem(let message):
            Label("Problem", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(message)
        case nil:
            Text("Not checked").foregroundStyle(.tertiary)
        }
    }
}

struct Onboarding: View {
    @EnvironmentObject private var model: Model

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.shield")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(Color.accentColor)
            VStack(spacing: 6) {
                Text("Open Domains Only From the Right Country").font(.title2).bold()
                Text("Domain Guard blocks a domain and all its subdomains unless your internet connection comes from a country you choose.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 420)
            }
            Button("Install Service…") { model.installService() }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            Text("macOS will ask for your password once. The service keeps working when the app is closed.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Add / edit rule

struct RuleDraft: Identifiable {
    let id = UUID()
    var original: String?
    var domain = ""
    var countries: [String] = []

    init() {}
    init(_ rule: Rule) {
        original = rule.domain
        domain = rule.domain
        countries = rule.countries
    }
}

struct RuleSheet: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    @State var draft: RuleDraft
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(draft.original == nil ? "New Rule" : "Edit Rule").font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Domain").font(.subheadline).foregroundStyle(.secondary)
                TextField("facebook.com", text: $draft.domain)
                    .textFieldStyle(.roundedBorder)
                Text("Covers the domain and all its subdomains.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Allowed In").font(.subheadline).foregroundStyle(.secondary)
                CountryPicker(selected: $draft.countries)
                    .frame(height: 240)
            }

            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.callout).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.original == nil ? "Add Rule" : "Save") {
                    error = model.saveRule(domain: draft.domain, countries: draft.countries,
                                           replacing: draft.original)
                    if error == nil { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.domain.trimmingCharacters(in: .whitespaces).isEmpty || draft.countries.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// Searchable country list. Click a country to select or unselect it; selected ones stay on top.
struct CountryPicker: View {
    @Binding var selected: [String]
    @State private var search = ""

    private var matches: [String] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let found = q.isEmpty ? allCountries : allCountries.filter {
            let name = countryName($0)
            let initials = String(name.split(separator: " ").compactMap(\.first))  // "UAE", "UK"
            return name.localizedCaseInsensitiveContains(q)
                || $0.caseInsensitiveCompare(q) == .orderedSame
                || initials.caseInsensitiveCompare(q) == .orderedSame
        }
        return found.filter(selected.contains) + found.filter { !selected.contains($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search country or code (UAE, AE)", text: $search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            Divider()
            List(matches, id: \.self) { code in
                Button {
                    if selected.contains(code) { selected.removeAll { $0 == code } } else { selected.append(code) }
                } label: {
                    HStack {
                        Text(flag(code))
                        Text(countryName(code))
                        Text(code).foregroundStyle(.secondary)
                        Spacer()
                        if selected.contains(code) {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .overlay { if matches.isEmpty { Text("No Country Found").foregroundStyle(.secondary) } }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

// MARK: - Settings window (⌘,)

struct SettingsView: View {
    @EnvironmentObject private var model: Model
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var confirmUninstall = false

    var body: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: setOpenAtLogin))
                if loginStatus == .requiresApproval {
                    LabeledContent("macOS needs your approval in Login Items.") {
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    .foregroundStyle(.orange)
                }
                if let loginError {
                    Text(loginError).foregroundStyle(.red)
                }
            } header: {
                Text("General")
            } footer: {
                Text("Blocking works even when the app is closed. This adds the menu bar icon at login. Quit only closes the window; the icon stays until you choose Quit Domain Guard Completely from it.")
                    .foregroundStyle(.secondary)
            }

            Section("Service") {
                LabeledContent("Status") {
                    if model.serviceRunning {
                        Label("Running", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if model.installed {
                        Label("Not responding — try Reinstall", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else {
                        Label("Not installed", systemImage: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Reinstall the service to repair it or update it to this app version.") {
                    Button(model.installed ? "Reinstall…" : "Install…") { model.installService() }
                }
                if model.installed {
                    LabeledContent("Remove the service and every block it added.") {
                        Button("Uninstall…", role: .destructive) { confirmUninstall = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { loginStatus = SMAppService.mainApp.status }
        .confirmationDialog("Uninstall Domain Guard’s service?", isPresented: $confirmUninstall) {
            Button("Uninstall", role: .destructive) { model.uninstallService() }
        } message: {
            Text("All domains will open from any country. Your rules are deleted.")
        }
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "Could not change this: \(error.localizedDescription) Move the app to Applications and try again."
        }
        loginStatus = SMAppService.mainApp.status
    }
}

// MARK: - How it works window

struct InfoView: View {
    private let sections: [(String, String, String)] = [
        ("shield.lefthalf.filled", "What It Does",
         "Each rule is a domain and the countries it is allowed from. The domain and all its subdomains open only when your public IP is in one of those countries. Example: facebook.com + United Arab Emirates opens Facebook only while ExpressVPN is on a UAE location."),
        ("globe", "How It Knows Your Country",
         "A background service asks Cloudflare which country your public IP is in. It checks as soon as macOS reports a network or VPN change, right after you edit a rule, and every 60 seconds as a backup."),
        ("lock.fill", "How It Blocks",
         "When a domain is not allowed, the service points it to nowhere: it adds the domain and www. to /etc/hosts, and adds a file in /etc/resolver that covers every subdomain. It removes them when the domain is allowed again."),
        ("exclamationmark.shield", "When the Country Is Unknown",
         "If the country cannot be found (for example, you are offline), every domain in the list is blocked."),
        ("stethoscope", "Health Check",
         "The app tries to open each domain and shows OK when the result matches the rule, or Problem when it does not. Hover over a result for details."),
        ("gearshape.2", "The Service",
         "Installing needs your Mac password once. The service keeps working when the app is closed and after a restart. Manage it in Settings (⌘,)."),
        ("menubar.rectangle", "Menu Bar Icon",
         "The shield in the menu bar is red when a domain is blocked, blue when every domain is allowed, and gray when the service is not running (or there are no rules). Click it for the status. Quit only closes the window; use Quit Domain Guard Completely in the menu bar to remove the icon. Blocking keeps working either way."),
        ("lightbulb", "Good to Know",
         "• Use the ExpressVPN Mac app, not a browser extension or proxy: the service checks the Mac’s connection.\n• If a browser uses its own DNS (Secure DNS), it can skip the block. Turn that off.\n• Pages already open may keep working until you reload them.\n• Anyone with an admin password can turn it off."),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(sections, id: \.1) { icon, title, text in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: icon)
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title).font(.headline)
                            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(24)
        }
        .frame(width: 460, height: 560)
    }
}

// MARK: - Menu bar

let appBlue = NSColor(srgbRed: 0.10, green: 0.40, blue: 0.85, alpha: 1)

enum IconState { case off, allowed, blocked }

extension Model {
    /// Gray: service not running (or no rules). Red: a domain is blocked now. Blue: all allowed.
    var iconState: IconState {
        guard serviceRunning, !rules.isEmpty else { return .off }
        return rules.contains { blockedNow.contains($0.domain) } ? .blocked : .allowed
    }
}

func menuBarIcon(_ state: IconState) -> NSImage {
    let size = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
    let (symbol, color, label): (String, NSColor?, String) = switch state {
    case .off: ("lock.shield", nil, "Domain Guard: not running")
    case .allowed: ("checkmark.shield.fill", appBlue, "Domain Guard: allowed")
    case .blocked: ("lock.shield.fill", .systemRed, "Domain Guard: blocked")
    }
    let config = color.map { size.applying(.init(paletteColors: [.white, $0])) } ?? size
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)!
        .withSymbolConfiguration(config)!
    image.isTemplate = color == nil  // gray follows the menu bar's own color
    return image
}

/// Shows the main window and the Dock icon again.
@MainActor
func showMainWindow(_ openWindow: OpenWindowAction) {
    NSApp.setActivationPolicy(.regular)
    openWindow(id: "main")
    NSApp.activate(ignoringOtherApps: true)
}

@MainActor
func showSettingsWindow() {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    // macOS 14+ uses showSettingsWindow:, macOS 13 showPreferencesWindow:
    if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
        NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
    }
}

struct MenuBarMenu: View {
    @EnvironmentObject private var model: Model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if !model.installed {
            Text("Service not installed")
        } else {
            if let c = model.country {
                Text("\(flag(c)) Connected from \(countryName(c))")
            } else {
                Text(model.status.isEmpty ? "Waiting for the first check…" : "Country unknown — all rules blocking")
            }
            let blocked = model.rules.filter { model.blockedNow.contains($0.domain) }.count
            Text(blocked == 0 ? "Nothing blocked right now" : "^[\(blocked) domain](inflect: true) blocked")
            if !model.rules.isEmpty {
                Divider()
                ForEach(model.rules) { rule in
                    let isBlocked = model.blockedNow.contains(rule.domain)
                    Button {
                        showMainWindow(openWindow)
                    } label: {
                        Label("\(rule.domain) — \(isBlocked ? "Blocked" : "Allowed")",
                              systemImage: isBlocked ? "lock.fill" : "lock.open")
                    }
                }
            }
        }
        Divider()
        Button("Open Domain Guard") { showMainWindow(openWindow) }
            .keyboardShortcut("o")
        if model.installed && !model.rules.isEmpty {
            Button("Check Health") { model.checkHealth() }
        }
        Button("Settings…") { showSettingsWindow() }
            .keyboardShortcut(",")
        Divider()
        Button("Quit Domain Guard Completely") {
            AppDelegate.allowQuit = true
            NSApp.terminate(nil)
        }
    }
}

// MARK: - App

/// Quit (⌘Q, Dock) only closes the windows: the app stays in the menu bar.
/// Logout, restart and shutdown still quit, and so does "Quit Domain Guard Completely".
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var allowQuit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let closing = note.object as? NSWindow
            DispatchQueue.main.async {
                let anyOpen = NSApp.windows.contains { $0 !== closing && $0.isVisible && $0.canBecomeMain }
                if !anyOpen { NSApp.setActivationPolicy(.accessory) }  // hide the Dock icon
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening the app again (Finder, Launchpad) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        NSApp.setActivationPolicy(.regular)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let systemQuit = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: kAEQuitReason) != nil  // logout / restart / shutdown
        if Self.allowQuit || systemQuit { return .terminateNow }
        for window in NSApp.windows where window.canBecomeMain { window.close() }
        NSApp.setActivationPolicy(.accessory)
        return .terminateCancel
    }
}

struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("How Domain Guard Works") { openWindow(id: "info") }
        }
    }
}

@main
struct DomainGuardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        Window("Domain Guard", id: "main") {
            ContentView().environmentObject(model)
        }
        .windowResizability(.contentMinSize)
        .commands {
            HelpCommands()
        }

        MenuBarExtra {
            MenuBarMenu().environmentObject(model)
        } label: {
            Image(nsImage: menuBarIcon(model.iconState))
        }

        Window("How Domain Guard Works", id: "info") {
            InfoView()
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView().environmentObject(model)
        }
    }
}
