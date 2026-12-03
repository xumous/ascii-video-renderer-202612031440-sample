Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class Cap {
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
  public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  public struct RECT { public int L, T, R, B; }
}
'@ -ReferencedAssemblies System.Drawing
Add-Type -AssemblyName System.Drawing
$p = Get-Process xu_gui -ErrorAction SilentlyContinue
if (-not $p) { Write-Output 'no process'; exit 1 }
$target = [IntPtr]::Zero
$bestArea = 0
$cb = [Cap+EnumWindowsProc]{
  param($h, $l)
  $pid2 = 0
  [Cap]::GetWindowThreadProcessId($h, [ref]$pid2) | Out-Null
  if ($pid2 -eq $p.Id) {
    $r = New-Object Cap+RECT
    [Cap]::GetWindowRect($h, [ref]$r) | Out-Null
    $area = ($r.R - $r.L) * ($r.B - $r.T)
    if ($area -gt $script:bestArea -and [Cap]::IsWindowVisible($h)) {
      $script:bestArea = $area
      $script:target = $h
    }
  }
  return $true
}
[Cap]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
if ($target -eq [IntPtr]::Zero) { Write-Output 'window not found'; exit 1 }
$r = New-Object Cap+RECT
[Cap]::GetWindowRect($target, [ref]$r) | Out-Null
$w = $r.R - $r.L; $h2 = $r.B - $r.T
Write-Output "hwnd=$target size=${w}x${h2}"
$sb = New-Object System.Text.StringBuilder 512
[Cap]::GetWindowTextW($target, $sb, 512) | Out-Null
[System.IO.File]::WriteAllText('d:\MyApp_uc5fec4r\task6_3-202612021825-rewrite\asm-desktop\title.txt', $sb.ToString(), [System.Text.Encoding]::UTF8)
$bmp = New-Object System.Drawing.Bitmap $w, $h2
$g = [System.Drawing.Graphics]::FromImage($bmp)
$hdc = $g.GetHdc()
# WM_PRINT 让窗口把自己画到我们的 DC 上（0=WM_PRINT 直接调用窗口过程）
[Cap]::PrintWindow($target, $hdc, 2) | Out-Null
$g.ReleaseHdc($hdc)
$g.Dispose()
$bmp.Save('d:\MyApp_uc5fec4r\task6_3-202612021825-rewrite\asm-desktop\shotwin.png', [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
Write-Output 'saved shotwin.png'
