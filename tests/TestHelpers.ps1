<#
    Dot-source this file to load the Packaging Console logic WITHOUT showing the window.
    Every top-level function of New-ADTPackage-GUI.ps1 is imported, and the WinForms controls
    are replaced by simple mock objects, so tests exercise the real generator code.
#>
$RepoRoot = Split-Path -Path $PSScriptRoot -Parent
$GuiPath = Join-Path -Path $RepoRoot -ChildPath 'New-ADTPackage-GUI.ps1'

$guiAst = [System.Management.Automation.Language.Parser]::ParseFile($GuiPath, [ref]$null, [ref]$null)
foreach ($fn in $guiAst.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false))
{
    . ([scriptblock]::Create($fn.Extent.Text))
}
$excludedAst = $guiAst.Find({ param($a) $a -is [System.Management.Automation.Language.AssignmentStatementAst] -and $a.Left.Extent.Text -eq '$ExcludedItems' }, $true)
$ExcludedItems = . ([scriptblock]::Create($excludedAst.Right.Extent.Text))

# Same globals the console sets up at start-up
$Root           = $RepoRoot
$TemplateScript = Join-Path -Path $Root -ChildPath 'Invoke-AppDeployToolkit.ps1'
$ConfigFile     = Join-Path -Path $Root -ChildPath 'Config\config.psd1'
$DefaultOutput  = Join-Path -Path $Root -ChildPath 'Packages'
$IntuneWinUtil  = Join-Path -Path $Root -ChildPath 'IntuneWinAppUtil.exe'
$TemplateText   = [System.IO.File]::ReadAllText($TemplateScript)
$CompanyName    = (Import-PowerShellDataFile -Path $ConfigFile).Toolkit.CompanyName
$PsadtVersion   = 'unknown'
if ($TemplateText -match "DeployAppScriptVersion\s*=\s*'([^']+)'") { $PsadtVersion = $Matches[1] }

function New-MockControl
{
    [pscustomobject]@{ Text = ''; Checked = $false; Value = 1; Enabled = $true; Cursor = $null; Items = (New-Object System.Collections.ArrayList) }
}

$MockNames = @(
    'txtVendor', 'txtAppName', 'txtVersion', 'cmbArch', 'cmbLang', 'numRev', 'txtAuthor', 'txtProcs', 'rbSystem', 'rbUser',
    'txtSource', 'lstFiles', 'txtOutput', 'chkDefer', 'numDefer', 'chkEndMsg', 'txtEndMsg',
    'rbInstMsi', 'rbInstExe', 'cmbInstFile', 'btnReadMsi', 'cmbMst', 'lblMst', 'lblInstArgs', 'txtInstArgs', 'txtInstPreview',
    'rbDetMsi', 'rbDetName', 'rbDetFile', 'rbDetReg', 'lblDet1', 'lblDet2', 'lblDet3', 'txtDet1', 'txtDet2', 'txtDet3', 'chkSkipIfPresent', 'txtDetPreview',
    'rbUnName', 'rbUnMsi', 'rbUnExe', 'lblUn1', 'cmbUn1', 'lblUn2', 'txtUn2', 'lblUnMatch', 'cmbUnMatch', 'lblUnHint', 'txtUnPreview',
    'chkIntuneWin', 'chkOpen', 'btnCreate', 'lblPkgName', 'form'
)
foreach ($n in $MockNames) { Set-Variable -Name $n -Value (New-MockControl) }

$txtLog = [pscustomobject]@{ Buffer = (New-Object System.Text.StringBuilder) }
$txtLog | Add-Member -MemberType ScriptMethod -Name AppendText -Value { param($s) [void]$this.Buffer.Append($s) }

$RadioGroups = @(
    @('rbSystem', 'rbUser'),
    @('rbInstMsi', 'rbInstExe'),
    @('rbDetMsi', 'rbDetName', 'rbDetFile', 'rbDetReg'),
    @('rbUnName', 'rbUnMsi', 'rbUnExe')
)

function Select-Radio([string]$Name)
{
    foreach ($group in $RadioGroups)
    {
        if ($group -contains $Name)
        {
            foreach ($n in $group) { (Get-Variable -Name $n).Value.Checked = ($n -eq $Name) }
        }
    }
}

function Get-MockLog { $txtLog.Buffer.ToString() }

function Reset-MockControls
{
    # Same defaults as the console when it opens
    foreach ($n in $MockNames)
    {
        $c = (Get-Variable -Name $n).Value
        $c.Text = ''; $c.Checked = $false; $c.Value = 1; $c.Enabled = $true; $c.Items.Clear()
    }
    [void]$txtLog.Buffer.Clear()
    $cmbArch.Text = 'x64'; $cmbLang.Text = 'FR'; $numRev.Value = 1; $txtAuthor.Text = 'ci'
    $txtOutput.Text = $DefaultOutput
    $chkDefer.Checked = $true; $numDefer.Value = 3
    $txtEndMsg.Text = "L'installation est terminée."
    $chkSkipIfPresent.Checked = $true; $chkOpen.Checked = $true
    $cmbUnMatch.Text = 'Contains'
    Select-Radio 'rbSystem'; Select-Radio 'rbInstMsi'; Select-Radio 'rbDetMsi'; Select-Radio 'rbUnMsi'
}

function Get-ParseErrors([string]$Code)
{
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($Code, [ref]$null, [ref]$errs)
    return , @($errs)
}

Reset-MockControls
