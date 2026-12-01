# DFU Button

A one-button macOS utility that reboots a USB-C-connected Apple Silicon Mac into **DFU mode**. You don't need the key-combo dance.

<!-- Optional: add a screenshot, e.g. docs/screenshot.png -->

It sends Apple's vendor-defined USB Power Delivery message to the target through this Mac's own USB-C port controller. This is the same technique as [macvdmtool](https://github.com/AsahiLinux/macvdmtool)'s `dfu` command. Once the target is in DFU mode, revive or restore it with Apple Configurator.

## Requirements

- **Host:** an Apple Silicon Mac running macOS 14 or later.
- **Target:** an Apple Silicon Mac, connected by its **DFU port**. Which port that is depends on the model; Apple lists them in [Identify the DFU port on Mac](https://support.apple.com/en-us/120694). The app also links to this page.
- A USB-C cable. A USB 2.0 charge cable is enough; Thunderbolt cables also work.
- An administrator password, because the port controller can only be driven as root.

## Build

Only the Xcode Command Line Tools are needed (`xcode-select --install`):

```bash
./build.sh
```

```bash
open "build/DFU Button.app"
```

Optional build settings:

```bash
BUNDLE_ID=com.yourorg.dfubutton SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh
```

The default is ad-hoc signing, which works on the Mac that built the app. To hand the app to other Macs, sign it with a Developer ID and notarize it.

## Use

1. Connect the target's DFU port to this Mac. The dot turns green when an Apple device is detected.
2. Press **DFU** (or Return) and enter an administrator password.
3. The target's screen goes dark, and it then appears in Apple Configurator as **DFU**.

## Command-line helper

The app bundles `dfu-helper` in `DFU Button.app/Contents/MacOS/`, and you can also run it directly:

| Command | Root? | What it does |
|---|---|---|
| `dfu-helper detect` | no | Prints the USB-C port an Apple device is attached to |
| `dfu-helper status` | for details | Lists the port controllers, their connection state and firmware mode |
| `sudo dfu-helper dfu` | yes | Reboots the target into DFU |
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
