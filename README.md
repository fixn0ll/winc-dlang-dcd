# Winc D (DCD LSP) Plugin

Native **D2** code plugin (`fixn0ll.dlang-dcd`) for **Winc** (`>=0.4.0`) — **Windows, Linux, and macOS**, zero Python dependency.

## Features

- **DCD LSP (`dcd-server --lsp`)** set as default (`auto: true`) with `dub.json` / `dub.sdl` root detection.
  - Automatically downloads the latest release from [`dlang-community/DCD`](https://github.com/dlang-community/DCD/releases/latest) into `~/.local/bin`.
  - On Windows, compiles a tiny native D `dcd-server.exe` stdio proxy that fixes four upstream DCD v0.19.6 Windows LSP issues:
    1. Binary-mode stdio serialization (prevents `Missing Content-Length` / `JSONException` crashes when pipelined messages cross the 4096-byte `FILE*` buffer boundary).
    2. Outbound `file:///C:/...` → `file://C:/...` URI rewrite (fixes `uriToPath` leading-slash bug that breaks `dscanner` spawning with `ERROR_DIRECTORY`).
    3. Inbound `file://C%3A%5C...` → `file:///C:/...` URI normalization (fixes Go-to-Definition and Find References in Winc).
    4. Stdlib `-I` injection via `dcd-stdlib.txt` and suppression of the false-positive `DCD could not locate the D standard library` popup.
  - `--self-test` verifies that the embedded Windows proxy source compiles cleanly (`dmd -o-`).
- **Optional `serve-d` LSP** (`auto: false`) — switchable in **Settings → Language Servers** and installable via **D: Download / Update serve-d LSP**.
- **Live DUB auto-configuration** — detects workspace + DUB `importPaths`, DMD/LDC stdlib (`sc.ini` / `dmd.conf`), `dscanner` (`dscanner.ini` or `.dscanner.ini`), and `dfmt`, merges them into `.winc/config.json`, auto-generates a compiler-aware `.winc/run.json` `debug` entry for executable DUB projects (respecting `compiler`, `dubConfiguration`, and `skipRegistry`), watches DUB manifests and D-Scanner configs for changes, prompts to restart DCD LSP after updates, and adds `.winc/` to `.git/info/exclude` (never committed).
- **Formatting (`dfmt`)**, **Linting (`dscanner`)**, **Debugging (`lldb-dap` / `lldb-vscode`)**, and **22 D2 snippets** (`snippets/d.json`).
- **Build / Run / Clean / Init commands**:
  - Smart Run (`Ctrl+Alt+N` / toolbar ▶ — runs `dub run` for executables, `dub test` for libraries, `rdmd` for standalone files)
  - Explicit `rdmd` single-file runner
  - `dub build` / `dub test` / `dub run` / `dub clean` with configurable `compiler` (`dmd` / `ldc2`), `dubConfiguration` (`--config`), and `skipRegistry` (`--skip-registry=all`)
  - `dub init` and Windows **D: Rebuild Windows DCD Proxy** (`--reinstall-proxy`)

## Installation in Winc

1. Download the universal `winc-dlang-dcd.zip` (includes Windows, Linux, and macOS binaries) from [GitHub Releases](https://github.com/fixn0ll/winc-dlang-dcd/releases/latest) and optionally verify it against `SHA256SUMS.txt`.
2. Open **Settings → Plugins → Add Plugin** and install `winc-dlang-dcd.zip`.
3. Restart Winc once after first DCD install if `~/.local/bin` was just added to `PATH`.

No prebuilt binaries are committed to git — release archives are compiled cleanly from source across `windows-latest`, `ubuntu-latest`, and `macos-latest` by GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)).

## Building from Source

```powershell
# Windows (DMD)
dmd -O -od="$env:TEMP" -of="bin\winc-dlang-plugin.exe" "src\winc_dlang_plugin.d"
```

```bash
# Linux (DMD)
mkdir -p bin && dmd -O -od="${TMPDIR:-/tmp}" -of="bin/winc-dlang-plugin-linux" "src/winc_dlang_plugin.d"

# macOS arm64 (LDC2)
mkdir -p bin && ldc2 -O -od="${TMPDIR:-/tmp}" -of="bin/winc-dlang-plugin-macos" "src/winc_dlang_plugin.d"
```

## CLI Helpers

- `winc-dlang-plugin --install-dcd [--force]`
- `winc-dlang-plugin --install-serve-d [--force]`
- `winc-dlang-plugin --install-tools [--force]`
- `winc-dlang-plugin --reinstall-proxy` *(Windows)*
- `winc-dlang-plugin --dub <build|test|run|clean> <dir> [--compiler dmd|ldc2] [--config <name>] [--skip-registry=all]`
- `winc-dlang-plugin --run <file> [--compiler dmd|ldc2] [--config <name>] [--skip-registry=all]`
- `winc-dlang-plugin --setup <dir> [--force] [--no-git-exclude] [--compiler dmd|ldc2] [--config <name>] [--skip-registry=all]`
- `winc-dlang-plugin --dub-init <dir>`
- `winc-dlang-plugin --print-import-paths <dir>`
- `winc-dlang-plugin --self-test`

## License

MIT — see [LICENSE](LICENSE).
