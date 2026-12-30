# Notices

G3010 for Mac is independent of Canon. Canon and PIXMA are names of Canon products. Obtain the [G3000 CUPS driver](https://asia.canon/en/support/0101155813) directly from Canon under its terms. This repository and its packages contain no Canon driver, PPD, printer filter, icon or firmware.

The feature reference was [zeallaez/canon-g3010-macos-compat](https://github.com/zeallaez/canon-g3010-macos-compat), published under MIT by zeallaez and contributors. The [reference review](docs/reference-review.md) records the compatibility inputs and design differences. The new implementation does not link to SANE or bundle sane-airscan. The [sane-airscan WS-Scan implementation](https://github.com/alexpevzner/sane-airscan/blob/master/airscan-wsd.c) was consulted for device interoperability details alongside [Microsoft's WS-Scan documentation](https://learn.microsoft.com/en-us/windows-hardware/drivers/image/wsd-scan-service-operation-elements).

The app package uses Apple's Swift runtime support for earlier macOS releases, staged by the toolchain's `swift-stdlib-tool`. Apple software and other third-party components remain subject to their respective terms.
