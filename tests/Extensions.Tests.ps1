#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
# Unit tests for the APT functions in PSAppDeployToolkit.Extensions (Windows only: loads the real PSADT 4.1.8 module).

BeforeDiscovery {
    $script:notWindows = -not ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows)
}

Describe 'APT extensions' -Skip:$notWindows {
    BeforeAll {
        $repoRoot = Split-Path -Path $PSScriptRoot -Parent
        Import-Module (Join-Path $repoRoot 'PSAppDeployToolkit\PSAppDeployToolkit.psd1') -Force
        Import-Module (Join-Path $repoRoot 'PSAppDeployToolkit.Extensions\PSAppDeployToolkit.Extensions.psd1') -Force
        $ext = 'PSAppDeployToolkit.Extensions'
        $testKey = 'SOFTWARE\PSADT-Deployments-PesterTest'
        InModuleScope $ext -Parameters @{ k = $testKey } { param($k) $Script:APTConfig.MarkerKey = $k }
    }

    AfterAll {
        Remove-Item -Path "HKCU:\$testKey" -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path 'HKCU:\SOFTWARE\APT-PesterDetect' -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'Module' {
        It 'exports the APT functions' {
            foreach ($f in 'Write-APTLog', 'Invoke-APTCustomDetection', 'Close-APTProcess', 'Set-APTDeploymentMarker', 'Get-APTDeploymentMarker')
            {
                Get-Command -Name $f -Module $ext -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty -Because "$f must be exported"
            }
        }
        It 'keeps the v3 APT names as aliases' {
            (Get-Alias -Name 'APT-RunCustomDetection').ResolvedCommandName | Should -Be 'Invoke-APTCustomDetection'
            (Get-Alias -Name 'APT-CloseProcesses').ResolvedCommandName | Should -Be 'Close-APTProcess'
        }
        It 'registers the PreClose callback exactly once, even after a re-import' {
            Import-Module (Join-Path $repoRoot 'PSAppDeployToolkit.Extensions\PSAppDeployToolkit.Extensions.psd1') -Force
            InModuleScope $ext -Parameters @{ k = $testKey } { param($k) $Script:APTConfig.MarkerKey = $k }
            # Get-ADTModuleCallback returns the list as one object: enumerate it with foreach.
            $found = @(foreach ($cb in (Get-ADTModuleCallback -Hookpoint PreClose)) { if ($cb.Name -eq 'Write-APTDeploymentResult') { $cb } })
            $found | Should -HaveCount 1
            $found[0].Module.Name | Should -Be $ext
        }
    }

    Context 'Write-APTLog' {
        It 'prefixes messages with "APT :: "' {
            Mock -ModuleName $ext Write-ADTLogEntry { }
            Write-APTLog -Message 'hello' -Severity 2
            Should -Invoke -ModuleName $ext Write-ADTLogEntry -Times 1 -Exactly -ParameterFilter { $Message -eq 'APT :: hello' -and $Severity -eq 2 }
        }
    }

    Context 'Invoke-APTCustomDetection' {
        It 'FilePath: <Case>' -ForEach @(
            @{ Case = 'existing file';               Path = '%SystemRoot%\System32\notepad.exe'; Min = $null;  Expected = $true }
            @{ Case = 'existing file, version ok';   Path = '%SystemRoot%\System32\notepad.exe'; Min = '1.0';  Expected = $true }
            @{ Case = 'existing file, version low';  Path = '%SystemRoot%\System32\notepad.exe'; Min = '99.0'; Expected = $false }
            @{ Case = 'missing file';                Path = 'C:\Nope\nothing.exe';              Min = $null;  Expected = $false }
        ) {
            $p = @{ FilePath = $Path }
            if ($Min) { $p.MinimumVersion = $Min }
            Invoke-APTCustomDetection @p | Should -Be $Expected
        }

        It 'RegistryKey: <Case>' -ForEach @(
            @{ Case = 'key only';                 Value = $null;     Expect = $null; Expected = $true }
            @{ Case = 'value >= expected';        Value = 'Version'; Expect = '2.0'; Expected = $true }
            @{ Case = 'value equals text';        Value = 'Channel'; Expect = 'Stable'; Expected = $true }
            @{ Case = 'value lower than expected'; Value = 'Version'; Expect = '3.0'; Expected = $false }
            @{ Case = 'missing value';            Value = 'Nope';    Expect = $null; Expected = $false }
        ) {
            New-Item -Path 'HKCU:\SOFTWARE\APT-PesterDetect' -Force | Out-Null
            Set-ItemProperty -Path 'HKCU:\SOFTWARE\APT-PesterDetect' -Name 'Version' -Value '2.1'
            Set-ItemProperty -Path 'HKCU:\SOFTWARE\APT-PesterDetect' -Name 'Channel' -Value 'Stable'
            $p = @{ RegistryKey = 'HKEY_CURRENT_USER\SOFTWARE\APT-PesterDetect' }
            if ($Value) { $p.ValueName = $Value }
            if ($Expect) { $p.ExpectedValue = $Expect }
            Invoke-APTCustomDetection @p | Should -Be $Expected
        }

        It 'DisplayName: minimum version <Min> -> <Expected>' -ForEach @(
            @{ Min = $null; Expected = $true }
            @{ Min = '1.2'; Expected = $true }
            @{ Min = '2.0'; Expected = $false }
        ) {
            Mock -ModuleName $ext Get-ADTApplication { [pscustomobject]@{ DisplayName = 'Contoso Tool'; DisplayVersion = '1.5' } }
            $p = @{ DisplayName = 'Contoso*' }
            if ($Min) { $p.MinimumVersion = $Min }
            Invoke-APTCustomDetection @p | Should -Be $Expected
        }

        It 'ProductCode: found / not found' {
            Mock -ModuleName $ext Get-ADTApplication { [pscustomobject]@{ DisplayName = 'X'; DisplayVersion = '1' } }
            Invoke-APTCustomDetection -ProductCode '{23170F69-40C1-2702-2409-000001000000}' | Should -BeTrue
            Mock -ModuleName $ext Get-ADTApplication { }
            Invoke-APTCustomDetection -ProductCode '{23170F69-40C1-2702-2409-000001000000}' | Should -BeFalse
        }

        It 'ScriptBlock and the v3 alias' {
            APT-RunCustomDetection -ScriptBlock { $true } | Should -BeTrue
            APT-RunCustomDetection -ScriptBlock { $false } | Should -BeFalse
        }
    }

    Context 'Close-APTProcess' {
        It 'stops a running process and reports it' {
            $p = Start-Process -FilePath "$env:SystemRoot\System32\PING.EXE" -ArgumentList '-n 120 127.0.0.1' -WindowStyle Hidden -PassThru
            Start-Sleep -Seconds 1
            Close-APTProcess -Name 'PING.exe' -TimeoutSeconds 2 | Should -BeGreaterOrEqual 1
            $p.Refresh()
            $p.HasExited | Should -BeTrue
        }
        It 'returns 0 when nothing is running' {
            APT-CloseProcesses -Name 'apt-not-a-real-process' | Should -Be 0
        }
    }

    Context 'Deployment marker' {
        It 'maps exit code <Code> to <Result>' -ForEach @(
            @{ Code = 0;     Result = 'Success' }
            @{ Code = 3010;  Result = 'RebootRequired' }
            @{ Code = 1602;  Result = 'Deferred' }
            @{ Code = 1618;  Result = 'Retry' }
            @{ Code = 60001; Result = 'Failed' }
        ) {
            Set-APTDeploymentMarker -InstallName 'Contoso_Tool_1.5_x64_FR_01' -AppVendor 'Contoso' -AppName 'Tool' -AppVersion '1.5' -DeploymentType Install -ExitCode $Code -Hive HKCU
            $m = Get-APTDeploymentMarker -InstallName 'Contoso_Tool_1.5_x64_FR_01' -Hive HKCU
            $m.Result | Should -Be $Result
            $m.ExitCode | Should -Be $Code
            $m.AppName | Should -Be 'Tool'
        }
        It 'does nothing with -WhatIf' {
            Set-APTDeploymentMarker -InstallName 'WhatIf_App' -DeploymentType Install -ExitCode 0 -Hive HKCU -WhatIf
            Get-APTDeploymentMarker -InstallName 'WhatIf_App' -Hive HKCU | Should -BeNullOrEmpty
        }
    }
}
