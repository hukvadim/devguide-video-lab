# One-time: "DevGuide Запис" shortcut on the desktop and in the repo root that opens the recording panel
# with no console window (conhost --headless), with its own icon (panel.ico, drawn here).
$root = $PSScriptRoot; $repo = (Resolve-Path "$root\..\..\..").Path
Add-Type -AssemblyName System.Drawing
$ico = "$root\panel.ico"
$bmp = New-Object Drawing.Bitmap 64, 64; $g = [Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'
$g.Clear([Drawing.Color]::FromArgb(24, 24, 27)); $g.FillEllipse((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(255, 90, 90))), 14, 14, 36, 36); $g.Dispose()
$fs = [IO.File]::Create($ico); [Drawing.Icon]::FromHandle($bmp.GetHicon()).Save($fs); $fs.Close()
$sh = New-Object -ComObject WScript.Shell
foreach ($dir in [Environment]::GetFolderPath('Desktop'), $repo) {
  $l = $sh.CreateShortcut("$dir\DevGuide Запис.lnk")
  $l.TargetPath = "$env:SystemRoot\System32\conhost.exe"
  $l.Arguments = "--headless powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File `"$root\panel.ps1`""
  $l.WorkingDirectory = $repo; $l.IconLocation = "$ico,0"; $l.Description = 'Пульт запису DevGuide: суфлер, сцени, запис екрана, камери й мікрофона'
  $l.Save(); "ярлик: $dir\DevGuide Запис.lnk"
}
