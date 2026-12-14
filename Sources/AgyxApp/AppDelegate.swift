import AgyxCore
import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let dropdown = StatusPanel()
    private var contentSize = NSSize(width: Layout.width, height: 200)
    private let panel = NSViewController()

    private var accounts: [Account] = []
    private var results: [String: UsageResult] = [:]
    private var profiles: [String: API.Profile] = [:]
    private var avatars: [String: NSImage] = [:]
    private var slotEmail: String?
    private var slotStamp: Store.SlotStamps?
    /// Last unified-session account Agyx could not import, so it is logged once.
    private var unifiedNotice: String?
    /// Puts the chosen account back under a dangling unified-session marker.
    private let danglingRepair = DanglingMarkerRepairer()
    /// Last repair problem logged, so a repeating one is logged once.
    private var repairNotice: String?
    /// Last reason agy's slot could not be read, so a repeating one is logged once.
    private var unreadableNotice: String?
    private var lastUpdated: Date?
    private var loading = false
    private var busy: String?
    private var signInTask: Task<Void, Never>?
    private var signInURL: URL?
    private var linkCopied = false
    private var flash: String?

    private let defaults = UserDefaults.standard
    private var keepPinned: Bool {
        get { defaults.object(forKey: "keepPinned") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "keepPinned") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        dropdown.onClose = { [weak self] in self?.statusItem?.button?.highlight(false) }

        panel.view = NSView(frame: NSRect(x: 0, y: 0, width: Layout.width, height: 200))

        reloadAccounts()
        loadCachedAvatars()
        slotEmail = Store.slotEmail()
        slotStamp = Store.slotStamps()
        render()

        Task { await refreshUsage() }
        if CommandLine.arguments.contains("--open") {
            // Debug: open the drop-down right away.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.togglePopover() }
        }
        Task { await usageLoop() }
        // A marker left dangling before launch is not a change watchLoop would see:
        // check once now (the stamps above stay the baseline for sign-in detection).
        Task { await repairDanglingMarker() }
        Task { await watchLoop() }

        Updater.shared.isIdle = { [weak self] in
            guard let self else { return true }
            return !self.dropdown.isVisible && self.signInTask == nil
        }
        Updater.shared.start()
        installSkill()
        do {
            let added = try AgySettings.allowAgyx()
            if !added.isEmpty { NSLog("agyx: allowed \(added) in agy's settings") }
        } catch {
            NSLog("agyx: updating agy's settings failed: \(error)")
        }
    }

    /// Makes the agy skill available (`~/.gemini/config/skills/agyx`, pointing into the
    /// app bundle so it follows updates) when agy is set up and the skill is missing.
    private func installSkill() {
        let fm = FileManager.default
        let gemini = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
        guard fm.fileExists(atPath: gemini.path),
              let bundled = Bundle.main.resourceURL?.appendingPathComponent("skills/agyx"),
              fm.fileExists(atPath: bundled.path) else { return }
        let skills = gemini.appendingPathComponent("config/skills")
        let link = skills.appendingPathComponent("agyx")
        // An existing entry, even a dangling link, is left alone.
        if (try? fm.attributesOfItem(atPath: link.path)) != nil { return }
        do {
            try fm.createDirectory(at: skills, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: link, withDestinationURL: bundled)
            NSLog("agyx: installed the agy skill at \(link.path)")
        } catch {
            NSLog("agyx: installing the agy skill failed: \(error)")
        }
    }

    // MARK: loops

    private func usageLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(300))
            await refreshUsage()
        }
    }

    /// Watches agy's keychain items and its unified-session marker (agy 1.5.30+).
    ///
    /// - A new sign-in inside agy recreates the item agy reads (its creation time
    ///   changes) or sets the unified marker: an account Agyx does not know is imported
    ///   and becomes the chosen one. Unified-session sign-ins cannot be imported (agyx
    ///   cannot refresh them); they are logged with the `agyx add --hint` command instead.
    /// - A running agy session refreshing its token only rewrites the item: an unknown
    ///   account is imported (so its sign-in is captured) but the choice stays, and
    ///   the chosen account is put back so new sessions keep starting as it.
    /// - Changes to the item of the slot agy does not read (an older agy session
    ///   refreshing or recreating the standard slot under the unified marker) are only
    ///   noted, and never make a change to the slot agy reads count as a sign-in.
    /// - A unified marker without its keychain item would make agy ask to sign in: the
    ///   chosen account is put back (which also removes the marker) by
    ///   `repairDanglingMarker`, checked on every poll, not only when the stamps change,
    ///   and retried with back-off when it fails.
    /// - Automatic restores never override a sign-in (even as the same account) or
    ///   switch that completes while the token is refreshed, and never touch a slot
    ///   that cannot be read (logged once per reason).
    private func watchLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(8))
            let stamp = await Task.detached { Store.slotStamps() }.value
            if stamp.activeSlotChanged(from: slotStamp) {
                await slotChanged(to: stamp)
            } else {
                slotStamp = stamp
            }
            await repairDanglingMarker()
        }
    }

    private func slotChanged(to stamp: Store.SlotStamps) async {
        let newSignIn = stamp.isNewSignIn(since: slotStamp)
        slotStamp = stamp
        let state = await Task.detached { Store.slotState() }.value
        let email = state.email
        slotEmail = email
        reloadAccounts()
        defer { render() }
        if case .unreadable(let reason, _) = state {
            // The item is there (its stamps changed) but its content cannot be used.
            if reason != unreadableNotice { NSLog("agyx: could not read agy's sign-in, so left it as it is: \(reason)") }
            unreadableNotice = reason
        } else {
            unreadableNotice = nil
        }
        if let email, !isSaved(email) {
            if stamp.unifiedSession {
                if unifiedNotice?.caseInsensitiveCompare(email) != .orderedSame {
                    unifiedNotice = email
                    NSLog("agyx: agy signed in as \(email) through its unified session, which agyx cannot import; run `agyx add --hint \(email)` to add it")
                }
            } else {
                do {
                    try Store.importSlot(alias: nil)
                    reloadAccounts()
                    NSLog("agyx: imported \(email) from agy (\(newSignIn ? "new sign-in" : "token refresh"))")
                    Task { await refreshUsage() }
                } catch {
                    NSLog("agyx: importing \(email) failed: \(error)")
                }
            }
            if newSignIn {
                if isSaved(email) { try? Store.setPinned(email) }
                return
            }
        }
        guard keepPinned, let pinWas = Store.pinned(), isSaved(pinWas),
              let email, email.caseInsensitiveCompare(pinWas) != .orderedSame else { return }
        if newSignIn {
            // Signed in again on purpose with another saved account: follow it.
            try? Store.setPinned(email)
            return
        }
        // A running agy session refreshed another account's token into the slot. `stamp`
        // was read before `state`, so a sign-in in between (even as the same account)
        // leaves the slot alone.
        let pin = pinWas
        switch await Task.detached(operation: { await Store.restorePinnedAfterDrift(pin, observed: state, stamps: stamp) }).value {
        case .restored(let outcome):
            await restored(outcome, because: "agy's credential changed to \(email)")
        case .superseded:
            NSLog("agyx: agy's credential changed while restoring \(pin); left the new one")
        case .failed(let error):
            NSLog("agyx: restoring \(pin) failed: \(error)")
        }
    }

    /// Checks for a unified-session marker without its credential (agy would ask to
    /// sign in) and puts the chosen account back; see `DanglingMarkerRepairer`.
    private func repairDanglingMarker() async {
        guard keepPinned, let result = await danglingRepair.check() else { return }
        let notice: String?
        switch result {
        case .notNeeded:
            notice = nil
        case .attempted(.restored(let outcome)):
            await restored(outcome, because: "agy's unified-session marker had no credential")
            notice = nil
        case .attempted(.superseded):
            notice = "agy's sign-in changed while restoring the chosen account; left the new one"
        case .attempted(.failed(let error)):
            notice = "restoring the chosen account under agy's dangling unified-session marker failed (retrying): \(error)"
        case .unreadable(let reason):
            notice = "could not read agy's sign-in, so left it as it is (retrying): \(reason)"
        case .noPin:
            notice = "agy's unified-session marker has no credential and no saved account is chosen; agy will ask to sign in"
        }
        if let notice, notice != repairNotice { NSLog("agyx: \(notice)") }
        repairNotice = notice
        render()
    }

    private func restored(_ outcome: Store.SwitchOutcome, because reason: String) async {
        slotEmail = outcome.email
        slotStamp = await Task.detached { Store.slotStamps() }.value
        NSLog("agyx: \(reason); restored \(outcome.email)")
        if let w = outcome.warning { NSLog("agyx: \(w)") }
    }

    private func isSaved(_ email: String) -> Bool {
        accounts.contains { $0.email.caseInsensitiveCompare(email) == .orderedSame }
    }

    // MARK: data

    private func reloadAccounts() {
        accounts = (try? Store.accounts()) ?? []
    }

    private func refreshUsage() async {
        guard !loading else { return }
        reloadAccounts()
        loading = true
        render()
        let emails = accounts.map(\.email)
        async let profileTask: Void = loadProfiles(emails)
        let fetched = await API.usage(for: emails)
        for r in fetched { results[r.email] = r }
        results = results.filter { k, _ in emails.contains(k) }
        _ = await profileTask
        lastUpdated = Date()
        loading = false
        slotEmail = await Task.detached { Store.slotEmail() }.value
        render()
    }

    private static var avatarDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("sb.moe.agyx/avatars")
    }

    private func loadCachedAvatars() {
        for a in accounts {
            if let img = NSImage(contentsOf: Self.avatarDir.appendingPathComponent(a.email + ".png")) { avatars[a.email] = img }
        }
        if let data = defaults.data(forKey: "profiles"), let p = try? JSONDecoder().decode([String: API.Profile].self, from: data) {
            profiles = p
        }
    }

    private func loadProfiles(_ emails: [String]) async {
        for email in emails where profiles[email] == nil || avatars[email] == nil {
            guard let p = try? await API.profile(for: email) else { continue }
            profiles[email] = p
            if let s = p.picture, let url = URL(string: s.replacingOccurrences(of: "=s96-c", with: "=s128-c")),
               let (data, _) = try? await URLSession.shared.data(from: url), let img = NSImage(data: data) {
                avatars[email] = img
                try? FileManager.default.createDirectory(at: Self.avatarDir, withIntermediateDirectories: true)
                try? data.write(to: Self.avatarDir.appendingPathComponent(email + ".png"))
            }
        }
        if let data = try? JSONEncoder().encode(profiles) { defaults.set(data, forKey: "profiles") }
    }

    // MARK: rendering

    private func render() {
        updateStatusTitle()
        buildPanel()
    }

    /// The menu bar shows only the chosen account's quota: its most constrained bucket.
    private func updateStatusTitle() {
        guard let button = statusItem?.button else { return }
        var attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)]
        let email = slotEmail
        let r = email.flatMap { e in results.first { $0.key.caseInsensitiveCompare(e) == .orderedSame }?.value }
        let text: String
        if let low = r?.lowest {
            text = String(format: "%.0f%%", low * 100)
            if low < 0.2 { attrs[.foregroundColor] = NSColor.systemRed }
        } else {
            text = loading ? "…" : "--%"
        }
        button.attributedTitle = NSAttributedString(string: text, attributes: attrs)
        var tip = email.map(shown) ?? "agy is not signed in"
        for g in r?.groups ?? [] {
            let parts = g.buckets.map { "\(UsageView.windowLabel($0.window)) \(Int(($0.remaining * 100).rounded()))%" }
            tip += "\n\(g.shortName): " + parts.joined(separator: " · ")
        }
        button.toolTip = tip
    }

    private func buildPanel() {
        let (container, size) = makePanelContent()
        panel.view = container
        contentSize = size
        dropdown.setContent(container, size: size)
    }

    /// Builds the panel's content view and its size, without installing it.
    private func makePanelContent() -> (NSView, NSSize) {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 14, left: Layout.outer, bottom: 10, right: Layout.outer)
        root.translatesAutoresizingMaskIntoConstraints = false

        // Header
        let icon = NSImageView(image: antigravityIcon())
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 30), icon.heightAnchor.constraint(equalToConstant: 30)])
        let title = label("Antigravity Accounts", size: 14, weight: .semibold)
        let sub = label(headerSubtitle(), size: 11, color: .secondaryLabelColor)
        let titles = NSStackView(views: [title, sub])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        let refresh = IconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshNow))
        refresh.spinning = loading
        let more = IconButton(symbol: "ellipsis", tip: "More", target: self, action: #selector(showMore(_:)))
        let header = NSStackView(views: [icon, titles, NSView(), refresh, more])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.setCustomSpacing(2, after: refresh)
        root.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -Layout.outer * 2).isActive = true

        // Cards
        if accounts.isEmpty {
            let empty = label("No accounts yet. Add the Google accounts you use with agy.", size: 12, color: .secondaryLabelColor)
            empty.lineBreakMode = .byWordWrapping
            empty.maximumNumberOfLines = 2
            root.addArrangedSubview(empty)
        }
        for a in accounts {
            let active = a.email.caseInsensitiveCompare(slotEmail ?? "") == .orderedSame
            let card = AccountCard(account: a, name: profiles[a.email]?.name, result: results[a.email],
                                   loading: loading, active: active, enabled: busy == nil)
            card.avatar.image = avatars[a.email]
            let email = a.email
            card.onSwitch = { [weak self] in self?.switchTo(email) }
            card.contextMenuProvider = { [weak self] in self?.contextMenu(for: email) ?? NSMenu() }
            root.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -Layout.outer * 2).isActive = true
        }

        if let s = slotEmail, !accounts.contains(where: { $0.email.caseInsensitiveCompare(s) == .orderedSame }) {
            let imp = NSButton(title: "Import \(shown(s)) from agy", target: self, action: #selector(importCurrent))
            imp.controlSize = .small
            root.addArrangedSubview(imp)
        }

        // Footer
        let footer: NSView
        if signInTask != nil {
            footer = signInBox()
        } else {
            let add = PlainButton(title: "Add Account", symbol: "plus", target: self, action: #selector(addAccount))
            let row = NSStackView(views: [add, NSView()])
            row.orientation = .horizontal
            row.alignment = .centerY
            footer = row
        }
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -Layout.outer * 2).isActive = true

        let container = NSView()
        container.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            root.topAnchor.constraint(equalTo: container.topAnchor),
            root.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: Layout.width),
        ])
        container.layoutSubtreeIfNeeded()
        return (container, NSSize(width: Layout.width, height: root.fittingSize.height))
    }

    /// Shown while a sign-in is waiting for the browser: copy the link to use
    /// another browser, open it again, or give up.
    private func signInBox() -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let text = label("Waiting for sign-in in the browser…", size: 12, weight: .medium)
        let hint = label("Use another browser? Copy the link and open it there.", size: 11, color: .secondaryLabelColor)
        let texts = NSStackView(views: [text, hint])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        let top = NSStackView(views: [spinner, texts])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 8

        func button(_ title: String, _ symbol: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage(),
                             target: self, action: action)
            b.controlSize = .small
            b.bezelStyle = .push
            b.imagePosition = .imageLeading
            b.isEnabled = signInURL != nil || action == #selector(cancelSignIn)
            return b
        }
        let copy = button(linkCopied ? "Copied" : "Copy Link", linkCopied ? "checkmark" : "doc.on.doc", #selector(copySignInLink))
        let reopen = button("Open Again", "safari", #selector(reopenSignInLink))
        let cancel = button("Cancel", "xmark", #selector(cancelSignIn))
        let buttons = NSStackView(views: [copy, reopen, NSView(), cancel])
        buttons.orientation = .horizontal
        buttons.spacing = 6

        let box = NSStackView(views: [top, buttons])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 8
        box.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        buttons.widthAnchor.constraint(equalTo: box.widthAnchor, constant: -24).isActive = true
        return box
    }

    @objc private func copySignInLink() {
        guard let url = signInURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        linkCopied = true
        render()
        Task {
            try? await Task.sleep(for: .seconds(2))
            linkCopied = false
            render()
        }
    }

    @objc private func reopenSignInLink() {
        if let url = signInURL { NSWorkspace.shared.open(url) }
    }

    @objc private func cancelSignIn() {
        signInTask?.cancel()
    }

    private func headerSubtitle() -> String {
        if let busy { return busy }
        if let flash { return flash }
        let n = accounts.count == 1 ? "1 account" : "\(accounts.count) accounts"
        if loading { return "\(n) · Updating…" }
        guard let t = lastUpdated else { return n }
        let s = Int(Date().timeIntervalSince(t))
        return "\(n) · " + (s < 60 ? "Updated just now" : "Updated \(s / 60) min ago")
    }

    // MARK: dropdown

    @objc private func togglePopover() {
        if dropdown.isVisible {
            dropdown.dismiss()
            return
        }
        guard let button = statusItem?.button else { return }
        render()
        dropdown.show(under: button)
        button.highlight(true)
        if lastUpdated.map({ Date().timeIntervalSince($0) > 60 }) ?? true {
            Task { await refreshUsage() }
        }
    }

    @objc private func showMore(_ sender: NSView) {
        let m = NSMenu()
        let pin = NSMenuItem(title: "Keep agy on Chosen Account", action: #selector(togglePinned), keyEquivalent: "")
        pin.target = self
        pin.state = keepPinned ? .on : .off
        pin.toolTip = "Running agy sessions write their own account back about once an hour; put the chosen one back right away."
        m.addItem(pin)
        let copyImage = NSMenuItem(title: "Copy as Image", action: #selector(copyAsImage), keyEquivalent: "")
        copyImage.target = self
        copyImage.toolTip = "Copy this panel as a picture on a solid background, for sharing."
        m.addItem(copyImage)
        m.addItem(.separator())
        let hide = NSMenuItem(title: "Hide Email Addresses", action: #selector(toggleHideEmails), keyEquivalent: "")
        hide.target = self
        hide.state = defaults.object(forKey: "hideEmails") as? Bool ?? true ? .on : .off
        m.addItem(hide)
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(login)
        m.addItem(.separator())
        if Updater.shared.isAvailable {
            let update = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
            update.target = self
            m.addItem(update)
        }
        let version = NSMenuItem(title: "Agyx \(AgyxVersion.string)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        m.addItem(version)
        m.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Agyx", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        m.addItem(quit)
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    private func contextMenu(for email: String) -> NSMenu {
        let m = NSMenu()
        let rename = NSMenuItem(title: "Set Alias…", action: #selector(renameAccount(_:)), keyEquivalent: "")
        rename.target = self
        rename.representedObject = email
        m.addItem(rename)
        let copy = NSMenuItem(title: "Copy agyx Command", action: #selector(copyCommand(_:)), keyEquivalent: "")
        copy.target = self
        copy.representedObject = email
        m.addItem(copy)
        m.addItem(.separator())
        let remove = NSMenuItem(title: "Remove…", action: #selector(removeAccount(_:)), keyEquivalent: "")
        remove.target = self
        remove.representedObject = email
        m.addItem(remove)
        return m
    }

    // MARK: actions

    private func switchTo(_ email: String) {
        Task {
            do {
                let outcome = try await Store.switchTo(email: email)
                if let w = outcome.warning { NSLog("agyx: \(w)") }
                slotEmail = email
                slotStamp = await Task.detached { Store.slotStamps() }.value
                render()
            } catch {
                showError("Could not switch to \(shown(email))", error)
            }
        }
    }

    @objc private func addAccount() {
        guard signInTask == nil else { return }
        busy = "Adding an account…"
        signInURL = nil
        signInTask = Task {
            defer {
                busy = nil
                signInTask = nil
                signInURL = nil
                linkCopied = false
                render()
            }
            do {
                let (email, token) = try await OAuth.signIn { url in
                    Task { @MainActor in
                        self.signInURL = url
                        self.render()
                        NSWorkspace.shared.open(url)
                    }
                }
                try Store.saveToken(token, for: email)
                try Store.upsert(email: email, alias: nil)
                reloadAccounts()
                if let alias = prompt(title: "Added \(shown(email))", message: "Optional short name for this account, used by `agyx NAME`:", value: ""),
                   !alias.isEmpty {
                    try? Store.setAlias(alias, for: email)
                    reloadAccounts()
                }
                await refreshUsage()
            } catch is CancellationError {
                // Cancelled from the panel.
            } catch let e as URLError where e.code == .cancelled {
                // Cancelled from the panel during a network call.
            } catch {
                showError("Could not add the account", error)
            }
        }
        render()
    }

    @objc private func importCurrent() {
        do {
            try Store.importSlot(alias: nil)
            reloadAccounts()
            Task { await refreshUsage() }
        } catch {
            showError("Could not import agy's account", error)
        }
    }

    @objc private func renameAccount(_ sender: NSMenuItem) {
        guard let email = sender.representedObject as? String else { return }
        let current = accounts.first { $0.email == email }?.alias ?? ""
        guard let alias = prompt(title: "Alias for \(shown(email))", message: "Short name for the account, used by `agyx NAME`. Leave empty to remove.", value: current) else { return }
        do {
            try Store.setAlias(alias, for: email)
            reloadAccounts()
            render()
        } catch {
            showError("Could not set the alias", error)
        }
    }

    @objc private func copyCommand(_ sender: NSMenuItem) {
        guard let email = sender.representedObject as? String,
              let a = accounts.first(where: { $0.email == email }) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("agyx \(a.alias ?? a.email)", forType: .string)
    }

    @objc private func removeAccount(_ sender: NSMenuItem) {
        guard let email = sender.representedObject as? String else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \(shown(email))?"
        alert.informativeText = "Agyx forgets this account's sign-in. agy's own credential is not changed."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard runAlert(alert) == .alertFirstButtonReturn else { return }
        do {
            try Store.remove(email: email)
            results[email] = nil
            reloadAccounts()
            render()
        } catch {
            showError("Could not remove \(shown(email))", error)
        }
    }

    /// Puts a picture of the panel on the clipboard. Window screenshots of the live
    /// panel come out gray, because the glass has nothing behind it to blur; this
    /// draws the same content on a solid background instead.
    @objc private func copyAsImage() {
        guard let png = snapshotPNG(appearance: NSApp.effectiveAppearance) else { return }
        NSPasteboard.general.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        NSPasteboard.general.writeObjects([item])
        flash = "Copied image"
        render()
        Task {
            try? await Task.sleep(for: .seconds(2))
            flash = nil
            render()
        }
    }

    /// The panel drawn on a rounded, solid card with a soft shadow, at 2x.
    func snapshotPNG(appearance: NSAppearance) -> Data? {
        let previous = NSApp.appearance
        NSApp.appearance = appearance
        defer { NSApp.appearance = previous }
        let (content, size) = makePanelContent()
        let margin: CGFloat = 36
        let canvas = SnapshotCanvas(frame: NSRect(x: 0, y: 0, width: size.width + margin * 2, height: size.height + margin * 2))
        canvas.appearance = appearance
        canvas.card = NSRect(x: margin, y: margin, width: size.width, height: size.height)
        content.frame = canvas.card
        canvas.addSubview(content)
        let window = NSWindow(contentRect: canvas.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.bounds.width * scale),
                                         pixelsHigh: Int(canvas.bounds.height * scale), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = canvas.bounds.size
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    @objc private func checkForUpdates() {
        dropdown.dismiss()
        Updater.shared.checkForUpdates()
    }

    @objc private func toggleHideEmails() {
        defaults.set(!(defaults.object(forKey: "hideEmails") as? Bool ?? true), forKey: "hideEmails")
        render()
    }

    @objc private func togglePinned() {
        keepPinned.toggle()
        guard keepPinned else { return }
        // Turned on: check for a dangling marker now rather than at the next change.
        danglingRepair.resetBackoff()
        Task { await repairDanglingMarker() }
    }

    @objc private func refreshNow() {
        Task { await refreshUsage() }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showError("Could not change Open at Login", error)
        }
    }

    // MARK: dialogs

    private func runAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        dropdown.dismiss()
        NSApp.activate()
        return alert.runModal()
    }

    private func prompt(title: String, message: String, value: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard runAlert(alert) == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespaces)
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = "\(error)"
        _ = runAlert(alert)
    }

    // MARK: debug

    /// Renders the panel into PNGs (light and dark) for checking the design.
    func renderPreview(to dir: URL, signingIn: Bool = false) async {
        if signingIn {
            signInTask = Task { try? await Task.sleep(for: .seconds(3600)) }
            signInURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")
        }
        reloadAccounts()
        loadCachedAvatars()
        slotEmail = Store.slotEmail()
        await refreshUsage()
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            guard let png = snapshotPNG(appearance: NSAppearance(named: appearance)!) else { continue }
            try? png.write(to: dir.appendingPathComponent("panel-\(name).png"))
        }
    }
}
