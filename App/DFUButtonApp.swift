// SPDX-License-Identifier: MIT
import AppKit
import CryptoKit
import IOKit
import LocalAuthentication
import Security
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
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
                Button("Check for Updates…") { UpdateChecker.shared.check(manual: true) }
                if PrivilegedDaemon.available {
                    Button("Remove Privileged Helper…") { PrivilegedDaemon.uninstallWithConfirmation() }
                }
            }
            CommandGroup(replacing: .help) {
                Button("DFU Button Help") { NSWorkspace.shared.open(wikiURL) }
                Divider()
                Button("Show Restore Log") { RestoreLog.showLatest() }
                Button("Open Logs Folder") { RestoreLog.openFolder() }
                Button("Show Downloaded Software") { Firmware.openFolder() }
                Divider()
                Button("Setup Checklist…") { NotificationCenter.default.post(name: .showSetup, object: nil) }
            }
        }

        Settings {
            SettingsView()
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
    static var status: SMAppService.Status { service.status }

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
    var inRecovery = false  // in recovery mode right now
    let chip: String        // its chip ID while in DFU or recovery, e.g. "8103"
    let ecid: String        // its ECID (hex) while in DFU or recovery, for Apple Configurator
    var serial = ""         // its serial number, when recovery mode reports it
    var id: String { port.isEmpty ? "dfu:\(chip)" : port }
    /// In DFU or recovery mode: it can be restored or restarted, but not sent into DFU from the button.
    var inRestoreMode: Bool { inDFU || inRecovery }
    var linked: Bool { !port.isEmpty }
    /// "USB-C 2" from "Port-USB-C@2".
    var portLabel: String {
        port.replacingOccurrences(of: "Port-", with: "").replacingOccurrences(of: "@", with: " ")
    }

    /// Parses `DEV: <port>|<name>|supported|unsupported|<reason>|target|dfu|recovery|<chip>|<ecid>[|<serial>]`
    /// and `DFU: <chip>|<ecid>` (a DFU device that couldn't be linked to a port).
    static func parse(_ output: String) -> [ConnectedDevice] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            if line.hasPrefix("DFU: ") {
                let f = line.dropFirst(5).split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                    .map(String.init)
                return ConnectedDevice(port: "", name: "A device", supported: true, reason: "", isTarget: false,
                                       inDFU: true, chip: f[0], ecid: f.count > 1 ? f[1] : "")
            }
            guard line.hasPrefix("DEV: ") else { return nil }
            let f = line.dropFirst(5).split(separator: "|", maxSplits: 8, omittingEmptySubsequences: false)
                .map(String.init)
            guard f.count == 8 || f.count == 9 else { return nil }
            return ConnectedDevice(port: f[0], name: f[1], supported: f[2] == "supported", reason: f[3],
                                   isTarget: f[4] == "target", inDFU: f[5] == "dfu", inRecovery: f[5] == "recovery",
                                   chip: f[6], ecid: f[7], serial: f.count == 9 ? f[8] : "")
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

    /// Erase and Restore: the confirmation being shown, and the restore in progress.
    struct RestoreRequest: Identifiable {
        let id = UUID()
        let name: String     // "iPad"
        let port: String     // "USB-C 1"
        let chip: String
        let ecid: String     // as Apple Configurator lists it, e.g. "0x1A2B3C4D5E6F"
        let model: String    // e.g. "iPad8,11"
        var ipsw: URL? = nil // a local IPSW file to install instead of downloading the latest
        var releases: [Firmware.Release] = [] // releases Apple signs for the model, newest first
        var latest: Firmware.Release? { releases.first }
        var download: Firmware.Release? = nil // chosen: DFU Button downloads this release first
        var system: String {
            model.hasPrefix("iPad") ? "iPadOS" : model.hasPrefix("Mac") ? "macOS"
                : model.hasPrefix("iPhone") ? "iOS" : "system software"
        }
    }
    struct RestoreJob {
        let name: String
        var status: String
        var fraction: Double? = nil   // 0…1 when Apple Configurator reports progress
        var fractionAt: Date? = nil   // when that figure last changed
        let started = Date()

        /// Apple Configurator reports progress early on, then goes quiet for most of the
        /// install (it stops at 50% and ends with -1). After 15 s without a new figure,
        /// show elapsed time instead of a percentage that isn't moving.
        func showsPercentage(at now: Date) -> Bool {
            guard fraction != nil, let at = fractionAt else { return false }
            return now.timeIntervalSince(at) < 15
        }
        var done = false
        var ok = false
        var log: URL? = nil
        var downloading = false   // DFU Button is still downloading: nothing is erased yet
    }
    @Published var restoreRequest: RestoreRequest?
    @Published private(set) var restoreJob: RestoreJob?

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
    /// `-PreviewRecoveryPanel YES` shows the recovery panel (for screenshots).
    var previewRecovery: Bool { UserDefaults.standard.bool(forKey: "PreviewRecoveryPanel") }
    var selectedInRecovery: Bool { selected.map { $0.inRecovery || previewRecovery } ?? false }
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
        guard let s = selected, s.inRestoreMode || previewDFU || previewRecovery else { return false }
        if s.linked { return true }
        return devices.filter { $0.linked && $0.supported }.count <= 1 && devices.filter { !$0.linked }.count == 1
    }

    /// Erase and Restore is offered for a device in DFU or recovery whose ECID is known,
    /// when Apple Configurator is installed.
    var canOfferRestore: Bool {
        guard let s = selected, s.inRestoreMode, !s.ecid.isEmpty else { return false }
        return Configurator.cfgutilURL != nil
    }

    /// Checks that Apple Configurator sees exactly this device, then asks for confirmation.
    func prepareRestore() {
        guard let s = selected, s.inRestoreMode, !s.ecid.isEmpty, restoreJob == nil else { return }
        let name = shortName(s), port = s.linked ? s.portLabel : "an unknown port"
        phase = .working
        message = "Checking with Apple Configurator…"
        Task.detached {
            let devices = Configurator.devices()
            await MainActor.run {
                self.phase = .idle
                guard let devices else {
                    self.phase = .failure
                    self.message = "Apple Configurator couldn't list devices. Quit Apple Configurator if it's open, then try again."
                    return
                }
                guard let d = devices.first(where: { Configurator.sameECID($0.ecid, s.ecid) }) else {
                    self.phase = .failure
                    self.message = "Apple Configurator doesn't see the \(name). Quit Apple Configurator if it's open, then try again."
                    return
                }
                // Look up the newest signed release, so DFU Button can offer to download it.
                self.phase = .working
                self.message = "Looking up the latest software…"
                Task {
                    let releases = await Firmware.signed(model: d.model)
                    self.phase = .idle
                    self.restoreRequest = RestoreRequest(name: name, port: port, chip: s.chip, ecid: d.ecid,
                                                         model: d.model, releases: releases)
                }
            }
        }
    }

    private var downloadControl: Firmware.Control?

    /// Stops a download in progress; the partial file is kept, and the next download resumes it.
    func stopDownload() { downloadControl?.stop() }

    /// Runs after the confirmation: Touch ID, then Apple Configurator's restore.
    /// Runs after the confirmation sheet, where Touch ID and the countdown already happened.
    func startRestore(_ r: RestoreRequest) {
        restoreRequest = nil
        Task {
            Notifier.requestPermission()   // asked once, the first time you restore
            // Keep the Mac awake: a download and restore can take an hour.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated], reason: "Erasing and restoring a device")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            var r = r
            let software = r.ipsw.map { "IPSW file \($0.path)" }
                ?? r.download.map { "\(r.system) \($0.version) (\($0.build)), downloaded by DFU Button from \($0.url.absoluteString)" }
                ?? "latest \(r.system), downloaded by Apple Configurator"
            let log = RestoreLog(header: """
                DFU Button restore log
                Started:  \(Date().formatted(date: .abbreviated, time: .standard))
                Device:   \(r.model.isEmpty ? r.name : r.model) on \(r.port)\(r.chip.isEmpty ? "" : ", chip \(r.chip)")
                ECID:     \(r.ecid)
                Software: \(software)
                """)
            self.restoreJob = RestoreJob(name: r.name, status: "Starting Apple Configurator…", log: log.url)

            // DFU Button downloads the software first, if that was chosen. Nothing is erased
            // until it's downloaded and its checksum matches.
            if let release = r.download {
                let control = Firmware.Control()
                self.downloadControl = control
                self.restoreJob?.downloading = true
                self.restoreJob?.status = "Connecting to Apple…"
                let fetched = await Task.detached {
                    Firmware.download(release, control: control, log: log) { message, fraction in
                        Task { @MainActor in
                            self.restoreJob?.status = message
                            if let fraction, fraction != self.restoreJob?.fraction {
                                self.restoreJob?.fraction = fraction
                                self.restoreJob?.fractionAt = Date()
                            }
                        }
                    }
                }.value
                self.downloadControl = nil
                switch fetched {
                case .success(let file):
                    r.ipsw = file
                    self.restoreJob?.downloading = false
                    self.restoreJob?.fraction = nil
                    self.restoreJob?.fractionAt = nil
                    self.restoreJob?.status = "Starting Apple Configurator…"
                    log.note("Restoring from \(file.path)")
                case .failure(let failure):
                    let message: String
                    switch failure {
                    case .stopped: message = "Download stopped. Nothing was erased. Next time, the download picks up where it stopped."
                    case .failed(let why): message = why
                    }
                    log.note(message)
                    log.close()
                    self.restoreJob?.downloading = false
                    self.restoreJob?.done = true
                    self.restoreJob?.ok = false
                    self.restoreJob?.status = message
                    if case .failed = failure {
                        Notifier.post(title: "The \(r.name)'s download didn't finish", body: message)
                    }
                    return
                }
            }
            let ipsw = r.ipsw
            let result = await Task.detached {
                Configurator.restore(ecid: r.ecid, ipsw: ipsw, log: log) { message, fraction in
                    Task { @MainActor in
                        if let message { self.restoreJob?.status = message }
                        if let fraction, fraction != self.restoreJob?.fraction {
                            self.restoreJob?.fraction = fraction
                            self.restoreJob?.fractionAt = Date()
                        }
                    }
                }
            }.value
            self.restoreJob?.done = true
            self.restoreJob?.ok = result.ok
            self.restoreJob?.status = result.message
            Notifier.post(title: result.ok ? "The \(r.name) is restored" : "The \(r.name)'s restore didn't finish",
                          body: result.message)
        }
    }

    func dismissRestore() {
        restoreJob = nil
        phase = .idle
        refresh()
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
            ?? found.first(where: { $0.inRestoreMode && $0.linked })?.id
            ?? found.first(where: { !$0.linked })?.id
            ?? found.first(where: \.isTarget)?.id
            ?? selectable.first?.id
        if selectedID != id { selectedID = id }

        // The selected device changed, or entered or left DFU: drop the stale result.
        let after = selected
        if before?.id != after?.id || before?.inDFU != after?.inDFU || before?.inRecovery != after?.inRecovery,
           phase == .success {
            phase = .idle
        }
    }

    func enterDFU() {
        guard let s = selected, s.linked, !s.inDFU else { return }   // from normal or recovery mode
        runPrivileged("dfu", port: s.port, name: shortName(s), progress: "Sending DFU request…")
    }

    /// Restarts a device in DFU or recovery mode (the USB-PD reboot message).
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

        let leaving = selected?.inRecovery == true ? "recovery" : "DFU"
        let reason = command == "dfu" ? "restart the \(name) in DFU mode" : "restart the \(name) out of \(leaving) mode"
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

    /// Apple Configurator's command-line tool, used from inside the app, so its
    /// Automation Tools don't need to be installed.
    static var cfgutilURL: URL? {
        guard let app = appURL else { return nil }
        let tool = app.appendingPathComponent("Contents/MacOS/cfgutil")
        return FileManager.default.isExecutableFile(atPath: tool.path) ? tool : nil
    }

    struct Device {
        let ecid: String    // "0x1A2B3C4D5E6F"
        let model: String   // "iPad8,11"
    }

    /// The devices Apple Configurator sees right now, or nil if it couldn't tell. Blocking.
    static func devices() -> [Device]? {
        guard let tool = cfgutilURL else { return nil }
        let p = Process()
        p.executableURL = tool
        p.arguments = ["--timeout", "10", "--format", "JSON", "list"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let output = json["Output"] as? [String: Any] ?? [:]
        return output.values.compactMap { entry in
            guard let d = entry as? [String: Any], let ecid = d["ECID"] as? String else { return nil }
            return Device(ecid: ecid, model: d["deviceType"] as? String ?? "")
        }
    }

    /// Compares ECIDs written as "0x1A2B…" or "1A2B…", ignoring case and leading zeros.
    static func sameECID(_ a: String, _ b: String) -> Bool {
        func value(_ s: String) -> UInt64? {
            let hex = s.lowercased().hasPrefix("0x") ? String(s.dropFirst(2)) : s
            return UInt64(hex, radix: 16)
        }
        guard let x = value(a), let y = value(b) else { return false }
        return x == y
    }

    /// Runs `cfgutil --ecid <ecid> --format JSON --progress restore [--ipsw <file>]`, which
    /// erases the device and installs the latest software (or the given IPSW). Everything it
    /// prints goes to `log`; status updates go to `onUpdate`. Blocking.
    static func restore(ecid: String, ipsw: URL?, log: RestoreLog,
                        onUpdate: @escaping @Sendable (String?, Double?) -> Void) -> (ok: Bool, message: String) {
        guard let tool = cfgutilURL else { return (false, "Apple Configurator isn't installed.") }
        var arguments = ["--ecid", ecid, "--format", "JSON", "--progress", "restore"]
        if let ipsw { arguments += ["--ipsw", ipsw.path] }
        log.note("Command: cfgutil " + arguments.joined(separator: " "))

        // cfgutil holds back its JSON output when it goes to a pipe and sends it in large
        // blocks, so progress would only arrive at the end. /usr/bin/script runs it on a
        // pseudo-terminal instead, which makes it send each line as it happens. script
        // passes cfgutil's exit status through.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", tool.path] + arguments
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let reader = ProgressReader()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = ProgressReader.clean(handle.availableData)
            log.write(data)
            for u in reader.feed(data) { onUpdate(u.message, u.fraction) }
        }
        do { try p.run() } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            log.note("Couldn't start: \(error.localizedDescription)")
            log.close()
            return (false, "Couldn't start Apple Configurator: \(error.localizedDescription)")
        }
        p.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        let rest = ProgressReader.clean(pipe.fileHandleForReading.readDataToEndOfFile())
        log.write(rest)
        for u in reader.feed(rest) + reader.finish() { onUpdate(u.message, u.fraction) }
        log.note("cfgutil exited with status \(p.terminationStatus)")
        log.close()

        if p.terminationStatus == 0 && reader.lastError == nil {
            return (true, "Restore finished. The device starts up like a new one.")
        }
        let why = reader.lastError ?? reader.lastMessage ?? "Apple Configurator stopped with error \(p.terminationStatus)."
        return (false, "Restore failed: \(why)")
    }
}

/// Reads cfgutil's streamed output. With `--format JSON` it prints JSON objects, one per
/// event (keys such as Type, Message, Progress and Step); anything else (e.g. "cfgutil:
/// error: …" lines) is plain text. Thread-safe: it's fed from a pipe's handler.
final class ProgressReader: @unchecked Sendable {
    struct Update { var message: String?; var fraction: Double? }

    private var buffer = ""
    private let lock = NSLock()
    private(set) var lastMessage: String?
    private(set) var lastError: String?

    /// Removes what the pseudo-terminal adds: script's "^D" plus two backspaces when its
    /// input closes, and carriage returns.
    static func clean(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        let marker: [UInt8] = [0x5E, 0x44, 0x08, 0x08]   // "^D" BS BS
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if i + 4 <= bytes.count, Array(bytes[i..<i + 4]) == marker { i += 4; continue }
            if bytes[i] != 0x0D && bytes[i] != 0x08 { out.append(bytes[i]) }
            i += 1
        }
        bytes = out
        return Data(bytes)
    }

    func feed(_ data: Data) -> [Update] {
        lock.lock()
        defer { lock.unlock() }
        buffer += String(decoding: data, as: UTF8.self)
        var updates: [Update] = []
        while !buffer.isEmpty {
            guard let open = buffer.firstIndex(of: "{") else {
                // No JSON pending: hand over complete plain lines, keep a partial one.
                guard let nl = buffer.lastIndex(where: { $0.isNewline }) else { break }
                updates += plainLines(String(buffer[..<nl]))
                buffer = String(buffer[buffer.index(after: nl)...])
                break
            }
            updates += plainLines(String(buffer[..<open]))
            guard let close = matchingBrace(from: open) else {
                buffer = String(buffer[open...])   // incomplete object: wait for more
                break
            }
            let object = String(buffer[open...close])
            buffer = String(buffer[buffer.index(after: close)...])
            if let u = update(fromJSON: object) { updates.append(u) }
        }
        return updates
    }

    func finish() -> [Update] {
        lock.lock()
        defer { lock.unlock() }
        let rest = buffer
        buffer = ""
        return plainLines(rest)
    }

    private func plainLines(_ text: String) -> [Update] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line != "^D" else { return nil }
            var isError = false
            for prefix in ["cfgutil: error: ", "cfgutil: ", "restore: "] where line.hasPrefix(prefix) {
                if prefix == "cfgutil: error: " { isError = true }
                line = String(line.dropFirst(prefix.count))
            }
            line = line.prefix(1).uppercased() + line.dropFirst()   // "target OS is …" → "Target OS is …"
            if isError { lastError = line }
            lastMessage = line
            return Update(message: line, fraction: nil)
        }
    }

    /// The index of the "}" that closes the "{" at `open`, skipping braces inside strings.
    private func matchingBrace(from open: String.Index) -> String.Index? {
        var depth = 0, inString = false, escaped = false
        var i = open
        while i < buffer.endIndex {
            let c = buffer[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" {
                inString = true
            } else if c == "{" {
                depth += 1
            } else if c == "}" {
                depth -= 1
                if depth == 0 { return i }
            }
            i = buffer.index(after: i)
        }
        return nil
    }

    private func update(fromJSON text: String) -> Update? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return nil }
        let type = (find("Type", in: object) as? String) ?? ""
        let message = (find("Message", in: object) as? String) ?? (find("Step", in: object) as? String)
        var fraction: Double?
        if let n = find("Progress", in: object) as? NSNumber {
            let v = n.doubleValue
            if v >= 0 { fraction = min(v > 1 ? v / 100 : v, 1) }   // -1 means "no figure"
        }
        if let message {
            lastMessage = message
            if type.localizedCaseInsensitiveContains("error") { lastError = message }
        }
        return message == nil && fraction == nil ? nil : Update(message: message, fraction: fraction)
    }

    /// The first value for `key` anywhere in a JSON object.
    private func find(_ key: String, in object: Any) -> Any? {
        if let d = object as? [String: Any] {
            if let v = d[key] { return v }
            for v in d.values { if let found = find(key, in: v) { return found } }
        } else if let a = object as? [Any] {
            for v in a { if let found = find(key, in: v) { return found } }
        }
        return nil
    }
}

/// macOS notifications for long-running work (a restore takes 7 to 15 minutes).
enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// Restore logs: everything Apple Configurator prints during a restore, one file per
/// restore, in ~/Library/Logs/DFU Button. Help → Show Restore Log opens the latest.
// MARK: - Firmware download

/// Finds the signed IPSW for a device model and downloads it from Apple: resuming after
/// a drop, reconnecting when a connection is slow, and checking the SHA-256 checksum.
/// Files are kept in ~/Downloads/DFU Button, so the next restore of that model can reuse them.
///
/// The list of signed releases comes from ipsw.me. Only files on Apple's own servers are
/// downloaded, and a restore only accepts software Apple has signed for the device, so
/// the checksum is a check for damage in transit, not the root of trust.
enum Firmware {
    struct Release: Sendable, Hashable {
        let model: String       // "iPad8,11"
        let version: String     // "27.2.1"
        let build: String       // "24B156"
        let url: URL            // https://updates.cdn-apple.com/…/…_Restore.ipsw
        let size: Int64
        let sha256: String      // lowercase hex
        var fileName: String { url.lastPathComponent }
        var file: URL { file(in: Firmware.folder) }
        func file(in dir: URL) -> URL { dir.appendingPathComponent(fileName) }
        func partial(in dir: URL) -> URL { dir.appendingPathComponent(fileName + ".download") }
        /// Already downloaded and checked (its checksum is checked again before each restore).
        var isDownloaded: Bool { Firmware.fileSize(file) == size }
        var major: String { String(version.split(separator: ".").first ?? "") }
    }

    /// UserDefaults key for the folder chosen in Settings → General; unset means the default.
    static let folderKey = "DownloadFolder"

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/DFU Button", isDirectory: true)
    }

    /// Where downloaded software is kept: the folder chosen in Settings, or Downloads › DFU Button.
    static var folder: URL {
        if let path = UserDefaults.standard.string(forKey: folderKey), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return defaultFolder
    }

    static var usesDefaultFolder: Bool { folder.standardizedFileURL.path == defaultFolder.standardizedFileURL.path }

    /// The folder as people see it: "Downloads › DFU Button", or a path like "/Volumes/Lab/IPSW".
    static func displayName(_ dir: URL) -> String {
        if dir.standardizedFileURL.path == defaultFolder.standardizedFileURL.path { return "Downloads › DFU Button" }
        return (dir.path as NSString).abbreviatingWithTildeInPath
    }

    static var folderName: String { displayName(folder) }

    /// Every release Apple is signing for `model`, newest first; empty if they couldn't be
    /// looked up (offline, unknown model, …). Usually just the latest for iPads, and many
    /// for Macs, which Apple lets you restore to older macOS versions.
    static func signed(model: String) async -> [Release] {
        guard !model.isEmpty,
              let name = model.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ","))),
              let api = URL(string: "https://api.ipsw.me/v4/device/\(name)?type=ipsw") else { return [] }
        var request = URLRequest(url: api, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let firmwares = json["firmwares"] as? [[String: Any]] else { return [] }
        let releases: [Release] = firmwares.compactMap { f in
            guard f["signed"] as? Bool == true,
                  let link = f["url"] as? String, let url = URL(string: link), isApple(url),
                  url.pathExtension.lowercased() == "ipsw",
                  let size = (f["filesize"] as? NSNumber)?.int64Value, size > 0, size < 64 << 30,
                  let sha = (f["sha256sum"] as? String)?.lowercased(), sha.count == 64,
                  sha.allSatisfy(\.isHexDigit) else { return nil }
            return Release(model: model, version: f["version"] as? String ?? "", build: f["buildid"] as? String ?? "",
                           url: url, size: size, sha256: sha)
        }
        // Newest first, by version number, then build ("15.2 (24C2101)" after "15.2 (24C101)").
        return releases.sorted {
            let v = $0.version.compare($1.version, options: .numeric)
            return v == .orderedSame ? $0.build.compare($1.build, options: .numeric) == .orderedDescending
                                     : v == .orderedDescending
        }
    }

    /// Only download from Apple (apple.com, or its download servers on cdn-apple.com), over HTTPS.
    static func isApple(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return ["apple.com", "cdn-apple.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// Lets the window stop a download (it resumes from where it stopped next time).
    final class Control: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var process: Process?

        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

        func stop() {
            lock.lock()
            stopped = true
            let p = process
            lock.unlock()
            if let p, p.isRunning { p.terminate() }
        }

        /// Runs `p`, unless stop() came first. False if stopped.
        func run(_ p: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped, (try? p.run()) != nil else { return false }
            process = p
            return true
        }
    }

    enum Failure: Error { case stopped, failed(String) }

    /// Downloads `r` to its file in `folder` and checks its checksum. Blocking.
    /// `onUpdate` gets a status line and the fraction done.
    static func download(_ r: Release, control: Control, log: RestoreLog,
                         onUpdate: @escaping @Sendable (String, Double?) -> Void) -> Result<URL, Failure> {
        let fm = FileManager.default
        let gb = ByteCountFormatter()
        gb.countStyle = .file
        let label = "\(r.model.hasPrefix("Mac") ? "macOS" : r.model.hasPrefix("iPad") ? "iPadOS" : "the software") \(r.version)"

        // The folder is fixed for this download, so changing the setting while it runs
        // can't split it between two places.
        let dir = folder, isDefault = usesDefaultFolder, name = displayName(dir)
        let file = r.file(in: dir), partial = r.partial(in: dir)
        let access = isDefault
            ? "If you didn't allow access to Downloads, allow it in System Settings → Privacy & Security → Files and Folders."
            : "Check that DFU Button may use it (System Settings → Privacy & Security → Files and Folders), or choose another folder in Settings → General."
        log.note("Download folder: \(dir.path)")

        if isDefault {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                return .failure(.failed("DFU Button couldn't create the Downloads › DFU Button folder. \(access)"))
            }
        } else {
            // A chosen folder isn't created: if it's missing, its disk may not be connected,
            // and creating it would put the download somewhere else.
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(.failed("The download folder, \(name), isn't available. If it's on a disk that isn't connected, connect it, or choose another folder in Settings → General. Nothing was erased."))
            }
        }

        if fileSize(file) == r.size {
            log.note("Using \(file.path), downloaded before.")
        } else {
            // A partial file bigger than the release is damaged: start over.
            if let have = fileSize(partial), have > r.size { try? fm.removeItem(at: partial) }
            if !fm.fileExists(atPath: partial.path), !fm.createFile(atPath: partial.path, contents: nil) {
                return .failure(.failed("DFU Button couldn't save to \(name). \(access)"))
            }
            let have = fileSize(partial) ?? 0
            let needed = r.size - have + (2 << 30)   // plus room to spare
            if let free = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage, free < needed {
                return .failure(.failed("There isn't enough free space to download \(label): it needs \(gb.string(fromByteCount: needed)), and \(gb.string(fromByteCount: free)) is free."))
            }
            log.note("Downloading \(r.url.absoluteString) (\(r.size) bytes) to \(partial.path)" +
                     (have > 0 ? ", resuming at \(have) bytes" : ""))

            var attempt = 0, stalls = 0
            while (fileSize(partial) ?? 0) < r.size {
                if control.isStopped { return .failure(.stopped) }
                attempt += 1
                let before = fileSize(partial) ?? 0
                // Resume where the file ends. A connection slower than 2 MB/s for 20 seconds
                // is dropped and a new one made: one slow connection to Apple's servers can
                // be 500 times slower than the next.
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                p.arguments = ["--fail", "--location", "--silent", "--show-error",
                               "--proto", "=https", "--proto-redir", "=https",
                               "--connect-timeout", "20", "--speed-limit", "2000000", "--speed-time", "20",
                               "--continue-at", "-", "--output", partial.path, r.url.absoluteString]
                let err = Pipe()
                p.standardOutput = FileHandle.nullDevice
                p.standardError = err
                p.standardInput = FileHandle.nullDevice
                guard control.run(p) else {
                    return control.isStopped ? .failure(.stopped) : .failure(.failed("DFU Button couldn't start the download."))
                }
                var last = (bytes: before, at: Date()), speed = 0.0
                while p.isRunning {
                    Thread.sleep(forTimeInterval: 1)
                    let now = fileSize(partial) ?? 0, t = Date()
                    let dt = t.timeIntervalSince(last.at)
                    if dt > 0 { speed = speed == 0 ? Double(now - last.bytes) / dt : speed * 0.7 + Double(now - last.bytes) / dt * 0.3 }
                    last = (now, t)
                    let rate = speed > 0 ? " · \(gb.string(fromByteCount: Int64(speed)))/s" : ""
                    onUpdate("Downloading \(label): \(gb.string(fromByteCount: now)) of \(gb.string(fromByteCount: r.size))\(rate)",
                             Double(now) / Double(r.size))
                }
                let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let after = fileSize(partial) ?? 0
                log.note("Attempt \(attempt): curl exited \(p.terminationStatus) at \(after) bytes" +
                         (message.isEmpty ? "" : ": \(message)"))
                if control.isStopped { return .failure(.stopped) }
                if after > r.size { try? fm.removeItem(at: partial); fm.createFile(atPath: partial.path, contents: nil) }
                if p.terminationStatus == 23 {
                    return .failure(.failed("DFU Button couldn't write the download to \(name). Check that there's space. \(access)"))
                }
                stalls = after > before ? 0 : stalls + 1
                if stalls >= 6 {
                    return .failure(.failed("The download from Apple isn't making progress. Check the network connection, then try again: it resumes where it stopped." +
                                            (message.isEmpty ? "" : " (\(message))")))
                }
                if after < r.size {
                    onUpdate("Reconnecting to Apple…", Double(after) / Double(r.size))
                    Thread.sleep(forTimeInterval: Double(min(2 * max(stalls, 1), 10)))
                }
            }
        }

        // Check the checksum: the downloaded file, or the one from before.
        let candidate = fileSize(file) == r.size ? file : partial
        onUpdate("Checking the download…", 0)
        guard let digest = sha256(of: candidate, total: r.size, control: control, onProgress: { f in
            onUpdate("Checking the download…", f)
        }) else {
            return control.isStopped ? .failure(.stopped) : .failure(.failed("DFU Button couldn't read the download to check it."))
        }
        log.note("SHA-256 \(digest), expected \(r.sha256)")
        guard digest == r.sha256 else {
            try? fm.removeItem(at: candidate)
            return .failure(.failed("The download was damaged: its checksum doesn't match Apple's. It has been deleted; try again to download it afresh. Nothing was erased."))
        }
        if candidate == partial {
            try? fm.removeItem(at: file)
            do { try fm.moveItem(at: partial, to: file) } catch {
                return .failure(.failed("DFU Button couldn't rename the finished download: \(error.localizedDescription)"))
            }
        }
        log.note("Checked: \(file.path)")
        return .success(file)
    }

    /// SHA-256 as lowercase hex, or nil if the file can't be read or `control` stopped it.
    static func sha256(of url: URL, total: Int64, control: Control,
                       onProgress: @escaping @Sendable (Double) -> Void) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        var done: Int64 = 0, lastReport = Date.distantPast
        while true {
            if control.isStopped { return nil }
            // read(upToCount:) returns nil or empty data at the end of the file, and throws on errors.
            let chunk: Data
            do {
                chunk = try autoreleasepool { try h.read(upToCount: 8 << 20) } ?? Data()
            } catch { return nil }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            done += Int64(chunk.count)
            if Date().timeIntervalSince(lastReport) > 0.5 {
                lastReport = Date()
                onProgress(total > 0 ? min(1, Double(done) / Double(total)) : 0)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @MainActor static func openFolder() {
        let dir = folder
        if usesDefaultFolder { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        if FileManager.default.fileExists(atPath: dir.path) {
            NSWorkspace.shared.open(dir)
        } else {
            let alert = NSAlert()
            alert.messageText = "The download folder isn't available"
            alert.informativeText = "\(displayName(dir)) doesn't exist. If it's on a disk that isn't connected, connect it, or choose another folder in Settings → General."
            alert.runModal()
        }
    }
}

final class RestoreLog: @unchecked Sendable {
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DFU Button", isDirectory: true)
    }

    let url: URL
    private let handle: FileHandle?
    private let lock = NSLock()

    init(header: String) {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        url = Self.folder.appendingPathComponent("Restore \(stamp.string(from: Date())).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        write(Data((header + "\n\n").utf8))
    }

    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        try? handle?.write(contentsOf: data)
    }

    func note(_ text: String) {
        write(Data("\n[\(Date().formatted(date: .omitted, time: .standard))] \(text)\n".utf8))
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
    }

    static var latest: URL? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "log" }.max {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
    }

    @MainActor static func showLatest() {
        if let url = latest {
            NSWorkspace.shared.open(url)   // opens in Console
        } else {
            let alert = NSAlert()
            alert.messageText = "No restore logs yet"
            alert.informativeText = "A log is written each time you use Erase and Restore."
            alert.runModal()
        }
    }

    @MainActor static func openFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

extension Configurator {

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
private let wikiURL = URL(string: "https://github.com/cmoranhbs/DFU-Button/wiki")!
private let mistURL = URL(string: "https://github.com/ninxsoft/Mist")!
private let ipswMeURL = URL(string: "https://ipsw.me")!
/// Apple's own short link for Studio Display firmware recovery (the one the display shows
/// in recovery mode); it opens "If an error occurred while updating your Apple Studio Display".
private let studioDisplayArticle = URL(string: "https://support.apple.com/display/restore")!

struct ContentView: View {
    @StateObject private var model = Model()
    @StateObject private var setup = Setup()
    @ObservedObject private var updates = UpdateChecker.shared
    private var kind: DeviceKind { model.kind }

    var body: some View {
        VStack(spacing: 16) {
            if let update = updates.available, !updates.dismissed {
                updateBanner(update)
            }

            deviceList

            if let job = model.restoreJob {
                restorePanel(job)
            } else if model.selectedInDFU {
                dfuPanel
            } else if model.selectedInRecovery {
                recoveryPanel
            } else {
                dfuButton
            }

            if model.restoreJob == nil {
                Text(detailText)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(model.phase == .failure ? .red : .secondary)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .top)
                .padding(.horizontal, 4)
            }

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
        .background(
            // A second sheet needs its own anchor view.
            Color.clear.sheet(isPresented: $setup.showing) { SetupView(setup: setup) }
        )
        .onAppear {
            setup.showIfNeeded()
            UpdateChecker.shared.checkIfDue()
        }
        .onReceive(NotificationCenter.default.publisher(for: .showSetup)) { _ in setup.show() }
        .sheet(item: $model.restoreRequest) { request in
            RestoreConfirmation(request: request,
                                cancel: { model.restoreRequest = nil },
                                confirm: { model.startRestore($0) })
        }
    }

    // MARK: Update banner

    private func updateBanner(_ u: UpdateChecker.Release) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
            Text("DFU Button \(u.version) is available.")
                .font(.callout)
            Spacer(minLength: 4)
            Button("View Release") { NSWorkspace.shared.open(u.page) }
                .controlSize(.small)
            Button { updates.dismissed = true } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Hide until the next launch")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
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
            } else if d.inRecovery || (isSelected && model.previewRecovery) {
                tag("Recovery mode", .orange)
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
        if d.inRecovery { return "lifepreserver" }
        if !choosable { return "circle.fill" }
        return isSelected ? "largecircle.fill.circle" : "circle"
    }

    private func rowIconColor(_ d: ConnectedDevice, isSelected: Bool, choosable: Bool) -> Color {
        if !d.supported || (d.inDFU && !d.linked) || d.inRecovery { return .orange }
        if d.inDFU || !choosable { return .green }
        return isSelected ? .accentColor : .secondary
    }

    private func rowHelp(_ d: ConnectedDevice, choosable: Bool) -> String {
        if !d.supported { return "Not supported: \(d.reason)." }
        if d.inDFU && !d.linked { return "A device is in DFU mode, but DFU Button can't tell which port it's on." }
        if d.inDFU { return "In DFU mode" + (d.chip.isEmpty ? "." : " (chip \(d.chip)).") }
        if d.inRecovery {
            return "In recovery mode" + (d.serial.isEmpty ? "." : " (serial number \(d.serial)).")
        }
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

                if model.canOfferRestore {
                    Button(role: .destructive, action: model.prepareRestore) {
                        Label("Erase and Restore…", systemImage: "exclamationmark.arrow.circlepath")
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                    }
                    .help("Erase everything on it and install the latest software, using Apple Configurator")
                }
            }
            .controlSize(.large)
            .disabled(model.phase == .working)
            .frame(width: 260)

            if Jamf.isConfigured, let d = model.selected, !d.ecid.isEmpty || !d.serial.isEmpty {
                JamfCard(device: d)
            }
        }
    }

    // The selected device is in recovery mode: restart it, take it on to DFU, or restore it.
    private var recoveryPanel: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.orange.gradient)
                    .shadow(color: .orange.opacity(0.4), radius: 14, y: 6)
                if model.phase == .working {
                    ProgressView().controlSize(.large).tint(.white)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "lifepreserver")
                            .font(.system(size: 32, weight: .bold))
                        Text("RECOVERY")
                            .font(.system(size: 19, weight: .heavy, design: .rounded))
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

                HStack(spacing: 8) {
                    Button(action: model.exitDFU) {
                        Label("Restart", systemImage: "arrow.clockwise.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!model.canExitDFU)
                    .help(model.canExitDFU ? "Restart it. If its software is damaged, it may come back in recovery mode."
                                           : "Unplug the other devices first")

                    Button(action: model.enterDFU) {
                        Label("DFU Mode", systemImage: "power.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!(model.selected?.linked ?? false))
                    .help("Restart it in DFU mode")
                }

                if model.canOfferRestore {
                    Button(role: .destructive, action: model.prepareRestore) {
                        Label("Erase and Restore…", systemImage: "exclamationmark.arrow.circlepath")
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                    }
                    .help("Erase everything on it and install the latest software, using Apple Configurator")
                }
            }
            .controlSize(.large)
            .disabled(model.phase == .working)
            .frame(width: 260)

            if Jamf.isConfigured, let d = model.selected, !d.ecid.isEmpty || !d.serial.isEmpty {
                JamfCard(device: d)
            }
        }
    }

    // A restore is running (or just finished).
    private func restorePanel(_ job: Model.RestoreJob) -> some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill((job.done ? (job.ok ? Color.green : Color.red) : Color.orange).gradient)
                    .shadow(color: .orange.opacity(0.35), radius: 14, y: 6)
                if job.done {
                    Image(systemName: job.ok ? "checkmark" : "xmark")
                        .font(.system(size: 38, weight: .bold))
                        .foregroundStyle(.white)
                } else {
                    ProgressView().controlSize(.large).tint(.white)
                }
            }
            .frame(width: 130, height: 130)

            Text(job.done ? (job.ok ? "The \(job.name) is restored" : "The restore didn't finish")
                          : job.downloading ? "Downloading the software for the \(job.name)…"
                          : "Erasing and restoring the \(job.name)…")
                .font(.headline)
            if !job.done {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(spacing: 6) {
                        if job.showsPercentage(at: context.date), let f = job.fraction {
                            ProgressView(value: f)
                                .frame(width: 240)
                            Text("\(Int((f * 100).rounded()))% · \(elapsed(since: job.started, now: context.date)) elapsed")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .frame(width: 240)
                            Text("\(elapsed(since: job.started, now: context.date)) elapsed")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Text(job.status)
                .font(.callout)
                .foregroundStyle(job.done && !job.ok ? .red : .secondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .frame(maxWidth: .infinity)
            HStack(spacing: 10) {
                if let log = job.log {
                    Button("Show Log") { NSWorkspace.shared.open(log) }
                }
                if job.downloading {
                    Button("Stop Download", action: model.stopDownload)
                        .help("Stop downloading. Nothing has been erased, and the download resumes next time.")
                }
                if job.done {
                    Button("Done", action: model.dismissRestore)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
            if job.downloading {
                Text("Nothing is erased until the download finishes and its checksum matches Apple's.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if !job.done {
                Text("Keep the cable connected. This can take a while, especially if the software needs to download first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    /// "7:32" or "1:02:05".
    private func elapsed(since start: Date, now: Date) -> String {
        let t = max(0, Int(now.timeIntervalSince(start)))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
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
        if model.selectedInRecovery && !model.selectedInDFU {
            if !model.canExitDFU {
                return "Unplug the devices you're not working on, so DFU Button knows which one to restart."
            }
            return "The \(model.shortName(model.selected)) is in recovery mode. Restart it, put it in DFU mode, " +
                "or erase and restore it."
        }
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

/// Confirmation for Erase and Restore: says exactly what will happen, lets you pick the
/// software (DFU Button's download, the latest from Apple, or a local IPSW file), asks for
/// Touch ID, then counts down 10 seconds, which you can stop, before the restore starts.
struct RestoreConfirmation: View {
    let request: Model.RestoreRequest
    let cancel: () -> Void
    let confirm: (Model.RestoreRequest) -> Void

    /// Where the software comes from.
    enum Source: Hashable { case download, configurator, file }

    /// The sheet's state. (An ObservableObject rather than @State: @State is a macro, and
    /// the Command Line Tools ship without SwiftUI's macro plugin.)
    @MainActor final class Form: ObservableObject {
        static let seconds = 10
        @Published var source: Source = .configurator
        @Published var file: URL?
        @Published var release: Firmware.Release?   // the version DFU Button downloads
        var useFile: Bool { source == .file }
        @Published private(set) var remaining: Int?   // seconds left while counting down
        @Published var authenticating = false          // the Touch ID sheet is up
        @Published var authError: String?
        private var timer: Timer?

        var counting: Bool { remaining != nil }

        func startCountdown(then done: @escaping @MainActor () -> Void) {
            remaining = Self.seconds
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let left = self.remaining else { return }
                    if left <= 1 {
                        self.stopCountdown()
                        done()
                    } else {
                        self.remaining = left - 1
                    }
                }
            }
        }

        func stopCountdown() {
            timer?.invalidate()
            timer = nil
            remaining = nil
        }
    }
    @StateObject private var form = Form()

    private var ready: Bool { !form.useFile || form.file != nil }
    private var bytes: ByteCountFormatter { let f = ByteCountFormatter(); f.countStyle = .file; return f }

    private var installs: String {
        switch form.source {
        case .file: "Apple Configurator will install the software in the IPSW file"
        case .download: "DFU Button will download \(request.system) \(form.release?.version ?? ""), then Apple Configurator will install it"
        case .configurator: "Apple Configurator will install the latest \(request.system)"
        }
    }

    /// The request as confirmed, with the chosen software.
    private var confirmed: Model.RestoreRequest {
        var r = request
        r.ipsw = form.useFile ? form.file : nil
        r.download = form.source == .download ? form.release : nil
        return r
    }
    private var isMac: Bool { request.system == "macOS" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Erase and restore the \(request.name)?", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.red)

            Text("Everything on it will be erased, and \(installs). This can't be undone.")
                .fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow { Text("Device").foregroundStyle(.secondary); Text(request.model.isEmpty ? request.name : request.model) }
                GridRow { Text("Port").foregroundStyle(.secondary); Text(request.port) }
                if !request.chip.isEmpty {
                    GridRow { Text("Chip").foregroundStyle(.secondary); Text(request.chip) }
                }
            }
            .font(.callout)

            VStack(alignment: .leading, spacing: 8) {
                Text("Software").font(.callout.weight(.semibold))
                // One radio button per choice (all bound to the same selection), so each
                // choice's details sit right under it.
                if !request.releases.isEmpty {
                    radio("\(request.system), downloaded by DFU Button", .download)
                    if form.source == .download { versionChoice }
                }
                radio("Latest \(request.system) from Apple (Apple Configurator downloads it)", .configurator)
                radio("An IPSW file on this Mac", .file)

                if form.useFile {
                    HStack {
                        Button("Choose IPSW…", action: chooseFile)
                            .disabled(form.counting)
                        Text(form.file?.lastPathComponent ?? "No file chosen")
                            .foregroundStyle(form.file == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    tip
                }
            }
            .font(.callout)

            VStack(alignment: .leading, spacing: 6) {
                Label("Activation Lock stays on. To set it up again you'll need its Apple Account, or your MDM's bypass code. Devices in Apple Business Manager re-enroll in your MDM.", systemImage: "lock")
                if form.source == .download {
                    Label("DFU Button downloads it from Apple, resumes if the connection drops, and checks it against Apple's checksum before anything is erased. It's kept in \(Firmware.folderName) for next time.", systemImage: "arrow.down.circle")
                } else if form.source == .configurator {
                    Label("If the software isn't downloaded yet, Apple Configurator downloads it first (several GB). On a slow connection, use an IPSW file instead.", systemImage: "arrow.down.circle")
                }
                Label("Keep the cable connected until it finishes. Quit Apple Configurator first if it's open.", systemImage: "cable.connector")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if let left = form.remaining {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Confirmed. Erasing the \(request.name) in \(left)… Click Stop to change your mind.")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.red)
                        .monospacedDigit()
                    ProgressView(value: Double(Form.seconds - left), total: Double(Form.seconds))
                        .tint(.red)
                }
            }

            if let why = form.authError {
                Text(why).font(.callout).foregroundStyle(.red)
            }

            // One choice at a time: Cancel / Erase and Restore, then only Stop while
            // counting down (Return and Escape both stop it).
            HStack {
                Spacer()
                if let left = form.remaining {
                    Button("Stop (\(left))") { form.stopCountdown() }
                        .keyboardShortcut(.defaultAction)   // Return; Escape is handled below
                        .monospacedDigit()
                        .controlSize(.large)
                } else {
                    Button("Cancel", role: .cancel, action: cancel)
                        .keyboardShortcut(.cancelAction)
                    // Touch ID first, then the countdown: once it reaches zero, the restore
                    // starts without another prompt, so you can walk away.
                    Button("Erase and Restore", role: .destructive) {
                        let r = confirmed
                        form.authError = nil
                        form.authenticating = true
                        Task { @MainActor in
                            let auth = await UserPresence.confirm("erase and restore the \(request.name)")
                            form.authenticating = false
                            if auth.ok {
                                form.startCountdown { confirm(r) }
                            } else if auth.message != "Cancelled." {
                                form.authError = auth.message
                            }
                        }
                    }
                    .disabled(!ready || form.authenticating)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .onExitCommand(perform: form.counting ? { form.stopCountdown() } : nil)   // Escape stops the countdown
        .onAppear {
            form.release = request.releases.first
            if form.release != nil { form.source = .download }
        }
        .onDisappear { form.stopCountdown() }
    }

    private func radio(_ title: String, _ source: Source) -> some View {
        Picker(title, selection: $form.source) { Text(title).tag(source) }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .disabled(form.counting)
    }

    /// Which signed version DFU Button downloads: a menu, grouped by major version, when
    /// Apple signs more than one (Macs); just the version otherwise (iPads).
    @ViewBuilder private var versionChoice: some View {
        let releases = request.releases
        let majors = releases.map(\.major).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        VStack(alignment: .leading, spacing: 4) {
            if releases.count > 1 {
                Picker("Version", selection: $form.release) {
                    ForEach(majors, id: \.self) { major in
                        Section("\(request.system) \(major)") {
                            ForEach(releases.filter { $0.major == major }, id: \.self) { r in
                                Text(label(r)).tag(Optional(r))
                            }
                        }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(form.counting)
                Text("\(releases.count) versions are signed by Apple for the \(request.model). Older versions erase the device the same way.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let r = releases.first {
                Text(label(r))
                Text("This is the only version Apple signs for the \(request.model) right now.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 20)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// "macOS 27.2.1 (26B131) · 25.6 GB · Latest", or "· Downloaded".
    private func label(_ r: Firmware.Release) -> String {
        var parts = ["\(request.system) \(r.version) (\(r.build))",
                     r.isDownloaded ? "Downloaded" : bytes.string(fromByteCount: r.size)]
        if r == request.releases.first { parts.append("Latest") }
        return parts.joined(separator: " · ")
    }

    /// Where to get an IPSW: Mist for macOS; Apple's own files for iPadOS (Mist is macOS-only).
    @ViewBuilder private var tip: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isMac {
                Text("Tip: download macOS IPSW files with Mist.")
                    .foregroundStyle(.secondary)
                Link("Get Mist (free, open source)", destination: mistURL)
            } else {
                Text("Tip: Mist downloads macOS IPSW files only. For this \(request.name), download Apple's IPSW for \(request.model.isEmpty ? "its model" : request.model); ipsw.me lists Apple's download links.")
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Link("ipsw.me", destination: ipswMeURL)
                    Link("Mist (for Macs)", destination: mistURL)
                }
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose an IPSW file"
        panel.allowedContentTypes = [UTType(filenameExtension: "ipsw") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { form.file = url }
    }
}

// MARK: - Setup checklist

extension Notification.Name {
    static let showSetup = Notification.Name("DFUButtonShowSetup")
}

/// What DFU Button needs, checked on first launch (and whenever something required
/// is missing), and again from Help → Setup Checklist….
@MainActor
final class Setup: ObservableObject {
    enum State { case ok, missing, optional, info }

    struct Item: Identifiable {
        let id: String
        let title: String
        let detail: String
        let state: State
        let action: (title: String, run: () -> Void)?
    }

    @Published var showing = false
    @Published private(set) var items: [Item] = []
    private var timer: Timer?
    private static let seenKey = "SetupChecklistSeen"

    /// Shows the checklist on first launch, or when something required is missing.
    func showIfNeeded() {
        refresh()
        let firstLaunch = !UserDefaults.standard.bool(forKey: Self.seenKey)
        if firstLaunch || items.contains(where: { $0.state == .missing }) { show() }
    }

    func show() {
        refresh()
        showing = true
        // Re-check every 2 seconds while it's open, so approvals and installs show up.
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func close() {
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        timer?.invalidate()
        timer = nil
        showing = false
    }

    var allRequiredOK: Bool { !items.contains { $0.state == .missing } }

    func refresh() {
        var list: [Item] = []

        // 1. This Mac
        var arm = Int32(0)
        var size = MemoryLayout<Int32>.size
        sysctlbyname("hw.optional.arm64", &arm, &size, nil, 0)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let macOK = arm == 1 && os.majorVersion >= 14
        list.append(Item(id: "mac", title: "This Mac",
                         detail: macOK ? "Apple silicon, macOS \(os.majorVersion).\(os.minorVersion)."
                                       : "DFU Button needs a Mac with Apple silicon running macOS 14 or later.",
                         state: macOK ? .ok : .missing, action: nil))

        // 2. Location: the helper is registered for wherever the app is.
        let inApplications = Bundle.main.bundlePath.hasPrefix("/Applications/")
        list.append(Item(id: "location", title: "Installed in Applications",
                         detail: inApplications ? "DFU Button is in your Applications folder."
                             : "Move DFU Button to Applications before setting up the helper, so it stays registered in one place.",
                         state: inApplications ? .ok : .optional,
                         action: inApplications ? nil : ("Show in Finder", {
                             NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                         })))

        // 3. The privileged helper (Developer ID builds) or the password fallback.
        if PrivilegedDaemon.available {
            switch PrivilegedDaemon.status {
            case .enabled:
                list.append(Item(id: "helper", title: "Privileged helper",
                                 detail: "Allowed. DFU Button can talk to the USB-C port controller.",
                                 state: .ok, action: nil))
            case .requiresApproval:
                list.append(Item(id: "helper", title: "Privileged helper",
                                 detail: "Waiting for your approval: switch on DFU Button in System Settings → General → Login Items & Extensions.",
                                 state: .missing, action: ("Open Login Items", { PrivilegedDaemon.openLoginItems() })))
            default:
                list.append(Item(id: "helper", title: "Privileged helper",
                                 detail: "Needed to send the DFU request. Setting it up adds DFU Button to Login Items, where you allow it once.",
                                 state: .missing, action: ("Set Up Helper", {
                                     if case .needsApproval = PrivilegedDaemon.prepare() { PrivilegedDaemon.openLoginItems() }
                                 })))
            }
        } else {
            list.append(Item(id: "helper", title: "Administrator access",
                             detail: "This is a developer build: it asks for an administrator password each time instead of using the helper.",
                             state: .info, action: nil))
        }

        // 4. Apple Configurator (optional: for Open Apple Configurator and Erase and Restore)
        let configurator = Configurator.cfgutilURL != nil
        list.append(Item(id: "configurator", title: "Apple Configurator",
                         detail: configurator ? "Installed. Erase and Restore is available."
                             : "Optional. Needed to revive, restore or erase a device once it's in DFU mode.",
                         state: configurator ? .ok : .optional,
                         action: configurator ? nil : ("Get from App Store", { NSWorkspace.shared.open(Configurator.storeURL) })))

        // 5. Touch ID (optional: the password works too)
        let ctx = LAContext()
        let touchID = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        list.append(Item(id: "touchid", title: "Touch ID",
                         detail: touchID ? "Set up. You'll confirm each action with your fingerprint."
                             : "Not set up or not available. You'll confirm with your account password instead.",
                         state: touchID ? .ok : .info,
                         action: touchID ? nil : ("Touch ID Settings", {
                             NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Touch-ID-Settings.extension")!)
                         })))

        items = list
    }
}

struct SetupView: View {
    @ObservedObject var setup: Setup

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up DFU Button").font(.title3.weight(.semibold))
                    Text(setup.allRequiredOK ? "Everything DFU Button needs is in place."
                                             : "A couple of things need your attention.")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                ForEach(setup.items) { item in
                    row(item)
                    if item.id != setup.items.last?.id { Divider() }
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))

            HStack {
                Text("You can reopen this from Help → Setup Checklist.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(setup.allRequiredOK ? "Get Started" : "Continue Anyway", action: setup.close)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func row(_ item: Setup.Item) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon(item.state))
                .foregroundStyle(color(item.state))
                .font(.title3)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.callout.weight(.semibold))
                Text(item.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let action = item.action {
                Button(action.title, action: action.run)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func icon(_ s: Setup.State) -> String {
        switch s {
        case .ok: "checkmark.circle.fill"
        case .missing: "exclamationmark.circle.fill"
        case .optional: "circle.dashed"
        case .info: "info.circle"
        }
    }

    private func color(_ s: Setup.State) -> Color {
        switch s {
        case .ok: .green
        case .missing: .orange
        case .optional: .secondary
        case .info: .blue
        }
    }
}

// MARK: - Updates

/// Checks GitHub for a newer release: automatically at most once a day (if enabled in
/// Settings), or on demand from DFU Button → Check for Updates…. The only data sent is
/// an ordinary HTTPS request to api.github.com.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()
    static let autoKey = "CheckForUpdatesAutomatically"
    private static let lastKey = "LastUpdateCheck"
    private static let api = URL(string: "https://api.github.com/repos/cmoranhbs/DFU-Button/releases/latest")!

    struct Release {
        let version: String
        let page: URL
    }

    @Published private(set) var available: Release?
    @Published var dismissed = false

    var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    init() {
        UserDefaults.standard.register(defaults: [Self.autoKey: true])
    }

    func checkIfDue() {
        guard UserDefaults.standard.bool(forKey: Self.autoKey) else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastKey)
        if Date().timeIntervalSince1970 - last > 24 * 3600 { check(manual: false) }
    }

    func check(manual: Bool) {
        var request = URLRequest(url: Self.api, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DFU-Button/\(current)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, error in
            let release: Release? = {
                guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String,
                      let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                return Release(version: version, page: page)
            }()
            Task { @MainActor in self.finish(release, manual: manual, failed: release == nil) }
        }.resume()
    }

    private func finish(_ release: Release?, manual: Bool, failed: Bool) {
        if !failed { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastKey) }
        if let release, Self.isNewer(release.version, than: current) {
            available = release
            dismissed = false
            if manual {
                let alert = NSAlert()
                alert.messageText = "DFU Button \(release.version) is available"
                alert.informativeText = "You have \(current)."
                alert.addButton(withTitle: "View Release")
                alert.addButton(withTitle: "Later")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(release.page) }
            }
        } else if manual {
            let alert = NSAlert()
            alert.messageText = failed ? "Couldn't check for updates" : "DFU Button is up to date"
            alert.informativeText = failed ? "GitHub couldn't be reached. Check your internet connection and try again."
                                           : "You have the latest version, \(current)."
            alert.runModal()
        }
    }

    /// Compares dotted versions numerically: "1.10" is newer than "1.9".
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
}

// MARK: - Settings

// MARK: - Jamf Pro

/// Read-only Jamf Pro lookup for the device in DFU or recovery mode: its name, serial
/// number, enrollment and Activation Lock status, and a link to its record. Uses an API
/// client (Jamf Pro 10.49 or later) with the Read Mobile Devices and Read Computers
/// privileges. Jamf Pro's API doesn't return Activation Lock bypass codes; the record's
/// page in Jamf Pro shows them.
enum Jamf {
    static let serverKey = "JamfServerURL"
    static let clientKey = "JamfClientID"

    struct Settings: Sendable {
        let server: URL
        let clientID: String
        let secret: String
    }

    /// The saved settings, or nil when Jamf Pro isn't set up.
    static var settings: Settings? {
        let d = UserDefaults.standard
        guard let s = d.string(forKey: serverKey), let server = normalizedServer(s),
              let id = d.string(forKey: clientKey), !id.isEmpty,
              let secret = Keychain.read(account: id), !secret.isEmpty else { return nil }
        return Settings(server: server, clientID: id, secret: secret)
    }

    static var isConfigured: Bool {
        let d = UserDefaults.standard
        return !(d.string(forKey: serverKey) ?? "").isEmpty && !(d.string(forKey: clientKey) ?? "").isEmpty
    }

    /// "yourcompany.jamfcloud.com" → https://yourcompany.jamfcloud.com. HTTPS only.
    static func normalizedServer(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix("/") { t.removeLast() }
        if !t.contains("://") { t = "https://" + t }
        guard let url = URL(string: t), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.query == nil, url.user == nil else { return nil }
        return url
    }

    /// Apple's UDID for a device with an ECID: "0000CPID-00000ECID" as 8-4 hex, e.g. "00008027-001E303C340A402E".
    static func udid(chip: String, ecid: String) -> String? {
        let hex = ecid.lowercased().hasPrefix("0x") ? String(ecid.dropFirst(2)) : ecid
        guard let c = UInt32(chip, radix: 16), let e = UInt64(hex, radix: 16) else { return nil }
        return String(format: "%08X-%016llX", c, e)
    }

    struct Record: Sendable, Equatable {
        let kind: Kind
        let id: String
        let name: String
        let serial: String
        let model: String
        let managed: Bool?
        let supervised: Bool?
        let automatedEnrollment: Bool?   // enrolled with Automated Device Enrollment (ADE)
        let activationLock: Bool?
        let lastInventory: String
        let page: URL                    // the record in Jamf Pro (shows the bypass code)
        enum Kind: Sendable { case mobileDevice, computer }
    }

    enum Failure: Error, Sendable { case notFound, failed(String) }

    // MARK: Requests

    private struct Token { let value: String; let expires: Date }
    nonisolated(unsafe) private static var token: Token?
    private static let tokenLock = NSLock()

    private static func accessToken(_ s: Settings, fresh: Bool = false) async throws -> String {
        if !fresh, let t = tokenLock.withLock({ token }), t.expires > Date().addingTimeInterval(10) { return t.value }
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "grant_type", value: "client_credentials"),
                           URLQueryItem(name: "client_id", value: s.clientID),
                           URLQueryItem(name: "client_secret", value: s.secret)]
        // Form encoding: URLComponents leaves "+" and "&" alone in values, so escape them.
        let body = (form.percentEncodedQuery ?? "")
            .replacingOccurrences(of: "+", with: "%2B")
        for path in ["api/v1/oauth/token", "api/oauth/token"] {
            var r = URLRequest(url: s.server.appendingPathComponent(path), timeoutInterval: 20)
            r.httpMethod = "POST"
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            r.httpBody = Data(body.utf8)
            let (data, response) = try await URLSession.shared.data(for: r)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { continue }   // older servers: /api/oauth/token
            guard status == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let value = json["access_token"] as? String else {
                if status == 400 || status == 401 {
                    throw Failure.failed("Jamf Pro didn't accept the client ID and secret.")
                }
                throw Failure.failed("Jamf Pro's sign-in returned HTTP \(status).")
            }
            let life = (json["expires_in"] as? NSNumber)?.doubleValue ?? 60
            tokenLock.withLock { token = Token(value: value, expires: Date().addingTimeInterval(life)) }
            return value
        }
        throw Failure.failed("This server doesn't offer Jamf Pro API clients (Jamf Pro 10.49 or later).")
    }

    /// GET a Jamf Pro API path (with query) as JSON.
    private static func get(_ s: Settings, _ pathAndQuery: String) async throws -> [String: Any] {
        guard let url = URL(string: s.server.absoluteString + "/" + pathAndQuery) else {
            throw Failure.failed("Couldn't build the Jamf Pro request.")
        }
        for attempt in 0..<2 {
            var r = URLRequest(url: url, timeoutInterval: 30)
            r.setValue("Bearer \(try await accessToken(s, fresh: attempt > 0))", forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: r)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && attempt == 0 { continue }   // token expired: get a new one
            if status == 403 {
                throw Failure.failed("The Jamf Pro API client needs the Read Mobile Devices and Read Computers privileges.")
            }
            guard status == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure.failed("Jamf Pro returned HTTP \(status).")
            }
            return json
        }
        throw Failure.failed("Jamf Pro didn't accept the access token.")
    }

    private static func rsql(_ field: String, _ value: String) -> String {
        let f = "\(field)==\"\(value.replacingOccurrences(of: "\"", with: ""))\""
        return f.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ""
    }

    /// Checks the settings by signing in.
    static func test(_ s: Settings) async -> String? {
        tokenLock.withLock { token = nil }
        do { _ = try await accessToken(s); return nil } catch Failure.failed(let why) { return why } catch {
            return error.localizedDescription
        }
    }

    /// Finds the device: as a mobile device by UDID or serial number, then as a computer
    /// by serial number or provisioning UDID.
    static func lookUp(udid: String?, serial: String?) async -> Result<Record, Failure> {
        guard let s = settings else { return .failure(.failed("Jamf Pro isn't set up. Open Settings → Jamf Pro.")) }
        do {
            let sections = "section=GENERAL&section=HARDWARE&section=SECURITY"
            for (field, value) in [("udid", udid), ("serialNumber", serial)] {
                guard let value, !value.isEmpty else { continue }
                let json = try await get(s, "api/v2/mobile-devices/detail?\(sections)&page-size=5&filter=\(rsql(field, value))")
                if let d = (json["results"] as? [[String: Any]])?.first { return .success(mobileRecord(d, s)) }
            }
            if let serial, !serial.isEmpty {
                let json = try await get(s, "api/v4/computers-inventory?\(sections)&page-size=5&filter=\(rsql("hardware.serialNumber", serial))")
                if let d = (json["results"] as? [[String: Any]])?.first { return .success(computerRecord(d, s)) }
            }
            if let udid, !udid.isEmpty {
                // A Mac in DFU mode has no serial number to search by, and Jamf Pro can't filter on
                // the provisioning UDID, so go through the computers' hardware sections.
                for page in 0..<50 {
                    let json = try await get(s, "api/v4/computers-inventory?section=HARDWARE&page-size=1000&page=\(page)")
                    let results = json["results"] as? [[String: Any]] ?? []
                    if let d = results.first(where: {
                        (($0["hardware"] as? [String: Any])?["provisioningUdid"] as? String)?.uppercased() == udid
                    }), let id = d["id"] as? String {
                        let safe = id.filter { $0.isNumber }
                        return .success(computerRecord(try await get(s, "api/v4/computers-inventory-detail/\(safe)"), s))
                    }
                    if results.count < 1000 { break }
                }
            }
            return .failure(.notFound)
        } catch Failure.failed(let why) {
            return .failure(.failed(why))
        } catch {
            return .failure(.failed("Couldn't reach Jamf Pro: \(error.localizedDescription)"))
        }
    }

    private static func string(_ d: [String: Any]?, _ key: String) -> String {
        guard let v = d?[key] else { return "" }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private static func date(_ s: String) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let d = iso.date(from: s) ?? { iso.formatOptions = [.withInternetDateTime]; return iso.date(from: s) }()
        return d?.formatted(date: .abbreviated, time: .shortened) ?? s
    }

    private static func page(_ s: Settings, _ file: String, _ id: String) -> URL {
        var c = URLComponents(url: s.server.appendingPathComponent(file), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "o", value: "r")]
        return c.url ?? s.server
    }

    private static func mobileRecord(_ d: [String: Any], _ s: Settings) -> Record {
        let g = d["general"] as? [String: Any], h = d["hardware"] as? [String: Any], sec = d["security"] as? [String: Any]
        let id = string(d, "mobileDeviceId")
        let prestage = g?["enrollmentMethodPrestage"]
        let hasPrestage = prestage is [String: Any] && !string(prestage as? [String: Any], "mobileDevicePrestageId").isEmpty
        return Record(kind: .mobileDevice, id: id, name: string(g, "displayName"), serial: string(h, "serialNumber"),
                      model: [string(h, "model"), string(h, "modelIdentifier")].filter { !$0.isEmpty }.joined(separator: " · "),
                      managed: g?["managed"] as? Bool, supervised: g?["supervised"] as? Bool,
                      automatedEnrollment: prestage == nil ? nil : hasPrestage,
                      activationLock: sec?["activationLockEnabled"] as? Bool,
                      lastInventory: date(string(g, "lastInventoryUpdateDate")),
                      page: page(s, "mobileDevices.html", id))
    }

    private static func computerRecord(_ d: [String: Any], _ s: Settings) -> Record {
        let g = d["general"] as? [String: Any], h = d["hardware"] as? [String: Any], sec = d["security"] as? [String: Any]
        let id = string(d, "id")
        return Record(kind: .computer, id: id, name: string(g, "name"), serial: string(h, "serialNumber"),
                      model: [string(h, "model"), string(h, "modelIdentifier")].filter { !$0.isEmpty }.joined(separator: " · "),
                      managed: (g?["remoteManagement"] as? [String: Any])?["managed"] as? Bool, supervised: g?["supervised"] as? Bool,
                      automatedEnrollment: g?["enrolledViaAutomatedDeviceEnrollment"] as? Bool,
                      activationLock: sec?["activationLockEnabled"] as? Bool,
                      lastInventory: date(string(g, "reportDate")),
                      page: page(s, "computers.html", id))
    }
}

/// The client secret lives in the login keychain, never in preferences.
enum Keychain {
    static let service = "io.github.cmoranhbs.DFUButton.JamfPro"

    static func read(account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ secret: String, account: String) -> Bool {
        deleteAll()
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecValueData as String: Data(secret.utf8),
                                kSecAttrLabel as String: "DFU Button: Jamf Pro API client"]
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func deleteAll() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(q as CFDictionary)
    }
}

/// Lookups for the window, kept per device so switching back and forth doesn't repeat them.
@MainActor
final class JamfLookup: ObservableObject {
    static let shared = JamfLookup()
    enum State: Equatable { case loading, found(Jamf.Record), notFound, failed(String) }
    @Published private(set) var states: [String: State] = [:]   // by UDID or serial number

    func state(for key: String) -> State? { states[key] }

    func lookUp(key: String, udid: String?, serial: String?, again: Bool = false) async {
        if !again, let s = states[key], s != .loading { return }
        states[key] = .loading
        let result = await Jamf.lookUp(udid: udid, serial: serial)
        switch result {
        case .success(let r): states[key] = .found(r)
        case .failure(.notFound): states[key] = .notFound
        case .failure(.failed(let why)): states[key] = .failed(why)
        }
    }

    func forgetAll() { states = [:] }
}

/// What Jamf Pro knows about the device in DFU or recovery mode.
struct JamfCard: View {
    let device: ConnectedDevice
    @ObservedObject private var lookup = JamfLookup.shared

    private var udid: String? { Jamf.udid(chip: device.chip, ecid: device.ecid) }
    private var serial: String? { device.serial.isEmpty ? nil : device.serial }
    private var key: String { udid ?? serial ?? device.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Jamf Pro", systemImage: "building.2")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if case .found(let r) = lookup.state(for: key) {
                    Link("Open Record", destination: r.page)
                        .font(.caption)
                        .help("Open the device's record in Jamf Pro, which also shows its Activation Lock bypass code")
                }
                Button { Task { await lookup.lookUp(key: key, udid: udid, serial: serial, again: true) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .help("Look it up again")
            }
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .task(id: key) { await lookup.lookUp(key: key, udid: udid, serial: serial) }
    }

    @ViewBuilder private var content: some View {
        switch lookup.state(for: key) {
        case nil, .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Looking it up…").font(.caption).foregroundStyle(.secondary)
            }
        case .notFound:
            Text("Not found in Jamf Pro\(serial == nil ? " by its UDID" : "").")
                .font(.caption).foregroundStyle(.secondary)
        case .failed(let why):
            Text(why).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        case .found(let r):
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 2) {
                row("Name", r.name.isEmpty ? "—" : r.name)
                if !r.serial.isEmpty { row("Serial", r.serial) }
                if !r.model.isEmpty { row("Model", r.model) }
                row("Enrollment", enrollment(r))
                GridRow {
                    Text("Activation Lock").foregroundStyle(.secondary)
                    switch r.activationLock {
                    case true?: Text("On. The bypass code is in its Jamf Pro record.").foregroundStyle(.orange)
                    case false?: Text("Off")
                    case nil: Text("Unknown")
                    }
                }
                if !r.lastInventory.isEmpty { row("Inventory", r.lastInventory) }
            }
            .font(.caption)
            .textSelection(.enabled)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).lineLimit(2)
        }
    }

    private func enrollment(_ r: Jamf.Record) -> String {
        var parts: [String] = []
        if let m = r.managed { parts.append(m ? "Managed" : "Not managed") }
        if r.supervised == true { parts.append("supervised") }
        if r.automatedEnrollment == true { parts.append("Automated Device Enrollment") }
        return parts.isEmpty ? "—" : parts.joined(separator: ", ")
    }
}

/// Settings → Jamf Pro.
struct JamfSettingsView: View {
    @MainActor final class Form: ObservableObject {
        @Published var server = UserDefaults.standard.string(forKey: Jamf.serverKey) ?? ""
        @Published var clientID = UserDefaults.standard.string(forKey: Jamf.clientKey) ?? ""
        @Published var secret = ""
        @Published var hasSecret = Jamf.isConfigured
        @Published var status: String?
        @Published var ok = false
        @Published var testing = false

        func save() {
            guard let url = Jamf.normalizedServer(server) else {
                status = "Enter the server's address, such as yourcompany.jamfcloud.com (HTTPS only)."
                ok = false
                return
            }
            let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { status = "Enter the API client's ID."; ok = false; return }
            server = url.absoluteString
            UserDefaults.standard.set(server, forKey: Jamf.serverKey)
            UserDefaults.standard.set(id, forKey: Jamf.clientKey)
            if !secret.isEmpty {
                guard Keychain.save(secret, account: id) else { status = "Couldn't save the secret in the keychain."; ok = false; return }
                secret = ""
            }
            hasSecret = Keychain.read(account: id) != nil
            JamfLookup.shared.forgetAll()
            guard let s = Jamf.settings else { status = "Enter the API client's secret."; ok = false; return }
            testing = true
            status = "Signing in…"
            Task {
                let why = await Jamf.test(s)
                testing = false
                ok = why == nil
                status = why ?? "Signed in to Jamf Pro."
            }
        }

        func remove() {
            Keychain.deleteAll()
            UserDefaults.standard.removeObject(forKey: Jamf.serverKey)
            UserDefaults.standard.removeObject(forKey: Jamf.clientKey)
            server = ""; clientID = ""; secret = ""; hasSecret = false
            status = nil
            JamfLookup.shared.forgetAll()
        }
    }
    @StateObject private var form = Form()

    var body: some View {
        SwiftUI.Form {
            TextField("Server", text: $form.server, prompt: Text("yourcompany.jamfcloud.com"))
            TextField("Client ID", text: $form.clientID)
            SecureField("Client secret", text: $form.secret,
                        prompt: Text(form.hasSecret ? "Saved in the keychain" : "Required"))
            HStack {
                Button("Save and Test", action: form.save).disabled(form.testing)
                if form.hasSecret || !form.server.isEmpty { Button("Remove", action: form.remove) }
                Spacer()
            }
            if let status = form.status {
                Text(status).font(.caption).foregroundStyle(form.ok ? Color.green : form.testing ? .secondary : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Shows what Jamf Pro knows about a device in DFU or recovery mode: its name, serial number, enrollment and Activation Lock status, with a link to its record (which shows the bypass code). Read-only. Create an API client in Jamf Pro (Settings → API roles and clients) with the Read Mobile Devices and Read Computers privileges. The secret is kept in your keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }
}

struct SettingsView: View {
    @AppStorage(UpdateChecker.autoKey) private var autoUpdates = true
    @AppStorage(Firmware.folderKey) private var downloadFolder = ""

    var body: some View {
        TabView {
            Form {
                Toggle("Check for updates automatically", isOn: $autoUpdates)
                Text("Once a day, DFU Button asks GitHub whether a newer version has been released.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Check Now") { UpdateChecker.shared.check(manual: true) }

                Divider().padding(.vertical, 6)

                Text("Downloaded software")
                    .fontWeight(.semibold)
                Label(Firmware.displayName(folderURL), systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(folderURL.path)
                HStack {
                    Button("Choose…") { choose() }
                    Button("Show in Finder") { Firmware.openFolder() }
                    Button("Use Default") { downloadFolder = "" }
                        .disabled(downloadFolder.isEmpty)
                }
                Text("Where DFU Button keeps the software it downloads for Erase and Restore. Files already downloaded stay where they are: to keep using them, move them to the new folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .tabItem { Label("General", systemImage: "gearshape") }

            JamfSettingsView()
                .tabItem { Label("Jamf Pro", systemImage: "building.2") }
        }
        .frame(width: 460)
    }

    private var folderURL: URL {
        downloadFolder.isEmpty ? Firmware.defaultFolder : URL(fileURLWithPath: downloadFolder, isDirectory: true)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where DFU Button keeps the software it downloads. IPSW files are 10–26 GB each."
        let current = folderURL
        panel.directoryURL = FileManager.default.fileExists(atPath: current.path) ? current : current.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Choosing the default folder itself is the same as Use Default.
        downloadFolder = url.standardizedFileURL.path == Firmware.defaultFolder.standardizedFileURL.path ? "" : url.path
    }
}
