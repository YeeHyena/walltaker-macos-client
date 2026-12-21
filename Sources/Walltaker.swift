import AppKit
import Security
import ServiceManagement
import UserNotifications

// MARK: - Constants

let clientName = "YeeHyena's MacOS Client/1.0.0"
let baseURL = "https://www.walltaker.com"

/// Shared session. Sends a real User-Agent so the CDN and Walltaker can identify us.
let netSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.httpAdditionalHeaders = ["User-Agent": clientName]
    config.waitsForConnectivity = true
    return URLSession(configuration: config)
}()

// MARK: - Models

struct LinkPayload: Decodable {
    let type: String?
    let success: Bool?
    let why: String?
    let id: Int?
    let username: String?
    let terms: String?
    let post_url: String?
    let post_url_backup: String?
    let set_by: String?
    let response_type: String?
    let response_text: String?
    let online: Bool?
}

/// Action Cable envelope. `message` is decoded leniently because pings carry a number there.
struct Envelope: Decodable {
    let type: String?
    let message: LinkPayload?
    let reconnect: Bool?
    let reason: String?

    enum CodingKeys: String, CodingKey { case type, message, reconnect, reason }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try? c.decode(String.self, forKey: .type)
        message = try? c.decode(LinkPayload.self, forKey: .message)
        reconnect = try? c.decode(Bool.self, forKey: .reconnect)
        reason = try? c.decode(String.self, forKey: .reason)
    }
}

// MARK: - Keychain (for the optional API key)

enum Keychain {
    private static let service = "com.example.walltaker-mac"

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: - Menu bar icon (developer settings)

/// SF Symbol shown in the menu bar. Browse names in Apple's free "SF Symbols" app.
let menuBarSymbol = "photo.on.rectangle"

/// To use your own artwork instead, put `MenuIcon.png` (and optionally `MenuIcon@2x.png`)
/// next to Package.swift and rebuild. A bundled image takes priority over the symbol above.
/// true  = drawn as a single-colour shape that follows light/dark mode (use a transparent PNG)
/// false = shown in its own colours
let menuBarImageIsTemplate = false

// MARK: - Scaling

enum ScalingMode: String, CaseIterable {
    case fit, fill, stretch, center

    var title: String {
        switch self {
        case .fit: return "Fit to Screen"
        case .fill: return "Fill Screen"
        case .stretch: return "Stretch to Fill"
        case .center: return "Centre"
        }
    }

    func options(fill color: NSColor) -> [NSWorkspace.DesktopImageOptionKey: Any] {
        switch self {
        case .fit:
            return [.imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                    .allowClipping: false, .fillColor: color]
        case .fill:
            return [.imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                    .allowClipping: true, .fillColor: color]
        case .stretch:
            return [.imageScaling: NSImageScaling.scaleAxesIndependently.rawValue,
                    .allowClipping: true, .fillColor: color]
        case .center:
            return [.imageScaling: NSImageScaling.scaleNone.rawValue,
                    .allowClipping: false, .fillColor: color]
        }
    }
}

// MARK: - Background colour (shown around the image in Fit / Center modes)

enum BackgroundChoice: String, CaseIterable {
    case black, white, gray, custom

    var title: String {
        switch self {
        case .black: return "Black"
        case .white: return "White"
        case .gray: return "Grey"
        case .custom: return "Custom Colour…"
        }
    }
}

extension NSColor {
    convenience init?(hex: String) {
        guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
                  green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255,
                  alpha: 1)
    }

    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "%02X%02X%02X",
                      Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()),
                      Int((c.blueComponent * 255).rounded()))
    }
}

// MARK: - Wallpaper download + apply

enum Wallpaper {
    enum Failure: LocalizedError {
        case badURL
        case http(Int)
        case unsupported(String)
        case notAnImage

        var errorDescription: String? {
            switch self {
            case .badURL: return "Invalid wallpaper URL"
            case .http(let code): return "Download failed (HTTP \(code))"
            case .unsupported(let kind): return "Unsupported media type: \(kind)"
            case .notAnImage: return "Downloaded file is not a readable image"
            }
        }
    }

    static let directory: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Walltaker", isDirectory: true)
    }()

    private static let videoExtensions: Set<String> = ["mp4", "webm", "mov", "m4v", "mkv", "swf"]
    private static let nativeExtensions: Set<String> = ["jpg", "jpeg", "png", "heic"]

    private static func fileExtension(mime: String?, url: URL) -> String {
        switch mime?.lowercased() {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        default: return url.pathExtension.lowercased()
        }
    }

    /// Downloads `urlString` and sets it as the desktop picture on every screen.
    @MainActor
    static func apply(_ urlString: String, scaling: ScalingMode, fill: NSColor) async throws {
        guard let url = URL(string: urlString) else { throw Failure.badURL }
        if videoExtensions.contains(url.pathExtension.lowercased()) {
            throw Failure.unsupported(url.pathExtension.lowercased())
        }

        let (tmp, response) = try await netSession.download(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.http(http.statusCode)
        }
        if let mime = response.mimeType, mime.hasPrefix("video/") {
            throw Failure.unsupported(mime)
        }

        let ext = fileExtension(mime: response.mimeType, url: url)
        guard let image = NSImage(contentsOf: tmp) else { throw Failure.notAnImage }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "wallpaper-\(UUID().uuidString)"

        let destination: URL
        if nativeExtensions.contains(ext) {
            destination = directory.appendingPathComponent("\(name).\(ext)")
            try FileManager.default.copyItem(at: tmp, to: destination)
        } else {
            // WebP, GIF (first frame) and anything else ImageIO can read: convert to PNG.
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                throw Failure.notAnImage
            }
            destination = directory.appendingPathComponent("\(name).png")
            try png.write(to: destination)
        }
        try? FileManager.default.removeItem(at: tmp)

        try set(destination, scaling: scaling, fill: fill)
    }

    /// The file currently used as the desktop picture, so style changes don't need a re-download.
    @MainActor private static var currentFile: URL?

    /// Re-applies the current wallpaper with a new scaling mode / background colour.
    @MainActor
    static func reapplyCurrent(scaling: ScalingMode, fill: NSColor) throws {
        guard let current = currentFile else { return }
        // A fresh filename is needed each time or macOS may not refresh the desktop.
        let copy = directory.appendingPathComponent("wallpaper-\(UUID().uuidString).\(current.pathExtension)")
        try FileManager.default.copyItem(at: current, to: copy)
        try set(copy, scaling: scaling, fill: fill)
    }

    @MainActor
    private static func set(_ file: URL, scaling: ScalingMode, fill: NSColor) throws {
        let options = scaling.options(fill: fill)
        for screen in NSScreen.screens {
            try NSWorkspace.shared.setDesktopImageURL(file, for: screen, options: options)
        }
        currentFile = file

        // Clean up older wallpapers.
        let old = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for other in old where other != file && other.lastPathComponent.hasPrefix("wallpaper-") {
            try? FileManager.default.removeItem(at: other)
        }
    }
}

// MARK: - WebSocket connection (Action Cable)

@MainActor
final class WalltakerConnection {
    enum Outcome { case retry, fatal(String) }

    var onStatus: ((String) -> Void)?
    var onLink: ((LinkPayload) -> Void)?

    private var runner: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var lastReceived = Date()
    private var confirmed = false

    func start(linkID: String) {
        stop()
        runner = Task { [weak self] in
            var backoff: UInt64 = 1
            while !Task.isCancelled {
                guard let self else { return }
                let outcome = await self.runOnce(linkID: linkID)
                if Task.isCancelled { return }
                if case .fatal(let message) = outcome {
                    self.onStatus?(message)
                    return
                }
                if self.confirmed { backoff = 1 }
                self.onStatus?("Reconnecting…")
                try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                backoff = min(backoff * 2, 30)
            }
        }
    }

    func stop() {
        runner?.cancel()
        runner = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    private static func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func runOnce(linkID: String) async -> Outcome {
        let task = netSession.webSocketTask(
            with: URL(string: "wss://www.walltaker.com/cable")!,
            protocols: ["actioncable-v1-json"]
        )
        socket = task
        confirmed = false
        lastReceived = Date()
        task.resume()

        // Action Cable pings every ~3s. If we hear nothing for 20s the connection is dead
        // (sleep/wake, Wi-Fi change), so force a reconnect.
        let watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                if Date().timeIntervalSince(self.lastReceived) > 20 {
                    task.cancel(with: .goingAway, reason: nil)
                    return
                }
            }
        }
        defer { watchdog.cancel() }

        let linkValue: Any = Int(linkID) ?? linkID // numeric and custom IDs are both accepted
        let identifier = Self.json([
            "channel": "LinkChannel",
            "link_id": linkValue,
            "client": clientName,
        ])

        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                return .retry
            }
            lastReceived = Date()

            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { continue }

            switch envelope.type {
            case "welcome":
                let subscribe = Self.json(["command": "subscribe", "identifier": identifier])
                try? await task.send(.string(subscribe))

            case "confirm_subscription":
                confirmed = true
                if !Task.isCancelled { onStatus?("Connected") }

                // announce_client: an Action Cable "message" command carrying a JSON-encoded string.
                let data = Self.json(["action": "announce_client", "client": clientName])
                let announce = Self.json(["command": "message", "identifier": identifier, "data": data])
                try? await task.send(.string(announce))

            case "reject_subscription":
                task.cancel(with: .goingAway, reason: nil)
                return .fatal("Link subscription rejected")

            case "disconnect":
                task.cancel(with: .goingAway, reason: nil)
                if envelope.reconnect == false {
                    return .fatal("Server closed the connection: \(envelope.reason ?? "unknown reason")")
                }
                return .retry

            case nil:
                guard let link = envelope.message else { continue }
                if link.type == "user" { continue } // watch_user status, not a wallpaper update
                if link.success == false {
                    task.cancel(with: .goingAway, reason: nil)
                    return .fatal(link.why ?? "Link unavailable")
                }
                if link.success == true { onLink?(link) }

            default:
                break // "ping" and anything else
            }
        }
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let connection = WalltakerConnection()

    private var latestLink: LinkPayload?
    private var currentPostURL: String?
    private var applying = false
    private var paused = false
    private var status = "Not configured"
    private var lastError: String?

    private var linkID: String { UserDefaults.standard.string(forKey: "linkID") ?? "" }
    private var apiKey: String { Keychain.get("apiKey") ?? "" }
    private var scalingMode: ScalingMode {
        get { ScalingMode(rawValue: UserDefaults.standard.string(forKey: "scalingMode") ?? "") ?? .fit }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "scalingMode") }
    }
    private var backgroundChoice: BackgroundChoice {
        get { BackgroundChoice(rawValue: UserDefaults.standard.string(forKey: "backgroundChoice") ?? "") ?? .black }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "backgroundChoice") }
    }
    private var customColorHex: String {
        get { UserDefaults.standard.string(forKey: "customColorHex") ?? "000000" }
        set { UserDefaults.standard.set(newValue, forKey: "customColorHex") }
    }
    private var restyleTask: Task<Void, Never>?

    /// Who set the wallpaper that's currently on the desktop, and when it was applied.
    private var appliedInfo: (setter: String, date: Date)?

    private static let changeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true // "Today, 14:32"
        return formatter
    }()

    /// Anonymous users come through with no name (or the word "anonymous"); show them as "anon".
    private static func displayName(for link: LinkPayload) -> String {
        let name = link.set_by?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty || name.lowercased() == "anonymous" { return "anon" }
        return name
    }

    /// Colour shown around the image in Fit / Center modes.
    private var backgroundColor: NSColor {
        switch backgroundChoice {
        case .black: return .black
        case .white: return .white
        case .gray: return NSColor(white: 0.5, alpha: 1)
        case .custom: return NSColor(hex: customColorHex) ?? .black
        }
    }
    private var notificationsEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "notificationsEnabled") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        connection.onStatus = { [weak self] in self?.status = $0 }
        connection.onLink = { [weak self] in self?.received($0) }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.connect()
            }
        }

        if linkID.isEmpty { showSettings() } else { connect() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        connection.stop()
    }

    // MARK: Connection + wallpaper

    private func connect() {
        guard !linkID.isEmpty else {
            status = "Not configured"
            return
        }
        status = "Connecting…"
        connection.start(linkID: linkID)
    }

    private func received(_ link: LinkPayload) {
        latestLink = link
        Task { await applyLatest() }
    }

    /// Serialises wallpaper work so overlapping updates never race; always applies the newest link.
    private func applyLatest() async {
        if applying { return }
        applying = true
        defer { applying = false }

        while let link = latestLink, !paused {
            guard let primary = link.post_url else {
                currentPostURL = nil
                break
            }
            if primary == currentPostURL { break }

            var candidates = [primary]
            if let backup = link.post_url_backup, !backup.isEmpty, backup != primary { candidates.append(backup) }

            var done = false
            for urlString in candidates {
                do {
                    try await Wallpaper.apply(urlString, scaling: scalingMode, fill: backgroundColor)
                    currentPostURL = primary // remember the primary even if the backup was used
                    lastError = nil
                    appliedInfo = (Self.displayName(for: link), Date())
                    notifyChanged(link)
                    done = true
                    break
                } catch let failure as Wallpaper.Failure {
                    if case .unsupported = failure {
                        // Videos etc. won't ever work; don't retry this link.
                        lastError = failure.localizedDescription
                        currentPostURL = primary
                        done = true
                        break
                    }
                    lastError = failure.localizedDescription
                } catch {
                    lastError = error.localizedDescription
                }
            }

            if !done, latestLink?.post_url == link.post_url {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    // MARK: Notifications

    private func notifyChanged(_ link: LinkPayload) {
        guard notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = "Wallpaper changed"
        if let setter = link.set_by {
            content.body = "\(setter) set your wallpaper"
        } else {
            content.body = "Your Walltaker wallpaper was updated"
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Show the banner even if the app happens to be frontmost (e.g. right after closing Settings).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(NSMenuItem(title: status + (paused ? " (paused)" : ""), action: nil, keyEquivalent: ""))
        if latestLink != nil {
            menu.addItem(NSMenuItem(title: "Link \(linkID)", action: nil, keyEquivalent: ""))
        }
        if let info = appliedInfo {
            let when = Self.changeFormatter.string(from: info.date)
            menu.addItem(NSMenuItem(title: "Changed by \(info.setter) · \(when)", action: nil, keyEquivalent: ""))
        }
        if let error = lastError {
            menu.addItem(NSMenuItem(title: "⚠︎ \(error)", action: nil, keyEquivalent: ""))
        }
        menu.addItem(.separator())

        let react = NSMenuItem(title: "React to Wallpaper", action: nil, keyEquivalent: "")
        let reactMenu = NSMenu()
        for (title, type) in [("Love it", "horny"), ("Hate it (rolls back)", "disgust"), ("Came", "came"), ("Thanks", "ok")] {
            let item = NSMenuItem(title: title, action: #selector(sendReaction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = type
            reactMenu.addItem(item)
        }
        react.submenu = reactMenu
        react.isEnabled = latestLink?.post_url != nil
        menu.addItem(react)

        let pause = NSMenuItem(title: paused ? "Resume" : "Pause", action: #selector(togglePause), keyEquivalent: "")
        pause.target = self
        menu.addItem(pause)

        let open = NSMenuItem(title: "Open Link on Walltaker", action: #selector(openLink), keyEquivalent: "")
        open.target = self
        open.isEnabled = !linkID.isEmpty
        menu.addItem(open)

        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Settings…", action: #selector(settingsAction), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let scaling = NSMenuItem(title: "Scaling", action: nil, keyEquivalent: "")
        let scalingMenu = NSMenu()
        for mode in ScalingMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(setScaling(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = mode == scalingMode ? .on : .off
            scalingMenu.addItem(item)
        }
        scaling.submenu = scalingMenu
        menu.addItem(scaling)

        let background = NSMenuItem(title: "Background Colour", action: nil, keyEquivalent: "")
        let backgroundMenu = NSMenu()
        for choice in BackgroundChoice.allCases {
            if choice == .custom { backgroundMenu.addItem(.separator()) }
            let item = NSMenuItem(title: choice.title, action: #selector(setBackground(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = choice == backgroundChoice ? .on : .off
            backgroundMenu.addItem(item)
        }
        background.submenu = backgroundMenu
        menu.addItem(background)

        let notify = NSMenuItem(title: "Notify on Wallpaper Change", action: #selector(toggleNotifications), keyEquivalent: "")
        notify.target = self
        notify.state = notificationsEnabled ? .on : .off
        menu.addItem(notify)

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Walltaker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func togglePause() {
        paused.toggle()
        if !paused { Task { await applyLatest() } }
    }

    @objc private func setScaling(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = ScalingMode(rawValue: raw),
              mode != scalingMode else { return }
        scalingMode = mode
        restyle()
    }

    @objc private func setBackground(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let choice = BackgroundChoice(rawValue: raw) else { return }
        backgroundChoice = choice
        if choice == .custom {
            let panel = NSColorPanel.shared
            panel.showsAlpha = false
            panel.color = NSColor(hex: customColorHex) ?? .black
            panel.setTarget(self)
            panel.setAction(#selector(customColorChanged(_:)))
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
        restyle()
    }

    @objc private func customColorChanged(_ sender: NSColorPanel) {
        customColorHex = sender.color.hexString
        backgroundChoice = .custom
        // Debounce while the user drags around the colour wheel.
        restyleTask?.cancel()
        restyleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            if !Task.isCancelled { self?.restyle() }
        }
    }

    /// Re-applies the current wallpaper with the chosen scaling and background colour (no re-download).
    private func restyle() {
        do {
            try Wallpaper.reapplyCurrent(scaling: scalingMode, fill: backgroundColor)
        } catch {
            lastError = "Couldn't update wallpaper: \(error.localizedDescription)"
        }
    }

    // MARK: Menu bar icon

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let image: NSImage?

        if let bundled = Bundle.main.image(forResource: "MenuIcon") {
            let height: CGFloat = 18
            let ratio = bundled.size.height > 0 ? bundled.size.width / bundled.size.height : 1
            bundled.size = NSSize(width: height * ratio, height: height)
            bundled.isTemplate = menuBarImageIsTemplate
            image = bundled
        } else {
            image = NSImage(systemSymbolName: menuBarSymbol, accessibilityDescription: "Walltaker")
                ?? NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: "Walltaker")
            image?.isTemplate = true
        }

        statusItem.length = NSStatusItem.variableLength // wide images shouldn't be clipped
        button.image = image
    }

    @objc private func toggleNotifications() {
        notificationsEnabled.toggle()
    }

    @objc private func openLink() {
        if let url = URL(string: "\(baseURL)/links/\(linkID)") { NSWorkspace.shared.open(url) }
    }

    @objc private func settingsAction() { showSettings() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            lastError = "Launch at login failed: \(error.localizedDescription)"
        }
    }

    // MARK: Settings + reactions

    private func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        guard let values = runForm(
            title: "Walltaker Settings",
            info: "Enter your link ID (numeric or custom). The API key is optional and only needed to send reactions.",
            fields: [("Link ID", linkID, false), ("API key (optional)", apiKey, true)],
            okTitle: "Save"
        ) else { return }

        UserDefaults.standard.set(values[0], forKey: "linkID")
        Keychain.set(values[1], account: "apiKey")

        latestLink = nil
        currentPostURL = nil
        appliedInfo = nil
        lastError = nil
        connect()
    }

    @objc private func sendReaction(_ sender: NSMenuItem) {
        guard let type = sender.representedObject as? String, let id = latestLink?.id else { return }
        guard !apiKey.isEmpty else {
            lastError = "Add your API key in Settings to send reactions"
            return
        }

        var text = ""
        if type != "disgust" {
            NSApp.activate(ignoringOtherApps: true)
            let who = latestLink?.set_by.map { "for \($0)" } ?? ""
            guard let values = runForm(
                title: "Send Reaction",
                info: "Optional message \(who)",
                fields: [("Message", "", false)],
                okTitle: "Send"
            ) else { return }
            text = values[0]
        }

        let key = apiKey
        Task {
            do {
                var request = URLRequest(url: URL(string: "\(baseURL)/api/links/\(id)/response.json")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                var body: [String: Any] = ["api_key": key, "type": type]
                if !text.isEmpty { body["text"] = text }
                request.httpBody = try JSONSerialization.data(withJSONObject: body)

                let (_, response) = try await netSession.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    lastError = http.statusCode == 403 ? "Reaction failed: invalid API key" : "Reaction failed (HTTP \(http.statusCode))"
                } else {
                    lastError = nil
                }
            } catch {
                lastError = "Reaction failed: \(error.localizedDescription)"
            }
        }
    }

    /// Small modal form built from an NSAlert. Returns trimmed field values, or nil if cancelled.
    private func runForm(title: String, info: String, fields: [(String, String, Bool)], okTitle: String) -> [String]? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: okTitle)
        alert.addButton(withTitle: "Cancel")

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6

        var inputs: [NSTextField] = []
        for (label, value, secure) in fields {
            let field: NSTextField = secure ? NSSecureTextField(string: value) : NSTextField(string: value)
            field.widthAnchor.constraint(equalToConstant: 280).isActive = true
            stack.addArrangedSubview(NSTextField(labelWithString: label))
            stack.addArrangedSubview(field)
            inputs.append(field)
        }
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        alert.window.initialFirstResponder = inputs.first

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return inputs.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

// MARK: - Entry point

@main
enum Entry {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
