# Verification and contribution guide

## Local checks

Run the following in a fresh checkout. None of these commands installs a driver, changes a queue, adds a login service or intentionally contacts a physical printer.

| Command | Coverage |
| --- | --- |
| `make check` | Swift tests with warnings treated as errors, formatting, property lists and shell syntax |
| `make thread-test` | The same test suite under Thread Sanitizer |
| `swift test -c release -Xswiftc -warnings-as-errors` | Optimized production code paths |
| `make preview` | Run the app's offline helper and render four offscreen window previews in `.build` |
| `make image-capture-test` | Use Apple's ImageCaptureCore with a synthetic local scanner |
| `make package` | Build universal executables, verify signatures, compare expanded payloads and check SHA-256 sums |

The standard tests use private temporary directories, simulated system actions, native IPP attributes, generated images and real loopback HTTP connections. The two-server integration test sends eSCL through the bridge to a simulated WS-Scan device. It verifies the requested crop and mode, returns a MIME attachment and reopens the resulting image. A separate test holds a transfer open until a cancellation request reaches the simulated printer. The raster tests cut generated JPEG, PNG and TIFF files inside their image data and keep the end of each file valid. For a TIFF with JPEG strips they drop, empty and exchange strips in a directory that stays well formed, and remove the tables that the strips share. They also put zeros into quantization tables, change the sample precision of a frame and of a strip, and convert a handmade JPEG with 12-bit samples. Handmade JPEGs in one tone carry the sampling factors that Image I/O itself never writes, on their own and as the strip of a TIFF whose directory gives the same factors, other ones or none. They change the values and the code lengths of Huffman tables that a JPEG and the strips of a TIFF use, without touching the image data. A PNG is inflated, given another filter byte in one scanline and compressed again. An uncompressed TIFF of a luminance with two color differences is written by hand for each pair of sampling factors, in strips, tiles and separate planes. Its pixels form a pattern in which no row or column repeats its neighbor, so a page whose rows start in the wrong place is told from a whole one. Handmade TIFF directories give a tag two values or none, point the width at a list of hundreds of numbers, list a strip that the image does not have and use tiles of sides that are no multiple of 16. Others give the resolution in inches, in centimeters or without a unit, which is also patched into the Exif data of a JPEG. Handmade JFIF headers and Exif segments are placed at the start of a JPEG, between its tables and its scan and after its image data, once and twice, and the same is done to the JPEG strip of a TIFF. A header is also placed behind another `APP0` segment and into a handmade JPEG with 12-bit samples, where Image I/O reports no density for it, and cut short before its density. Marked replies start one pixel before or after the selection, as the region or the media that the simulated scanner reports, and the converted page has to hold the marked pixels and no others. The simulated `launchctl` runs on a simulated clock, on which its queries can take time. It can fail single queries, keep reporting an agent that is still stopping, also behind a bootout that it reports as failed, and report a failed bootstrap for an agent that it loaded. A callback in its bootout stands for another tool that replaces, rewrites or removes the agent's definition and program while the agent stops: before a removal, before an installation replaces the files, and before a failed installation puts the previous ones back. The simulated launchd can also keep reporting an agent whose files were deleted. A simulated printer search installs an agent before it returns, as another command would during the search. Loopback listeners that answer for the same printer as a foreground bridge, as the login service of another user and as the current user's stand in for the process that holds the port while launchd reports the agent loaded. The interrupt tests send SIGINT and SIGTERM to the test process itself while a simulated agent is awaited or stopped. The save tests stand in for another writer while the scanner moves and while the page is synchronized to the disk. They append to an 8 MiB staging file, write over its start and its end, cut it short, give it a hard link in another folder and change its mode, and then check what was saved and what was left behind. They give the folder an access control list with inheritable entries, compare a file created there the plain way, and give the staging file an entry of its own. A hook at the end of the read-back stands for what happens during it. The staging name is given to another file, the file gets a hard link, another mode or a list entry, its first bytes are overwritten with a write and through a shared mapping, and the cancellation token is set. Replies whose `ScanData` holds text or another element beside the XOP reference, and tickets whose unit prefix starts with a digit, a hyphen or a period, have to be refused.

The Image Capture test is opt-in and requires a logged-in graphical macOS session. It publishes a uniquely named local-only scanner on an ephemeral port, opens only that synthetic device, requests a 150 dpi overview and then a 2 × 1 inch crop at 300 dpi. The image is received in memory. The test checks the 600 × 300 pixel result and withdraws the temporary service. It exercises Apple's client and the eSCL server independently of the real Canon firmware. Cancelling from Image Capture during a six-second synthetic acquisition on macOS 27.3 reached the bridge only after the page was delivered. The standard tests cover cancellation over a second connection.

Builds require Xcode and the macOS SDK. The package build uses Xcode's Swift 5.5 compatibility library for Big Sur. The signed executables are ad hoc builds. To review the payload without installation, run these commands from the repository root.

```sh
(cd dist && shasum -a 256 -c SHA256SUMS)
codesign --verify --strict --deep --all-architectures dist/G3010.app
lipo -archs dist/g3010
xcrun vtool -show-build dist/g3010
otool -L dist/g3010
pkgutil --payload-files dist/G3010-1.0.0.pkg
```

The last command can list virtual `._` metadata records. The package build expands the payload in a temporary directory, compares its complete contents against the staging directory and checks for installer scripts and stray files. A checksum manifest shipped alongside a package only verifies consistency with that manifest.

## Physical printer

**Unverified with this rewrite.** Use an expendable page with markings near each corner. Check the selected host before requesting any real output. Skip print steps when testing scanning alone.

1. Connect the printer and Mac to the same trusted LAN. Allow local network access on the Mac. Confirm Bonjour, LPD and WSD on the printer.
2. Run `dist/g3010 discover` and compare its result to the printer's network settings. For a renamed service, pass the printer's `.local` hostname with `--host`.
3. Run `dist/g3010 scan --list`. Confirm the carriage stays still and the expected resolutions and modes are reported.
4. Use **Scan to File…** with a fresh destination. Check A4 color JPEG at 150 dpi, US Letter grayscale PDF at 300 dpi, and a full-bed TIFF or PNG at 600 dpi. Check orientation, page edges, color channels and physical size. Confirm an existing output is preserved.
5. Run `dist/g3010 bridge run`. In Image Capture verify **Shared → Canon G3010 series**, overview, A4 availability and an offset crop. Cancel one scan. Image Capture sends its cancellation after the page has arrived, so expect the carriage to finish. Wait for the printer to settle, then start another. Stop the foreground bridge with Control-C.
6. If testing login startup, use **Install & Start**. Check `dist/g3010 bridge doctor`, log out and in, and repeat. For a hostname-based setup, verify the next job still succeeds after a normal DHCP address change. Use `dist/g3010 bridge uninstall` to remove the service.
7. Install Canon's G3000 driver separately. Use `dist/g3010 install --queue G3010_Check --dry-run`. Ensure the name is unused, then remove `--dry-run` and add `--test` only when ready to print one page. Check output, queue status, default printer and sharing in System Settings. A submitted job alone does not prove paper output.
8. After the job leaves the queue, run `dist/g3010 uninstall --queue G3010_Check --yes`. Verify unrelated printers, the Canon driver and any previously selected default remain unchanged.

## Contributing

Keep tests reproducible without a LAN printer. Add a synthetic fixture for new printer responses, with no real tokens, network identifiers or images. Keep all executable paths and system changes explicit. Include the tests you ran and note the architecture, macOS version and which steps used hardware. Use one Conventional Commit subject per independently testable change.
