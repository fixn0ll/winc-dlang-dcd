# Changelog

## 0.4.2

- Passed `dubConfiguration` via the `DLANG_DUB_CONFIG` environment variable instead of CLI `--config` arguments (fixing Winc's PowerShell error `The value of ${setting:dubConfiguration} can't be passed safely to this shell.` when `dubConfiguration` is empty on `dub run`, `dub test`, `dub build`, `dub init`, and setup commands).
- Added `--config=<value>` CLI parsing alongside `--config <value>` (both override `DLANG_DUB_CONFIG`).

## 0.4.1

- Changed automatic project configuration (`autoConfigureProject`) to use static fallback import paths only (`dub.json` `importPaths`/`sourcePaths`, `dub.selections.json`, local DUB cache, and compiler stdlib) — it no longer runs `dub describe` automatically when opening a file, preventing untrusted `preGenerateCommands` execution or network access.
- Restricted `dub describe` to explicit user commands (**D: Configure Project for DCD**, **D: Init New DUB Project**, **D: Run (Smart)**, and `--print-import-paths`) and strictly respected `skipRegistry` (removed the silent retry without `--skip-registry=all`).
- Updated `.winc/config.json` merging to preserve user-configured `importPaths`, `dscanner`, and `dfmt` settings (including disabled state and custom paths).

## 0.4.0

- Restructured repository into `plugins/dlang-dcd/` to match Winc Registry v1 rules.
- Added `main.binaries` with prebuilt native binaries for all 6 targets (`windows-x64`, `windows-arm64`, `linux-x64`, `linux-arm64`, `macos-x64`, `macos-arm64`), built from source by GitHub Actions using LDC 1.43.0.
- Changed `autoDownloadDcd` default to `false` so external tools are only downloaded on explicit user action or opt-in.
- Switched Windows binary paths to `${plugin:dir}/.winc-bin/winc-dlang-plugin.exe` and Unix paths to `${plugin:dir}/.winc-bin/winc-dlang-plugin`.
- Allowed `selectReleaseAsset` on Windows ARM64 to use upstream `windows-x86_64` DCD and `serve-d` releases (via Windows 11 ARM64 emulation).
- Documented full Data, Files, and Network details in `README.md` (keeping `"process"` permission as required by Winc for shell LSP install commands and the `lldb` debug adapter).

## 0.3.0

- Added cross-platform support (Windows, Linux, macOS) with universal CI release packaging.
- Added `dubConfiguration` (`--config`), `D: DUB Clean`, and compiler-aware `.winc/run.json` generation.
- Added `D: Rebuild Windows DCD Proxy` and embedded proxy compile verification in `--self-test`.
- Added Posix install steps for `dcd-server` and `serve-d` and `/etc/dmd.conf` fallback.

## 0.2.3

- Added `.dscanner.ini` discovery alongside `dscanner.ini` and manifest watching for both.

## 0.2.2

- Upgraded embedded Windows `dcd-server.exe` stdio proxy to fix DCD v0.19.6 framing, URI rewrite, `dscanner` spawning, and stdlib `-I` injection issues.
- Added `--reinstall-proxy` and automatic proxy recompilation when the plugin binary is newer.
