$ErrorActionPreference = 'Stop'
$exe = 'I:\AI-new-Fram\galaxy_ui\build\windows\x64\runner\Release\galaxy_ui.exe'
$art = 'I:\AI-new-Fram\galaxy_ui\artifacts'
$shot = Join-Path $art 'windows_desktop.png'
$p = Start-Process -FilePath $exe -PassThru
Start-Sleep -Seconds 9
$proc = Get-Process -Name 'galaxy_ui' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $proc) { Write-Output 'WINDOW_CHECK process=missing'; exit 1 }
$proc.Refresh()
Write-Output ("WINDOW_CHECK pid={0} title='{1}' handle={2} responding={3}" -f $proc.Id, $proc.MainWindowTitle, $proc.MainWindowHandle, $proc.Responding)

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class WinRect {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@
$r = New-Object WinRect+RECT
if ($proc.MainWindowHandle -ne 0) {
  [WinRect]::SetForegroundWindow($proc.MainWindowHandle) | Out-Null
  Start-Sleep -Milliseconds 700
  [WinRect]::GetWindowRect($proc.MainWindowHandle, [ref]$r) | Out-Null
  $w = $r.Right - $r.Left
  $h = $r.Bottom - $r.Top
  Write-Output ("WINDOW_RECT x={0} y={1} w={2} h={3}" -f $r.Left, $r.Top, $w, $h)
  if ($w -gt 100 -and $h -gt 100) {
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName System.Windows.Forms
    $bmp = New-Object System.Drawing.Bitmap $w, $h
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($r.Left, $r.Top, 0, 0, (New-Object System.Drawing.Size $w, $h))
    $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    Write-Output ("WINDOW_SHOT saved=" + (Test-Path $shot))
  }
}
# Close the window politely so we do not leave it on the user's desktop.
if ($proc.MainWindowHandle -ne 0) { $proc.CloseMainWindow() | Out-Null; Start-Sleep -Seconds 2 }
$still = Get-Process -Name 'galaxy_ui' -ErrorAction SilentlyContinue
foreach ($s in $still) { Stop-Process -Id $s.Id -Force -ErrorAction SilentlyContinue }
Write-Output 'WINDOW_CHECK closed'
