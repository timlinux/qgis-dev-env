<!--
SPDX-FileCopyrightText: 2026 Kartoza (Pty) Ltd <tim@kartoza.com>
SPDX-License-Identifier: MIT
-->

# Toolchain glossary

Every tool the devshell puts on `PATH`, in one-liner form — the same table
`qgis-dev explain` prints in the terminal (they're generated from the exact
same file, [`lib/tools.md`](https://github.com/timlinux/qgis-dev-env/blob/main/lib/tools.md),
so they can't drift apart).

```bash
qgis-dev explain
```

--8<-- "lib/tools.md"

Where each tool comes from — which nixpkgs list in `flake.nix` it's
declared in — is covered in [The flake](../internals/the-flake.md); this
page is the *what does it do*, not the *where does it come from*.
