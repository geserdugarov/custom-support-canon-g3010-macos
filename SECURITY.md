# Security and privacy

## What runs

The source build calls the local Apple toolchain. There is no network bootstrap, package dependency resolver for external libraries, shell evaluation of printer responses or downloaded backend. The app starts its own CLI by absolute path. Queue management uses the system CUPS library, `/usr/sbin/lpadmin`, `/usr/sbin/cupsreject`, `/usr/sbin/cupsaccept` and `/usr/bin/lp`. Login-service changes go through `/bin/launchctl` in the signed-in user's GUI session.

The installer contains no scripts. Creating an unshared CUPS queue, changing the default, printing a test page, acquiring a page and installing a login service are separate actions. The software never asks for printer administrator credentials. Leave Gatekeeper and System Integrity Protection enabled.

## Network and document exposure

- Use a trusted LAN. Bonjour names and UUIDs are routing information. Another device on the same network can advertise a conflicting name. Verify the destination before printing sensitive material.
- LPD on TCP 515 and WS-Scan over HTTP on TCP 80 are unencrypted. The WS-Scan client resolves a private or link-local IPv4 address, refuses redirects and authentication challenges, uses an ephemeral session and bounds response sizes. An HTTP request can still expose document data to devices on its path.
- The optional eSCL listener binds to `127.0.0.1:8090`. The app uses local-only DNS-SD publication. Requests with browser-origin headers or an unrelated Host are rejected. The login service adds the numeric ID of its user to the capabilities reply, so that a command can tell it from another bridge on the same port. **Other local applications and users can still request scans.** The protocol provides no local account authentication. Stop or remove the service when you do not need it.
- The app sends no telemetry. The CLI uses owner-only files and refuses to overwrite existing paths. A scan has mode 0600 and no access control list entry, also in a folder that passes its entries on to new files. Choose a local folder if your Desktop or Documents folder is synchronized to the cloud. A forced shutdown can leave a private `.g3010-*.partial` file beside the output.
- The login service keeps no permanent document spool. The per-user temporary lock files for the flatbed, the agent and each queue name are empty. CUPS can retain job history and spool files according to system policy.

## Changes and removal

| Item | Location | Removal |
| --- | --- | --- |
| Managed printer | Local CUPS queue, default name `Canon_G3010` | `g3010 uninstall --yes` |
| Agent definition | `~/Library/LaunchAgents/local.g3010.airscan.plist` | `g3010 bridge uninstall` |
| Agent executable | `~/Library/Application Support/G3010/g3010` | `g3010 bridge uninstall` |
| Package payload | `/Applications/G3010.app` and `/usr/local/bin/g3010` | Remove only those installed items |
| Canon driver | Installed separately by the user | Follow Canon's instructions |

An existing agent with an unfamiliar definition or unexpected file type is left alone, also where its files change while the agent is being stopped for removal, installation or repair. Deleting the two files by hand does not stop a running agent. `g3010 bridge uninstall` and `g3010 bridge status` then report that launchd still holds the service, with the command that stops it, and do not call it absent. Replacing the app leaves an installed agent's private executable unchanged until you reinstall or run `g3010 bridge doctor --repair`.

## Reporting a problem

Share the macOS version, app version, printer model, steps and the error text. Review `g3010 doctor --offline` output before sharing. Omit hostnames, network addresses, UUIDs, usernames, document names and page contents. Use private vulnerability reporting on the hosting service when available. Avoid attaching print spools, scan images or raw network traces.
