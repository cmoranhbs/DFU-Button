// SPDX-License-Identifier: MIT
import AppKit
import SwiftUI

@main
struct DFUButtonApp: App {
    init() { scrubEnvironment() }

    var body: some Scene {
        WindowGroup("DFU Button") {
            ContentView()
                .frame(width: 340, height: 405)
        }
        .windowResizability(.contentSize)
    }
}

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

    /// Unprivileged run (used for `detect`).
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

    /// Privileged run via the standard macOS administrator prompt.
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
        let out = result.stringValue ?? ""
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

// MARK: - UI

@MainActor
final class Model: ObservableObject {
    enum Phase { case idle, working, success, failure }

    @Published var port: String?          // e.g. "Port-USB-C@1" when an Apple device is attached
    @Published var phase: Phase = .idle
    @Published var message = ""

    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard phase != .working else { return }
        Task.detached {
            let r = Helper.run("detect")
            await MainActor.run { self.port = r.ok ? r.message : nil }
        }
    }

    func enterDFU() {
        phase = .working
        message = "Sending DFU request…"
        Task.detached {
            let r = Helper.runAsAdmin("dfu")
            await MainActor.run {
                self.phase = r.ok ? .success : .failure
                self.message = r.message
                self.refresh()
            }
        }
    }
}

private let dfuPortArticle = URL(string: "https://support.apple.com/en-us/120694")!

struct ContentView: View {
    @StateObject private var model = Model()

    var body: some View {
        VStack(spacing: 22) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.port == nil ? Color.secondary.opacity(0.5) : .green)
                    .frame(width: 9, height: 9)
                Text(model.port.map { "Apple device on \($0)" } ?? "No Mac connected")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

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
                .frame(width: 190, height: 190)
            }
            .buttonStyle(.plain)
            .disabled(model.phase == .working)
            .keyboardShortcut(.defaultAction)
            .help("Reboot the connected Mac into DFU mode")

            Text(statusText)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(model.phase == .failure ? .red : .secondary)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .top)
                .padding(.horizontal, 20)

            Spacer(minLength: 0)

            Link(destination: dfuPortArticle) {
                Label("Which port is the DFU port?", systemImage: "questionmark.circle")
            }
            .font(.callout)
            .help(dfuPortArticle.absoluteString)
        }
        .padding(.top, 24)
        .padding(.bottom, 16)
    }

    private var buttonColor: Color {
        switch model.phase {
        case .success: .green
        case .failure: .red
        default: model.port == nil ? .gray : .accentColor
        }
    }

    private var statusText: String {
        if model.phase == .idle {
            return "Connect the target Mac's DFU port to this Mac with a USB-C cable, then press the button."
        }
        return model.message
    }
}
