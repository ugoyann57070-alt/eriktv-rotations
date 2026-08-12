param(
    [string]$ManifestUrl = "https://github.com/ugoyann57070-alt/eriktv-rotations/releases/latest/download/manifest.json",
    [string]$ApepPath = "",
    [switch]$Silent
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:AppName = "ErikTV Rotations"
$script:AppVersion = "1.0.0"
$script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:DataRoot = Join-Path $env:LOCALAPPDATA "ErikTVRotations"
$script:SettingsPath = Join-Path $script:DataRoot "settings.json"
$script:BundledManifest = Join-Path $script:Root "manifest.json"
$script:Manifest = $null
$script:Rows = @{}
$script:Busy = $false

New-Item -ItemType Directory -Force -Path $script:DataRoot | Out-Null

function Read-Settings {
    $defaults = [ordered]@{ apepPath = ""; manifestUrl = ""; channel = "stable" }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $saved = Get-Content -LiteralPath $script:SettingsPath -Raw | ConvertFrom-Json
            foreach ($key in @("apepPath", "manifestUrl", "channel")) {
                if ($null -ne $saved.$key) { $defaults[$key] = [string]$saved.$key }
            }
        } catch { }
    }
    [pscustomobject]$defaults
}

function Save-Settings {
    param([string]$Path, [string]$Url)
    [ordered]@{ apepPath = $Path; manifestUrl = $Url; channel = "stable" } |
        ConvertTo-Json | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8
}

function Find-ApepPath {
    $candidates = @(
        $ApepPath,
        (Join-Path ([Environment]::GetFolderPath("MyDocuments")) "Apep"),
        "C:\Apep\Apep_3.3.5.1234\Apep"
    ) | Where-Object { $_ }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath (Join-Path $candidate "rotations")) {
            return [IO.Path]::GetFullPath($candidate)
        }
    }
    return ""
}

function Get-Sha256 {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "" }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

function Resolve-SafeDestination {
    param([string]$RootPath, [string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath) -or [IO.Path]::IsPathRooted($RelativePath)) {
        throw "Destination invalide : $RelativePath"
    }
    $rootFull = [IO.Path]::GetFullPath($RootPath).TrimEnd('\') + '\'
    $full = [IO.Path]::GetFullPath((Join-Path $rootFull $RelativePath))
    if (-not $full.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Destination hors du dossier Apep : $RelativePath"
    }
    return $full
}

function Get-ManifestSource {
    param([string]$RequestedUrl)
    if (-not [string]::IsNullOrWhiteSpace($RequestedUrl)) { return $RequestedUrl }
    if (Test-Path -LiteralPath $script:BundledManifest) { return $script:BundledManifest }
    throw "Aucun manifeste disponible. Indique une URL ou place manifest.json a cote de l'application."
}

function Read-ReleaseManifest {
    param([string]$Source)
    if ($Source -match '^https://') {
        $cache = Join-Path $script:DataRoot "manifest.remote.json"
        Invoke-WebRequest -UseBasicParsing -Uri $Source -OutFile $cache
        $json = Get-Content -LiteralPath $cache -Raw
    } elseif ($Source -match '^http://') {
        throw "Les mises a jour HTTP non chiffrees sont refusees. Utilise HTTPS."
    } else {
        $json = Get-Content -LiteralPath $Source -Raw
    }
    $manifest = $json | ConvertFrom-Json
    if ([int]$manifest.schemaVersion -ne 1) { throw "Version de manifeste non prise en charge." }
    if (-not $manifest.files -or @($manifest.files).Count -eq 0) { throw "Le manifeste ne contient aucun fichier." }
    foreach ($file in @($manifest.files)) {
        if ([string]$file.sha256 -notmatch '^[A-Fa-f0-9]{64}$') { throw "SHA-256 invalide pour $($file.name)." }
        if ([string]::IsNullOrWhiteSpace([string]$file.destination)) { throw "Destination absente pour $($file.name)." }
    }
    return $manifest
}

function Get-ArtifactSource {
    param($File, [string]$ManifestSource)
    $source = [string]$File.source
    if ($source -match '^https://') { return $source }
    if ($source -match '^http://') { throw "Source HTTP refusee : $source" }
    if ($ManifestSource -match '^https://') {
        $base = if ($script:Manifest.baseUrl) { [string]$script:Manifest.baseUrl } else { $ManifestSource.Substring(0, $ManifestSource.LastIndexOf('/') + 1) }
        return ([Uri]::new([Uri]$base, $source)).AbsoluteUri
    }
    return [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $ManifestSource) $source))
}

function Get-FileState {
    param($File, [string]$RootPath)
    $destination = Resolve-SafeDestination $RootPath ([string]$File.destination)
    if (-not (Test-Path -LiteralPath $destination)) { return "NON INSTALLEE" }
    if ((Get-Sha256 $destination) -eq ([string]$File.sha256).ToUpperInvariant()) { return "A JOUR" }
    return "MISE A JOUR"
}

function Copy-VerifiedArtifact {
    param($File, [string]$ManifestSource, [string]$RootPath, [string]$BackupRoot)
    $source = Get-ArtifactSource $File $ManifestSource
    $destination = Resolve-SafeDestination $RootPath ([string]$File.destination)
    $temp = Join-Path $env:TEMP ("eriktv-" + [Guid]::NewGuid().ToString("N") + ".tmp")
    try {
        if ($source -match '^https://') {
            Invoke-WebRequest -UseBasicParsing -Uri $source -OutFile $temp
        } else {
            Copy-Item -LiteralPath $source -Destination $temp -Force
        }
        $actual = Get-Sha256 $temp
        if ($actual -ne ([string]$File.sha256).ToUpperInvariant()) {
            throw "Controle SHA-256 refuse pour $($File.name). Fichier non installe."
        }
        if (Test-Path -LiteralPath $destination) {
            $relativeBackup = ([string]$File.destination) -replace '/', '\'
            $backup = Join-Path $BackupRoot $relativeBackup
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $backup) | Out-Null
            Copy-Item -LiteralPath $destination -Destination $backup -Force
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
        Copy-Item -LiteralPath $temp -Destination $destination -Force
    } finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
}

$settings = Read-Settings
$initialApep = if ($ApepPath) { $ApepPath } elseif ($settings.apepPath) { $settings.apepPath } else { Find-ApepPath }
$initialUrl = if ($PSBoundParameters.ContainsKey("ManifestUrl")) { $ManifestUrl }
    elseif ($settings.manifestUrl) { $settings.manifestUrl }
    else { $ManifestUrl }

if ($Silent) {
    $manifestSource = Get-ManifestSource $initialUrl
    $script:Manifest = Read-ReleaseManifest $manifestSource
    if (-not $initialApep) { throw "Dossier Apep introuvable." }
    $backupRoot = Join-Path $initialApep ("ErikTV_Backups\" + (Get-Date -Format "yyyyMMdd-HHmmss"))
    foreach ($file in @($script:Manifest.files)) { Copy-VerifiedArtifact $file $manifestSource $initialApep $backupRoot }
    Save-Settings $initialApep $initialUrl
    Write-Host "ErikTV Rotations $($script:Manifest.releaseVersion) installe avec succes."
    exit 0
}

# ---- Premium WinForms shell -------------------------------------------------
$cBg = [Drawing.Color]::FromArgb(12, 14, 19)
$cPanel = [Drawing.Color]::FromArgb(19, 22, 29)
$cCard = [Drawing.Color]::FromArgb(27, 31, 40)
$cBorder = [Drawing.Color]::FromArgb(54, 61, 75)
$cGold = [Drawing.Color]::FromArgb(237, 181, 67)
$cMint = [Drawing.Color]::FromArgb(65, 231, 172)
$cText = [Drawing.Color]::FromArgb(235, 238, 244)
$cMuted = [Drawing.Color]::FromArgb(145, 153, 170)
$font = New-Object Drawing.Font("Segoe UI", 10)
$fontBold = New-Object Drawing.Font("Segoe UI Semibold", 10)

function New-FlatButton {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, [Drawing.Color]$Back = $cGold)
    $button = New-Object Windows.Forms.Button
    $button.Text = $Text; $button.SetBounds($X, $Y, $W, $H)
    $button.FlatStyle = "Flat"; $button.FlatAppearance.BorderSize = 0
    $button.BackColor = $Back; $button.ForeColor = $cBg; $button.Font = $fontBold
    $button.Cursor = [Windows.Forms.Cursors]::Hand
    return $button
}

$form = New-Object Windows.Forms.Form
$form.Text = "${script:AppName} - Updater"
$form.StartPosition = "CenterScreen"; $form.Size = New-Object Drawing.Size(980, 650)
$form.MinimumSize = New-Object Drawing.Size(900, 600)
$form.BackColor = $cBg; $form.ForeColor = $cText; $form.Font = $font
$form.FormBorderStyle = "FixedSingle"; $form.MaximizeBox = $false

$header = New-Object Windows.Forms.Panel
$header.SetBounds(0, 0, 980, 92); $header.BackColor = $cPanel
$form.Controls.Add($header)
$brand = New-Object Windows.Forms.Label
$brand.Text = "ERIKTV  ROTATIONS"; $brand.ForeColor = $cGold
$brand.Font = New-Object Drawing.Font("Segoe UI Semibold", 22)
$brand.SetBounds(28, 16, 400, 38); $header.Controls.Add($brand)
$subtitle = New-Object Windows.Forms.Label
$subtitle.Text = "Gestionnaire premium de rotations Apep - mises a jour verifiees"
$subtitle.ForeColor = $cMuted; $subtitle.SetBounds(31, 56, 560, 22); $header.Controls.Add($subtitle)
$versionLabel = New-Object Windows.Forms.Label
$versionLabel.Text = "UPDATER v${script:AppVersion}"; $versionLabel.ForeColor = $cMuted
$versionLabel.TextAlign = "MiddleRight"; $versionLabel.SetBounds(730, 28, 210, 25); $header.Controls.Add($versionLabel)

$pathLabel = New-Object Windows.Forms.Label
$pathLabel.Text = "DOSSIER APEP"; $pathLabel.ForeColor = $cGold; $pathLabel.Font = $fontBold
$pathLabel.SetBounds(28, 112, 150, 22); $form.Controls.Add($pathLabel)
$pathBox = New-Object Windows.Forms.TextBox
$pathBox.Text = $initialApep; $pathBox.SetBounds(28, 138, 760, 31)
$pathBox.BackColor = $cCard; $pathBox.ForeColor = $cText; $pathBox.BorderStyle = "FixedSingle"
$form.Controls.Add($pathBox)
$browse = New-FlatButton "PARCOURIR" 802 136 138 34 $cBorder
$browse.ForeColor = $cText; $form.Controls.Add($browse)

$releaseLabel = New-Object Windows.Forms.Label
$releaseLabel.Text = "Aucune verification effectuee"; $releaseLabel.ForeColor = $cMuted
$releaseLabel.SetBounds(28, 186, 600, 24); $form.Controls.Add($releaseLabel)

$list = New-Object Windows.Forms.ListView
$list.SetBounds(28, 220, 912, 292); $list.View = "Details"; $list.FullRowSelect = $true
$list.CheckBoxes = $true; $list.HideSelection = $false; $list.GridLines = $false
$list.BackColor = $cPanel; $list.ForeColor = $cText; $list.BorderStyle = "FixedSingle"
[void]$list.Columns.Add("ROTATION / MODULE", 245)
[void]$list.Columns.Add("VERSION", 120)
[void]$list.Columns.Add("ETAT", 155)
[void]$list.Columns.Add("DESTINATION", 365)
$form.Controls.Add($list)

$status = New-Object Windows.Forms.Label
$status.Text = "Pret."; $status.ForeColor = $cMuted; $status.SetBounds(28, 528, 650, 28)
$form.Controls.Add($status)
$checkButton = New-FlatButton "VERIFIER" 28 568 165 42 $cBorder
$checkButton.ForeColor = $cText; $form.Controls.Add($checkButton)
$updateButton = New-FlatButton "INSTALLER LES SELECTIONS" 207 568 250 42 $cGold
$form.Controls.Add($updateButton)
$allButton = New-FlatButton "TOUT SELECTIONNER" 471 568 190 42 $cBorder
$allButton.ForeColor = $cText; $form.Controls.Add($allButton)
$backupButton = New-FlatButton "OUVRIR SAUVEGARDES" 675 568 265 42 $cBorder
$backupButton.ForeColor = $cText; $form.Controls.Add($backupButton)

function Set-Busy {
    param([bool]$Value, [string]$Message = "")
    $script:Busy = $Value
    $checkButton.Enabled = -not $Value; $updateButton.Enabled = -not $Value
    $browse.Enabled = -not $Value; $allButton.Enabled = -not $Value
    if ($Message) { $status.Text = $Message }
    $form.Refresh()
}

function Refresh-ManifestView {
    if ($script:Busy) { return }
    try {
        Set-Busy $true "Verification des versions..."
        $rootPath = $pathBox.Text.Trim()
        if (-not (Test-Path -LiteralPath (Join-Path $rootPath "rotations"))) { throw "Selectionne le dossier Apep contenant 'rotations'." }
        $script:ManifestSource = Get-ManifestSource $initialUrl
        $script:Manifest = Read-ReleaseManifest $script:ManifestSource
        $list.Items.Clear(); $script:Rows = @{}
        foreach ($file in @($script:Manifest.files)) {
            $state = Get-FileState $file $rootPath
            $item = New-Object Windows.Forms.ListViewItem([string]$file.name)
            [void]$item.SubItems.Add([string]$file.version)
            [void]$item.SubItems.Add($state)
            [void]$item.SubItems.Add([string]$file.destination)
            $item.Checked = ($state -ne "A JOUR")
            $item.Tag = $file
            if ($state -eq "A JOUR") { $item.ForeColor = $cMint } elseif ($state -eq "MISE A JOUR") { $item.ForeColor = $cGold }
            [void]$list.Items.Add($item)
        }
        $releaseLabel.Text = "CANAL STABLE  -  VERSION DISPONIBLE $($script:Manifest.releaseVersion)  -  $($list.Items.Count) MODULES"
        Save-Settings $rootPath $initialUrl
        Set-Busy $false "Verification terminee. Selectionne les modules a installer."
    } catch {
        Set-Busy $false ("Erreur : " + $_.Exception.Message)
        [Windows.Forms.MessageBox]::Show($_.Exception.Message, $script:AppName, "OK", "Error") | Out-Null
    }
}

$browse.Add_Click({
    $dialog = New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description = "Selectionne le dossier Apep contenant le dossier rotations"
    if ($pathBox.Text) { $dialog.SelectedPath = $pathBox.Text }
    if ($dialog.ShowDialog() -eq "OK") { $pathBox.Text = $dialog.SelectedPath }
})
$checkButton.Add_Click({ Refresh-ManifestView })
$allButton.Add_Click({ foreach ($item in $list.Items) { $item.Checked = $true } })
$backupButton.Add_Click({
    $folder = Join-Path $pathBox.Text "ErikTV_Backups"
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    Start-Process explorer.exe -ArgumentList $folder
})
$updateButton.Add_Click({
    if ($script:Busy) { return }
    try {
        if (-not $script:Manifest) { Refresh-ManifestView; if (-not $script:Manifest) { return } }
        $selected = @($list.Items | Where-Object { $_.Checked })
        if ($selected.Count -eq 0) { throw "Aucun module selectionne." }
        Set-Busy $true "Sauvegarde et installation en cours..."
        $rootPath = $pathBox.Text.Trim()
        $backupRoot = Join-Path $rootPath ("ErikTV_Backups\" + (Get-Date -Format "yyyyMMdd-HHmmss"))
        $done = 0
        foreach ($item in $selected) {
            $status.Text = "Installation : $($item.Text)..."; $form.Refresh()
            Copy-VerifiedArtifact $item.Tag $script:ManifestSource $rootPath $backupRoot
            $done++
        }
        Save-Settings $rootPath $initialUrl
        Set-Busy $false "$done module(s) installe(s). Recharge Apep dans le jeu."
        [Windows.Forms.MessageBox]::Show("Mise a jour terminee.`n`n$done module(s) installe(s).`nUne sauvegarde a ete creee avant remplacement.", $script:AppName, "OK", "Information") | Out-Null
        Refresh-ManifestView
    } catch {
        Set-Busy $false ("Erreur : " + $_.Exception.Message)
        [Windows.Forms.MessageBox]::Show($_.Exception.Message, $script:AppName, "OK", "Error") | Out-Null
    }
})

$form.Add_Shown({ Refresh-ManifestView })
[void]$form.ShowDialog()
