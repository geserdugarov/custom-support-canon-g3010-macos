# How the Mac talks to the G3010

## Selecting a printer

`Bonjour.swift` resolves the default `Canon G3010 series._printer._tcp.local.` service with the system DNS-SD library. The resolver expects an LPD service on port 515 and accepts an absent, empty or `auto` remote queue. It parses the length-prefixed TXT data, validates the target and normalizes the UUID. A Bonjour timeout is bounded.

| Action | Selection order |
| --- | --- |
| Print setup | Explicit host, otherwise default Bonjour service |
| Direct scan | Explicit host, saved bridge host, selected CUPS queue, Bonjour |
| Bridge setup or foreground session | Explicit host, selected CUPS queue, Bonjour |
| Bridge repair | Validated host and UUID from the installed agent |

Providing `--queue` skips the saved bridge host. The app passes this option to scanning, bridge setup and diagnostics only for a custom queue in **Printing**. Clearing the field restores the default selection order and the default queue name for setup and removal. Queue lookup recognizes the G3010 DNS-SD URI or an LPD URI with remote queue `auto`. A missing queue or unavailable scheduler allows independent Bonjour scan discovery. A discovered UUID that conflicts with the selected DNS-SD queue stops selection. A queue chosen with `--queue` has to identify its printer. If it exists with any other kind of URI, selection stops instead of scanning whichever printer Bonjour finds. Under the default name such a queue is ignored.

The app's **Find** retains both the hostname and UUID. For manual configuration you can pass `--host HOST --uuid UUID` when you know the default service's identity. A bridge installed with a host alone gets its own UUID, which persists across repairs. The scanner resolves a `.local` name at the start of each job, then uses one private IPv4 address through retrieval and cancellation. No polling service is needed for DHCP changes. Explicit IPv4 addresses must be in the private or link-local ranges. USB, IPv6, public addresses and routed DNS names outside `.local` are outside this version's scope.

## Printing

The local CUPS scheduler exposes queue metadata over its Unix socket. The program reads IPP attributes for the URI, location, sharing state and queued jobs. The location field identifies a managed queue. If someone edits that field manually, the tool will refuse to change or delete the queue. The marker prevents accidental changes and provides no authentication.

Printing requires Canon's `/Library/Printers/PPDs/Contents/Resources/CanonIJG3000series.ppd.gz`. The G3000 filter supplies the native raster data. CUPS uses the UUID-bearing DNS-SD URI when available or `lpd://HOST/auto` otherwise. This relies on the G3010 accepting the G3000 renderer's output. The [Canon driver page](https://asia.canon/en/support/0101155813) describes the G3000.

`Printing.swift` passes one argument array to the system `lpadmin` tool, explicitly selecting the local scheduler. The program verifies the queue identity and sharing state afterward. Setting the default and submitting a test page happen only after verification. CUPS changes are separate operations. A failure after queue creation can leave the queue installed. Inspect it before retrying. This project does not remove a possibly in-use queue to recover from an error.

Deleting a queue also deletes its jobs. Removal therefore reads whether the queue accepts jobs, closes it with `cupsreject` and checks again that it is empty before `lpadmin -x`. A job sent in between is either refused or found by that second check. If removal does not finish, `cupsaccept` reopens a queue that accepted jobs before. A queue that already rejected jobs stays closed. [CUPS documents these commands and the deprecation of PPD-based drivers](https://www.cups.org/doc/man-lpadmin.html).

## Acquiring a page

The CLI and Image Capture bridge share the same Swift WS-Scan client. It sends SOAP 1.2 requests to `http://PRINTER:80/wsd/scanservice.cgi`. The address and the Canon queue conventions are device-specific compatibility assumptions.

1. **GetScannerElements** reads the flatbed dimensions, input colors, formats and the common horizontal and vertical resolutions. The CLI's `--list` ends here.
2. **CreateScanJob** asks for one page and sets [`MustHonor` on the resolution](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/resolution). When the printer returns [`DocumentFinalParameters`](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/documentfinalparameters), the client checks both resolution axes before retrieval. An omitted height equals the width. A scanner that cannot fulfill a [scan region](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/scanregion) reports the one it will use. The client accepts the selection or the whole input media around it, within one output pixel. The selection can also end before the unscanned strip described below. Any other region is another part of the page. Creation can be retried up to twice after explicit busy responses. A connection failure never triggers blind job creation.
3. **RetrieveImage** sends the numeric job identifier and XML-escaped token, preserving whitespace in the token. The client matches the SOAP XOP reference to a binary MIME attachment by Content-ID. The response has a 128 MiB limit and a five-minute transfer deadline.
4. **CancelJob** is attempted on an unusable job token, a resolution mismatch, a changed scan region, interrupted retrieval or missing attachment. It needs only the job number, which has to be a single [WS-Scan value from 1 through 2147483648](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/jobid). A reply with any other identifier names no job, so nothing is cancelled. If an interrupt arrives during the bounded creation request, the client waits for the job identifier so it can cancel the correct job.

The nominal platen is 216 × 297 mm. AirScan uses 2551 × 3508 units of 1/300 inch so the A4 preset fits. The bridge converts selection edges to the [WS-Scan coordinate system](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/scanregion), measured in thousandths of an inch. A pixel selection at 600 dpi stays in units of 1/600 inch until that conversion, so its odd edges are kept. It clips the nominal edge to the device's reported bed. Firmware may leave a narrow unscanned strip at the edge. The input media includes the offset of a crop. The platen's [minimum size](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/platenminimumsize) is the smallest document, so it limits that input media and not the selection. Output dpi and selection coordinates remain independent.

Image I/O decodes one supported raster. JPEG attachments must also end with the [end-of-image marker](https://www.w3.org/Graphics/JPEG/itu-t81.pdf#page=38). The converter uses the clipped ticket edges to identify and crop whole-media replies, including a one-pixel margin. A reply the scanner already cropped keeps the rounded length of the region. One of the two readings has to fit both axes. When both fit, a length equal to the media and not to the page selects the whole media, even where the offset rounds to no pixels. It rejects oversized images with ambiguous offsets. A reply can stop short of the far edge by the unscanned strip. It is rejected when an axis is short by more than a quarter inch, or by more than an eighth of a smaller selection. The client prefers a lossless printer format for PNG, TIFF and PDF when advertised. A scanner offering only JPEG cannot gain additional detail from conversion. Core Graphics creates one-page PDFs sized according to the output resolution. A CLI scan is committed to disk using an exclusive rename in the destination directory, unless an interrupt arrived before that rename.

See Microsoft's [WS-Scan operations](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/wsd-scan-service-operation-elements) and [MTOM image responses](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/retrieveimageresponse).

## Image Capture

The process binds IPv4 loopback before registering an A record and a `_uscan._tcp` record on the local-only DNS-SD interface. The listener speaks the subset of eSCL needed for one flatbed page.

| Operation | Behavior |
| --- | --- |
| GET `/eSCL/ScannerCapabilities` | Report the G3010 presets, formats and identity |
| GET `/eSCL/ScannerStatus` | Report pending, active and recent jobs |
| POST `/eSCL/ScanJobs` | Validate a ticket, reserve a job and return its location |
| GET `/eSCL/ScanJobs/{id}/NextDocument` | Acquire and return one page, then return 404 on subsequent reads |
| DELETE `/eSCL/ScanJobs/{id}` | Remove a pending job or signal cancellation of an active transfer |

Status and cancellation can proceed while a physical scan is blocked. Image Capture makes no use of it. On macOS 27.3 it sends nothing while `NextDocument` is pending, also once the response has started, and keeps that connection open. It deletes the job after the page has arrived and then reports the scan as cancelled. The printer therefore finishes a page that Image Capture discards. A direct scan from the app or CLI sends the printer its cancel request at once. A nonblocking file lock coordinates the CLI and bridge for the current user. A busy service returns HTTP 503 with a retry interval. There are at most 12 concurrent HTTP workers and 16 job records. A record expires five minutes after its last page request or change of state, so a client that was told to retry finds its job again. Status polls do not extend it. The bridge holds page bytes in memory while replying and retains only job metadata afterward.

The advertised profile is static for this model. Each acquisition checks the actual device capabilities. A visible service can outlive an offline printer. Use `bridge doctor` to distinguish local service health from printer connectivity. The listener requires port 8090 and supports one bridge per Mac at a time.

The installer unloads any previous agent and checks that the loopback port is free before installing the new one. Stop any foreground `bridge run` first, even if it uses the same printer UUID. `bridge start` unloads an agent it loaded if the service does not become ready. An agent that was already loaded is left as it is.
