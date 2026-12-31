# Winc D (DCD LSP) Plugin

Native **D2** code plugin (`fixn0ll.dlang-dcd`) for **Winc** (`>=0.4.0`) — zero Python dependency.

## Features

- **DCD LSP (`dcd-server --lsp`)** set as default (`auto: true`) with `dub.json` / `dub.sdl` root detection.
  - Automatically downloads the latest release from [`dlang-community/DCD`](https://github.com/dlang-community/DCD/releases/latest) into `~/.local/bin`.
  - On Windows, compiles a tiny native D `dcd-server.exe` stdio proxy that fixes four upstream DCD v0.19.6 Windows LSP issues:
    1. Binary-mode stdio serialization (prevents `Missing Content-Length` / `JSONException` crashes when pipelined messages cross the 4096-byte `FILE*` buffer boundary).
    2. Outbound `file:///C:/...` → `file://C:/...` URI rewrite (fixes `uriToPath` leading-slash bug that breaks `dscanner` spawning with `ERROR_DIRECTORY`).
    3. Inbound `file://C%3A%5C...` → `file:///C:/...` URI normalization (fixes Go-to-Definition and Find References in Winc).
    4. Stdlib `-I` injection via `dcd-stdlib.txt` and suppression of the false-positive `DCD could not locate the D standard library` popup.
- **Optional `serve-d` LSP** (`auto: false`) — switchable in **Settings → Language Servers** and installable via **D: Download / Update serve-d LSP**.
- **Live DUB auto-configuration** — detects workspace + DUB `importPaths`, DMD/LDC stdlib (`sc.ini` / `dmd.conf`), `dscanner`, and `dfmt`, merges them into `.winc/config.json`, auto-generates a `.winc/run.json` `debug` entry for executable DUB projects, watches `dub.json` / `dub.sdl` / `dub.selections.json` for changes, and adds `.winc/` to `.git/info/exclude` (never committed).
- **Formatting (`dfmt`)**, **Linting (`dscanner`)**, **Debugging (`lldb-dap` / `lldb-vscode`)**, and **22 D2 snippets** (`snippets/d.json`).
- **Build / Run / Init commands**: smart Run (`Ctrl+Alt+N` / toolbar ▶ — runs `dub run` for executables, `dub test` for libraries, `rdmd` for standalone files), explicit `rdmd` single-file runner, `dub build` / `dub test` / `dub run` with configurable compiler (`dmd` / `ldc2`) and `--skip-registry=all`, plus `dub init`.

## Installation in Winc

1. Download `winc-dlang-dcd.zip` from [GitHub Releases](https://github.com/fixn0ll/winc-dlang-dcd/releases/latest) (optionally verify it against `SHA256SUMS.txt`).
2. Open **Settings → Plugins → Add Plugin** and install `winc-dlang-dcd.zip`.
3. Restart Winc once after first DCD install if `~/.local/bin` was just added to `PATH`.

No prebuilt binaries are committed to git — release archives are compiled cleanly from source by GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)).

## Building from Source

```powershell
dmd -O -od="$env:TEMP" -of="bin\winc-dlang-plugin.exe" "src\winc_dlang_plugin.d"
```

## CLI Helpers

- `bin\winc-dlang-plugin.exe --install-dcd [--force]`
- `bin\winc-dlang-plugin.exe --install-serve-d [--force]`
- `bin\winc-dlang-plugin.exe --install-tools [--force]`
- `bin\winc-dlang-plugin.exe --reinstall-proxy`
- `bin\winc-dlang-plugin.exe --setup <dir> [--force] [--no-git-exclude]`
- `bin\winc-dlang-plugin.exe --dub-init <dir>`
- `bin\winc-dlang-plugin.exe --print-import-paths <dir>`
- `bin\winc-dlang-plugin.exe --self-test`

## License

MIT — see [LICENSE](LICENSE).
