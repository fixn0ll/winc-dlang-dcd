# Winc D (DCD LSP) Plugin

Native **D2** code plugin (`fixn0ll.dlang-dcd`) for **Winc** (`>=0.4.0`) — **Windows, Linux, and macOS** (`x64` and `arm64`), zero Python dependency.

## Features

- **DCD LSP (`dcd-server --lsp`)** set as default (`auto: true`) with `dub.json` / `dub.sdl` root detection.
  - Installs the latest release from [`dlang-community/DCD`](https://github.com/dlang-community/DCD/releases/latest) into `~/.local/bin` via Winc's install button, **D: Download / Update DCD LSP**, or optional opt-in `autoDownloadDcd`.
  - On Windows ARM64, selects the upstream `windows-x86_64` release of DCD / `serve-d` (runs via Windows 11 ARM64 emulation since upstream releases do not publish Windows ARM64 zips yet).
  - On Windows, compiles a tiny native D `dcd-server.exe` stdio proxy that fixes four upstream DCD v0.19.6 Windows LSP issues:
    1. Binary-mode stdio serialization (prevents `Missing Content-Length` / `JSONException` crashes when pipelined messages cross the 4096-byte `FILE*` buffer boundary).
    2. Outbound `file:///C:/...` → `file://C:/...` URI rewrite (fixes `uriToPath` leading-slash bug that breaks `dscanner` spawning with `ERROR_DIRECTORY`).
    3. Inbound `file://C%3A%5C...` → `file:///C:/...` URI normalization (fixes Go-to-Definition and Find References in Winc).
    4. Stdlib `-I` injection via `dcd-stdlib.txt` and suppression of the false-positive `DCD could not locate the D standard library` popup.
  - `--self-test` verifies that the embedded Windows proxy source compiles cleanly (`dmd -o-` / `ldc2 -o-`).
- **Optional `serve-d` LSP** (`auto: false`) — switchable in **Settings → Language Servers** and installable via **D: Download / Update serve-d LSP**.
- **Live project auto-configuration** — automatically discovers static fallback import paths (`dub.json` and `dub.sdl` `importPaths`/`sourcePaths`, `dub.selections.json`, local DUB cache, and DMD/LDC stdlib from `sc.ini` / `dmd.conf`), `dscanner` (`dscanner.ini` or `.dscanner.ini`), and `dfmt` without running `dub` or touching the network, merges them into `.winc/config.json` while preserving user edits (`importPaths`, disabled/custom `dscanner` and `dfmt` entries), auto-generates a compiler-aware `.winc/run.json` `debug` entry for executable DUB projects (respecting `compiler`, `dubConfiguration`, `dubBuildType`, and `skipRegistry`), watches DUB manifests and D-Scanner configs for changes, prompts to restart DCD LSP after updates, and adds `.winc/` to `.git/info/exclude` (never committed). Run **D: Configure Project for DCD** explicitly to invoke `dub describe` (honoring `skipRegistry`, with no silent network retry).
- **Formatting (`dfmt`)**, **Linting (`dscanner`)**, **Debugging (`lldb-dap` / `lldb-vscode`)**, and **22 D2 snippets** (`snippets/d.json`).
- **Build / Run / Clean / Init commands**:
  - Smart Run (`Ctrl+Alt+N` / toolbar ▶ — runs `dub run` for executables, `dub test` for libraries, `rdmd` for standalone files including files opened without a folder)
  - Explicit `rdmd` single-file runner
  - `dub build` / `dub test` / `dub run` / `dub clean` with configurable `compiler` (`dmd` / `ldc2`), `dubConfiguration` (`--config`), `dubBuildType` (`--build`), and `skipRegistry` (`--skip-registry=all`)
  - `dub init` and Windows **D: Rebuild Windows DCD Proxy** (`--reinstall-proxy`)

## Requirements

- **Winc** `>=0.4.0`
- For building/running D code: `dmd` or `ldc2` and `dub` (and `rdmd` for single-file execution).
- Optional tools (discovered automatically on `PATH`, `~/.local/bin`, or DUB cache): `dcd-server`, `serve-d`, `dfmt`, `dscanner`, `lldb-dap` / `lldb-vscode`.
- On Windows, compiling the `dcd-server.exe` stdio proxy during DCD installation requires `dmd` or `ldc2` on `PATH`.

## Data, Files, and Network

- **Files read:**
  - Project manifests and configs: `dub.json`, `dub.sdl`, `dub.selections.json`, `dscanner.ini`, `.dscanner.ini`.
  - Compiler configuration for stdlib discovery: DMD/LDC `sc.ini` (Windows) and `dmd.conf` (Linux/macOS, including `/etc/dmd.conf`).
  - Existing `<project>/.winc/config.json`, `<project>/.winc/run.json`, `<project>/.git` (for worktree/submodule detection with `HEAD` verification), and `<project>/.git/info/exclude` before merging updates.
  - Network/UNC/NT/device paths (`\\host\share`, `//host/share`, `\\?\UNC\...`, `\??\...`, `\\.\...`) referenced in untrusted project manifests or `.git` files are rejected before any filesystem check unless strictly inside the project root or DUB package cache.
  - Local executable discovery on `PATH`, `~/.local/bin/`, and the DUB package cache (`$DUB_HOME/packages`, `%LOCALAPPDATA%\dub\packages`, `~/.dub/packages`) for `dcd-server`, `serve-d`, `dscanner`, `dfmt`, `dub`, `dmd`, `ldc2`, and `rdmd`.
- **Files written:**
  - `<project>/.winc/config.json` — merged `importPaths`, `dscanner`, and `dfmt` settings (when `autoConfigureProject` is enabled using static fallback paths only, or when **D: Configure Project for DCD** is run explicitly to invoke `dub describe`). Existing user-configured `importPaths` outside DUB cache roots, custom paths, and `enabled: false` overrides are preserved; refreshes prune only outdated versions of re-discovered DUB cache packages so subpackage import paths discovered by `dub describe` (such as `vibe-d:http`) survive automatic refreshes.
  - `<project>/.winc/run.json` — `debug` launch entry for executable DUB projects (only when not already defined by the user).
  - `<project>/.git/info/exclude` — appends `.winc/` locally so machine-specific paths are not committed (when `autoGitExcludeWinc` is enabled).
  - `~/.local/bin/` — stores downloaded/installed `dcd-server`, `dcd-client`, `dcd-stdlib.txt`, `serve-d`, `dfmt`, `dscanner`, and (on Windows) the compiled `dcd-server.exe` proxy **only** when explicitly invoked via commands/install button (or when the user enables `autoDownloadDcd`).
  - On Windows, installing tools may add `~/.local/bin` to the user `PATH` environment variable in `HKCU\Environment`.
- **Network access:**
  - **No telemetry, no analytics, and no project code is ever uploaded.**
  - External network requests happen **only** when you click Winc's install button, run an explicit command, or opt into `autoDownloadDcd: true`:
    - `https://api.github.com/repos/dlang-community/DCD/releases/latest` and its GitHub Releases asset download URL.
    - `https://api.github.com/repos/Pure-D/serve-d/releases/latest` and its GitHub Releases asset download URL.
    - The DUB registry (via `dub`) when running **D: Install / Update dfmt & dscanner**, or when running explicit DUB commands (**D: Configure Project for DCD**, **D: DUB Build/Test/Run**, **D: Run (Smart)**) with `skipRegistry` disabled. Automatic configuration never runs `dub`.
- **Prebuilt binaries:**
  - Compiled cleanly from `plugins/dlang-dcd/src/winc_dlang_plugin.d` across all 6 targets (`windows-x64`, `windows-arm64`, `linux-x64`, `linux-arm64`, `macos-x64`, `macos-arm64`) by GitHub Actions using LDC 1.43.0 ([`../../.github/workflows/release.yml`](https://github.com/fixn0ll/winc-dlang-dcd/blob/main/.github/workflows/release.yml)).

## CLI Helpers

- `winc-dlang-plugin --install-dcd [--force]`
- `winc-dlang-plugin --install-serve-d [--force]`
- `winc-dlang-plugin --install-tools [--force]`
- `winc-dlang-plugin --reinstall-proxy` *(Windows)*
- `winc-dlang-plugin --dub <build|test|run|clean> <dir> [--compiler dmd|ldc2] [--config <name>] [--build <type>] [--skip-registry=all]`
- `winc-dlang-plugin --run <file> [--compiler dmd|ldc2] [--config <name>] [--build <type>] [--skip-registry=all]`
- `winc-dlang-plugin --setup <dir> [--force] [--no-git-exclude] [--compiler dmd|ldc2] [--config <name>] [--build <type>] [--skip-registry=all]`
- `winc-dlang-plugin --dub-init <dir>`
- `winc-dlang-plugin --print-import-paths <dir>`
- `winc-dlang-plugin --self-test`

## License

MIT — see [LICENSE](LICENSE).
