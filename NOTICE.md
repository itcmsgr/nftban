# NOTICE

**Project:** NFTBan — Open-source Linux IPS and nftables firewall manager  
**Website:** https://nftban.com

Copyright © 2024-2026 Antonios Voulvoulis.

This product includes software developed by contributors to the **nftban** project.  
The **Core** is licensed under the **Mozilla Public License 2.0 (MPL-2.0)**. See `LICENSE` for details.  
Commercial **Pro** components are licensed under the **nftban Pro Commercial License Agreement**.

---

## Trademarks

“nftban”, the nftban wordmark, and the nftban logo are trademarks of **NFTBAN Project / Antonios Voulvoulis**.  
No trademark rights are granted by the software license. See `TRADEMARK.md`.  
All branding, marks, and graphical assets located in `/branding` are subject to the terms of `TRADEMARK.md` and the nftban Brand Guide.

Where third-party open-source components are used, their licenses and notices are included in source headers or the package metadata as applicable.

---

## Third-Party Artwork Notice

This project includes the **Tux penguin** image originally created by **Larry Ewing** using **The GIMP**.  
Permission to use and/or modify the image is granted provided that credit is given to Larry Ewing and The GIMP if requested.  
The Tux image is used here solely for identification and representation of Linux-related functionality and does **not** imply any affiliation or endorsement by the **Linux Foundation**, **Linus Torvalds**, or any related organization.

The inclusion of the Tux figure in the nftban logo follows the creator’s terms and attribution requirements.  
See `branding/README.md` for further details on artwork attribution and logo composition.

---

## Third-Party Data Notice

**DB-IP Lite.** The default GeoIP database is **DB-IP Lite** (IP to Country), licensed under the
**Creative Commons Attribution 4.0 International** licence (CC BY 4.0,
https://creativecommons.org/licenses/by/4.0/).

> IP Geolocation by DB-IP: https://db-ip.com

NFTBan does not ship this database. Each host downloads it from `download.db-ip.com` and unpacks
it; NFTBan does not change its content. Anyone who shares results that contain this data must keep
the attribution above.

Other data sources are listed in `CREDITS.md`; the terms of each provider apply.

---

## Third-Party Project References

- **Fail2Ban** is a registered trademark of Cyril Jaquier and contributors.  
  nftban is an independent project and is **not affiliated with, endorsed by, or derived from Fail2Ban**, although it may offer functional compatibility or conceptual inspiration in the area of adaptive banning and firewall management.

- **nftables** is a subsystem of the Linux kernel and a descriptive name associated with the **Linux Foundation**.  
  nftban integrates with nftables as a management and automation layer but is **not affiliated with or endorsed by the Linux Foundation, Linus Torvalds, or the nftables maintainers**.

- **Linux** is a registered trademark of Linus Torvalds.  
  nftban is developed for Linux systems but is **not endorsed by or officially associated with Linus Torvalds or the Linux Foundation**.

- **The GIMP** is a registered trademark of the GIMP Development Team.  
  Mentioned here solely for attribution regarding the creation of the original Tux artwork.

---

## License Summary

- **Core:** Licensed under **MPL-2.0**.  
- **Pro Components:** Licensed under the **nftban Pro Commercial License Agreement**.  
- **Documentation:** NFTBan-authored documentation is licensed under **MPL-2.0**, the same
  licence as the source it documents. Operators may redistribute package documentation,
  examples, operational guides and derived deployment material without a second copyright
  regime. Third-party or derived documentation retains its own upstream licence and is
  never silently relicensed — see the exceptions below.
- **Brand Assets:** All rights reserved. See `branding/README.md` and `TRADEMARK.md`.
- **Documentation exceptions (third-party / derived, NOT MPL-2.0):**
  - `.github/CODE_OF_CONDUCT.md` — adapted from the Contributor Covenant v2.1, licensed
    **CC-BY-4.0**; the upstream text retains its own licence and attribution.
  - `branding/logo/nftban-logo.png` — incorporates the **Tux** penguin by **Larry Ewing**
    (The GIMP), used under the creator's attribution terms. See the Third-Party Artwork
    Notice above.
- **SPDX Identifiers:** See `SPDX-HEADERS.md` for headers required in all source files.

---

© 2024-2026 Antonios Voulvoulis <contact@nftban.com>.
NFTBan Core and NFTBan-authored documentation are licensed under the Mozilla Public
License 2.0 — see `LICENSE`. Trademarks and brand assets are reserved and governed
separately — see `TRADEMARK.md`.
