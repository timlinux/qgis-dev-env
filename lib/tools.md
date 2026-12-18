<!--
SPDX-FileCopyrightText: 2026 Kartoza (Pty) Ltd <tim@kartoza.com>
SPDX-License-Identifier: MIT
-->

<!--
Single source of truth for "what does each tool in this devshell do" —
rendered in the terminal by `qgis-dev explain` and embedded verbatim into
docs/reference/toolchain.md (via pymdownx.snippets), so the two can never
drift apart. Keep each "Does" cell a one-liner; longer explanations belong
in the handbook pages that link here, not in this table.
-->

## Build & link

| Tool | Does |
|---|---|
| **cmake** | Generates the Ninja build files from QGIS's `CMakeLists.txt` |
| **ninja** | Fast parallel build executor — compiles QGIS |
| **ccache** | Caches compiled objects by content hash, so rebuilding unchanged code is near-instant |
| **mold** | Modern linker; opt-in via `qgis-dev linker mold` for faster incremental links (default is the toolchain's own linker, matching the upstream QGIS flake build) |
| **pkg-config** | Finds libraries for CMake's `find_package`/feature probes |
| **gdb** | C++ debugger — wired into Neovim's DAP and Qt Creator's debug UI |

## Code intelligence

| Tool | Does |
|---|---|
| **clangd** | C/C++ language server: completion, go-to-definition, live diagnostics, reads `build/compile_commands.json` |
| **clang-format** | Formats C++ to QGIS's exact pinned style (v21) — touched lines only by default |
| **clang-tidy** | Lint + QGIS identifier-naming checks, same v21 pin as CI |
| **basedpyright** | Python/PyQGIS type checker and language server |
| **ruff** | Fast Python linter/formatter |
| **universal-ctags** | Supplementary tag index (SIP, CMake, shell) for jump-to-definition where LSP doesn't reach |
| **neocmakelsp** | Language server for `CMakeLists.txt` editing |
| **nixd** | Language server for the sidecar's `flake.nix` |
| **bash-language-server** | Language server for `lib/tasks.sh` and friends |
| **lua-language-server** | Language server for the Neovim config (`overlay/nvim.lua`) |
| **yaml-language-server** | Language server for CI/config YAML |

## QA & profiling

| Tool | Does |
|---|---|
| **valgrind** | Memory-error detector — `qgis-dev qa memcheck` |
| **heaptrack** | Heap allocation profiler — `qgis-dev qa heaptrack` |
| **cppcheck** | Static analysis — `qgis-dev qa cppcheck` |
| **perf** | Linux CPU sampling profiler |
| **hotspot** | Graphical viewer for `perf` traces — `qgis-dev qa perf` |
| **massif-visualizer** | Graphs Valgrind Massif heap profiles |
| **kcachegrind** | Visualises Callgrind traces — `qgis-dev qa callgrind` |
| **gammaray** | Live Qt object/signal/property inspector — `qgis-dev qa gammaray` |

## Editors

| Tool | Does |
|---|---|
| **Neovim** (nix-vim) | The standard editor — full `<leader>p` task menu, DAP debugging, LSP, formatting |
| **Qt Creator** | Optional full C++ IDE — one generated CMake preset, no kit wizard, Build/Run work instantly |
| **Visual Studio Code** | Optional editor — CMake Tools + clangd, workspace settings regenerated each launch |
| **Qt Designer / Linguist / Assistant** (qttools) | `.ui` file editing, translation files, Qt help browser |

## Docs & reporting

| Tool | Does |
|---|---|
| **doxygen** | Generates QGIS's API documentation — `qgis-dev docs` |
| **graphviz** | Renders the class/collaboration diagrams inside those docs |
| **gnuplot** | Build-time trend graphs — `qgis-dev stats --graph`, `qgis-dev report` |
| **mkdocs** + **Material** | Builds this handbook |

## Sidecar tooling

| Tool | Does |
|---|---|
| **bats** | Tests the sidecar's bootstrap/isolation logic |
| **shellcheck** | Lints the sidecar's shell scripts |
| **gitleaks** | Secret-scanning pre-commit hook |
| **reuse** | SPDX/licence header compliance checking |
| **chafa** | Renders the Kartoza mark in the `nix develop` activation banner |
| **jq** | Parses JSON for the VS Code extension-sync script |
| **power-profiles-daemon** | CPU performance-mode control — `qgis-dev perf` |
