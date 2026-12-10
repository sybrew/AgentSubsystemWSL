---
name: project-licensing
description: Maintain AgentSubSystem's MIT source notices and check which license texts ship in its Windows releases.
license: MIT
---

# Project licensing

Use the copyright holder and grant in the repository's `LICENSE`. Mark project-owned source, build scripts and the release workflow with an SPDX copyright notice and `SPDX-License-Identifier: MIT`. Preserve the original year on existing work. Tests need no individual notice.

Use the file format's comment syntax. Keep interpreter directives and XML declarations first, and preserve encoding and line endings. Plain JSON and binary assets take their licensing information from accompanying notices.

Keep the provenance and license of bundled third-party material with the files. The two GitHub icons have their own notice in `assets/Octicons-LICENSE.txt`. Launcher icons read from an installed application belong to that vendor.

When changing release contents, run `python -B tests/Test-Release.py` from the repository root. Check that the source and portable archives contain the project license and third-party notices. The Windows build also compares the MSI payload with the portable archive and checks the setup EXE's embedded MSI.
