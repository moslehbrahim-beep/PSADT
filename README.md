# Company PSADT Template + Packaging Console

Built on the **official PSAppDeployToolkit 4.1.8** release (latest stable as of December 2026),
downloaded from https://github.com/PSAppDeployToolkit/PSAppDeployToolkit/releases.

```
PSADT-Company-Template\
├── New-ADTPackage-GUI.ps1          ← the Packaging Console (wizard)
├── Create-Shortcut.ps1             ← creates the console shortcuts (this folder + Start Menu)
├── README.md
├── Packages\                       ← every package the console builds lands here
│
│   ── everything below is copied into each package ──
├── Invoke-AppDeployToolkit.ps1     ← official 4.1.8 script, unmodified (the console patches the copy)
├── Invoke-AppDeployToolkit.exe     ← official signed launcher
├── Config\config.psd1              ← branding (2 lines marked  # <-- EDIT ME)
├── Assets\                         ← AppIcon.png, AppIcon.Dark.png, Banner.Classic.png  (placeholders)
├── Strings\  Files\  SupportFiles\
├── PSAppDeployToolkit\             ← the toolkit module
└── PSAppDeployToolkit.Extensions\  ← put shared company functions here (included in every package)
```

## 0. Install with the setup EXE (recommended)

Download **PackagerStudio-Setup-x.y.z.exe** from the [Releases](../../releases) page (or the *PackagerStudio-Setup* artifact of any CI run) and run it.

- Installs for your account only (no admin rights): `%LOCALAPPDATA%\Programs\PackagerStudio` - toolkit, template, Packager Studio, package wizard.
- Start Menu > **Packager Studio** folder: *Packager Studio*, *Packaging Console*, *Packages folder*. No desktop shortcut.
- Shortcuts start the signed Windows PowerShell with the scripts - no compiled script EXE (those get flagged by Defender for Endpoint).
- Uninstall from *Settings > Apps*: your `Packages` folder is kept. Silent: `PackagerStudio-Setup-x.y.z.exe /VERYSILENT` and `unins000.exe /VERYSILENT`.

**Setup with your company branding** (build it on your PC, never commit your branding to the public repo):

```powershell
winget install JRSoftware.InnoSetup          # free, once
# C:\Branding\MyCompany\Config\config.psd1 and C:\Branding\MyCompany\Assets\AppIcon.png, AppIcon.Dark.png, Banner.Classic.png
.\build\Build-Installer.ps1 -BrandingPath C:\Branding\MyCompany
# -> build\out\PackagerStudio-Setup-<version>.exe
```

The setup is not code-signed: Windows SmartScreen may warn on first run. Sign it with your company certificate for wide distribution (`signtool sign /fd SHA256 /a PackagerStudio-Setup-x.y.z.exe`), or deploy it with Intune as a Win32 app (`/VERYSILENT`).

## 1. Branding (one time, 5 minutes)

1. **Logo and banner**: replace the placeholder images in `Assets\` with files of the same name:

   | File | Size | Used for |
   |---|---|---|
   | `AppIcon.png` | square PNG, 1024×1024 recommended, transparent background | Fluent dialogs (light), console header |
   | `AppIcon.Dark.png` | same, version readable on a dark background | Fluent dialogs (dark mode) |
   | `Banner.Classic.png` | 900×125 recommended | Classic dialogs only |

2. **Name and colour**: in `Config\config.psd1`, edit the two lines marked `# <-- EDIT ME`:
   ```powershell
   CompanyName = 'Your Company'
   FluentAccentColor = 0xFF0078D4     # 0xFF + RRGGBB, no quotes
   ```
   The accent colour `0xFF0078D4` is a placeholder. Use your brand colour.

The console reads both values, so its header, title and buttons follow the branding automatically.

## 2. Start the console

Run once: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Create-Shortcut.ps1`
Then use the **<Company> Packaging Console** shortcut (this folder or Start Menu).

> Don't compile the console with PS2EXE. MDE flags PS2EXE binaries. The shortcut is the supported way.
> Optional: copy `IntuneWinAppUtil.exe` next to the console to build the `.intunewin` automatically.

## 3. Build a package (5 tabs)

| Tab | What you enter | What it generates |
|---|---|---|
| **1. Application** | Vendor, name, version, arch, language (FR/EN/ML…), revision, processes to close | Name `Vendor_App_Version_Arch_Lang_R1` + `$adtSession` values |
| **2. Context and Source** | System or User context, installer folder, deferral, optional end message | `RequireAdmin`, `Show-ADTInstallationWelcome` options |
| **3. Install** | MSI (+ .mst, extra properties) or EXE + switches. Presets: NSIS, generic, **Inno Setup**, **InstallShield**. **Read MSI info** fills vendor, name, version and Product Code | `Start-ADTMsiProcess` / `Start-ADTProcess` (+ MSI repair) |
| **4. Detection** | MSI Product Code, Programs-list name (+ min version), file (+ min version) or registry value | `Intune\Detect-Application.ps1` + optional "already installed → skip" check at the start of Pre-Install |
| **5. Uninstall** | By name (`Uninstall-ADTApplication`, removes all matching versions), MSI Product Code/file, or EXE uninstaller | Uninstall code. A GUID is always sent to `-ProductCode` |

Result:
```
Packages\VideoLAN_VLCmediaplayer_3.0.21_x64_FR_R1\
├── Source\    ← content to package (toolkit + your installer in Files\)
└── Intune\    ← Detect-Application.ps1, Intune-Info.txt (commands, return codes), .intunewin
```
`Intune-Info.txt` holds the install/uninstall commands, return codes and detection to enter in Intune.

The demo end-of-install message from the stock template is removed unless you set your own on tab 2.
Anything app-specific (registry tweaks, Active Setup, Start Menu shortcut, licence file…) goes into the
generated `Invoke-AppDeployToolkit.ps1` under the matching `## <Perform … tasks here>` marker.

## 4. Upgrading to a newer PSADT release

The console never relies on tokens: it patches the **official** script by its markers. So an upgrade is:

1. Download `PSAppDeployToolkit_Template_v4.zip` of the new release.
2. Replace `Invoke-AppDeployToolkit.ps1`, `Invoke-AppDeployToolkit.exe`, `PSAppDeployToolkit\`, `Strings\`.
3. Merge new settings into `Config\config.psd1` (keep your two EDIT ME lines and `LogoDark`).
4. Build a test package. Any patch point that no longer matches is reported as a WARNING in the console log.

**PSADT 4.2.0** is in release candidate (RC2, Oct 2026). Things to check when it goes GA: its default template
is trimmed (Zero-Config moved out), `Auto` mode now goes silent even with no processes defined
(`NoProcessDetection`), `Get-ADTApplication` ignores hidden system entries, and dark-mode accent colour gets its own setting
(`FluentAccentColorDark`).

## 5. Tests (GitHub Actions)

`.github/workflows/ci.yml` runs on every push and pull request:

| Job | What it checks |
|---|---|
| **Lint & integrity** | Every `.ps1/.psm1/.psd1` parses in Windows PowerShell 5.1. PSScriptAnalyzer runs, and errors fail the build. The official PSADT module and launcher signatures are still valid |
| **Unit tests** | `tests/Generator.Tests.ps1` (Pester 5, run in both Windows PowerShell 5.1 and PowerShell 7) loads the console logic headless and checks naming, install/uninstall/detection code, GUID → `-ProductCode`, template patch points, accents and quoting |
| **Integration** | On a real Windows runner, builds a 7-Zip package (MSI and EXE scenarios) with the console code, then runs **install → detection → re-install skipped → uninstall → not detected**. PSADT logs are uploaded as artifacts |

Run locally: `Invoke-Pester ./tests` (unit), or from an elevated prompt
`./tests/Invoke-IntegrationTest.ps1 -Scenario Msi -InstallerPath C:\temp\7z2409-x64.msi -WorkDir C:\temp\it`.

## 6. Team functions (APT conventions in v4)

`PSAppDeployToolkit.Extensions` is loaded automatically by every package. It carries the team's v3 "APT"
habits over to v4, and the old names still work as aliases:

| v3 (APT) | v4 function | Example |
|---|---|---|
| `APT ::` log prefix | `Write-APTLog` | `Write-APTLog 'Licence copied.'` (`-Severity 2` warning, `3` error) |
| `APT-RunCustomDetection` | `Invoke-APTCustomDetection` | `$Appdetected = Invoke-APTCustomDetection -DisplayName '7-Zip*' -MinimumVersion '24.09'` |
| `$Appdetected` gate | (same pattern) | `if ($Appdetected) { Write-APTLog 'Already installed.'; return }` |
| `APT-CloseProcesses` | `Close-APTProcess` | `Close-APTProcess -Name 'excel', 'winword'` (silent; graceful close, then force) |

`Invoke-APTCustomDetection` methods: `-ProductCode`, `-DisplayName` (+ `-MinimumVersion`), `-FilePath`
(+ `-MinimumVersion`, `%ProgramFiles%` allowed), `-RegistryKey` (+ `-ValueName`, `-ExpectedValue`), `-ScriptBlock`.

**Deployment markers (diagnostics):** every deployment automatically records its result, through a PSADT
`PreClose` callback, in `HKLM:\SOFTWARE\PSADT-Deployments\<InstallName>` (or `HKCU` for user-context
packages). It stores the app, version, `DeploymentType`, `ExitCode`, `Result` (Success / RebootRequired /
Deferred / Retry / Failed) and the date. On a device, `Get-APTDeploymentMarker | Where-Object Result -ne 'Success'`
lists what went wrong, and a Remediation can report it for the whole fleet.

The settings at the top of the module (`$Script:APTConfig`: log prefix, marker registry key, auto-marker on/off)
are marked `EDIT ME`. Custom exit codes use the 70000–79999 range reserved for extensions.

### Build a package from a catalogue app

In Packager Studio > Catalogue, search an app, select it, then click **Create PSADT package**. Studio downloads the installer (SHA256 checked against the WinGet catalogue, the file is deleted if it does not match) and opens the package wizard with every field already filled in: vendor, app, version, architecture, context, source folder, installer, silent switches, detection (ProductCode or name + version) and uninstall. Review the tabs, then click **Create package**.

### Reverse engineer a stubborn installer

Packager Studio > **Reverse engineer** (or *Not silent? Reverse engineer it* on the Analyze page), for setups that ignore every silent switch:

- **Inspect**: what is packed inside (MSI, CAB, 7-Zip, ZIP, Inno/NSIS data, nested EXEs) and the switches the file itself mentions (help text).
- **Extract (best method)**: picks the extractor for the technology - innoextract for Inno Setup up to 6.1 (free, downloaded once, SHA256 checked), `msiexec /a` for MSI, 7-Zip for NSIS / 7z / CAB / ZIP wrappers on this PC (read-only); WiX Burn `-layout`, InstallShield `/a` and `/x /b`, Advanced Installer `/extract:` and newer Inno Setup (silent install into a folder) run only in Windows Sandbox.
- **How to unpack it**: extraction commands per technology (Burn `-layout`, InstallShield `/a` and `/r`, `innoextract`, Advanced Installer `/extract`...) and **Extract with 7-Zip** (read-only, nothing runs).
- **Watch a manual install** in Windows Sandbox: you click through the setup; Studio records every command line (how the bootstrapper calls msiexec, with which properties), copies any MSI/CAB/MST dropped in TEMP before it is deleted, and lists what was installed (uninstall entry, services, shortcuts, folders, tasks).
- **Probe silent switches** in Windows Sandbox: tries each switch until one installs without a click (a setup still waiting after the timeout is stopped).
- **Capture help screens**: runs `/?`, `/help`, `-h`, `--help` in the sandbox and reads the text of the dialog or console (UI Automation).
- **Record answer file**: InstallShield (`setup.iss`), Inno Setup (`setup.inf`), InstallAnywhere (`installer.properties`) - click through once, get the silent replay line.
- **Silent uninstall** is searched too (quiet string, then the uninstaller with common switches) and verified.
- File identity: version info, signer, requested execution level (asInvoker = per-user installer warning).
- **MSI inspector & transform**: custom actions with risk (VBScript, EXE, error actions, UI-only actions skipped by /qn), launch conditions, features, public properties - and a transform (.mst) with your property values (the MSI is never modified).
- Result: ready-to-copy PSADT install / uninstall / detection code. The setup never runs on your own PC.

### InstallShield setups without MSI (InstallScript)

Reverse engineer detects the InstallShield project kind: **Basic MSI** (`/s /v"/qn"` or extract the MSI), **InstallScript MSI**, or **pure InstallScript** (no MSI - silent only with a recorded answer file).

For InstallScript, **Record answer file** (with *Record the uninstall too*) runs in Windows Sandbox: you click through the install (`setup.iss`), then the uninstall (`uninstall.iss`). Studio generates the PSADT code: install `/s /f1"<Files>\setup.iss" /f2"<log>"`, uninstall through `InstallShield Installation Information\{GUID}\setup.exe -runfromtemp -removeonly /s /f1"<Files>\uninstall.iss"`, and a check of `ResultCode=` in the log - InstallShield returns 0 even when it fails (-3 = a dialog missing from the .iss, -12 = dialogs in another order).

Tip: record in the same situation as the target PCs (no previous version installed, same language, prerequisites present) - a dialog that was not recorded makes the silent install fail with -3.

### Check & test a package

Packager Studio > **Check & test**: pick a package from your Packages folder (or Browse).

- **Run checks**: structure, installer present and referenced, naming convention, version consistency, script syntax, install *and* uninstall commands, return codes, hard-coded user/network paths, detection script, installer signature, sandbox result.
- **Test in Windows Sandbox**: a clean disposable Windows runs detection > silent install > detection > silent uninstall > detection; results and logs come back to Studio and are saved in `Intune\SandboxTest.json`. Needs the Windows Sandbox feature (`Enable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All`, Windows 11 Pro/Enterprise).
- **Create review sheet**: `Review-<package>.html` in the package folder (commands, detection, checks, sandbox result, sign-off) - print it to PDF for your reviewer.

### Update watcher

Packager Studio > **Updates** compares every package in the Packages folder with the latest WinGet version. Packages built from the catalogue are linked automatically (`Package.json`); link older ones once with **Link WinGet Id**. **Package the new version** downloads the new installer (SHA256 checked) and opens the wizard pre-filled with the same architecture, language and context.

## 7. Packager Studio (desktop app for packagers)

`PackagerStudio\` is a modern Windows app (PowerShell + WPF) that brings every packaging tool together.
Run `Create-Shortcut.ps1` once: it adds **Packager Studio** and **<Company> Packaging Console** to the Start Menu.

| Section | What it does |
|---|---|
| **Analyze installer** | Drop an MSI/EXE/MSIX: detects the technology (MSI, WiX Burn, Inno Setup, NSIS, InstallShield, Advanced Installer, Setup Factory, InstallAnywhere, Squirrel, Wise, 7-Zip SFX), reads the MSI ProductCode/UpgradeCode, suggests silent switches, tips and the PSADT v4 install/uninstall code. Runs locally, nothing is sent anywhere |
| **App catalogue** | Searches the public WinGet catalogue: description, publisher, licence, **latest version**, every installer with its silent switches and ProductCode, a recommended packaging (prefers the machine-wide MSI), and **downloads the official installer with SHA256 verification** **Research all sources** compares the latest version from WinGet, the vendor site (Evergreen), Chocolatey and GitHub releases. These sources are free and need no AI, and the research also works for apps that aren't in WinGet |
| **AI assistant** | Optional. Uses the AI service your company approves (Azure OpenAI, Anthropic or any OpenAI-compatible endpoint). Sends only the question and app metadata. It's off until configured, and the key is stored encrypted (DPAPI) |
| **Script library** | Ready-to-paste PSADT v4 snippets following the team rules (Start Menu shortcuts only, SID permissions, HKCU for all users, Active Setup, prerequisites, licences, firewall...). Add your own `.ps1` files to `PackagerStudio\Scripts` |
| **Logs & exit codes** | CMTrace-style viewer for PSADT / Intune (IME) / MSI logs with errors highlighted, filter, exit code explainer (MSI, PSADT 600xx, APT 700xx), and the deployment results recorded on the PC |
| **New package** | Opens the package wizard and the Packages folder |

The logic lives in `PackagerStudio.Core.psm1` (no UI), covered by `tests\PackagerStudio.Tests.ps1`. You can also use it from a prompt:
```powershell
Import-Module .\PackagerStudio\PackagerStudio.Core.psm1
Get-PKSInstallerInfo -Path C:\Sources\setup.exe
Get-PKSWingetManifest -Id '7zip.7zip' | Get-PKSPackagingAdvice
```

## Notes

- Logs on devices: `C:\Windows\Logs\Software` (System) / `C:\ProgramData\Logs\Software` (User).
- Generated scripts are saved as UTF-8 with BOM, so French accents work in Windows PowerShell 5.1.
- If your execution policy is `AllSigned`, sign `New-ADTPackage-GUI.ps1`, `Create-Shortcut.ps1` and the generated
  `Invoke-AppDeployToolkit.ps1` / `Detect-Application.ps1` with your code-signing certificate.
