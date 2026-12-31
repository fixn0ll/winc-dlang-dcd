# winc-dlang-dcd

Repository hosting the native **D2** code plugin (`fixn0ll.dlang-dcd`) for the [Winc](https://github.com/DEEIX-AI/Winc) editor (`>=0.4.0`), structured for [Winc Registry](https://github.com/DEEIX-AI/winc-registry).

- **Plugin documentation, features, requirements, and privacy/network details:** [`plugins/dlang-dcd/README.md`](plugins/dlang-dcd/README.md)
- **Changelog:** [`plugins/dlang-dcd/CHANGELOG.md`](plugins/dlang-dcd/CHANGELOG.md)
- **Source code:** [`plugins/dlang-dcd/src/winc_dlang_plugin.d`](plugins/dlang-dcd/src/winc_dlang_plugin.d)

## Installation

### From Winc Marketplace (recommended)

Open **Settings → Plugins → Browse**, search for **D (DCD LSP)** (`fixn0ll.dlang-dcd`), and click **Install**. Winc downloads the pinned plugin directory and the matching prebuilt native binary for your platform (`windows-x64`, `windows-arm64`, `linux-x64`, `linux-arm64`, `macos-x64`, `macos-arm64`).

### From GitHub Releases

Download the matching `winc-dlang-plugin-<platform>-<arch>.zip` from [GitHub Releases](https://github.com/fixn0ll/winc-dlang-dcd/releases/latest) (optionally verify with `SHA256SUMS.txt`), place the binary inside `plugins/dlang-dcd/.winc-bin/`, and install it in Winc.

No prebuilt binaries are committed to git — all 6 target archives are built from source by GitHub Actions using LDC 1.43.0 ([`.github/workflows/release.yml`](.github/workflows/release.yml)).

## Building from Source

```powershell
# Windows x64 (DMD)
dmd -O -od="$env:TEMP" -of="plugins\dlang-dcd\.winc-bin\winc-dlang-plugin.exe" "plugins\dlang-dcd\src\winc_dlang_plugin.d"
```

```bash
# Linux / macOS (LDC2 or DMD)
mkdir -p plugins/dlang-dcd/.winc-bin
ldc2 -O -od="${TMPDIR:-/tmp}" -of="plugins/dlang-dcd/.winc-bin/winc-dlang-plugin" "plugins/dlang-dcd/src/winc_dlang_plugin.d"
```

Run `--self-test` on the built binary to execute the unit checks (and verify the embedded Windows proxy compiles cleanly on Windows).

## License

MIT — see [LICENSE](LICENSE).
