#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
# Unit tests for Packager Studio's core engine (cross-platform) and its WPF window (Windows only).

BeforeDiscovery {
    $script:notWindows = -not ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows)
}

Describe 'Packager Studio core' {
    BeforeAll {
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        Import-Module (Join-Path $repoRoot 'PackagerStudio/PackagerStudio.Core.psm1') -Force
        $fixtures = Join-Path $PSScriptRoot 'fixtures'
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pks-tests-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp | Out-Null
        function New-FakeFile([string]$Name, [byte[]]$Header, [string]$Ascii = '', [string]$Wide = '')
        {
            $bytes = New-Object System.Collections.Generic.List[byte]
            $bytes.AddRange($Header)
            $bytes.AddRange([byte[]](1..200))
            if ($Ascii) { $bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes($Ascii)) }
            if ($Wide) { $bytes.AddRange([System.Text.Encoding]::Unicode.GetBytes($Wide)) }
            $bytes.AddRange([byte[]](1..200))
            $p = Join-Path $tmp $Name
            [System.IO.File]::WriteAllBytes($p, $bytes.ToArray())
            return $p
        }
        $mz = [byte[]](0x4D, 0x5A, 0x90, 0x00)
    }

    AfterAll {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'YAML reader' {
        It 'reads scalars, quotes, lists, nested maps and block scalars' {
            $y = @"
# comment
Id: Contoso.App
Version: '1.10'
Name: "Contoso ""Pro"""
Tags:
- one
- 'two'
Installers:
- Architecture: x64
  InstallerType: inno
  InstallerSwitches:
    Silent: /VERYSILENT
    Custom: /NORESTART
- Architecture: x86
  InstallerType: msi
Notes: |-
  line 1
  line 2
Folded: >-
  a
  b
"@
            $o = ConvertFrom-PKSYaml -Yaml $y
            $o.Id | Should -Be 'Contoso.App'
            $o.Version | Should -Be '1.10'
            $o.Tags | Should -HaveCount 2
            $o.Tags[1] | Should -Be 'two'
            $o.Installers | Should -HaveCount 2
            $o.Installers[0].InstallerSwitches.Silent | Should -Be '/VERYSILENT'
            $o.Installers[1].InstallerType | Should -Be 'msi'
            $o.Notes | Should -Be "line 1`nline 2"
            $o.Folded | Should -Be 'a b'
        }
        It 'keeps a one-item list as a list' {
            $o = ConvertFrom-PKSYaml -Yaml "Commands:`n- 7z`nNext: x"
            @($o.Commands) | Should -HaveCount 1
            $o.Next | Should -Be 'x'
        }
    }

    Context 'WinGet catalogue (offline, real 7-Zip manifests)' {
        BeforeAll {
            $m = Get-PKSWingetManifest -Id '7zip.7zip' `
                -InstallerYaml (Get-Content -Raw (Join-Path $fixtures '7zip.7zip.installer.yaml')) `
                -LocaleYaml (Get-Content -Raw (Join-Path $fixtures '7zip.7zip.locale.en-US.yaml'))
        }
        It 'reads the package details' {
            $m.Id | Should -Be '7zip.7zip'
            $m.Version | Should -Be '24.09'
            $m.Name | Should -Be '7-Zip'
            $m.Publisher | Should -Be 'Igor Pavlov'
            $m.ShortDescription | Should -Not -BeNullOrEmpty
            $m.License | Should -Be 'LGPL-2.1'
        }
        It 'reads all installers with switches and Product Codes' {
            $m.Installers | Should -HaveCount 6
            ($m.Installers | Where-Object { $_.Architecture -eq 'x64' -and $_.Type -eq 'exe' }).Silent | Should -Be '/S'
            ($m.Installers | Where-Object { $_.Architecture -eq 'x64' -and $_.Type -eq 'wix' }).ProductCode | Should -Be '{23170F69-40C1-2702-2409-000001000000}'
        }
        It 'recommends the x64 MSI with Product Code uninstall and detection' {
            $a = Get-PKSPackagingAdvice -Manifest $m -Architecture x64
            $a.FileName | Should -Be '7z2409-x64.msi'
            $a.Context | Should -Be 'System'
            $a.PsadtInstall | Should -Be "Start-ADTMsiProcess -Action Install -FilePath '7z2409-x64.msi'"
            $a.PsadtUninstall | Should -Be "Start-ADTMsiProcess -Action Uninstall -ProductCode '{23170F69-40C1-2702-2409-000001000000}'"
            $a.Detection | Should -Match '23170F69-40C1-2702-2409-000001000000'
        }
        It 'falls back to the ARM64 EXE with the catalogue switch' {
            $a = Get-PKSPackagingAdvice -Manifest $m -Architecture arm64
            $a.PsadtInstall | Should -Be "Start-ADTProcess -FilePath '7z2409-arm64.exe' -ArgumentList '/S'"
        }
        It 'warns about per-user installers' {
            $user = [pscustomobject]@{ Name = 'Chat'; Version = '1.0'; Installers = @([pscustomobject]@{ Architecture = 'x64'; Scope = 'user'; Type = 'exe'; NestedType = $null; Url = 'https://x/ChatSetup.exe'; Silent = '--silent'; Custom = $null; ProductCode = $null; DisplayName = 'Chat' }) }
            $a = Get-PKSPackagingAdvice -Manifest $user -Architecture x64
            $a.Context | Should -Be 'User'
            ($a.Warnings -join ' ') | Should -Match 'PER-USER'
        }
        It 'builds manifest URLs' {
            Get-PKSWingetManifestUrl -Id '7zip.7zip' -Version '24.09' | Should -Be 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/7/7zip/7zip/24.09/'
            Get-PKSWingetManifestUrl -Id 'Microsoft.VisualStudioCode' -Version '1.95.0' | Should -Be 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/m/Microsoft/VisualStudioCode/1.95.0/'
        }
        It 'picks the latest version numerically' {
            Select-PKSLatestVersion -Versions '24.09', '9.20', '24.10', '23.01', 'latest' | Should -Be '24.10'
            Select-PKSLatestVersion -Versions '1.9.9', '1.10.0' | Should -Be '1.10.0'
        }
        It 'parses winget search output in English and French' {
            $en = @('Name      Id         Version Source', '-----------------------------------', '7-Zip     7zip.7zip  24.09   winget', '7-Zip ZS  M2Team.7z  24.09   winget')
            $r = ConvertFrom-PKSWingetTable -Lines $en
            $r | Should -HaveCount 2
            $r[0].Id | Should -Be '7zip.7zip'
            $fr = @('Nom       ID         Version Source', '-----------------------------------', '7-Zip     7zip.7zip  24.09   winget')
            (ConvertFrom-PKSWingetTable -Lines $fr)[0].Version | Should -Be '24.09'
        }
    }

    Context 'App research (free sources)' {
        BeforeAll {
            $chocoXml = Get-Content -Raw (Join-Path $fixtures 'chocolatey-7zip.xml')
            $m7 = Get-PKSWingetManifest -Id '7zip.7zip' `
                -InstallerYaml (Get-Content -Raw (Join-Path $fixtures '7zip.7zip.installer.yaml')) `
                -LocaleYaml (Get-Content -Raw (Join-Path $fixtures '7zip.7zip.locale.en-US.yaml'))
        }
        It 'compares versions numerically (<A> vs <B> = <Expected>)' -ForEach @(
            @{ A = '24.09'; B = '24.9.0'; Expected = 0 }
            @{ A = '24.10'; B = '24.9';   Expected = 1 }
            @{ A = '1.9.9'; B = '1.10';   Expected = -1 }
            @{ A = 'v2.0';  B = '2.0.0.0'; Expected = 0 }
            @{ A = 'abc';   B = '1.0';    Expected = -1 }
        ) {
            Compare-PKSVersion $A $B | Should -Be $Expected
        }
        It 'reads the Chocolatey feed' {
            $c = @(ConvertFrom-PKSChocolateyFeed -Xml $chocoXml)
            $c | Should -HaveCount 2
            $c[0].Id | Should -Be '7zip.install'
            $c[0].Version | Should -Be '24.9.0'
            $c[0].Description | Should -Match 'LZMA2'
            $c[1].ProjectUrl | Should -Be 'https://www.7-zip.org/'
        }
        It 'finds GitHub repositories in URLs' {
            Get-PKSGitHubRepoFromUrl -Url 'https://7-zip.org/', 'https://github.com/ip7z/7zip/releases/tag/24.09' | Should -Be 'ip7z/7zip'
            Get-PKSGitHubRepoFromUrl -Url 'https://github.com/sponsors/someone' | Should -BeNullOrEmpty
            Get-PKSGitHubRepoFromUrl -Url 'https://example.com' | Should -BeNullOrEmpty
        }
        It 'turns a GitHub release into a version' {
            $g = ConvertFrom-PKSGitHubRelease -Release ([pscustomobject]@{ tag_name = 'v25.01'; name = '25.01'; published_at = '2026-03-01'; html_url = 'https://github.com/ip7z/7zip/releases/tag/25.01'; assets = @([pscustomobject]@{ name = '7z2501-x64.msi'; browser_download_url = 'https://x/7z2501-x64.msi' }) })
            $g.Version | Should -Be '25.01'
            $g.Assets | Should -Contain '7z2501-x64.msi'
        }
        It 'reports the newest version and flags WinGet as behind' {
            $r = Invoke-PKSAppResearch -Name '7-Zip' -Manifest $m7 -Providers @{
                Evergreen  = { param($n, $a) [pscustomobject]@{ App = '7zip'; Version = '25.01'; Url = 'https://www.7-zip.org/a/7z2501-x64.exe'; Type = 'exe'; Link = $null } }
                Chocolatey = { param($n) ConvertFrom-PKSChocolateyFeed -Xml $chocoXml }
                GitHub     = { param($repo) [pscustomobject]@{ Version = '25.01'; Name = '25.01'; Published = '2026-03-01'; Url = "https://github.com/$repo/releases" } }
            }
            $r.Latest | Should -Be '25.01'
            $r.WingetBehind | Should -BeTrue
            $r.LatestSources | Should -Contain 'GitHub releases'
            ($r.Results | Where-Object Source -like 'Chocolatey*').Details | Should -Match '\(7zip\)'
            $r.Description | Should -Match 'LZMA2'
        }
        It 'ignores look-alike Chocolatey packages (Easy 7-Zip is not 7-Zip)' {
            $easy = [pscustomobject]@{ Id = 'easy7zip'; Title = 'Easy 7-Zip'; Version = '0.1.6'; Summary = 'Easy 7-Zip'; Description = ('Briefly speaking, Easy 7-Zip is an easy-to-use version of 7-Zip. ' * 10); ProjectUrl = 'https://e7z.org' }
            $real = [pscustomobject]@{ Id = '7zip.install'; Title = '7-Zip (Install)'; Version = '26.6.0'; Summary = 'File archiver'; Description = '7-Zip is a file archiver with a high compression ratio, LZMA2 and many formats supported in this package description.'; ProjectUrl = 'https://www.7-zip.org/' }
            $r = Invoke-PKSAppResearch -Name '7-Zip' -Manifest $m7 -Providers @{ Evergreen = { throw 'no' }; Chocolatey = { param($n) @($easy, $real) }; GitHub = { throw 'no' } }
            $row = $r.Results | Where-Object Source -like 'Chocolatey*'
            $row.Details | Should -Match '7zip\.install'
            $row.Version | Should -Be '26.6.0'
            $r.Description | Should -Not -Match 'Easy'
            $r.Description | Should -Match 'LZMA2'
            $only = Invoke-PKSAppResearch -Name '7-Zip' -Providers @{ Evergreen = { throw 'no' }; Chocolatey = { param($n) @($easy) }; GitHub = { throw 'no' } }
            ($only.Results | Where-Object Source -like 'Chocolatey*').Status | Should -Be 'Not found'
            $only.Description | Should -BeNullOrEmpty
        }
        It 'builds a package spec for the MSI (ProductCode detection and uninstall)' {
            $a = Get-PKSPackagingAdvice -Manifest $m7 -Architecture x64
            $path = Join-Path (Join-Path $tmp 'dl') '7z2409-x64.msi'
            $spec = New-PKSPackageSpec -Manifest $m7 -Advice $a -InstallerPath $path
            $spec.Vendor | Should -Be 'Igor Pavlov'
            $spec.AppName | Should -Be '7-Zip'
            $spec.Version | Should -Be '24.09'
            $spec.InstallType | Should -Be 'MSI'
            $spec.InstallFile | Should -Be '7z2409-x64.msi'
            $spec.SourceFolder | Should -Be (Split-Path $path -Parent)
            $spec.DetectionType | Should -Be 'MSI'
            $spec.DetectionValue | Should -Be '{23170F69-40C1-2702-2409-000001000000}'
            $spec.UninstallType | Should -Be 'MSI'
            $spec.Context | Should -Be 'System'
            $spec.WinGetId | Should -Be $m7.Id
        }
        It 'builds a package spec for an EXE (switches, name detection, uninstall switches)' {
            $a = Get-PKSPackagingAdvice -Manifest $m7 -Architecture arm64
            $spec = New-PKSPackageSpec -Manifest $m7 -Advice $a -InstallerPath (Join-Path $tmp '7z2409-arm64.exe')
            $spec.Architecture | Should -Be 'ARM64'
            $spec.InstallType | Should -Be 'EXE'
            $spec.InstallArgs | Should -Be '/S'
            $spec.DetectionType | Should -Be 'Name'
            $spec.DetectionValue | Should -Be '7-Zip*'
            $spec.DetectionVersion | Should -Be '24.09'
            $spec.UninstallValue | Should -Be '7-Zip'
            $spec.UninstallArgs | Should -Be '/S'
        }
        It 'keeps going when sources fail' {
            $r = Invoke-PKSAppResearch -Name 'Nothing' -Providers @{ Evergreen = { throw 'No Evergreen app' }; Chocolatey = { @() }; GitHub = { throw 'x' } }
            $r.Latest | Should -BeNullOrEmpty
            $r.Results | Should -HaveCount 3
            ($r.Results | Where-Object Source -like 'Vendor*').Status | Should -Be 'Not found'
        }
    }

    Context 'Installer analysis' {
        It 'recognises <Expected>' -ForEach @(
            @{ Name = 'app.msi';       Kind = 'ole'; Ascii = '';                      Wide = '';                        Expected = 'MSI' }
            @{ Name = 'inno.exe';      Kind = 'mz';  Ascii = 'Inno Setup Setup Data'; Wide = '';                        Expected = 'InnoSetup' }
            @{ Name = 'nsis.exe';      Kind = 'mz';  Ascii = '';                      Wide = 'Nullsoft Install System'; Expected = 'NSIS' }
            @{ Name = 'bundle.exe';    Kind = 'mz';  Ascii = '.wixburn';              Wide = '';                        Expected = 'WixBurn' }
            @{ Name = 'is.exe';        Kind = 'mz';  Ascii = '';                      Wide = 'InstallShield';           Expected = 'InstallShield' }
            @{ Name = 'sf.exe';        Kind = 'mz';  Ascii = 'Setup Factory';         Wide = '';                        Expected = 'SetupFactory' }
            @{ Name = 'ia.exe';        Kind = 'mz';  Ascii = 'InstallAnywhere';       Wide = '';                        Expected = 'InstallAnywhere' }
            @{ Name = 'plain.exe';     Kind = 'mz';  Ascii = 'hello';                 Wide = '';                        Expected = 'Unknown' }
            @{ Name = 'pkg.msix';      Kind = 'zip'; Ascii = '';                      Wide = '';                        Expected = 'MSIX' }
        ) {
            $header = switch ($Kind) { 'ole' { [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1) } 'zip' { [byte[]](0x50, 0x4B, 0x03, 0x04) } default { $mz } }
            $p = New-FakeFile -Name $Name -Header $header -Ascii $Ascii -Wide $Wide
            $i = Get-PKSInstallerInfo -Path $p
            $i.Type | Should -Be $Expected
            $i.PsadtInstall | Should -Not -BeNullOrEmpty
        }
        It 'writes ready-to-use PSADT lines for Inno Setup' {
            $i = Get-PKSInstallerInfo -Path (New-FakeFile -Name "o'brien setup.exe" -Header $mz -Ascii 'Inno Setup Setup Data')
            $i.PsadtInstall | Should -Be "Start-ADTProcess -FilePath 'o''brien setup.exe' -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'"
        }
        It 'builds uninstall lines' {
            New-PKSPsadtUninstallLine -Type MSI -ProductCode '23170f69-40c1-2702-2409-000001000000' | Should -Be "Start-ADTMsiProcess -Action Uninstall -ProductCode '{23170F69-40C1-2702-2409-000001000000}'"
            New-PKSPsadtUninstallLine -Type InnoSetup -DisplayName "Bob's Tool" | Should -Be "Uninstall-ADTApplication -Name 'Bob''s Tool' -NameMatch Contains -ApplicationType EXE -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART'"
        }
        It 'maps WinGet installer types to profiles' {
            (Get-PKSSwitchProfile -Type 'nullsoft').Type | Should -Be 'NSIS'
            (Get-PKSSwitchProfile -Type 'burn').Install | Should -Be '/quiet /norestart'
            (Get-PKSSwitchProfile -Type 'whatever').Type | Should -Be 'Unknown'
        }
    }

    Context 'Logs and exit codes' {
        It 'reads CMTrace logs and flags severities' {
            $log = Join-Path $tmp 'psadt.log'
            $lines = @(
                '<![LOG[[Install] :: Starting]LOG]!><time="10:00:00.000+60" date="12-06-2026" component="Open-ADTSession" context="SYSTEM" type="1" thread="1" file="x">'
                '<![LOG[APT :: low disk]LOG]!><time="10:00:01.000+60" date="12-06-2026" component="APT" context="SYSTEM" type="2" thread="1" file="x">'
                '<![LOG[Execution failed with exit code [1603].]LOG]!><time="10:00:02.000+60" date="12-06-2026" component="Start-ADTMsiProcess" context="SYSTEM" type="3" thread="1" file="x">'
                '<![LOG[The installer failed silently]LOG]!><time="10:00:03.000+60" date="12-06-2026" component="Install" context="SYSTEM" type="1" thread="1" file="x">'
            )
            [System.IO.File]::WriteAllText($log, ($lines -join "`r`n"))
            $r = Read-PKSCMTraceLog -Path $log
            $r | Should -HaveCount 4
            $r[1].Severity | Should -Be 'Warning'
            $r[2].Severity | Should -Be 'Error'
            $r[2].Component | Should -Be 'Start-ADTMsiProcess'
            $r[3].Severity | Should -Be 'Error?'
            $r[0].Time | Should -Be '12-06-2026 10:00:00.000'
        }
        It 'reads plain text logs' {
            $log = Join-Path $tmp 'setup.txt'
            [System.IO.File]::WriteAllText($log, "ok line`r`nERROR something broke`r`nwarning: careful")
            $r = Read-PKSCMTraceLog -Path $log
            $r.Severity | Should -Be @('Info', 'Error?', 'Warning')
        }
        It 'explains exit code <Code>' -ForEach @(
            @{ Code = 0;     Match = 'Success';        Ok = $true }
            @{ Code = 3010;  Match = 'restart';        Ok = $true }
            @{ Code = 1602;  Match = 'DEFERRAL';       Ok = $false }
            @{ Code = 1603;  Match = 'Fatal';          Ok = $false }
            @{ Code = 60001; Match = 'unhandled';      Ok = $false }
            @{ Code = 69005; Match = '69000-69999';    Ok = $false }
            @{ Code = 70003; Match = 'closed';         Ok = $false }
        ) {
            $i = Get-PKSExitCodeInfo -ExitCode $Code
            $i.Meaning | Should -Match $Match
            $i.IsSuccess | Should -Be $Ok
        }
    }

    Context 'Script library' {
        It 'every snippet has a title and category and is valid PowerShell' {
            $lib = @(Get-PKSScriptLibrary -Path (Join-Path $repoRoot 'PackagerStudio/Scripts'))
            $lib.Count | Should -BeGreaterOrEqual 10
            foreach ($s in $lib)
            {
                $s.Category | Should -Not -Be 'General' -Because "$($s.File) needs '# Category:'"
                $s.Title | Should -Not -Be ([System.IO.Path]::GetFileNameWithoutExtension($s.File)) -Because "$($s.File) needs '# Title:'"
                $errs = $null
                [void][System.Management.Automation.Language.Parser]::ParseInput($s.Content, [ref]$null, [ref]$errs)
                @($errs).Count | Should -Be 0 -Because "$($s.File) must parse"
            }
        }
        It 'never creates desktop shortcuts (company policy)' {
            foreach ($s in Get-PKSScriptLibrary -Path (Join-Path $repoRoot 'PackagerStudio/Scripts'))
            {
                $s.Content | Should -Not -Match 'New-ADTShortcut[^\r\n]*envCommonDesktop' -Because $s.File
            }
        }
    }

    Context 'Settings and AI assistant' {
        It 'defaults to AI off' {
            (Get-PKSSettings -Path (Join-Path $tmp 'none.json')).AiProvider | Should -Be 'None'
        }
        It 'refuses to call an AI when it is off' {
            { Invoke-PKSAIAssist -Question 'x' -Settings ([pscustomobject]@{ AiProvider = 'None' }) } | Should -Throw '*off*'
        }
        It 'sends only metadata and the team rules' {
            $i = [pscustomobject]@{ FileName = 'setup.exe'; SizeMB = 12; TypeName = 'Inno Setup'; ProductName = 'Tool'; ProductVersion = '1.0'; CompanyName = 'Contoso'; ProductCode = $null }
            $p = New-PKSAIPrompt -Question 'How?' -InstallerInfo $i
            $p.User | Should -Match 'Inno Setup'
            $p.User | Should -Match 'Question: How\?'
            $p.System | Should -Match 'PSADT'
            $p.System | Should -Match 'Start Menu shortcuts only'
        }
    }
}

Describe 'Package check, sandbox test and update watcher' {
    BeforeAll {
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        Import-Module (Join-Path $repoRoot 'PackagerStudio/PackagerStudio.Core.psm1') -Force
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pks-qa-' + [guid]::NewGuid().ToString('N'))
        $packages = Join-Path $tmp 'Packages'
        function New-TestPackage([string]$Name = 'IgorPavlov_7-Zip_26.06_x64_FR_R1', [string]$Version = '26.06', [string]$Uninstall = "Start-ADTMsiProcess -Action Uninstall -ProductCode '{23170F69-40C1-2702-2606-000001000000}'", [string]$WinGetId = '7zip.7zip', [switch]$NoInstaller, [string]$Extra = '', [string]$Vendor = 'Igor Pavlov', [string]$App = '7-Zip')
        {
            $pkg = Join-Path $packages $Name
            $src = Join-Path $pkg 'Source'
            foreach ($d in 'Files', 'PSAppDeployToolkit', 'Config') { New-Item -ItemType Directory -Path (Join-Path $src $d) -Force | Out-Null }
            New-Item -ItemType Directory -Path (Join-Path $pkg 'Intune') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $src 'Invoke-AppDeployToolkit.exe') -Value 'x'
            Set-Content -LiteralPath (Join-Path (Join-Path $src 'Config') 'config.psd1') -Value '@{}'
            if (-not $NoInstaller) { Set-Content -LiteralPath (Join-Path (Join-Path $src 'Files') '7z2606-x64.msi') -Value 'x' }
            $script = @"
`$adtSession = @{
    AppVendor = '$Vendor'
    AppName = '$App'
    AppVersion = '$Version'
    AppArch = 'x64'
    AppLang = 'FR'
    AppSuccessExitCodes = @(0)
    AppRebootExitCodes = @(1641, 3010)
    AppScriptAuthor = 'Packager'
    RequireAdmin = `$true
}
function Install-ADTDeployment
{
    if (`$adtSession.UseDefaultMsi) { Start-ADTMsiProcess @ExecuteDefaultMSISplat }
    Start-ADTMsiProcess -Action Install -FilePath '7z2606-x64.msi'
    $Extra
}
function Uninstall-ADTDeployment
{
    $Uninstall
}
"@
            Set-Content -LiteralPath (Join-Path $src 'Invoke-AppDeployToolkit.ps1') -Value $script
            Set-Content -LiteralPath (Join-Path (Join-Path $pkg 'Intune') 'Detect-Application.ps1') -Value "if (Test-Path 'HKLM:\SOFTWARE') { Write-Output 'Detected' }; exit 0"
            Set-Content -LiteralPath (Join-Path (Join-Path $pkg 'Intune') 'Intune-Info.txt') -Value 'Install command: Invoke-AppDeployToolkit.exe'
            if ($WinGetId) { @{ PackageName = $Name; Vendor = $Vendor; AppName = $App; Version = $Version; Architecture = 'x64'; Language = 'FR'; Revision = 'R1'; Context = 'System'; WinGetId = $WinGetId } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $pkg 'Package.json') }
            return $pkg
        }
    }
    AfterAll { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    AfterEach { Remove-Item -LiteralPath $packages -Recurse -Force -ErrorAction SilentlyContinue }

    It 'passes a complete package with no blocking issue' {
        $r = Test-PKSPackage -Path (New-TestPackage)
        @($r | Where-Object Status -EQ 'Fail') | Should -HaveCount 0
        ($r | Where-Object Check -EQ 'Install command').Detail | Should -Be "Start-ADTMsiProcess -Action Install -FilePath '7z2606-x64.msi'"
        ($r | Where-Object Check -EQ 'Naming convention').Status | Should -Be 'Pass'
    }
    It 'flags a missing uninstall, a missing installer and hard-coded paths' {
        $r = Test-PKSPackage -Path (New-TestPackage -Uninstall '# nothing yet' -NoInstaller -Extra "Copy-Item 'C:\Users\jdoe\Desktop\app.lic' 'C:\App'")
        ($r | Where-Object Check -EQ 'Uninstall command').Status | Should -Be 'Fail'
        ($r | Where-Object Check -EQ 'Installer files').Status | Should -Be 'Fail'
        ($r | Where-Object Check -EQ 'Installer referenced').Status | Should -Be 'Fail'
        ($r | Where-Object Check -EQ 'Hard-coded paths').Detail | Should -Match 'jdoe'
    }
    It 'warns when the folder name and the script version differ' {
        $r = Test-PKSPackage -Path (New-TestPackage -Version '26.07')
        ($r | Where-Object Check -EQ 'Version consistency').Status | Should -Be 'Warning'
    }
    It 'writes a review sheet with the verdict, commands and checks' {
        $pkg = New-TestPackage -Uninstall '# nothing'
        $sheet = New-PKSReviewSheet -Path $pkg -Reviewer 'Team lead'
        Test-Path -LiteralPath $sheet | Should -BeTrue
        $html = Get-Content -LiteralPath $sheet -Raw
        $html | Should -Match 'NOT READY'
        $html | Should -Match 'Start-ADTMsiProcess -Action Install'
        $html | Should -Match 'Team lead'
        $html | Should -Not -Match '<script'
    }
    It 'prepares a Windows Sandbox test (valid .wsb, runner that parses)' {
        $pkg = New-TestPackage
        $t = New-PKSSandboxTest -PackagePath $pkg -WorkRoot (Join-Path $tmp 'sb') -CloseWhenDone -NoNetwork
        [xml]$wsb = Get-Content -LiteralPath $t.WsbPath -Raw
        $wsb.Configuration.Networking | Should -Be 'Disable'
        @($wsb.Configuration.MappedFolders.MappedFolder) | Should -HaveCount 4
        ($wsb.Configuration.MappedFolders.MappedFolder | Where-Object SandboxFolder -EQ 'C:\Pkg\Results').ReadOnly | Should -Be 'false'
        $wsb.Configuration.LogonCommand.Command | Should -Match 'Run-SandboxTest\.ps1'
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Join-Path $t.Folder 'Runner') 'Run-SandboxTest.ps1'), [ref]$null, [ref]$errs)
        $errs | Should -HaveCount 0
        Test-Path -LiteralPath (Join-Path (Join-Path $t.Folder 'Runner') 'close.flag') | Should -BeTrue
    }
    It 'reads the sandbox result into the package and the quality check' {
        $pkg = New-TestPackage
        $t = New-PKSSandboxTest -PackagePath $pkg -WorkRoot (Join-Path $tmp 'sb')
        '{"Overall":"Fail","Finished":"2026-12-06 15:00","Steps":[{"Step":"Install","Ok":true},{"Step":"Detected after install","Ok":false}]}' | Set-Content -LiteralPath $t.ResultFile
        (Read-PKSSandboxResult -ResultFile $t.ResultFile -PackagePath $pkg).Overall | Should -Be 'Fail'
        $row = Test-PKSPackage -Path $pkg | Where-Object Check -EQ 'Sandbox test'
        $row.Status | Should -Be 'Fail'
        $row.Detail | Should -Match 'Detected after install: FAILED'
    }
    It 'lists the newest revision of each app and finds updates' {
        New-TestPackage -Name 'IgorPavlov_7-Zip_24.09_x64_FR_R1' -Version '24.09' | Out-Null
        New-TestPackage | Out-Null
        New-TestPackage -Name 'Contoso_Tool_1.0_x64_FR_R1' -Version '1.0' -WinGetId '' -Vendor 'Contoso' -App 'Tool' | Out-Null
        $inv = @(Get-PKSPackageInventory -Root $packages)
        $inv | Should -HaveCount 2
        $u = Get-PKSUpdateStatus -Inventory $inv -LatestProvider { param($Id) if ($Id -eq '7zip.7zip') { '26.10' } }
        ($u | Where-Object WinGetId -EQ '7zip.7zip').Status | Should -Be 'Update available'
        ($u | Where-Object WinGetId -EQ '7zip.7zip').Packaged | Should -Be '26.06'
        ($u | Where-Object AppName -EQ '7-Zip' | Select-Object -First 1).Latest | Should -Be '26.10'
        @($u | Where-Object Status -EQ 'No WinGet Id') | Should -HaveCount 1
        (Get-PKSUpdateStatus -Inventory $inv -LatestProvider { '26.06' } | Where-Object WinGetId -EQ '7zip.7zip').Status | Should -Be 'Up to date'
    }
    It 'links a package built outside Studio to its WinGet Id' {
        $pkg = New-TestPackage -Name 'Contoso_Tool_1.0_x64_FR_R1' -Version '1.0' -WinGetId '' -Vendor 'Contoso' -App 'Tool'
        Set-PKSPackageWinGetId -Path $pkg -WinGetId 'Contoso.Tool'
        (Get-PKSPackageInfo -Path $pkg).WinGetId | Should -Be 'Contoso.Tool'
        (Get-PKSPackageInfo -Path $pkg).Version | Should -Be '1.0'
    }
}

Describe 'Reverse engineering of stubborn installers' {
    BeforeAll {
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        Import-Module (Join-Path $repoRoot 'PackagerStudio/PackagerStudio.Core.psm1') -Force
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pks-re-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp | Out-Null
        $bytes = New-Object System.Collections.Generic.List[byte]
        $bytes.AddRange([byte[]](0x4D, 0x5A, 0x90, 0x00)); $bytes.AddRange([byte[]](1..250))
        $bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes('This program cannot be run in DOS mode'))
        $bytes.AddRange([byte[]](1..100))
        $bytes.AddRange([System.Text.Encoding]::Unicode.GetBytes('Usage: setup.exe [/quiet] [/norestart] [/log file] /extract:<dir>'))
        $bytes.AddRange([byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)); $bytes.AddRange([byte[]](1..50))
        $bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes('MSCF')); $bytes.AddRange([byte[]](0, 0, 0, 0, 1, 2)); $bytes.AddRange([byte[]](1..50))
        $bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes('MZ This program cannot be run in DOS mode'))
        $bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes("q?ARR/S`$%k -x&Pg"))
        $crazy = Join-Path $tmp 'crazy setup.exe'
        [System.IO.File]::WriteAllBytes($crazy, $bytes.ToArray())
        $capture = [pscustomobject]@{
            Mode = 'Probe'; Installer = 'VendorSetup.exe'
            Attempts = @(
                [pscustomobject]@{ Switches = '/VERYSILENT'; ExitCode = $null; Result = 'Hung after 120 s (waiting for a click?)'; Seconds = 121 }
                [pscustomobject]@{ Switches = '/quiet'; ExitCode = 0; Result = 'INSTALLED silently: Vendor App 5.2.1'; Seconds = 44 })
            Processes = @([pscustomobject]@{ Name = 'msiexec.exe'; CommandLine = '"C:\Windows\System32\msiexec.exe" /i "C:\Users\X\AppData\Local\Temp\{AB}\Vendor_App.msi" /qn ALLUSERS=1 LICENSESERVER=lic01 CLIENTUILEVEL=3 REBOOT=ReallySuppress' })
            NewUninstall = @([pscustomobject]@{ Key = '{11111111-2222-3333-4444-555555555555}'; DisplayName = 'Vendor App'; DisplayVersion = '5.2.1'; WindowsInstaller = $true; UninstallString = 'MsiExec.exe /X{11111111-2222-3333-4444-555555555555}'; QuietUninstallString = $null })
            NewServices = @('VendorSvc'); NewShortcuts = @(); NewFolders = @('C:\Program Files\Vendor'); NewTasks = @()
            Payload = @(
                [pscustomobject]@{ Name = 'Temp_{AB}_Vendor_App.msi'; Original = 'C:\Users\X\AppData\Local\Temp\{AB}\Vendor_App.msi'; SizeKB = 52000 }
                [pscustomobject]@{ Name = 'Temp_{AB}_data1.cab'; Original = 'C:\Users\X\AppData\Local\Temp\{AB}\data1.cab'; SizeKB = 90000 })
        }
    }
    AfterAll { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

    It 'finds the MSI, CAB and nested EXE packed inside' {
        $p = @(Find-PKSEmbeddedPayload -Path $crazy)
        $p.Payload | Should -Contain 'MSI / OLE package'
        $p.Payload | Should -Contain 'CAB archive'
        ($p | Where-Object Payload -EQ 'Nested EXE').Count | Should -Be 1
    }
    It 'reads the switches from the help text and ignores binary noise' {
        $h = @(Get-PKSSwitchHints -Path $crazy)
        $h.Switch | Should -Contain '/quiet'
        $h.Switch | Should -Contain '/norestart'
        ($h | Where-Object Switch -EQ '/quiet').Confidence | Should -Be 'High'
        $h.Switch | Should -Not -Contain '/S'
        $h.Switch | Should -Not -Contain '-x'
    }
    It 'builds a probe list that starts with the switches found in the file' {
        $r = Get-PKSReverseReport -Path $crazy
        $r.ProbeSwitches[0] | Should -Be '/quiet'
        $r.ProbeSwitches | Should -Contain '/S'
        ($r.ProbeSwitches | Where-Object { $_ -match '<|\bor\b' }) | Should -BeNullOrEmpty
        $r.Summary | Should -Match 'MSI is packed inside'
    }
    It 'knows the extraction methods of each technology' {
        (Get-PKSExtractionMethods -Type WixBurn -FileName 'b.exe').Command | Should -Contain '"b.exe" -layout C:\Extract'
        (Get-PKSExtractionMethods -Type InnoSetup).Method | Should -Contain 'innoextract'
        (Get-PKSExtractionMethods -Type Unknown).Method | Should -Contain '7-Zip (any EXE)'
    }
    It 'prepares a capture session in Windows Sandbox' {
        $s = New-PKSCaptureSession -InstallerPath $crazy -Mode Probe -Switches '/quiet', '/S' -TimeoutSeconds 60 -WorkRoot (Join-Path $tmp 'cap') -NoNetwork
        [xml]$wsb = Get-Content -LiteralPath $s.WsbPath -Raw
        $wsb.Configuration.Networking | Should -Be 'Disable'
        ($wsb.Configuration.MappedFolders.MappedFolder | Where-Object SandboxFolder -EQ 'C:\Cap\Installer').ReadOnly | Should -Be 'true'
        $cfg = Get-Content -LiteralPath (Join-Path (Join-Path $s.Folder 'Runner') 'capture.json') -Raw | ConvertFrom-Json
        $cfg.FileName | Should -Be 'crazy setup.exe'
        @($cfg.Switches) | Should -HaveCount 2
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Join-Path $s.Folder 'Runner') 'Capture-Installer.ps1'), [ref]$null, [ref]$errs)
        $errs | Should -HaveCount 0
    }
    It 'ignores junk switch strings like the ones seen in Inno Setup binaries' {
        $f = Join-Path $tmp 'inno-like.exe'
        $b = New-Object System.Collections.Generic.List[byte]
        $b.AddRange([byte[]](0x4D, 0x5A, 0x90, 0x00)); $b.AddRange([byte[]](1..200))
        foreach ($junk in '-R=(`', '-h=n', '/X=<', '-r=vA', '/DIR="x:\dirname"', '/NORESTART')
        {
            $b.Add(0); $b.AddRange([System.Text.Encoding]::ASCII.GetBytes($junk)); $b.Add(0)
        }
        [System.IO.File]::WriteAllBytes($f, $b.ToArray())
        $h = @(Get-PKSSwitchHints -Path $f).Switch
        $h | Should -Contain '/NORESTART'
        $h | Should -Contain '/DIR="x:\dirname"'
        foreach ($junk in '-R=(`', '-h=n', '/X=<', '-r=vA') { $h | Should -Not -Contain $junk }
    }
    It 'plans the extraction by technology' {
        $f = Join-Path $tmp 'inno-old.exe'
        [System.IO.File]::WriteAllBytes($f, [byte[]](@(0x4D, 0x5A) + [System.Text.Encoding]::ASCII.GetBytes('xx Inno Setup Setup Data (6.0.5) yy')))
        $p = Get-PKSExtractPlan -Path $f -Type InnoSetup
        $p.Host[0].Tool | Should -Be 'innoextract'
        $p.Sandbox[0].Arguments | Should -Match '/DIR="C:\\Cap\\Results\\Extract"'
        $f2 = Join-Path $tmp 'inno-new.exe'
        [System.IO.File]::WriteAllBytes($f2, [byte[]](@(0x4D, 0x5A) + [System.Text.Encoding]::ASCII.GetBytes('xx Inno Setup Setup Data (6.3.3) yy')))
        Get-PKSInnoVersion -Path $f2 | Should -Be '6.3.3'
        $p2 = Get-PKSExtractPlan -Path $f2 -Type InnoSetup
        $p2.Host.Tool | Should -Not -Contain 'innoextract'
        ($p2.Notes -join ' ') | Should -Match 'up to 6\.1'
        (Get-PKSExtractPlan -Path $f -Type MSI).Host[0].Tool | Should -Be 'msiexec-admin'
        (Get-PKSExtractPlan -Path $f -Type WixBurn).Sandbox[0].Arguments | Should -Be '-layout "C:\Cap\Results\Extract" /quiet'
        (Get-PKSExtractPlan -Path $f -Type InstallShield).Sandbox[0].Arguments | Should -Be '/a /s /v"/qn TARGETDIR=\"C:\Cap\Results\Extract\""'
        (Get-PKSExtractPlan -Path $f -Type AdvancedInstaller).Sandbox[0].Arguments | Should -Be '/extract:"C:\Cap\Results\Extract"'
        $nsis = Get-PKSExtractPlan -Path $f -Type NSIS
        $nsis.Host[0].Tool | Should -Be '7zip'
        $nsis.Sandbox | Should -BeNullOrEmpty
    }
    It 'tells the three kinds of InstallShield apart' {
        $mk = {
            param($n, [string[]]$strings, [switch]$Ole)
            $b = New-Object System.Collections.Generic.List[byte]
            $b.AddRange([byte[]](0x4D, 0x5A, 0x90, 0x00)); $b.AddRange([byte[]](1..200))
            if ($Ole) { $b.AddRange([byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)) }
            foreach ($s in $strings) { $b.AddRange([System.Text.Encoding]::Unicode.GetBytes($s)) }
            $f = Join-Path $tmp $n
            [System.IO.File]::WriteAllBytes($f, $b.ToArray())
            $f
        }
        $script1 = & $mk 'is-script.exe' 'data1.hdr', 'setup.inx', 'ISRT.dll'
        (Get-PKSInstallShieldKind -Path $script1).Kind | Should -Be 'InstallScript'
        (Get-PKSInstallShieldKind -Path (& $mk 'is-scriptmsi.exe' 'setup.inx' -Ole)).Kind | Should -Be 'InstallScriptMSI'
        (Get-PKSInstallShieldKind -Path (& $mk 'is-basic.exe' '[Startup]', 'PackageName=Vendor App.msi')).Kind | Should -Be 'BasicMSI'
        (Get-PKSInstallShieldKind -Path (& $mk 'is-none.exe' 'nothing')).Kind | Should -Be 'Unknown'
        $plan = Get-PKSExtractPlan -Path $script1 -Type InstallShield
        $plan.Sandbox | Should -BeNullOrEmpty
        ($plan.Notes -join ' ') | Should -Match 'Record answer file'
    }
    It 'writes InstallScript code that replays both answer files and checks ResultCode' {
        $code = Get-PKSInstallShieldScript -FileName 'setup.exe' -AppName 'Vendor Tool' -UninstallString '"C:\Program Files (x86)\InstallShield Installation Information\{1A2B3C4D-1111-2222-3333-444455556666}\setup.exe" -runfromtemp -l0x0409 -removeonly'
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$null, [ref]$errs)
        $errs | Should -HaveCount 0
        $code | Should -Match '/s /f1`"\$\(\$adtSession\.DirFiles\)\\setup\.iss`"'
        $code | Should -Match '\$\{env:ProgramFiles\(x86\)\}\\InstallShield Installation Information\\\{1A2B3C4D'
        $code | Should -Match '-runfromtemp -l0x0409 -removeonly /s /f1`"\$\(\$adtSession\.DirFiles\)\\uninstall\.iss`"'
        ([regex]::Matches($code, 'ResultCode=\(-\?\\d\+\)')).Count | Should -Be 2
        Get-PKSInstallShieldResultCode -Code -3 | Should -Match 'not recorded'
        Get-PKSInstallShieldResultCode -Code -12 | Should -Match 'out of order'
    }
    It 'turns an InstallShield recording into the full install and uninstall code' {
        $c = [pscustomobject]@{
            Mode = 'Record'; Installer = 'setup.exe'; RecordType = 'InstallShield'; Replay = 'x'
            Attempts = @([pscustomobject]@{ Switches = '/r /f1'; ExitCode = 0; Result = 'Recording finished' })
            UninstallAttempts = @([pscustomobject]@{ Command = 'setup.exe -removeonly /r'; Result = 'Uninstall recorded (app removed)'; ExitCode = 0 })
            NewUninstall = @([pscustomobject]@{ Key = '{1A2B3C4D-1111-2222-3333-444455556666}'; DisplayName = 'Vendor Tool'; DisplayVersion = '9.1'; WindowsInstaller = $false; UninstallString = '"C:\Program Files (x86)\InstallShield Installation Information\{1A2B3C4D-1111-2222-3333-444455556666}\setup.exe" -runfromtemp -l0x0409 -removeonly' })
            Payload = @([pscustomobject]@{ Name = 'setup.iss'; Original = 'setup.iss'; SizeKB = 1 }, [pscustomobject]@{ Name = 'uninstall.iss'; Original = 'uninstall.iss'; SizeKB = 1 })
        }
        $r = ConvertFrom-PKSCapture -Capture $c
        $r.Code | Should -Match 'Copy setup\.iss and uninstall\.iss'
        $r.Code | Should -Match 'uninstall\.iss`" /f2'
        $r.Code | Should -Match "Programs list name: 'Vendor Tool\*'"
        $r.AnswerFile.Name | Should -Be 'setup.iss'
        ($r.Findings | Where-Object Kind -EQ 'Uninstall try').Value | Should -Match 'Uninstall recorded'
    }
    It 'reads the requested execution level from the manifest' {
        $f = Join-Path $tmp 'peruser.exe'
        $b = New-Object System.Collections.Generic.List[byte]
        $b.AddRange([byte[]](0x4D, 0x5A, 0x90, 0x00)); $b.AddRange([byte[]](1..200))
        $b.AddRange([System.Text.Encoding]::ASCII.GetBytes('<assembly xmlns="urn:schemas-microsoft-com:asm.v1"><trustInfo><security><requestedPrivileges><requestedExecutionLevel level="asInvoker" uiAccess="false"/></requestedPrivileges></security></trustInfo></assembly>'))
        [System.IO.File]::WriteAllBytes($f, $b.ToArray())
        $id = Get-PKSFileIdentity -Path $f
        $id.ExecutionLevel | Should -Be 'asInvoker'
        ($id.Notes -join ' ') | Should -Match 'per-user'
        $id.SHA256 | Should -Match '^[0-9A-F]{64}$'
    }
    It 'explains MSI custom action types' {
        (Get-PKSCustomActionRisk -Type 38).Risk | Should -Be 'High'
        (Get-PKSCustomActionRisk -Type 3074).Kind | Should -Be 'EXE (stored in Binary)'
        (Get-PKSCustomActionRisk -Type 3074).NoImpersonate | Should -BeTrue
        (Get-PKSCustomActionRisk -Type 19).Risk | Should -Be 'High'
        (Get-PKSCustomActionRisk -Type 51).Risk | Should -Be 'Low'
    }
    It 'builds the MSI report: UI-only actions, warnings, interesting properties, ADDLOCAL' {
        $row = { param($h) [pscustomobject]$h }
        $m = ConvertTo-PKSMsiReport -Properties @((& $row @{ Property = 'ProductName'; Value = 'App' }), (& $row @{ Property = 'ALLUSERS'; Value = '' }), (& $row @{ Property = 'AUTOUPDATE'; Value = '1' }), (& $row @{ Property = 'ProductCode'; Value = '{X}' })) `
            -Features @((& $row @{ Feature = 'Main'; Title = 'Main'; Level = '1' }), (& $row @{ Feature = 'Extra'; Title = 'Extra'; Level = '4' })) `
            -CustomActions @((& $row @{ Action = 'CheckLic'; Type = '38'; Source = ''; Target = 'x' }), (& $row @{ Action = 'SetSrv'; Type = '51'; Source = 'SERVERNAME'; Target = '[EDIT1]' })) `
            -ExecuteSequence @((& $row @{ Action = 'CheckLic'; Condition = 'NOT Installed' })) -UISequence @((& $row @{ Action = 'SetSrv'; Condition = '' })) `
            -LaunchConditions @((& $row @{ Condition = 'VersionNT>=603'; Description = 'Windows 8.1 or later' })) -Media @((& $row @{ DiskId = '1'; Cabinet = 'data1.cab' })) -WordCount 0 -Template 'x64;1033'
        $m.CustomActions[0].Action | Should -Be 'CheckLic'
        ($m.CustomActions | Where-Object Action -EQ 'SetSrv').UIOnly | Should -BeTrue
        ($m.CustomActions | Where-Object Action -EQ 'SetSrv').Note | Should -Match 'SERVERNAME'
        ($m.Warnings -join ' ') | Should -Match 'ALLUSERS'
        ($m.Warnings -join ' ') | Should -Match 'External \.cab'
        ($m.Warnings -join ' ') | Should -Match 'Windows 8\.1'
        $m.InterestingProperties.Property | Should -Contain 'AUTOUPDATE'
        $m.AddLocalHint | Should -Be 'ADDLOCAL=Main'
        $m.Platform | Should -Be 'x64'
    }
    It 'parses transform property lines and refuses bad ones' {
        $h = ConvertFrom-PKSPropertyLines -Text "# note`nALLUSERS=1`n  LICENSESERVER = ""lic01:27000""`n"
        $h['ALLUSERS'] | Should -Be '1'
        $h['LICENSESERVER'] | Should -Be 'lic01:27000'
        { ConvertFrom-PKSPropertyLines -Text 'not a property' } | Should -Throw '*PROPERTY=Value*'
        { ConvertFrom-PKSPropertyLines -Text "X=it's" } | Should -Throw '*Single quotes*'
    }
    It 'knows how to record and replay answer files' {
        $r = Get-PKSRecordArguments -Type InstallShield -FileName 'setup.exe'
        $r.Arguments | Should -Match '/r /f1'
        $r.AnswerFile | Should -Be 'setup.iss'
        $errs = $null
        foreach ($t in 'InstallShield', 'InnoSetup', 'InstallAnywhere')
        {
            [void][System.Management.Automation.Language.Parser]::ParseInput((Get-PKSRecordArguments -Type $t).Replay, [ref]$null, [ref]$errs)
            $errs | Should -HaveCount 0
        }
        Get-PKSRecordArguments -Type NSIS | Should -BeNullOrEmpty
    }
    It 'prepares help and record sessions' {
        $s = New-PKSCaptureSession -InstallerPath $crazy -Mode Record -Arguments '/r /f1"C:\Cap\Results\Payload\setup.iss"' -Replay 'Start-ADTProcess x' -RecordType InstallShield -RecordUninstall -ProbeUninstall -WorkRoot (Join-Path $tmp 'cap2')
        $cfg = Get-Content -LiteralPath (Join-Path (Join-Path $s.Folder 'Runner') 'capture.json') -Raw | ConvertFrom-Json
        $cfg.Mode | Should -Be 'Record'
        $cfg.Arguments | Should -Match 'setup\.iss'
        $cfg.ProbeUninstall | Should -BeTrue
        $cfg.Replay | Should -Be 'Start-ADTProcess x'
        $cfg.RecordType | Should -Be 'InstallShield'
        $cfg.RecordUninstall | Should -BeTrue
    }
    It 'uses the verified silent uninstall, the main EXE and the recorded answer file' {
        $c = [pscustomobject]@{
            Mode = 'Probe'; Installer = 'tool-setup.exe'; Replay = ''
            Attempts = @([pscustomobject]@{ Switches = '/S'; ExitCode = 0; Result = 'INSTALLED silently: Tool 3.1' })
            UninstallAttempts = @([pscustomobject]@{ Command = 'C:\Program Files\Tool\uninst.exe /VERYSILENT'; Result = 'Hung (waiting for a click?)'; ExitCode = $null }, [pscustomobject]@{ Command = 'C:\Program Files\Tool\uninst.exe /S'; Result = 'REMOVED silently'; ExitCode = 0 })
            NewUninstall = @([pscustomobject]@{ Key = 'Tool'; DisplayName = 'Tool'; DisplayVersion = '3.1'; WindowsInstaller = $false; UninstallString = '"C:\Program Files\Tool\uninst.exe"'; QuietUninstallString = $null })
            MainExecutables = @([pscustomobject]@{ Path = 'C:\Program Files\Tool\tool.exe'; FileVersion = '3.1.0.12' })
            Help = @([pscustomobject]@{ Switch = '/?'; Text = 'Usage: /S silent' })
        }
        $r = ConvertFrom-PKSCapture -Capture $c
        $r.Code | Should -Match "Uninstall-ADTApplication -Name 'Tool' -ApplicationType EXE -ArgumentList '/S'"
        $r.Code | Should -Match '%ProgramFiles%\\Tool\\tool\.exe  version >= 3\.1\.0\.12'
        ($r.Findings | Where-Object Kind -EQ 'Help screen').Value | Should -Match 'Usage'
        $rec = Get-PKSRecordArguments -Type InnoSetup
        $c2 = [pscustomobject]@{ Mode = 'Record'; Installer = 'setup.exe'; Replay = $rec.Replay; Attempts = @(); Payload = @([pscustomobject]@{ Name = 'setup.inf'; Original = 'setup.inf'; SizeKB = 1 }) }
        $r2 = ConvertFrom-PKSCapture -Capture $c2
        $r2.AnswerFile.Name | Should -Be 'setup.inf'
        $r2.Code | Should -Match 'LOADINF'
    }
    It 'turns a capture into PSADT code (working switch, extracted MSI, uninstall, detection)' {
        $r = ConvertFrom-PKSCapture -Capture $capture
        $r.Winner.Switches | Should -Be '/quiet'
        $r.Code | Should -Match "Start-ADTProcess -FilePath 'VendorSetup.exe' -ArgumentList '/quiet'"
        $r.Code | Should -Match "Start-ADTMsiProcess -Action Install -FilePath 'Vendor_App.msi' -AdditionalArgumentList 'ALLUSERS=1 LICENSESERVER=lic01'"
        $r.Code | Should -Match 'external \.cab'
        $r.Code | Should -Match "-ProductCode '\{11111111-2222-3333-4444-555555555555\}'"
        ($r.Findings | Where-Object Kind -EQ 'Service').Value | Should -Be 'VendorSvc'
    }
}

Describe 'Packager Studio window' -Skip:$notWindows {
    It 'loads the XAML and finds every named control used by the code' {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        [xml]$xaml = Get-Content -LiteralPath (Join-Path $repoRoot 'PackagerStudio/UI/MainWindow.xaml') -Raw -Encoding UTF8
        $window = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
        $window | Should -Not -BeNullOrEmpty
        $code = Get-Content -LiteralPath (Join-Path $repoRoot 'PackagerStudio/PackagerStudio.ps1') -Raw
        $used = [regex]::Matches($code, '\$ui\.([A-Za-z0-9]+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        foreach ($n in $used)
        {
            $window.FindName($n) | Should -Not -BeNullOrEmpty -Because "the code uses `$ui.$n"
        }
        $window.Close()
    }

    It 'starts end-to-end: branding, window shown and closed (smoke test)' {
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $out = & $exe -NoProfile -ExecutionPolicy Bypass -STA -File (Join-Path $repoRoot 'PackagerStudio\PackagerStudio.ps1') -SmokeTest 2>&1
        $text = ($out | Out-String)
        $LASTEXITCODE | Should -Be 0 -Because $text
        $text | Should -Match 'SMOKE OK'
    }
}
