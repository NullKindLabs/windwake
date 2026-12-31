# Build the Windows 11 package with PyInstaller and, where Inno Setup is installed, a setup program.
# Output: desktop\dist\windows\{Windwake-windows-x64.zip,Windwake-Setup-<version>.exe,SHA256SUMS.txt}
param([string]$Version = $env:VERSION)
$ErrorActionPreference = "Stop"
$Desktop = Split-Path $PSScriptRoot
$Python = if ($env:PYTHON) { $env:PYTHON } else { "python" }
$Build = Join-Path $Desktop "build\windows"
$Dist = Join-Path $Desktop "dist\windows"
$App = Join-Path $Build "Windwake"
if (-not $Version) {
    $Version = [regex]::Match((Get-Content -Raw (Join-Path $Desktop "windwake_desktop\__init__.py")), '__version__ = "(.+?)"').Groups[1].Value
}
foreach ($dir in $Build, $Dist) {
    if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
    New-Item -ItemType Directory -Force $dir | Out-Null
}

$env:QT_QPA_PLATFORM = "offscreen"
$Icons = Join-Path $Build "icons"
& $Python (Join-Path $Desktop "scripts\generate_icons.py") $Icons
if ($LASTEXITCODE -ne 0) { throw "the icon was not rendered" }

Write-Host "::group::PyInstaller ($Version)"
$ErrorActionPreference = "Continue" # PyInstaller writes its log to stderr
& $Python -m PyInstaller --noconfirm --windowed --name Windwake --icon (Join-Path $Icons "windwake.ico") `
    --distpath $Build --workpath (Join-Path $Build "work") --specpath $Build `
    --paths $Desktop --collect-all uiautomation --collect-all comtypes `
    (Join-Path $Desktop "windwake_desktop\__main__.py")
$ErrorActionPreference = "Stop"
if ($LASTEXITCODE -ne 0) { throw "PyInstaller failed with exit code $LASTEXITCODE" }
Write-Host "::endgroup::"
# Software OpenGL and Qt's translations: 25 MB that Qt Widgets never loads.
"opengl32sw.dll", "translations" | ForEach-Object { Join-Path $App "_internal\PySide6\$_" } |
    Where-Object { Test-Path $_ } | Remove-Item -Recurse -Force
Copy-Item (Join-Path $Desktop "README.md"), (Join-Path $Desktop "..\LICENSE") $App

# Start the packaged program, not the checkout, with its windows drawn off screen.
$report = Join-Path $Build "report.json"
$run = Start-Process (Join-Path $App "Windwake.exe") -ArgumentList "--self-check", "`"$report`"" -PassThru
if (-not $run.WaitForExit(60000)) { $run.Kill(); throw "Windwake.exe --self-check did not finish within 60 s" }
if (-not (Test-Path $report)) { throw "Windwake.exe --self-check wrote no report (exit code $($run.ExitCode))" }
Get-Content -Raw $report | Write-Host
$check = Get-Content -Raw $report | ConvertFrom-Json
if ($check.platform.adapter -ne "windows") { throw "the Windows adapter was not selected" }
if (-not ($check.ui.start_ms -gt 0)) { throw "the windows did not open" }

Write-Host "Creating the archive"
$zip = Join-Path $Dist "Windwake-windows-x64.zip"
[System.Reflection.Assembly]::LoadWithPartialName("System.IO.Compression.FileSystem") | Out-Null
[System.IO.Compression.ZipFile]::CreateFromDirectory($App, $zip, "Optimal", $true)

$iscc = @((Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source, "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe") |
    Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if ($iscc) {
    Write-Host "Creating the setup program"
    $iss = Join-Path $Build "windwake.iss"
    Set-Content $iss -Encoding UTF8 @"
[Setup]
AppId={{7B3C0B2E-6F4E-4A0E-9D1D-3C5B8E9A7F11}
AppName=Windwake
AppVersion=$Version
AppPublisher=NullKindLabs
DefaultDirName={localappdata}\Programs\Windwake
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=$Dist
OutputBaseFilename=Windwake-Setup-$Version
Compression=lzma2/fast
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
WizardStyle=modern
UninstallDisplayIcon={app}\Windwake.exe
[Files]
Source: "$App\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion
[Icons]
Name: "{autoprograms}\Windwake"; Filename: "{app}\Windwake.exe"
[Run]
Filename: "{app}\Windwake.exe"; Description: "Start Windwake"; Flags: nowait postinstall skipifsilent
"@
    & $iscc /Q $iss
    if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed with exit code $LASTEXITCODE" }
} else {
    Write-Host "Inno Setup is not installed; no setup program."
}

Get-ChildItem $Dist -File | ForEach-Object { "$((Get-FileHash $_.FullName).Hash.ToLower())  $($_.Name)" } |
    Set-Content -Encoding ASCII (Join-Path $Dist "SHA256SUMS.txt")
Get-ChildItem $Dist | Format-Table Name, Length
