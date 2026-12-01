<p align="center"><img src="docs/icon.png" width="128" alt="DFU Button icon"></p>

# DFU Button

A one-button macOS utility that reboots a USB-C-connected **Apple Silicon Mac or iPad** into **DFU mode**. You don't need the key-combo dance.

<p align="center"><img src="docs/screenshot.png" width="640" alt="DFU Button: an iPad ready to send, and a device detected in DFU mode"></p>

It sends Apple's vendor-defined USB Power Delivery message to the target through this Mac's own USB-C port controller. This is the same technique as [macvdmtool](https://github.com/AsahiLinux/macvdmtool)'s `dfu` command. When a device is in DFU mode, the app offers two next steps: open Apple Configurator to revive or restore it, or exit DFU and restart it normally.

## Download

Get the notarized `DFU-Button-<version>.dmg` from [Releases](https://github.com/cmoranhbs/DFU-Button/releases). Open it and drag **DFU Button** to **Applications**.

## Requirements

- **Host:** an Apple Silicon Mac running macOS 14 or later.
- **Target:** one of:
  - An Apple Silicon Mac, connected by its **DFU port**. Which port that is depends on the model; Apple lists them in [Identify the DFU port on Mac](https://support.apple.com/en-us/120694). The app links to this page too.
  - A USB-C iPad, connected by its USB-C port.
- A USB-C cable. A USB 2.0 charge cable is enough; Thunderbolt cables also work.
- An administrator password, because the port controller can only be driven as root.

## Use

1. Connect the target. The app identifies what is attached from the product name its USB-C port reports (and, for an iPad, its USB presence). It adjusts its text to match, assuming a Mac when it can't tell.
2. Press **DFU** (or Return) and enter an administrator password. The target's screen goes dark.
3. Once the target is in DFU mode (USB `05AC:1227`), the window switches to the DFU panel:
   - **Open Apple Configurator** (or **Get Apple Configurator** if it isn't installed).
   - **Exit DFU and Restart**, which reboots the target normally. It also asks for the admin password.

## Build from source

Only the Xcode Command Line Tools are needed (`xcode-select --install`):

```bash
./build.sh
```

```bash
open "build/DFU Button.app"
```

The default is ad-hoc signing, which works on the Mac that built the app. To override it:

```bash
BUNDLE_ID=com.yourorg.dfubutton SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh
```

To regenerate the icon (`App/AppIcon.icns` and `docs/icon.png`), run `swift tools/make-icon.swift`.

### Notarized release

`release.sh` does the whole release:
- Builds with your Developer ID and the hardened runtime.
- Notarizes and staples the app.
- Wraps it in a drag-to-Applications DMG, then signs, notarizes and staples the DMG.
- Verifies the result with Gatekeeper.

One-time setup:
1. Xcode → Settings → Accounts → your team → **Manage Certificates…** → **+** → **Developer ID Application**.
2. Save your notarization credentials in the keychain. This prompts for an [app-specific password](https://support.apple.com/en-us/102654):

   ```bash
   xcrun notarytool store-credentials DFUButton --apple-id "<apple-id>" --team-id "<TEAMID>"
   ```

Then:

```bash
VERSION=1.1 ./release.sh
```

## Command-line helper

The app bundles `dfu-helper` in `DFU Button.app/Contents/MacOS/`, and you can also run it directly:

| Command | Root? | What it does |
|---|---|---|
| `dfu-helper detect` | no | Prints `<port>\|<product>` for the attached Apple device, e.g. `Port-USB-C@1\|iPad` |
| `dfu-helper status` | for details | Lists the port controllers, their connection state and firmware mode |
| `sudo dfu-helper dfu` | yes | Reboots the target (Mac or iPad) into DFU |
| `sudo dfu-helper reboot` | yes | Reboots the target normally (handy for leaving DFU) |

The helper only uses USB-C ports whose partner advertises Apple VDM support, and it never uses MagSafe ports. If more than one port qualifies, it prefers RID 0, the port macvdmtool uses.

## Security

The privileged step runs through the standard macOS administrator prompt (`do shell script … with administrator privileges`). It is hardened as follows:

- **No root code runs from the bundle in place.**
  - `build.sh` pins the SHA-256 of the signed helper into the app binary.
  - On each run, the root shell copies the helper's bytes into a fresh root-owned `0700` folder under `/private/var/tmp`. It copies regular files only (no symlinks) and caps the size.
  - It hashes that copy with `openssl` and runs it only if the hash matches the pinned one. Then it deletes the folder.
  - So the helper can't be swapped while the app is open.
- **Clean environment.** At launch, the app drops any inherited environment variables except a few harmless ones. The root shell also runs under `env -i` with a fixed `PATH`. This keeps variables like `BASH_ENV`, `SHELLOPTS`, exported bash functions and `PERL5OPT` from injecting code.
- **No shell interpolation.** The helper path, hash and command reach the root shell as separate arguments via AppleScript's `quoted form of`. None of them is spliced into shell code.
- **Small root surface.** The helper accepts one fixed command word. It reads only the IOKit registry and its own port controller. It blocks SIGINT, SIGTERM and SIGHUP while the controller is in debug mode, so an interrupted run can't leave it stuck there.

**Limits:**
- The pin can't protect against malware that is already running as you. Such malware could replace the whole app before you launch it, or show its own fake admin prompt. That is true of any app that asks for your password this way.
- An app dragged into `/Applications` stays owned by you. For a locked-down install, make it root-owned:

  ```bash
  sudo chown -R root:wheel "/Applications/DFU Button.app"
  ```

- A future version could use a root-owned `SMAppService` daemon instead. That needs a Developer ID-signed build.

## How it works

1. The helper finds the port controllers by matching IOKit services of class `AppleHPM`. It opens one through the `AppleHPMLib` plug-in that ships in `/System/Library/Extensions/AppleHPM.kext`.
2. It unlocks the controller with a key derived from the host's board ID, and switches the controller into its debug mode (`DBMa`).
3. It sends the Apple VDM `05AC8012 00000106 80010000` and waits for the target's acknowledgement.
4. It takes the controller out of debug mode again.

This relies on a private Apple interface. It works on current macOS releases, but a future update could break it.

## License

This project is licensed under the [MIT License](LICENSE), **except** for [`helper/dfu-helper.c`](helper/dfu-helper.c).

That file is a modified port of [macvdmtool](https://github.com/AsahiLinux/macvdmtool) (© 2021 The Asahi Linux Contributors). macvdmtool is in turn based on [ThunderboltPatcher](https://github.com/osy/ThunderboltPatcher) (© 2019 osy86). The file stays under the [Apache License 2.0](helper/LICENSE-APACHE-2.0), and its header lists the changes.

Not affiliated with or endorsed by Apple. "Mac" and "Apple Silicon" are trademarks of Apple Inc.
