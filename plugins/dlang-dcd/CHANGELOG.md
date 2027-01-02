# Changelog

## 0.5.0

- Added static `dub.sdl` manifest parsing (`name`, `targetType`, `targetName`, `targetPath`, `workingDirectory`, `importPaths`, `sourcePaths`, and first `configuration` block fallback while ignoring `subPackage` blocks and attributes) with full UNC/NT/network path-safety validation so `dub.sdl` projects get auto-configured import paths and `.winc/run.json` debug configs out of the box.
- Added the `dubBuildType` (`--build`) setting passed via `DLANG_DUB_BUILD` (and `--build` / `--build=` CLI flags) across `dub build`, `dub test`, `dub run`, `dub init`, **D: Run (Smart)**, **D: Configure Project for DCD**, and generated `.winc/run.json` debug launch entries.
- Fixed **D: Run (Smart)** for standalone `.d` files without an open folder (follow-up note on #292): removed `DLANG_PROJECT_ROOT: "${project:root}"` from `plugin.json` (which caused Winc to disable the command, toolbar button, and shortcut when no folder was open) and fall back to `getcwd()` instead (which Winc sets to the open workspace root or the file's directory).

## 0.4.5

- Fixed **D: Run (Smart)** trying to run `dub test` on compiler `druntime` (or an external dependency) when a Go-to-Definition tab outside the workspace was active: `run` now passes `DLANG_PROJECT_ROOT` (`${project:root}`) and prefers the open workspace DUB project when the active file is outside it, while skipping compiler stdlib and DUB cache roots in `runBootstrap`.

## 0.4.4

- Changed DUB cache pruning in `mergeWincProjectConfig` to remove only outdated versions of packages that were discovered again (supporting both modern `<pkg>/<ver>` and legacy `<pkg>-<ver>` cache layouts), preserving subpackage import paths discovered by `dub describe` (e.g. `vibe-d:http`) and packages not found by static search across automatic refreshes.

## 0.4.3

- Blocked Windows UNC, network, and NT/device paths (`\\...`, `//...`, `\/`, `/\`, `\\?\UNC\...`, `\??\...`, `\\.\...`) in untrusted `dub.json`, `dub.selections.json`, `dub describe`, and `.git` `gitdir:` entries before any filesystem access unless strictly inside the project root or DUB cache.
- Validated `dub.selections.json` package names/versions as safe path segments, verified `HEAD` exists in `.git` `gitdir:` targets before writing `info/exclude`, and restricted generated `.winc/run.json` `targetName`/`targetPath`/`workingDirectory` values strictly inside the project root.
- Removed automatic `~/.local/bin/dcd-stdlib.txt` creation during `setupProject` so `~/.local/bin/` is only written during explicit installs (or opt-in `autoDownloadDcd`).
- Pruned stale dependency version paths inside DUB cache roots (`$DUB_HOME/packages`, `%LOCALAPPDATA%\dub\packages`, `~/.dub/packages`, `<project>/.dub/packages`) from `.winc/config.json` while preserving all user-configured `importPaths` outside cache roots.
- Passed `--compiler "${setting:compiler}"` to `install-tools` with automatic `dmd` → `ldc2` fallback (fixes macOS/Linux ARM64 where DMD is unavailable).
- Updated `manifestWatcherLoop` to refresh with `force = true` on timestamp changes (avoiding missed refreshes on coarse FS clocks), respected `DUB_HOME` and `XDG_CONFIG_HOME`, quoted `--config` values containing spaces in generated debug build commands, bounded/validated `Content-Length` headers, removed unused `button.runFile` locale key, and cleared all `dscanner --styleCheck` warnings.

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
