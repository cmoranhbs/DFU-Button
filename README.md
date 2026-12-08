<p align="center"><img src="docs/icon.png" width="128" alt="DFU Button icon"></p>

# DFU Button

One button to restart a USB-C-connected **Apple Silicon Mac or iPad** in **DFU mode**. No key combos needed.

<p align="center">
  <img src="docs/main-window.png" width="400" alt="DFU Button with a Mac connected, ready to send">
  <img src="docs/dfu-panel.png" width="400" alt="DFU panel: Open Apple Configurator, Exit DFU and Restart, or Erase and Restore">
</p>

## Install

Download the notarized DMG for the latest version, **1.5.2**, from [**Releases**](https://github.com/cmoranhbs/DFU-Button/releases/latest), and drag **DFU Button** to **Applications**. The DMG's **Licenses** folder has the license texts.

On first launch, a **setup checklist** shows anything that still needs your attention, such as approving the helper or installing Apple Configurator, with a button to fix each one. Reopen it any time from **Help → Setup Checklist**.

You need an Apple Silicon Mac running macOS 14 or later. The target can be an Apple Silicon Mac, connected by its [DFU port](https://support.apple.com/en-us/120694), or a USB-C iPad.

## Use

1. Connect the target with a USB-C cable. The app lists every connected device by name, and marks anything that isn't a Mac or iPad, such as a display or dock, as **Not supported**. With several Macs or iPads connected, click the one you want.
2. Press **DFU** and confirm with Touch ID.
   - The first time only, macOS asks you to allow DFU Button in **System Settings → General → Login Items & Extensions**.
3. Once the device is in DFU mode, the DFU panel (right) offers:
   - **Open Apple Configurator**
   - **Exit DFU and Restart**. Only that device is restarted.
   - **Erase and Restore…**. This needs Apple Configurator. It wipes the device and installs a fresh OS. It asks for Touch ID first, then counts down 10 seconds, which you can stop, then starts without another prompt. For the software, choose one of these:
     - any version Apple still signs for the model, downloaded by DFU Button from Apple itself. For Macs that's usually dozens of macOS versions, in a menu; for iPads, usually just the latest. The download resumes if the connection drops, reconnects if it's slow, and checks the checksum before anything is erased. Files are kept in **Downloads › DFU Button**, or a folder you choose in **Settings → General**.
     - the latest release, downloaded by Apple Configurator.
     - an IPSW file you choose.

     Progress shows in the window, you get a notification when it's done, and **Help → Show Restore Log** opens the full output.

A device that's in **recovery mode** gets its own panel, with **Restart**, **DFU Mode** and **Erase and Restore…**.

<p align="center">
  <img src="docs/recovery-panel.png" width="300" alt="Recovery panel: Open Apple Configurator, Restart, DFU Mode, Erase and Restore">
  <img src="docs/download-progress.png" width="300" alt="DFU Button downloading the signed iPadOS release before the restore">
</p>

### Jamf Pro

If you use Jamf Pro, add a read-only API client in **DFU Button → Settings → Jamf Pro**. For a device in DFU or recovery mode, the window then shows its name in Jamf Pro, serial number, model, enrollment and Activation Lock status, with a link to its record. The record shows the bypass code, which Jamf's API doesn't return. The client secret is kept in your keychain. See [Jamf Pro](https://github.com/cmoranhbs/DFU-Button/wiki/Jamf-Pro) in the wiki.

<p align="center"><img src="docs/jamf-card.png" width="300" alt="DFU panel with the Jamf Pro card: name, serial, enrollment, Activation Lock"></p>

### Updates

DFU Button checks GitHub once a day for a new release and shows a banner when there is one. Turn this off in **Settings → General**, or check by hand with **DFU Button → Check for Updates…**.

### Download folder

DFU Button keeps the software it downloads in **Downloads › DFU Button**. To use another folder, such as an external disk with more room, click **Choose…** in **Settings → General**. **Use Default** goes back to Downloads › DFU Button. Files already downloaded stay where they are.

## Uninstall

First choose **DFU Button → Remove Privileged Helper…** from the menu bar. Then paste this into Terminal:

```bash
osascript -e 'quit app "DFU Button"' 2>/dev/null; sudo launchctl bootout system/io.github.cmoranhbs.DFUButton.daemon 2>/dev/null; sudo rm -rf "/Applications/DFU Button.app"; defaults delete io.github.cmoranhbs.DFUButton 2>/dev/null; rm -rf ~/Library/Logs/"DFU Button" ~/Downloads/"DFU Button"; security delete-generic-password -s io.github.cmoranhbs.DFUButton.JamfPro >/dev/null 2>&1; echo "DFU Button removed."
```

The command does the following:
- quits the app and unloads the helper;
- permanently deletes the app;
- removes its preferences, restore logs and the IPSW files in Downloads › DFU Button, and the Jamf Pro secret from your keychain. If you chose another download folder, delete its IPSW files yourself. See [Uninstalling](https://github.com/cmoranhbs/DFU-Button/wiki/Uninstalling) for details.

## Network use

DFU Button only connects to the internet for these features:
- **The update check:** GitHub's releases API, once a day, and only if it's turned on.
- **Erase and Restore, when DFU Button downloads the software:** ipsw.me, for the list of signed releases, and Apple's servers, for the file itself.
- **The Jamf Pro lookup:** your own Jamf Pro server, if you've set it up.

Entering and leaving DFU mode works offline.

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
VERSION=1.5.2 ./release.sh
```

That makes a signed, notarized DMG with a **Licenses** folder; the app also carries both licenses in `Contents/Resources`. It needs a Developer ID Application certificate and a `notarytool` keychain profile named `DFUButton`.

## License

MIT, except [`helper/dfu-helper.c`](helper/dfu-helper.c). That file is adapted from macvdmtool (© The Asahi Linux Contributors) and ThunderboltPatcher (© osy86), and stays under [Apache 2.0](helper/LICENSE-APACHE-2.0). Since 1.3.1, both license texts are included in the download: in the DMG's **Licenses** folder, and inside the app.

Full documentation is in the [**wiki**](https://github.com/cmoranhbs/DFU-Button/wiki). Not affiliated with Apple.
