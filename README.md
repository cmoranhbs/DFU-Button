<p align="center"><img src="docs/icon.png" width="128" alt="DFU Button icon"></p>

# DFU Button

One button to restart a USB-C-connected **Apple Silicon Mac or iPad** in **DFU mode**. No key combos needed.

<p align="center">
  <img src="docs/main-window.png" width="400" alt="DFU Button with a Mac connected, ready to send">
  <img src="docs/dfu-panel.png" width="400" alt="DFU panel: Open Apple Configurator, Exit DFU and Restart, or Erase and Restore">
</p>

## Install

Download the notarized DMG for the latest version, **1.4.1**, from [**Releases**](https://github.com/cmoranhbs/DFU-Button/releases/latest), and drag **DFU Button** to **Applications**. The DMG's **Licenses** folder has the license texts.

On first launch, a **setup checklist** shows anything that still needs your attention, such as approving the helper or installing Apple Configurator, with a button to fix each one. Reopen it any time from **Help → Setup Checklist**.

You need an Apple Silicon Mac running macOS 14 or later. The target can be an Apple Silicon Mac, connected by its [DFU port](https://support.apple.com/en-us/120694), or a USB-C iPad.

## Use

1. Connect the target with a USB-C cable. The app lists every connected device by name, and marks anything that isn't a Mac or iPad, such as a display or dock, as **Not supported**. With several Macs or iPads connected, click the one you want.
2. Press **DFU** and confirm with Touch ID.
   - The first time only, macOS asks you to allow DFU Button in **System Settings → General → Login Items & Extensions**.
3. Once the device is in DFU mode, the DFU panel (right) offers:
   - **Open Apple Configurator**
   - **Exit DFU and Restart**. Only that device is restarted.
   - **Erase and Restore…**. This needs Apple Configurator. It wipes the device and installs either the latest OS from Apple or an IPSW file you choose, after a 10-second countdown you can stop and a Touch ID check. Progress shows in the window, and **Help → Show Restore Log** opens the full output.

## Uninstall

First choose **DFU Button → Remove Privileged Helper…** from the menu bar. Then paste this into Terminal:

```bash
osascript -e 'quit app "DFU Button"' 2>/dev/null; sudo launchctl bootout system/io.github.cmoranhbs.DFUButton.daemon 2>/dev/null; sudo rm -rf "/Applications/DFU Button.app"; defaults delete io.github.cmoranhbs.DFUButton 2>/dev/null; rm -rf ~/Library/Logs/"DFU Button"; echo "DFU Button removed."
```

The command quits the app, unloads the helper, permanently deletes the app, and removes its preferences and restore logs. See [Uninstalling](https://github.com/cmoranhbs/DFU-Button/wiki/Uninstalling) for details.

## How it works

The app sends Apple's vendor-defined USB-PD "reboot to DFU" message through this Mac's USB-C port controller. This is the same private interface [macvdmtool](https://github.com/AsahiLinux/macvdmtool) uses, so a future macOS update could break it.

The hardware work runs in a small root helper registered with `SMAppService`:
- It only accepts `dfu` and `reboot` requests.
- It only accepts them from DFU Button signed by the same Developer ID team, and the app checks the helper's signature in return.
- Each request is confirmed with Touch ID first.

## Build

```bash
./build.sh
```

That makes an ad-hoc build. It asks for an admin password instead of using the helper.

```bash
VERSION=1.4 ./release.sh
```

That makes a signed, notarized DMG with a **Licenses** folder; the app also carries both licenses in `Contents/Resources`. It needs a Developer ID Application certificate and a `notarytool` keychain profile named `DFUButton`.

## License

MIT, except [`helper/dfu-helper.c`](helper/dfu-helper.c). That file is adapted from macvdmtool (© The Asahi Linux Contributors) and ThunderboltPatcher (© osy86), and stays under [Apache 2.0](helper/LICENSE-APACHE-2.0). Since 1.3.1, both license texts are included in the download: in the DMG's **Licenses** folder, and inside the app.

Full documentation is in the [**wiki**](https://github.com/cmoranhbs/DFU-Button/wiki). Not affiliated with Apple.
