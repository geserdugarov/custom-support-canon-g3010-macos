# G3010 for Mac

[How it works](docs/architecture.md) · [Verification](docs/verification.md) · [Security](SECURITY.md)

Print and scan over Wi-Fi with a Canon PIXMA G3010 series printer. Use the **G3010** Mac app, the **g3010** command, or the optional scanner service for **Image Capture**. This is an independent compatibility project.

**What has been tested** — On an Apple silicon Mac running macOS 27.3, Apple's ImageCaptureCore discovered a local test scanner, previewed a synthetic page and received a cropped image. Automated tests also exercise a simulated WS-Scan printer and CUPS operations. This implementation still needs a print and a scan on a physical G3010. See the [hardware checklist](docs/verification.md#physical-printer).

## Start from source

Use a Mac with Xcode 16 or newer, Swift 6 and the macOS SDK. The universal build targets macOS 11 and later on Apple silicon and Intel. The build uses the local Apple toolchain and has no remote package dependencies.

```sh
make check
make native
open dist/G3010.app
```

The app runs directly from `dist`. No administrator access is needed to build it or scan. Allow local network access if macOS asks. Connect the Mac and printer to the same trusted network, then choose **Find** or enter the printer’s private IPv4 address or `.local` name. A hostname follows DHCP changes. A numeric address remains fixed.

| Goal | In the app | What changes |
| --- | --- | --- |
| Scan a page | **Scan → Check Scanner**, then **Scan to File…** | Saves a new file at the chosen path |
| Print from Mac apps | **Printing → Preview**, then **Set Up Printer** | Creates or updates one unshared CUPS queue |
| Scan from Image Capture | **Image Capture → Install & Start** | Installs a per-user login service |
| Check the installation | **Diagnostics → Check Mac** | Reads local settings offline |

### Scan

Place the page face down and close the lid. Choose A4, US Letter or the full glass, color or grayscale, and 150, 300 or 600 dpi. The app and CLI save one page per scan as JPEG, PNG, TIFF or PDF. The default is A4 color at 300 dpi. Choose a new filename each time. Existing documents are protected, including files created while a scan is in progress.

Scanning uses the printer's WS-Scan service. It needs no Canon driver, Homebrew, SANE, Docker, USB connection or printer administrator password. Enable WSD on the printer if checking the scanner fails. Canon lists its [default LAN settings](https://ij.manual.canon/ij/webmanual/Manual/All/G3010%20series/EN/NTR/ntr_n_01_01.html) and explains how to [find the printer's IP address](https://ij.manual.canon/ij/webmanual/Manual/All/G3010%20series/EN/NTR/ntr_n_01_04.html).

### Print

Install [Canon’s G3000 CUPS driver](https://asia.canon/en/support/0101155813) directly from Canon. Canon lists the **G3000** for that driver. Its use with a G3010 is unofficial. Preview checks for the installed PPD and reports missing prerequisites without changing CUPS. The print queue uses the G3000 renderer and network LPD, with A4 plain paper, normal quality, color and one-sided output.

Setup preserves the existing default unless you select **Make this the default printer**. macOS can keep another default, such as the printer last used on this network. Setup then reports which printer stays the default and which setting selects it. A test page is also opt-in. macOS may request authorization to manage printers. If the queue name belongs to another setup, choose a new name. Avoid moving pending jobs between queues.

### Image Capture

After **Install & Start**, open Image Capture and select **Canon G3010 series** under **Shared**. A preview or a scan can move the carriage. The optional login service runs independently of the G3010 window. **Stop** lasts until the next login or manual start. **Remove…** also removes the login item. Cancelling in Image Capture discards the page, but the printer can finish it first. A scan started in the G3010 window sends the printer a cancel request at once.

Discovery and the AirScan listener stay on this Mac. Other local processes and accounts can access the scanner while it runs. Traffic between the Mac and the printer uses unencrypted LAN protocols. Use direct scans when you do not want a background service. See [security and privacy](SECURITY.md).

## Terminal

After `make native`, use `dist/g3010`. After package installation use `g3010` or `/usr/local/bin/g3010`. View all options with `--help`.

```sh
dist/g3010 doctor --offline
dist/g3010 discover
dist/g3010 scan --host pixma.local --list
dist/g3010 scan --ip 192.168.1.50 --mode gray --paper letter --resolution 600 --output page.pdf
dist/g3010 install --dry-run
dist/g3010 install --queue Canon_G3010 --test
```

The last command configures printing and sends one real test page. Omit `--test` to skip printing. Use `--default` only if you want to change the default printer. Supply `--host` to use a fixed LPD destination when Bonjour discovery fails. Control-C stops the setup once the running CUPS tool has ended, and the message says how far it got.

For a foreground Image Capture session run `dist/g3010 bridge run --host pixma.local` and press Control-C to stop. To start the service at login instead, run these commands as the signed-in user.

```sh
dist/g3010 bridge install --host pixma.local
dist/g3010 bridge status
dist/g3010 bridge doctor
```

Use `bridge start` and `bridge stop` to control a saved service. Every bridge uses port 8090, so stop a foreground `bridge run` before you start the service. `bridge start`, `bridge status` and `bridge doctor` say so when another bridge answers in place of the login service. After upgrading the app, `bridge doctor --repair` replaces the service executable with the current one, preserves the saved printer identity, restarts it and checks both endpoints. Control-C during `bridge install`, `bridge start` or a repair puts the previous service back before the command ends. `bridge stop` and `bridge uninstall` finish first. A plain `doctor` never repairs anything. No diagnostic command starts a physical scan.

## Remove

Printing and Image Capture are independent. Run only the commands for the parts you installed, before removing the app.

```sh
dist/g3010 uninstall --dry-run
dist/g3010 uninstall --yes
dist/g3010 bridge uninstall
```

Pass the same `--queue NAME` used during setup if you changed it. Queue removal requires the project's marker, a recognized transport and an empty queue. It stops the queue accepting new jobs before it checks that and deletes the queue. A removal that fails or is interrupted reopens the queue. It leaves Canon's driver in place. If you changed your default printer, select the desired default in System Settings. If the login service's files were deleted by hand while it was running, `bridge uninstall` says that launchd still holds it and prints the `launchctl bootout` command that stops it.

A standalone app can be moved to the Trash. The package places `G3010.app` in `/Applications` and the CLI at `/usr/local/bin/g3010`. Remove those two items if you installed that package and no longer need them.

## Build and inspect a package

```sh
make package
(cd dist && shasum -a 256 -c SHA256SUMS)
```

The package contains the app and CLI. It has no installer scripts and never contacts the printer. The app is also available as a ZIP. A clean Git checkout adds a source ZIP from the current commit. Packaging local changes removes a source ZIP of the same version that an earlier build left in `dist`. The executables carry local ad hoc signatures. The package has no Developer ID signature or notarization. Checksums verify file integrity against a trusted manifest. Build from reviewed source if macOS blocks a downloaded build.

[Architecture and limitations](docs/architecture.md) · [Tests and contribution guide](docs/verification.md) · [Reference project review](docs/reference-review.md) · [Notices](NOTICE.md)
