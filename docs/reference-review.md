# Reference project review

The working tree of [canon-g3010-macos-compat](https://github.com/zeallaez/canon-g3010-macos-compat) identified itself as version 1.4.0. It was inspected as text for its public behavior, protocol choices, defaults and packaging approach. No program, package script, build recipe or Git hook from that tree was run. This review cannot certify the safety of that project, its downloads or a published binary.

| Observation in the reference | Decision in this implementation |
| --- | --- |
| The native build fetches server archives, applies patches and collects libraries from the build machine. The archive download step has no digest check. | Use the Apple SDK, system libraries and a Swift WS-Scan client. Build without network downloads. |
| Package scripts can create a queue, set a default printer and install a login service. | Install only the app and CLI. Make print setup, a default change, a real test page and login startup distinct choices. |
| Queue deletion is keyed by name. A bridge maintenance path can remove files and a container from an older setup. | Check a queue marker, transport and pending jobs. Only manage this project's two login-service files. Never clean up another project's installation. |
| The eSCL server starts a worker for each connection and keeps job records until a client deletes them. | Cap HTTP work and retained jobs, expire old jobs and coordinate CLI and GUI use of the scanner. |
| The bridge announces a loopback address using a network-visible service. | Publish the A record and AirScan service to the Mac's local DNS-SD interface only. |
| The scanner command passes its final output path to an external scanning program. | Reserve a private staging file and atomically publish a complete scan without replacing another file. |

The printer model, Bonjour service, G3000 PPD name, Canon option values, LPD queue, WSD path and platen conventions are compatibility inputs. The new Swift sources, test fixtures, vector artwork and build tools were developed independently. No Canon driver, source snapshot, downloaded scanner backend, prebuilt tool or patch from the reference repository is included.

The original project's reports of successful hardware use do not establish hardware compatibility for this rewrite. [Verification](verification.md) separates the local software tests from the physical-device checks.
