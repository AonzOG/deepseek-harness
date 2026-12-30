# DSH Windows Installer

**Version 1.0.0.** `Installer.bat` is the Windows installer for this repository. It builds one isolated DeepSeek Harness (DSH) instance from source and generates `Launch.bat`, `Uninstall.bat` and `Repair.bat` in the install folder.

## Files

| File | Purpose |
| --- | --- |
| `Installer.bat` | Double-click entry point in the repository root. |
| `installer\Installer.ps1` | Wizard, installer engine, worker and self-test. |
| `installer\README.md` | This document. |

Keep `Installer.bat` and the `installer\` folder together.

## Default source

The default source is this repository: `https://github.com/AonzOG/deepseek-harness`

Use **Fork / imported repository URL** on page 2 to install another compatible DSH source. If this repository is private, configure Git credentials on the computer before running the installer.

## Wizard

1. **Step 1 - Action:** Install, Repair or Uninstall. Repair and Uninstall ask for an existing installation folder and read its `installer-manifest.json`.
2. **Step 2 - Configuration:** instance name, install directory, App Home (DSH_HOME), AppData Local, DSH profile path, Workspace folder, source URL and optional ref, and Port with **Auto-detect**. Each path has a Browse button.
3. **Step 3 - Install:** clones the source, downloads and SHA-256-verifies Node.js 24, installs private pnpm and locked dependencies, builds DSH and writes the instance files. The log is live and copyable.
4. **Step 4 - Verification:** checks the manifest, launchers, overlay, app, runtime and data folders.
5. **Step 5 - Run or exit:** Run starts `Launch.bat`; Exit closes the wizard.

## Generated files

`Launch.bat`, `Uninstall.bat`, `Repair.bat`, `installer-manifest.json`, `workspace.patch.yml`, `installer\Installer.ps1`, `app\`, `runtime\node\`, `runtime\tools\`, `cache\`, `temp\`, `logs\`.

`Launch.bat` binds DSH to `127.0.0.1` on the chosen port and sets this instance's `DSH_HOME`, `LOCALAPPDATA`, DSH profile, overlay and telemetry settings.

## Isolation, OneDrive and maintenance

- Every instance has its own install folder, App Home, AppData Local, DSH profile path, Workspace folder and port.
- Defaults are outside OneDrive. OneDrive paths require explicit confirmation, and the DSH overlay pins the first-use Workspace folder to the chosen location.
- Repair rebuilds from the recorded source commit, keeps user data, and retains the previous installation as a `*.repair-backup-*` folder.
- Uninstall removes only installer-owned files and preserves user data unless the optional delete-user-data checkbox is used.
- Close a running DSH before Repair or Uninstall.

## Build notes

- Requirements: Windows 10/11 x64, Windows PowerShell 5.1, Git 2.26+, internet access, no administrator rights.
- Node.js 24 is downloaded from nodejs.org and verified against the vendor SHA-256 file. No system Node.js is installed.
- Dependencies, pnpm store and build cache stay under the install folder; AppData Local holds per-instance runtime data.
- The build uses `CI=true` and upstream's `DSH_SKIP_CUA_HELPER_BUILD=1`: local Git hooks and the optional .NET Computer Use helper are skipped.
- Session-log upload to DeepSeek is off and telemetry is disabled. The installer is not code-signed.

## Checks

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\installer\Installer.ps1 -SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File .\installer\Installer.ps1 -GuiSmokeTest
```

`-SelfTest` runs 25 offline checks, including path safety, source URL validation, overlay and launcher generation, and manifest identity.
