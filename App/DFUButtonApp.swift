// SPDX-License-Identifier: MIT
import AppKit
import IOKit
import LocalAuthentication
import ServiceManagement
import SwiftUI
import XPC

@main
struct DFUButtonApp: App {
    init() { scrubEnvironment() }

    var body: some Scene {
        WindowGroup("DFU Button") {
            ContentView()
                .frame(width: 360)
                .fixedSize(horizontal: false, vertical: true)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                if PrivilegedDaemon.available {
                    Button("Remove Privileged Helper…") { PrivilegedDaemon.uninstallWithConfirmation() }
                }
            }
        }
    }
}

/// (Only matters for the ad-hoc / AppleScript fallback path, but it's cheap.)
/// Anything that launches this app (a shell, `launchctl setenv`, …) controls
/// its environment, and `do shell script` hands that environment to the shell
/// it runs. Variables such as BASH_ENV, SHELLOPTS/PS4, exported BASH_FUNC_*
/// functions or PERL5OPT could then inject code into the privileged command,
/// so drop everything except a few harmless variables before anything else runs.
private func scrubEnvironment() {
    let keep: Set = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "__CF_USER_TEXT_ENCODING"]
    for key in ProcessInfo.processInfo.environment.keys where !keep.contains(key) {
        unsetenv(key)
    }
    setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin", 1)
}

// MARK: - Helper bridge

enum Helper {
    static var path: String {
        Bundle.main.url(forAuxiliaryExecutable: "dfu-helper")?.path
            ?? (Bundle.main.bundlePath as NSString).appendingPathComponent("Contents/MacOS/dfu-helper")
    }

    /// Unprivileged run, full output (used for `list`).
    static func runRaw(_ arg: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = [arg]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return "ERR: Helper missing: \(error.localizedDescription)" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Unprivileged run, summarized.
    static func run(_ arg: String) -> (ok: Bool, message: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = [arg]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (false, "Helper missing: \(error.localizedDescription)") }
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (p.terminationStatus == 0, summarize(out))
    }

    /// Root-side wrapper, run as `env -i PATH=… /bin/sh -c <this> dfubutton $1 $2 $3`
    /// with $1 = helper path, $2 = expected SHA-256, $3 = helper command, $4 = port (may be empty).
    ///
    /// The app bundle is writable by the logged-in user, so the helper is never
    /// executed in place: its bytes are copied (size-capped, regular files only)
    /// into a fresh root-owned 0700 directory, hashed there with a compiled tool,
    /// compared with the hash built into this app, and only that copy is run.
    /// Always exits 0; the outcome is reported through OK:/ERR: lines.
    private static let rootScript = #"""
    umask 077; \
    if [ ! -f "$1" ] || [ -L "$1" ]; then echo "ERR: The bundled helper is missing."; exit 0; fi; \
    d=$(/usr/bin/mktemp -d /private/var/tmp/dfubutton.XXXXXX) || { echo "ERR: Could not create a temporary directory."; exit 0; }; \
    trap '/bin/rm -rf "$d"' EXIT; \
    /usr/bin/head -c 4194304 "$1" > "$d/dfu-helper" && /bin/chmod 0700 "$d/dfu-helper" || { echo "ERR: Could not copy the helper."; exit 0; }; \
    s=$(/usr/bin/openssl dgst -sha256 -r "$d/dfu-helper" | /usr/bin/cut -d " " -f 1); \
    if [ "$s" != "$2" ]; then echo "ERR: The bundled helper failed its integrity check. Rebuild the app."; exit 0; fi; \
    "$d/dfu-helper" "$3" ${4:+"$4"}; exit 0
    """#.replacingOccurrences(of: "\\\n", with: "")

    /// Fallback for builds without a Developer ID team (ad-hoc dev builds), where
    /// the SMAppService daemon can't be used: the AppleScript administrator prompt.
    static func runAsAdmin(_ command: String, port: String?) -> (ok: Bool, message: String) {
        precondition(["dfu", "reboot"].contains(command))
        let port = port ?? ""
        guard isValidPortName(port) else { return (false, "Invalid port name.") }
        // Every value reaches the shell as a single argument via `quoted form of`,
        // never by string interpolation into shell code.
        let source = """
        do shell script "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c " & quoted form of \(appleScriptLiteral(rootScript)) & \
        " dfubutton " & quoted form of \(appleScriptLiteral(path)) & \
        " " & quoted form of \(appleScriptLiteral(helperSHA256)) & \
        " " & quoted form of \(appleScriptLiteral(command)) & \
        " " & quoted form of \(appleScriptLiteral(port)) \
        with prompt "DFU Button needs to talk to the USB-C port controller." \
        with administrator privileges
        """
        var err: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&err) else {
            if err?[NSAppleScript.errorNumber] as? Int == -128 { return (false, "Cancelled.") }
            return (false, summarize(err?[NSAppleScript.errorMessage] as? String ?? "Unknown error"))
        }
        return parse(result.stringValue ?? "")
    }

    /// Same rule as the daemon: a port name like "Port-USB-C@2", or empty.
    static func isValidPortName(_ s: String) -> Bool {
        s.count < 64 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || " -@.".contains($0)) }
    }

    /// Outcome of a helper run: its last OK:/ERR: line decides.
    static func parse(_ out: String) -> (ok: Bool, message: String) {
        let ok = out.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("OK: ") || $0.hasPrefix("ERR: ") })?
            .hasPrefix("OK: ") ?? false
        return (ok, summarize(out))
    }

    /// AppleScript string literal: only backslash and double quote are special.
    private static func appleScriptLiteral(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Keep the last OK:/ERR: line, stripped of its prefix.
    private static func summarize(_ out: String) -> String {
        let lines = out.split(whereSeparator: \.isNewline).map(String.init)
        if let line = lines.last(where: { $0.hasPrefix("OK: ") || $0.hasPrefix("ERR: ") }) {
            return String(line.drop(while: { $0 != " " }).dropFirst())
        }
        return lines.last ?? out
    }
}

// MARK: - Privileged daemon (Developer ID builds)

/// The root half of the app: `dfu-daemon`, registered with SMAppService from
/// Contents/Library/LaunchDaemons and started on demand by launchd. macOS asks
/// the user to allow it once (System Settings → General → Login Items); after
/// that, presses need no admin password, only the Touch ID / password check
/// below. Both ends verify each other's code signature (same bundle family,
/// same Developer ID team), so nothing else can drive it.
enum PrivilegedDaemon {
    static var available: Bool { !buildTeamID.isEmpty }
    private static var service: SMAppService { SMAppService.daemon(plistName: "\(daemonLabel).plist") }

    enum Readiness { case ready, needsApproval, failed(String) }

    static var isEnabled: Bool { service.status == .enabled }

    /// Registers the daemon if needed. Registration adds it to Login Items;
    /// until the user allows it there, its status is `.requiresApproval`.
    static func prepare() -> Readiness {
        let s = service
        if s.status == .enabled { return .ready }
        if s.status != .requiresApproval {
            do { try s.register() } catch {
                if s.status != .requiresApproval {
                    return .failed("Couldn't install the privileged helper: \(error.localizedDescription)")
                }
            }
        }
        return s.status == .enabled ? .ready : .needsApproval
    }

    static func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    static func uninstallWithConfirmation() {
        let alert = NSAlert()
        alert.messageText = "Remove the privileged helper?"
        alert.informativeText = "DFU Button's background helper will be removed from Login Items. " +
            "It's installed again (and needs your approval again) the next time you press DFU."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try service.unregister() } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Sends one command and waits for the daemon's reply (blocking; call off the main thread).
    static func send(_ command: String, port: String?) -> (ok: Bool, message: String) {
        let conn = xpc_connection_create_mach_service(daemonLabel, nil, UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        // Only talk to our own daemon, signed by our team.
        let requirement = "anchor apple generic and identifier \"\(daemonLabel)\" " +
            "and certificate leaf[subject.OU] = \"\(buildTeamID)\""
        guard xpc_connection_set_peer_code_signing_requirement(conn, requirement) == 0 else {
            return (false, "Couldn't set up a secure connection to the helper.")
        }
        xpc_connection_set_event_handler(conn) { _ in }
        xpc_connection_activate(conn)
        defer { xpc_connection_cancel(conn) }

        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", command)
        if let port, !port.isEmpty { xpc_dictionary_set_string(msg, "port", port) }
        let reply = xpc_connection_send_message_with_reply_sync(conn, msg)
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY,
              let out = xpc_dictionary_get_string(reply, "output") else {
            return (false, "Couldn't reach the privileged helper. Check that DFU Button is allowed in " +
                "System Settings → General → Login Items, then try again.")
        }
        return Helper.parse(String(cString: out))
    }
}

/// Native Touch ID sheet (falls back to the account password) before each action.
enum UserPresence {
    static func confirm(_ reason: String) async -> (ok: Bool, message: String) {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use Password…"
        do {
            _ = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return (true, "")
        } catch let e as LAError where [.userCancel, .appCancel, .systemCancel].contains(e.code) {
            return (false, "Cancelled.")
        } catch {
            return (false, error.localizedDescription)
        }
    }
}

// MARK: - Model

enum DeviceKind {
    case mac, ipad
    var name: String { self == .mac ? "Mac" : "iPad" }

    /// From a device's name ("iPad", "MacBook Pro", …). nil = can't tell.
    static func identify(_ name: String?) -> DeviceKind? {
        let p = (name ?? "").lowercased()
        if p.contains("ipad") { return .ipad }
        if p.contains("mac") { return .mac }
        return nil
    }
    var instructions: String {
        switch self {
        case .mac: "Connect the target Mac's DFU port to this Mac with a USB‑C cable, then press the button."
        case .ipad: "Connect the iPad's USB-C port to this Mac with a USB‑C cable, then press the button."
        }
    }
}

/// One device on one of this Mac's USB-C ports, as `dfu-helper list` reports it.
struct ConnectedDevice: Identifiable, Equatable {
    let port: String        // "Port-USB-C@2"; "" for a DFU device not linked to a port
    let name: String        // "Studio Display", "iPad", "Apple device", …
    let supported: Bool     // an Apple Silicon Mac or USB-C iPad (or a device in DFU)
    let reason: String      // why not, when unsupported
    let isTarget: Bool      // the helper's default DFU target
    let inDFU: Bool         // in DFU mode right now
    let chip: String        // its chip ID while in DFU, e.g. "8103"
    var id: String { port.isEmpty ? "dfu:\(chip)" : port }
    var linked: Bool { !port.isEmpty }
    /// "USB-C 2" from "Port-USB-C@2".
    var portLabel: String {
        port.replacingOccurrences(of: "Port-", with: "").replacingOccurrences(of: "@", with: " ")
    }

    /// Parses `DEV: <port>|<name>|supported|unsupported|<reason>|target|dfu|<chip>`
    /// and `DFU: <chip>` (a DFU device that couldn't be linked to a port).
    static func parse(_ output: String) -> [ConnectedDevice] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            if line.hasPrefix("DFU: ") {
                return ConnectedDevice(port: "", name: "A device", supported: true, reason: "",
                                       isTarget: false, inDFU: true, chip: String(line.dropFirst(5)))
            }
            guard line.hasPrefix("DEV: ") else { return nil }
            let f = line.dropFirst(5).split(separator: "|", maxSplits: 6, omittingEmptySubsequences: false)
                .map(String.init)
            guard f.count == 7 else { return nil }
            return ConnectedDevice(port: f[0], name: f[1], supported: f[2] == "supported", reason: f[3],
                                   isTarget: f[4] == "target", inDFU: f[5] == "dfu", chip: f[6])
        }
    }
}

@MainActor
final class Model: ObservableObject {
    enum Phase { case idle, working, success, failure, needsApproval }

    @Published private(set) var devices: [ConnectedDevice] = []   // everything on a USB-C port
    @Published private(set) var selectedID: String?                // the device the window acts on
    @Published var phase: Phase = .idle
    @Published var message = ""

    private var userChoice: String?          // set when the user clicks a device
    private var names: [String: String] = [:] // last real name seen on each port
    private var missing: [String: Int] = [:]  // refreshes a port has been empty
    private var timer: Timer?

    var selected: ConnectedDevice? { devices.first { $0.id == selectedID } }
    /// Devices the window can act on: supported ones, including those in DFU.
    var selectable: [ConnectedDevice] { devices.filter(\.supported) }
    /// `open "DFU Button.app" --args -PreviewDFUPanel YES` shows the DFU panel (for screenshots).
    var previewDFU: Bool { UserDefaults.standard.bool(forKey: "PreviewDFUPanel") }
    var selectedInDFU: Bool { selected.map { $0.inDFU || previewDFU } ?? false }
    var kind: DeviceKind { DeviceKind.identify(selected.map(displayName)) ?? .mac }

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// The device's name, remembered from before it went into DFU if it no longer reports one.
    func displayName(_ d: ConnectedDevice) -> String {
        if !d.linked { return "A device" }
        if d.name != "Apple device" { return d.name }
        return names[d.port] ?? d.name
    }

    /// For sentences: "iPad", "MacBook Pro" or "device".
    func shortName(_ d: ConnectedDevice?) -> String {
        guard let d else { return "device" }
        let n = displayName(d)
        return n == "Apple device" || n == "A device" ? "device" : n
    }

    /// Exit DFU only goes where it's unambiguous: the DFU device is linked to its port,
    /// or it's the only Apple device connected.
    var canExitDFU: Bool {
        guard let s = selected, s.inDFU || previewDFU else { return false }
        if s.linked { return true }
        return devices.filter { $0.linked && $0.supported }.count <= 1 && devices.filter { !$0.linked }.count == 1
    }

    func select(_ d: ConnectedDevice) {
        guard d.supported, phase != .working, d.id != selectedID else { return }
        userChoice = d.id
        selectedID = d.id
        if phase != .needsApproval { phase = .idle }
    }

    func refresh() {
        guard phase != .working else { return }
        // The user just allowed the helper in System Settings.
        if phase == .needsApproval, PrivilegedDaemon.isEnabled {
            phase = .idle
        }
        Task.detached {
            let found = ConnectedDevice.parse(Helper.runRaw("list"))
            await MainActor.run { self.update(found) }
        }
    }

    private func update(_ found: [ConnectedDevice]) {
        let before = selected

        // Remember names per port, so a device in DFU keeps its name; forget a port's
        // name once it has been empty for a couple of refreshes (a different device may come next).
        for d in found where d.linked {
            missing[d.port] = nil
            if d.name != "Apple device" { names[d.port] = d.name }
        }
        for port in names.keys where !found.contains(where: { $0.port == port }) {
            missing[port, default: 0] += 1
            if missing[port, default: 0] >= 3 { names[port] = nil; missing[port] = nil }
        }
        if devices != found { devices = found }

        // Keep the user's choice while it's still there; otherwise: a device in DFU,
        // then the helper's default target, then any supported device.
        let ids = Set(selectable.map(\.id))
        if let c = userChoice, !ids.contains(c) { userChoice = nil }
        let id = userChoice
            ?? found.first(where: { $0.inDFU && $0.linked })?.id
            ?? found.first(where: { !$0.linked })?.id
            ?? found.first(where: \.isTarget)?.id
            ?? selectable.first?.id
        if selectedID != id { selectedID = id }

        // The selected device changed, or entered or left DFU: drop the stale result.
        let after = selected
        if before?.id != after?.id || before?.inDFU != after?.inDFU, phase == .success {
            phase = .idle
        }
    }

    func enterDFU() {
        guard let s = selected, s.linked, !s.inDFU else { return }
        runPrivileged("dfu", port: s.port, name: shortName(s), progress: "Sending DFU request…")
    }

    func exitDFU() {
        guard let s = selected, canExitDFU else { return }
        runPrivileged("reboot", port: s.linked ? s.port : nil, name: shortName(s),
                      progress: "Restarting the \(shortName(s))…")
    }

    private func runPrivileged(_ command: String, port: String?, name: String, progress: String) {
        guard PrivilegedDaemon.available else {
            // Ad-hoc dev build: AppleScript administrator prompt.
            phase = .working
            message = progress
            Task.detached {
                let r = Helper.runAsAdmin(command, port: port)
                await MainActor.run { self.finish(r) }
            }
            return
        }

        switch PrivilegedDaemon.prepare() {
        case .ready: break
        case .needsApproval:
            phase = .needsApproval
            message = "One-time setup: allow DFU Button in System Settings → General → Login Items " +
                "(under “Allow in the Background”), then press the button again."
            PrivilegedDaemon.openLoginItems()
            return
        case .failed(let why):
            finish((false, why))
            return
        }

        let reason = command == "dfu" ? "restart the \(name) in DFU mode" : "restart the \(name) out of DFU mode"
        phase = .working
        message = progress
        Task {
            let auth = await UserPresence.confirm(reason)
            guard auth.ok else {
                self.phase = auth.message == "Cancelled." ? .idle : .failure
                self.message = auth.message
                return
            }
            let r = await Task.detached { PrivilegedDaemon.send(command, port: port) }.value
            self.finish(r)
        }
    }

    private func finish(_ r: (ok: Bool, message: String)) {
        phase = r.ok ? .success : .failure
        message = r.message
        refresh()
    }
}

enum Configurator {
    static let bundleID = "com.apple.configurator.ui"
    static let storeURL = URL(string: "macappstore://apps.apple.com/app/id1037126344")!

    static var appURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }

    static func open() {
        if let url = appURL {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        } else {
            NSWorkspace.shared.open(storeURL)
        }
    }
}

// MARK: - UI

private let dfuPortArticle = URL(string: "https://support.apple.com/en-us/120694")!
/// Apple's own short link for Studio Display firmware recovery (the one the display shows
/// in recovery mode); it opens "If an error occurred while updating your Apple Studio Display".
private let studioDisplayArticle = URL(string: "https://support.apple.com/display/restore")!

struct ContentView: View {
    @StateObject private var model = Model()
    private var kind: DeviceKind { model.kind }

    var body: some View {
        VStack(spacing: 16) {
            deviceList

            if model.selectedInDFU { dfuPanel } else { dfuButton }

            Text(detailText)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(model.phase == .failure ? .red : .secondary)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .top)
                .padding(.horizontal, 4)

            if model.phase == .needsApproval {
                Button("Open Login Items Settings", action: PrivilegedDaemon.openLoginItems)
                    .controlSize(.large)
            } else {
                VStack(spacing: 8) {
                    if hasStudioDisplay {
                        Link(destination: studioDisplayArticle) {
                            Label("Studio Display firmware help from Apple", systemImage: "display")
                        }
                        .help("Apple: If an error occurred while updating your Apple Studio Display")
                    }
                    if kind == .mac {
                        Link(destination: dfuPortArticle) {
                            Label("Which port is the DFU port?", systemImage: "questionmark.circle")
                        }
                        .help(dfuPortArticle.absoluteString)
                    }
                }
                .font(.callout)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 18)
    }

    // MARK: Devices

    @ViewBuilder private var deviceList: some View {
        if model.devices.isEmpty {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 9, height: 9)
                Text("No device connected")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(spacing: 6) {
                ForEach(model.devices) { deviceRow($0) }
            }
        }
    }

    private func deviceRow(_ d: ConnectedDevice) -> some View {
        let choosable = d.supported && model.selectable.count > 1
        let isSelected = d.supported && d.id == model.selectedID
        let highlight = isSelected && choosable
        return HStack(spacing: 8) {
            Image(systemName: rowIcon(d, isSelected: isSelected, choosable: choosable))
                .foregroundStyle(rowIconColor(d, isSelected: isSelected, choosable: choosable))
                .frame(width: 16)
            Text(model.displayName(d))
                .font(.callout.weight(.medium))
                .lineLimit(1)
            if d.linked {
                Text(d.portLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if !d.supported {
                tag("Not supported", .orange)
            } else if d.inDFU && !d.linked {
                tag("Which one?", .orange)
            } else if d.inDFU || (isSelected && model.previewDFU) {
                tag("In DFU mode", .green)
            } else if highlight {
                tag("DFU target", .accentColor)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(highlight ? Color.accentColor.opacity(0.12) : .clear))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(highlight ? Color.accentColor : Color.secondary.opacity(0.25),
                              lineWidth: highlight ? 1.5 : 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture { if choosable { model.select(d) } }
        .accessibilityAddTraits(choosable ? .isButton : [])
        .help(rowHelp(d, choosable: choosable))
    }

    private func rowIcon(_ d: ConnectedDevice, isSelected: Bool, choosable: Bool) -> String {
        if !d.supported { return "circle.slash" }
        if d.inDFU && !d.linked { return "questionmark.circle" }
        if d.inDFU { return "checkmark.circle.fill" }
        if !choosable { return "circle.fill" }
        return isSelected ? "largecircle.fill.circle" : "circle"
    }

    private func rowIconColor(_ d: ConnectedDevice, isSelected: Bool, choosable: Bool) -> Color {
        if !d.supported || (d.inDFU && !d.linked) { return .orange }
        if d.inDFU || !choosable { return .green }
        return isSelected ? .accentColor : .secondary
    }

    private func rowHelp(_ d: ConnectedDevice, choosable: Bool) -> String {
        if !d.supported { return "Not supported: \(d.reason)." }
        if d.inDFU && !d.linked { return "A device is in DFU mode, but DFU Button can't tell which port it's on." }
        if d.inDFU { return "In DFU mode" + (d.chip.isEmpty ? "." : " (chip \(d.chip)).") }
        return choosable ? "Click to choose this device." : "The DFU button restarts this device in DFU mode."
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
            .fixedSize()
    }

    // MARK: Actions

    // Normal state: the one big button, for the selected device.
    private var dfuButton: some View {
        let ready = (model.selected?.linked ?? false) && !(model.selected?.inDFU ?? false)
        return Button(action: model.enterDFU) {
            ZStack {
                Circle()
                    .fill(buttonColor(ready).gradient)
                    .shadow(color: buttonColor(ready).opacity(0.45), radius: 14, y: 6)
                if model.phase == .working {
                    ProgressView().controlSize(.large).tint(.white)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "power")
                            .font(.system(size: 44, weight: .semibold))
                        Text("DFU")
                            .font(.system(size: 30, weight: .heavy, design: .rounded))
                    }
                    .foregroundStyle(.white)
                }
            }
            .frame(width: 180, height: 180)
        }
        .buttonStyle(.plain)
        .disabled(model.phase == .working || !ready)
        .keyboardShortcut(.defaultAction)
        .help("Restart the \(model.shortName(model.selected)) in DFU mode")
    }

    // The selected device is in DFU mode: offer the ways out and onward.
    private var dfuPanel: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.green.gradient)
                    .shadow(color: .green.opacity(0.4), radius: 14, y: 6)
                if model.phase == .working {
                    ProgressView().controlSize(.large).tint(.white)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 34, weight: .bold))
                        Text("IN DFU")
                            .font(.system(size: 24, weight: .heavy, design: .rounded))
                    }
                    .foregroundStyle(.white)
                }
            }
            .frame(width: 130, height: 130)

            VStack(spacing: 8) {
                Button(action: Configurator.open) {
                    Label(Configurator.appURL == nil ? "Get Apple Configurator" : "Open Apple Configurator",
                          systemImage: "arrow.up.forward.app")
                        .frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.defaultAction)

                Button(action: model.exitDFU) {
                    Label(exitTitle, systemImage: "arrow.uturn.backward.circle")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!model.canExitDFU)
                .help(model.canExitDFU ? "Restart it normally" : "Unplug the other devices first")
            }
            .controlSize(.large)
            .disabled(model.phase == .working)
            .frame(width: 260)
        }
    }

    private var exitTitle: String {
        let n = model.shortName(model.selected)
        return model.canExitDFU && n != "device" ? "Exit DFU and Restart the \(n)" : "Exit DFU and Restart"
    }

    // MARK: Text

    private var hasStudioDisplay: Bool {
        model.devices.contains { $0.name.localizedCaseInsensitiveContains("Studio Display") }
    }

    private func buttonColor(_ ready: Bool) -> Color {
        switch model.phase {
        case .success: .green
        case .failure: .red
        default: ready ? .accentColor : .gray
        }
    }

    private var detailText: String {
        if model.phase != .idle { return model.message }
        if model.selectedInDFU {
            if !model.canExitDFU {
                return "Unplug the devices you're not working on, so DFU Button knows which one to restart."
            }
            return "Restore or revive it in Apple Configurator, or exit DFU to restart it normally."
        }
        if let s = model.selected, s.linked {
            let more = model.selectable.count > 1 ? " Click another device to choose it instead." : ""
            return "Press the button to restart the \(model.shortName(s)) in DFU mode." + more
        }
        if let u = model.devices.first(where: { !$0.supported }) {
            let name = model.displayName(u)
            let why = u.reason.contains("accessor")
                ? "The \(name) is an accessory, and accessories can't be put into DFU mode."
                : "The \(name) isn't an Apple Silicon Mac or iPad, so it can't be put into DFU mode."
            let display = hasStudioDisplay ? " To fix a Studio Display's own firmware, see Apple's instructions below." : ""
            return why + " Connect a Mac by its DFU port, or a USB‑C iPad." + display
        }
        return kind.instructions
    }
}
