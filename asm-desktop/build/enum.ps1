# 枚举指定进程的全部顶层窗口 / 菜单 / 子控件，输出 UTF-8 报告。
# 说明：本机远程会话下 CopyFromScreen/PrintWindow 无法可靠抓取自绘窗口，
#       因此用“窗口枚举 + 文本长度 + 控件矩形”核对界面结构与布局。
# 注意：所有 DllImport 必须显式 CharSet.Unicode，否则 StringBuilder 按 ANSI 封送，
#       宽字符会被截断/乱码（这正是之前看到 “恄術” 的原因）。
param([string]$ProcName = 'xu_gui', [string]$OutFile = 'build\enum_out.txt')
$src = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class W {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetWindowTextLengthW(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr m);
  [DllImport("user32.dll")] public static extern IntPtr GetSubMenu(IntPtr m, int i);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetMenuStringW(IntPtr m, uint id, StringBuilder s, int n, uint flags);
  [DllImport("user32.dll")] public static extern int GetMenuState(IntPtr m, uint id, uint flags);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }

  static string Txt(IntPtr h) {
    int n = GetWindowTextLengthW(h);
    if (n <= 0) return "";
    StringBuilder sb = new StringBuilder(n + 2);
    GetWindowTextW(h, sb, sb.Capacity);
    return sb.ToString();
  }
  static string Cls(IntPtr h) {
    StringBuilder sb = new StringBuilder(256);
    GetClassNameW(h, sb, 256);
    return sb.ToString();
  }
  public static string Dump(string procName) {
    List<string> o = new List<string>();
    int[] ids;
    System.Diagnostics.Process[] ps = System.Diagnostics.Process.GetProcessesByName(procName);
    if (ps.Length == 0) return "no process " + procName;
    ids = new int[ps.Length];
    for (int i = 0; i < ps.Length; i++) ids[i] = ps[i].Id;
    o.Add("pids: " + string.Join(",", ids));
    List<IntPtr> tops = new List<IntPtr>();
    EnumWindows((h, l) => {
      uint p; GetWindowThreadProcessId(h, out p);
      for (int i = 0; i < ids.Length; i++) if ((int)p == ids[i]) { tops.Add(h); break; }
      return true;
    }, IntPtr.Zero);
    foreach (IntPtr h in tops) {
      RECT wr, cr;
      GetWindowRect(h, out wr); GetClientRect(h, out cr);
      string t = Txt(h);
      o.Add(string.Format("TOP hwnd={0} cls=[{1}] len={2} vis={3} rect={4},{5},{6},{7} client={8}x{9} title=[{10}]",
        h, Cls(h), GetWindowTextLengthW(h), IsWindowVisible(h), wr.L, wr.T, wr.R, wr.B, cr.R, cr.B, t));
      IntPtr m = GetMenu(h);
      if (m == IntPtr.Zero) o.Add("MENU none");
      else {
        int n = GetMenuItemCount(m);
        o.Add("MENU tops=" + n);
        for (int i = 0; i < n; i++) {
          IntPtr sm = GetSubMenu(m, i);
          StringBuilder sb = new StringBuilder(256);
          GetMenuStringW(m, (uint)i, sb, 256, 0x400);
          int mc = sm == IntPtr.Zero ? 0 : GetMenuItemCount(sm);
          o.Add(string.Format("  MENU[{0}] items={1} text=[{2}]", i, mc, sb.ToString()));
          if (sm != IntPtr.Zero) {
            for (int k = 0; k < mc; k++) {
              StringBuilder s2 = new StringBuilder(256);
              GetMenuStringW(sm, (uint)k, s2, 256, 0x400);
              o.Add(string.Format("    [{0}] [{1}]", k, s2.ToString()));
            }
          }
        }
      }
      List<IntPtr> kids = new List<IntPtr>();
      EnumChildWindows(h, (c, l) => { kids.Add(c); return true; }, IntPtr.Zero);
      o.Add("CHILDREN n=" + kids.Count);
      foreach (IntPtr c in kids) {
        RECT kr, kc;
        GetWindowRect(c, out kr); GetClientRect(c, out kc);
        int id = GetDlgCtrlID(c);
        o.Add(string.Format("  id={0,-5} cls=[{1}] len={2,-3} vis={3,-5} text=[{4}]  rect={5},{6},{7},{8} client={9}x{10}",
          id, Cls(c), GetWindowTextLengthW(c), IsWindowVisible(c), Txt(c), kr.L, kr.T, kr.R, kr.B, kc.R, kc.B));
      }
    }
    return string.Join("\r\n", o.ToArray());
  }
}
'@
Add-Type -TypeDefinition $src -Language CSharp
$text = [W]::Dump($ProcName)
$utf8 = New-Object System.Text.UTF8Encoding($false)
# 输出文件固定放在本脚本所在的 build 目录下（$PSScriptRoot 不受调用者当前目录影响）
$path = Join-Path $PSScriptRoot 'enum_out.txt'
[System.IO.File]::WriteAllText($path, $text, $utf8)
Write-Output ("-> " + $path)
