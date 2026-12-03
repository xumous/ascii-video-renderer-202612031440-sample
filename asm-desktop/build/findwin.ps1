Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class W {
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
  public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int cx, int cy, uint f);
  public struct RECT { public int L, T, R, B; }
}
'@
$p = Get-Process xu_gui -ErrorAction SilentlyContinue
if (-not $p) { Write-Output 'process not running'; exit }
Write-Output "pid=$($p.Id)"
$found = @()
$cb = [W+EnumWindowsProc]{
  param($h, $l)
  $pid2 = 0
  [W]::GetWindowThreadProcessId($h, [ref]$pid2) | Out-Null
  if ($pid2 -eq $p.Id) {
    $sb = New-Object System.Text.StringBuilder 256
    [W]::GetWindowTextW($h, $sb, 256) | Out-Null
    $r = New-Object W+RECT
    [W]::GetWindowRect($h, [ref]$r) | Out-Null
    $script:found += [pscustomobject]@{H=$h; Title=$sb.ToString(); Vis=[W]::IsWindowVisible($h); L=$r.L; T=$r.T; W=($r.R-$r.L); Hh=($r.B-$r.T)}
  }
  return $true
}
[W]::EnumWindows($cb, [IntPtr]::Zero) | Out-Null
$found | Format-Table -AutoSize
foreach ($f in $found) {
  if ($f.Title -like '*徐某*') {
    [W]::ShowWindow($f.H, 5) | Out-Null
    [W]::SetWindowPos($f.H, [IntPtr]::Zero, 60, 60, 1000, 700, 0x0040) | Out-Null
    [W]::SetForegroundWindow($f.H) | Out-Null
    Write-Output "brought to front: $($f.H)"
  }
}
