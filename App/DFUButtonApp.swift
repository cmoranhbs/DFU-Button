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
    /// with $1 = helper path, $2 = expected SHA-256, $3 = helper command.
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
    "$d/dfu-helper" "$3"; exit 0
    """#.replacingOccurrences(of: "\\\n", with: "")

    /// Fallback for builds without a Developer ID team (ad-hoc dev builds), where
    /// the SMAppService daemon can't be used: the AppleScript administrator prompt.
    static func runAsAdmin(_ command: String) -> (ok: Bool, message: String) {
        precondition(["dfu", "reboot"].contains(command))
        // Every value reaches the shell as a single argument via `quoted form of`,
        // never by string interpolation into shell code.
        let source = """
        do shell script "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c " & quoted form of \(appleScriptLiteral(rootScript)) & \
        " dfubutton " & quoted form of \(appleScriptLiteral(path)) & \
        " " & quoted form of \(appleScriptLiteral(helperSHA256)) & \
        " " & quoted form of \(appleScriptLiteral(command)) \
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
    static func send(_ command: String) -> (ok: Bool, message: String) {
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

// MARK: - USB probes (no root needed)

enum USBProbe {
    /// Serial string of the first Apple USB device with the given product ID and/or
    /// name ("" if it has none), or nil if there's no such device. Filters in code:
    /// IOUSBHostDevice matching only honours idVendor together with idProduct.
    private static func appleDevice(productID: Int? = nil, named name: String? = nil) -> String? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it)
            == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while case let dev = IOIteratorNext(it), dev != 0 {
            defer { IOObjectRelease(dev) }
            func prop(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(dev, key as CFString, nil, 0)?.takeRetainedValue()
            }
            guard (prop("idVendor") as? Int) == 0x05AC else { continue }
            if let productID, (prop("idProduct") as? Int) != productID { continue }
            if let name, (prop("USB Product Name") as? String) != name { continue }
            return prop("kUSBSerialNumberString") as? String ?? ""
        }
        return nil
    }

    /// A device in DFU mode enumerates as "Apple Mobile Device (DFU Mode)", USB 05AC:1227.
    /// Its serial string carries the chip ID, e.g. "CPID:8103 …".
    static func dfuDevice() -> (found: Bool, chipID: String?) {
        guard let serial = appleDevice(productID: 0x1227) else { return (false, nil) }
        let cpid = serial.split(separator: " ").first(where: { $0.hasPrefix("CPID:") })?.dropFirst(5)
        return (true, cpid.map(String.init))
    }

    /// A normally booted iPad shows up on USB as "iPad" (a Mac partner doesn't enumerate as USB).
    static func iPadAttached() -> Bool { appleDevice(named: "iPad") != nil }
}

// MARK: - Model

enum DeviceKind {
    case mac, ipad
    var name: String { self == .mac ? "Mac" : "iPad" }

    /// From the product name the USB-C port reports for the partner ("iPad", …)
    /// and whether an iPad is enumerated on USB. nil = can't tell.
    static func identify(product: String?, iPadOnUSB: Bool) -> DeviceKind? {
        let p = (product ?? "").lowercased()
        if p.contains("ipad") || iPadOnUSB { return .ipad }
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
    let port: String        // "Port-USB-C@2"
    let name: String        // "Studio Display", "iPad", "Apple device", …
    let supported: Bool     // an Apple Silicon Mac or USB-C iPad
    let reason: String      // why not, when unsupported
    let isTarget: Bool      // the device the DFU button would use
    var id: String { port }

    /// Parses `DEV: <port>|<name>|supported|unsupported|<reason>|target` lines.
    static func parse(_ output: String) -> [ConnectedDevice] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("DEV: ") else { return nil }
            let f = line.dropFirst(5).split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false)
                .map(String.init)
            guard f.count == 5 else { return nil }
            return ConnectedDevice(port: f[0], name: f[1], supported: f[2] == "supported",
                                   reason: f[3], isTarget: f[4] == "target")
        }
    }
}

@MainActor
final class Model: ObservableObject {
    enum Phase { case idle, working, success, failure, needsApproval }

    @Published var devices: [ConnectedDevice] = []   // everything on a USB-C port
    @Published var port: String?          // the DFU target's port, nil if no supported device
    @Published var targetName: String?    // the DFU target's name, e.g. "iPad", "MacBook Pro"
    /// What's attached (or was, before it went into DFU). Defaults to Mac.
    @Published var kind: DeviceKind = .mac
    @Published var kindKnown = false
    @Published var inDFU = false
    @Published var chipID: String?
    @Published var phase: Phase = .idle
    @Published var message = ""

    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard phase != .working else { return }
        // The user just allowed the helper in System Settings.
        if phase == .needsApproval, PrivilegedDaemon.isEnabled {
            phase = .idle
        }
        Task.detached {
            let devices = ConnectedDevice.parse(Helper.runRaw("list"))
            let dfu = USBProbe.dfuDevice()
            let iPadOnUSB = USBProbe.iPadAttached()
            await MainActor.run {
                let wasInDFU = self.inDFU
                let target = devices.first(where: \.isTarget)
                if self.devices != devices { self.devices = devices }
                self.port = target?.port
                self.targetName = target.flatMap { $0.name == "Apple device" ? nil : $0.name }
                if let k = DeviceKind.identify(product: target?.name, iPadOnUSB: iPadOnUSB && target != nil) {
                    self.kind = k
                    self.kindKnown = true
                } else if !dfu.found && self.port == nil {
                    // Nothing attached: back to the Mac default. (In DFU, keep what we last saw.)
                    self.kind = .mac
                    self.kindKnown = false
                }
                // `open "DFU Button.app" --args -PreviewDFUPanel YES` shows the DFU panel (for screenshots).
                self.inDFU = dfu.found || UserDefaults.standard.bool(forKey: "PreviewDFUPanel")
                self.chipID = dfu.chipID
                // Device left (or entered) DFU since the last action: drop the stale result.
                if wasInDFU != dfu.found, self.phase != .failure { self.phase = .idle }
            }
        }
    }

    func enterDFU() { runPrivileged("dfu", progress: "Sending DFU request…") }
    func exitDFU() { runPrivileged("reboot", progress: "Rebooting out of DFU…") }

    private func runPrivileged(_ command: String, progress: String) {
        guard PrivilegedDaemon.available else {
            // Ad-hoc dev build: AppleScript administrator prompt.
            phase = .working
            message = progress
            Task.detached {
                let r = Helper.runAsAdmin(command)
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

        let name = kindKnown ? kind.name : "device"
        let reason = command == "dfu"
            ? "restart the connected \(name) in DFU mode"
            : "restart the \(name) out of DFU mode"
        phase = .working
        message = progress
        Task {
            let auth = await UserPresence.confirm(reason)
            guard auth.ok else {
                self.phase = auth.message == "Cancelled." ? .idle : .failure
                self.message = auth.message
                return
            }
            let r = await Task.detached { PrivilegedDaemon.send(command) }.value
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
        VStack(spacing: 18) {
            statusArea

            if model.inDFU { dfuPanel } else { dfuButton }

            Text(detailText)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(model.phase == .failure ? .red : .secondary)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .top)
                .padding(.horizontal, 20)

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
        .padding(.top, 22)
        .padding(.bottom, 18)
    }

    // What's connected: one row per device on a USB-C port, unsupported ones flagged.
    @ViewBuilder private var statusArea: some View {
        if model.inDFU || model.devices.isEmpty {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                Text(statusLine)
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
        let several = model.devices.filter(\.supported).count > 1
        return HStack(spacing: 6) {
            Circle()
                .fill(d.supported ? Color.green : Color.orange)
                .frame(width: 9, height: 9)
            Text(d.name)
                .font(.callout.weight(.medium))
            Text("on \(d.port)")
                .font(.callout)
                .foregroundStyle(.secondary)
            if !d.supported {
                tag("Not supported", .orange)
            } else if d.isTarget && several {
                tag("DFU target", .accentColor)
            }
        }
        .help(d.supported ? (d.isTarget ? "The DFU button restarts this device in DFU mode."
                                        : "Supported. Disconnect the other device to use this one.")
                          : "Not supported: \(d.reason).")
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
    }

    // Normal state: the one big button.
    private var dfuButton: some View {
        Button(action: model.enterDFU) {
            ZStack {
                Circle()
                    .fill(buttonColor.gradient)
                    .shadow(color: buttonColor.opacity(0.45), radius: 14, y: 6)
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
        .disabled(model.phase == .working || model.port == nil)
        .keyboardShortcut(.defaultAction)
        .help("Reboot the connected \(kind.name) into DFU mode")
    }

    // A device is already in DFU mode: offer the ways out / onward.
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
                    Label("Exit DFU and Restart", systemImage: "arrow.uturn.backward.circle")
                        .frame(maxWidth: .infinity)
                }
                .help("Reboot the device normally")
            }
            .controlSize(.large)
            .disabled(model.phase == .working)
            .frame(width: 260)
        }
    }

    private var hasStudioDisplay: Bool {
        model.devices.contains { $0.name.localizedCaseInsensitiveContains("Studio Display") }
    }

    private var statusColor: Color {
        if model.inDFU { return .green }
        return model.port == nil ? Color.secondary.opacity(0.5) : .green
    }

    private var statusLine: String {
        let name = model.kindKnown ? kind.name : "Device"
        if model.inDFU {
            return "\(name) in DFU mode" + (model.chipID.map { " (chip \($0))" } ?? "")
        }
        guard let port = model.port else { return "No device connected" }
        return "\(model.kindKnown ? kind.name : "Apple device") connected on \(port)"
    }

    private var buttonColor: Color {
        switch model.phase {
        case .success: .green
        case .failure: .red
        default: model.port == nil ? .gray : .accentColor
        }
    }

    private var detailText: String {
        if model.phase != .idle { return model.message }
        if model.inDFU { return "Restore or revive it in Apple Configurator, or exit DFU to restart it normally." }
        if model.port != nil {
            let name = model.targetName ?? (model.kindKnown ? kind.name : "device")
            return "Press the button to restart the \(name) in DFU mode."
        }
        if let u = model.devices.first(where: { !$0.supported }) {
            let why = u.reason.contains("accessor")
                ? "The \(u.name) is an accessory, and accessories can't be put into DFU mode."
                : "The \(u.name) isn't an Apple Silicon Mac or iPad, so it can't be put into DFU mode."
            let display = hasStudioDisplay ? " To fix a Studio Display's own firmware, see Apple's instructions below." : ""
            return why + " Connect a Mac by its DFU port, or a USB‑C iPad." + display
        }
        return kind.instructions
    }
}
