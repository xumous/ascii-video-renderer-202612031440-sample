# GUI 自动化实测脚本（不依赖屏幕截图）
# 关键点：跨进程 SendMessage 传指针的消息（SB_GETTEXTW / WM_SETTEXT）必须用
#         目标进程里的缓冲区（VirtualAllocEx + ReadProcessMemory/WriteProcessMemory），
#         否则目标进程会往自己地址空间里的野指针写数据而崩溃。
# 实测内容：窗口/菜单/控件枚举 → 拖放打开图片 → 列数/帧率滑块 → 背景填充开关
#          → 保存 PNG → 导出 TXT → 拖放视频播放/暂停 → 导出视频（含进度）→ 关于框 → 关闭
param(
  [string]$Exe   = 'xu_gui.exe',
  [string]$Image = '..\测试视频图片\App.png',
  [string]$Video = 'probe_test.mp4'
)
$src = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using System.IO;

public class UiTest {
  const uint WM_COMMAND   = 0x0111;
  const uint WM_CLOSE     = 0x0010;
  const uint WM_SETTEXT   = 0x000C;
  const uint WM_GETTEXT   = 0x000D;
  const uint WM_KEYDOWN   = 0x0100;
  const uint WM_HSCROLL   = 0x0114;
  const uint WM_DROPFILES = 0x0233;
  const uint BM_CLICK     = 0x00F5;
  const uint BM_GETCHECK  = 0x00F0;
  const uint TBM_SETPOS   = 0x0405;
  const uint TBM_GETPOS   = 0x0400;
  const uint TBM_GETRANGEMIN = 0x0401;
  const uint TBM_GETRANGEMAX = 0x0402;
  const uint SB_GETPARTS  = 0x0406;
  const uint SB_GETTEXTW  = 0x040D;
  const uint PBM_GETPOS   = 0x0408;

  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetWindowTextLengthW(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr m);
  [DllImport("user32.dll")] public static extern IntPtr GetSubMenu(IntPtr m, int i);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetMenuStringW(IntPtr m, uint id, StringBuilder s, int n, uint flags);
  [DllImport("user32.dll", EntryPoint="SendMessageW")] public static extern IntPtr SM(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll", EntryPoint="PostMessageW")] public static extern bool PM(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool inh, uint pid);
  [DllImport("kernel32.dll")] public static extern IntPtr VirtualAllocEx(IntPtr hp, IntPtr addr, UIntPtr n, uint type, uint prot);
  [DllImport("kernel32.dll")] public static extern bool VirtualFreeEx(IntPtr hp, IntPtr addr, UIntPtr n, uint type);
  [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr hp, IntPtr addr, byte[] buf, UIntPtr n, out UIntPtr read);
  [DllImport("kernel32.dll")] public static extern bool WriteProcessMemory(IntPtr hp, IntPtr addr, byte[] buf, UIntPtr n, out UIntPtr written);
  [DllImport("kernel32.dll")] public static extern IntPtr GlobalAlloc(uint f, UIntPtr n);
  [DllImport("kernel32.dll")] public static extern IntPtr GlobalLock(IntPtr h);
  [DllImport("kernel32.dll")] public static extern bool GlobalUnlock(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }

  static List<string> log = new List<string>();
  static IntPtr hProc = IntPtr.Zero;
  public static StreamWriter logFile = null;
  static void L(string s) { log.Add(s); if (logFile != null) { logFile.WriteLine(s); logFile.Flush(); } }
  // 轮询等待文件出现（模态对话框由代理线程点掉，这里只等结果）
  static bool WaitFile(string path, int maxMs) {
    int t = 0;
    while (t < maxMs) { if (File.Exists(path) && new FileInfo(path).Length > 0) return true; Thread.Sleep(200); t += 200; }
    return File.Exists(path) && new FileInfo(path).Length > 0;
  }
  // 等某个类的顶层窗口出现
  static IntPtr WaitTop(uint pid, string cls, int maxMs) {
    int t = 0;
    while (t < maxMs) {
      IntPtr h = FindTop(pid, cls);
      if (h != IntPtr.Zero) return h;
      Thread.Sleep(150); t += 150;
    }
    return IntPtr.Zero;
  }
  // 等本进程所有 #32770 对话框消失（消息框被点掉）
  static bool WaitNoDialog(uint pid, int maxMs) {
    int t = 0;
    while (t < maxMs) {
      bool any = false;
      EnumWindows(delegate(IntPtr h, IntPtr l) {
        uint p; GetWindowThreadProcessId(h, out p);
        if (p == pid && IsWindowVisible(h) && Cls(h) == "#32770") { any = true; return false; }
        return true;
      }, IntPtr.Zero);
      if (!any) return true;
      Thread.Sleep(150); t += 150;
    }
    return false;
  }

  // 目标进程里分配/释放字符串缓冲，用于跨进程读写控件文字
  const uint MEM_COMMIT_RESERVE = 0x3000;
  const uint PAGE_RW = 0x04;
  const uint MEM_RELEASE = 0x8000;
  static IntPtr RemoteBuf(int bytes) { return VirtualAllocEx(hProc, IntPtr.Zero, (UIntPtr)(uint)bytes, MEM_COMMIT_RESERVE, PAGE_RW); }
  static string ReadRemoteStr(IntPtr addr) {
    byte[] b = new byte[4096]; UIntPtr got;
    if (!ReadProcessMemory(hProc, addr, b, (UIntPtr)(uint)b.Length, out got)) return "";
    string s = Encoding.Unicode.GetString(b);
    int z = s.IndexOf('\0');
    return z >= 0 ? s.Substring(0, z) : s;
  }
  static void WriteRemoteStr(IntPtr addr, string s) {
    byte[] b = Encoding.Unicode.GetBytes(s + "\0"); UIntPtr w;
    WriteProcessMemory(hProc, addr, b, (UIntPtr)(uint)b.Length, out w);
  }
  // 读状态栏某栏文字（SB_GETTEXTW 的 lParam 必须是目标进程地址）
  static string SbPart(IntPtr sb, int idx) {
    IntPtr rb = RemoteBuf(4096);
    if (rb == IntPtr.Zero) return "";
    SM(sb, SB_GETTEXTW, (IntPtr)idx, rb);
    string s = ReadRemoteStr(rb);
    VirtualFreeEx(hProc, rb, UIntPtr.Zero, MEM_RELEASE);
    return s;
  }
  static string SbAll(IntPtr sb) {
    if (sb == IntPtr.Zero || !IsWindow(sb)) return "(状态栏已失效)";
    int n = (int)SM(sb, SB_GETPARTS, IntPtr.Zero, IntPtr.Zero);
    StringBuilder o = new StringBuilder();
    for (int i = 0; i < n; i++) { if (i > 0) o.Append(" || "); o.Append(SbPart(sb, i)); }
    return o.ToString();
  }
  static void SetText(IntPtr hwnd, string text) {
    IntPtr rb = RemoteBuf(4096);
    if (rb == IntPtr.Zero) return;
    WriteRemoteStr(rb, text);
    SM(hwnd, WM_SETTEXT, IntPtr.Zero, rb);
    VirtualFreeEx(hProc, rb, UIntPtr.Zero, MEM_RELEASE);
  }
  // 跨进程往编辑框“打字”：EM_SETSEL 全选 → WM_CLEAR 清空 → 逐字符 WM_CHAR。
  // 这三个消息都不带指针，系统直接转发，比 WM_SETTEXT 的封送更可靠。
  static void TypeInto(IntPtr h, string s) {
    if (h == IntPtr.Zero) return;
    SM(h, 0x00B1, (IntPtr)0, (IntPtr)(-1));          // EM_SETSEL(0, -1) 全选
    SM(h, 0x0303, IntPtr.Zero, IntPtr.Zero);         // WM_CLEAR 清空
    foreach (char ch in s) SM(h, 0x0102, (IntPtr)(int)ch, IntPtr.Zero);   // WM_CHAR
  }

  static string Txt(IntPtr h) {
    int n = GetWindowTextLengthW(h);
    if (n <= 0) return "";
    StringBuilder sb = new StringBuilder(n + 2);
    GetWindowTextW(h, sb, sb.Capacity);
    return sb.ToString();
  }
  static string Cls(IntPtr h) { StringBuilder sb = new StringBuilder(256); GetClassNameW(h, sb, 256); return sb.ToString(); }
  static List<IntPtr> Kids(IntPtr h) {
    List<IntPtr> r = new List<IntPtr>();
    EnumChildWindows(h, delegate(IntPtr c, IntPtr l) { r.Add(c); return true; }, IntPtr.Zero);
    return r;
  }
  static IntPtr Kid(List<IntPtr> kids, int id) {
    foreach (IntPtr c in kids) if (GetDlgCtrlID(c) == id) return c;
    return IntPtr.Zero;
  }
  static IntPtr FindTop(uint pid, string cls) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p == pid && Cls(h) == cls) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  static string RectStr(IntPtr h) {
    RECT r; GetWindowRect(h, out r);
    return string.Format("{0},{1},{2},{3} ({4}x{5})", r.L, r.T, r.R, r.B, r.R - r.L, r.B - r.T);
  }

  static bool IsDialogFree(uint pid) {
    bool any = false;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p == pid && IsWindowVisible(h) && Cls(h) == "#32770") { any = true; return false; }
      return true;
    }, IntPtr.Zero);
    return !any;
  }
  // 把当前所有 #32770 对话框点掉（消息框），返回是否全部消失
  static bool DismissAll(uint pid, int maxMs, string tag) {
    Dictionary<IntPtr, int> tries = new Dictionary<IntPtr, int>();
    int spent = 0;
    while (spent < maxMs) {
      IntPtr d = IntPtr.Zero;
      EnumWindows(delegate(IntPtr h, IntPtr l) {
        uint p; GetWindowThreadProcessId(h, out p);
        if (p == pid && IsWindowVisible(h) && Cls(h) == "#32770") { d = h; return false; }
        return true;
      }, IntPtr.Zero);
      if (d == IntPtr.Zero) {
        if (tries.Count > 0 && IsDialogFree(pid)) return true;
        Thread.Sleep(150); spent += 150; continue;
      }
      int n = tries.ContainsKey(d) ? tries[d] : 0;
      if (n < 12) {
        if (n == 0) L("      对话框[" + tag + "] 标题=[" + Txt(d) + "] → 点确定");
        IntPtr okBtn = IntPtr.Zero;
        foreach (IntPtr c in Kids(d)) if (Cls(c) == "Button" && GetDlgCtrlID(c) == 1) okBtn = c;
        // 三种方式一起上：点按钮、投递 IDOK、投递回车键（消息框三者任意一种都能关掉）
        if (okBtn != IntPtr.Zero) SM(okBtn, BM_CLICK, IntPtr.Zero, IntPtr.Zero);
        PM(d, WM_COMMAND, (IntPtr)1, IntPtr.Zero);
        PM(d, 0x0100, (IntPtr)0x0D, IntPtr.Zero);   // WM_KEYDOWN VK_RETURN
        PM(d, 0x0101, (IntPtr)0x0D, IntPtr.Zero);   // WM_KEYUP   VK_RETURN
        tries[d] = n + 1;
      }
      Thread.Sleep(250); spent += 250;
    }
    return IsDialogFree(pid);
  }

  // 代理点掉系统对话框：文件对话框填路径后按“保存/打开”，消息框直接按“确定”
  class PumpResult { public bool FileOk; public int MsgBoxes; public string Title = ""; }
  static PumpResult PumpDialogs(uint pid, string fileName, int maxMs) {
    PumpResult pr = new PumpResult();
    HashSet<IntPtr> seen = new HashSet<IntPtr>();
    int spent = 0;
    while (spent < maxMs) {
      List<IntPtr> tops = new List<IntPtr>();
      EnumWindows(delegate(IntPtr h, IntPtr l) {
        uint p; GetWindowThreadProcessId(h, out p);
        if (p == pid && IsWindowVisible(h) && Cls(h) == "#32770") tops.Add(h);
        return true;
      }, IntPtr.Zero);
      bool acted = false;
      foreach (IntPtr d in tops) {
        if (seen.Contains(d)) continue;
        List<IntPtr> dk = Kids(d);
        IntPtr edit = IntPtr.Zero, editFallback = IntPtr.Zero, okBtn = IntPtr.Zero;
        foreach (IntPtr c in dk) {
          string k = Cls(c);
          int cid = GetDlgCtrlID(c);
          if (k == "Edit") {
            // 经典对话框文件名框 id=1148，新式(DirectUI)对话框是 id=1001
            if (cid == 1148 || cid == 1001) edit = c;
            else if (editFallback == IntPtr.Zero) editFallback = c;
          }
          if (k == "Button" && cid == 1 && okBtn == IntPtr.Zero) okBtn = c;
        }
        if (edit == IntPtr.Zero) edit = editFallback;
        if (edit != IntPtr.Zero) {
          pr.Title = Txt(d);
          TypeInto(edit, fileName);
          Thread.Sleep(200);
          if (okBtn != IntPtr.Zero) SM(okBtn, BM_CLICK, IntPtr.Zero, IntPtr.Zero);
          else PM(d, WM_COMMAND, (IntPtr)1, IntPtr.Zero);
          pr.FileOk = true;
        } else {
          pr.MsgBoxes++;
          if (okBtn != IntPtr.Zero) SM(okBtn, BM_CLICK, IntPtr.Zero, IntPtr.Zero);
          else PM(d, WM_COMMAND, (IntPtr)1, IntPtr.Zero);
        }
        seen.Add(d);
        acted = true;
        Thread.Sleep(200);
      }
      // 文件对话框只处理一次就收工，避免后面的对话框被上一个线程抢走
      if (pr.FileOk) break;
      if (!acted) Thread.Sleep(100);
      spent += acted ? 250 : 100;
      if (pr.FileOk && pr.MsgBoxes > 0) break;
    }
    return pr;
  }

  static bool DropFile(IntPtr hwnd, string path) {
    int need = 20 + (path.Length + 2) * 2;
    IntPtr hg = GlobalAlloc(0x0042, (UIntPtr)(uint)need);
    if (hg == IntPtr.Zero) return false;
    IntPtr p = GlobalLock(hg);
    Marshal.WriteInt32(p, 0, 20);
    Marshal.WriteInt32(p, 4, 0);
    Marshal.WriteInt32(p, 8, 0);
    Marshal.WriteInt32(p, 12, 0);
    Marshal.WriteInt32(p, 16, 1);        // fWide = TRUE
    byte[] b = Encoding.Unicode.GetBytes(path + "\0\0");
    Marshal.Copy(b, 0, (IntPtr)(p.ToInt64() + 20), b.Length);
    GlobalUnlock(hg);
    return PM(hwnd, WM_DROPFILES, hg, IntPtr.Zero);
  }

  public static string Run(string exe, string img, string video, string outDir) {
    log.Clear();
    Directory.CreateDirectory(outDir);
    ProcessStartInfo psi = new ProcessStartInfo(exe);
    psi.WorkingDirectory = Path.GetDirectoryName(Path.GetFullPath(exe));
    Process proc = Process.Start(psi);
    uint pid = (uint)proc.Id;
    hProc = OpenProcess(0x0038, false, pid);   // VM_OPERATION|VM_WRITE|VM_READ
    L("== 启动 " + exe + " pid=" + pid + " 进程句柄=" + hProc);

    IntPtr main = IntPtr.Zero;
    for (int i = 0; i < 120 && main == IntPtr.Zero; i++) { Thread.Sleep(100); main = FindTop(pid, "XuMouAsmMainWnd"); }
    if (main == IntPtr.Zero) { L("!! 找不到主窗口 XuMouAsmMainWnd"); try { proc.Kill(); } catch { } return string.Join("\r\n", log); }
    L("主窗口 hwnd=" + main + " 标题=[" + Txt(main) + "] 矩形=" + RectStr(main));

    // 1. 菜单
    IntPtr m = GetMenu(main);
    int tops = GetMenuItemCount(m);
    L("-- 菜单：顶层 " + tops + " 项");
    for (int i = 0; i < tops; i++) {
      IntPtr smm = GetSubMenu(m, i);
      StringBuilder sb = new StringBuilder(256); GetMenuStringW(m, (uint)i, sb, 256, 0x400);
      int mc = smm == IntPtr.Zero ? 0 : GetMenuItemCount(smm);
      L(string.Format("   [{0}] {1}（{2} 项）", i, sb.ToString(), mc));
      for (int k = 0; k < mc; k++) {
        StringBuilder s2 = new StringBuilder(256); GetMenuStringW(smm, (uint)k, s2, 256, 0x400);
        L("        - " + s2.ToString());
      }
    }

    // 2. 子控件
    List<IntPtr> kids = Kids(main);
    L("-- 子控件 " + kids.Count + " 个");
    foreach (IntPtr c in kids)
      L(string.Format("   id={0,-5} cls={1,-20} text=[{2}] 矩形={3}", GetDlgCtrlID(c), Cls(c), Txt(c), RectStr(c)));
    IntPtr canvas = IntPtr.Zero, status = IntPtr.Zero;
    foreach (IntPtr c in kids) {
      string k = Cls(c);
      if (k == "XuMouAsmCanvasWnd") canvas = c;
      if (k == "msctls_statusbar32") status = c;
    }
    IntPtr trkCols = Kid(kids, 1010), trkFps = Kid(kids, 1011), trkVol = Kid(kids, 1012), chkFill = Kid(kids, 1013);
    L(string.Format("句柄：画布={0} 状态栏={1} 列数滑块={2} 帧率滑块={3} 音量滑块={4} 填充框={5}",
      canvas, status, trkCols, trkFps, trkVol, chkFill));
    L("状态栏初始：" + SbAll(status));
    L(string.Format("滑块范围：列数 {0}~{1} 当前 {2}；帧率 {3}~{4} 当前 {5}；音量 {6}~{7} 当前 {8}",
      SM(trkCols, TBM_GETRANGEMIN, IntPtr.Zero, IntPtr.Zero), SM(trkCols, TBM_GETRANGEMAX, IntPtr.Zero, IntPtr.Zero), SM(trkCols, TBM_GETPOS, IntPtr.Zero, IntPtr.Zero),
      SM(trkFps, TBM_GETRANGEMIN, IntPtr.Zero, IntPtr.Zero), SM(trkFps, TBM_GETRANGEMAX, IntPtr.Zero, IntPtr.Zero), SM(trkFps, TBM_GETPOS, IntPtr.Zero, IntPtr.Zero),
      SM(trkVol, TBM_GETRANGEMIN, IntPtr.Zero, IntPtr.Zero), SM(trkVol, TBM_GETRANGEMAX, IntPtr.Zero, IntPtr.Zero), SM(trkVol, TBM_GETPOS, IntPtr.Zero, IntPtr.Zero)));
    L("填充框初始勾选=" + SM(chkFill, BM_GETCHECK, IntPtr.Zero, IntPtr.Zero));

    // 3. 拖放打开图片
    string imageFull = Path.GetFullPath(img);
    L("-- 拖放图片：" + imageFull + " 存在=" + File.Exists(imageFull));
    L("   拖放消息投递=" + DropFile(main, imageFull));
    Thread.Sleep(2000);
    L("   拖放后状态栏：" + SbAll(status));
    L("   列数数值标签=[" + Txt(Kid(kids, 1023)) + "]");

    // 4. 列数滑块 → 重绘
    SM(trkCols, TBM_SETPOS, (IntPtr)1, (IntPtr)140);
    PM(main, WM_HSCROLL, IntPtr.Zero, trkCols);
    Thread.Sleep(1500);
    L("把列数设 140 后：数值标签=[" + Txt(Kid(kids, 1023)) + "] 状态栏=" + SbAll(status));

    // 5. 帧率滑块
    SM(trkFps, TBM_SETPOS, (IntPtr)1, (IntPtr)30);
    PM(main, WM_HSCROLL, IntPtr.Zero, trkFps);
    Thread.Sleep(400);
    L("把帧率设 30 后：数值标签=[" + Txt(Kid(kids, 1024)) + "]");

    // 6. 背景填充复选框
    long b0 = (long)SM(chkFill, BM_GETCHECK, IntPtr.Zero, IntPtr.Zero);
    SM(chkFill, BM_CLICK, IntPtr.Zero, IntPtr.Zero);
    Thread.Sleep(1000);
    long b1 = (long)SM(chkFill, BM_GETCHECK, IntPtr.Zero, IntPtr.Zero);
    SM(chkFill, BM_CLICK, IntPtr.Zero, IntPtr.Zero);
    Thread.Sleep(1000);
    long b2 = (long)SM(chkFill, BM_GETCHECK, IntPtr.Zero, IntPtr.Zero);
    L(string.Format("背景填充复选框：初始 {0} → 点击 {1} → 再点击 {2}（1=勾选）", b0, b1, b2));

    // 7. 保存 PNG（模态保存对话框由代理线程点掉；主线程不再阻塞）
    string pngOut = Path.Combine(outDir, "ui_save.png");
    if (File.Exists(pngOut)) File.Delete(pngOut);
    Thread t1 = new Thread(delegate() { PumpDialogs(pid, pngOut, 25000); });
    t1.IsBackground = true; t1.Start();
    L("   点“保存 PNG”=" + PM(main, WM_COMMAND, (IntPtr)1004, IntPtr.Zero));
    bool pngOk = WaitFile(pngOut, 25000);
    t1.Join(2000);
    Thread.Sleep(400);
    L("保存 PNG：存在=" + pngOk + " 大小=" + (pngOk ? new FileInfo(pngOut).Length : 0) + " 状态栏=" + SbAll(status));

    // 8. 导出 TXT
    string txtOut = Path.Combine(outDir, "ui_save.txt");
    if (File.Exists(txtOut)) File.Delete(txtOut);
    Thread t2 = new Thread(delegate() { PumpDialogs(pid, txtOut, 25000); });
    t2.IsBackground = true; t2.Start();
    PM(main, WM_COMMAND, (IntPtr)1006, IntPtr.Zero);
    bool txtOk = WaitFile(txtOut, 25000);
    t2.Join(2000);
    Thread.Sleep(400);
    int lines = 0, maxLen = 0;
    if (txtOk) foreach (string ln in File.ReadAllLines(txtOut)) { lines++; if (ln.Length > maxLen) maxLen = ln.Length; }
    L("导出 TXT：存在=" + txtOk + " 行数=" + lines + " 最长行=" + maxLen + " 状态栏=" + SbAll(status));

    // 9. 打开视频 → 播放 → 暂停 → 停止
    string videoFull = Path.GetFullPath(video);
    L("-- 拖放视频：" + videoFull + " 存在=" + File.Exists(videoFull));
    L("   拖放消息投递=" + DropFile(main, videoFull));
    Thread.Sleep(3000);
    L("   播放中状态栏：" + SbAll(status));
    PM(main, WM_KEYDOWN, (IntPtr)0x20, IntPtr.Zero);   // 空格 → 暂停
    Thread.Sleep(1200);
    L("   按空格后状态栏：" + SbAll(status));
    PM(main, WM_COMMAND, (IntPtr)1003, IntPtr.Zero);   // 停止
    Thread.Sleep(800);
    L("   点“停止”后状态栏：" + SbAll(status));

    // 10. 导出视频（模态导出窗口 + 进度 + 完成消息框）
    string mp4Out = Path.Combine(outDir, "ui_export.mp4");
    if (File.Exists(mp4Out)) File.Delete(mp4Out);
    Thread t3 = new Thread(delegate() {
      IntPtr dlg = WaitTop(pid, "XuMouAsmExportWnd", 20000);
      if (dlg == IntPtr.Zero) { L("!! 导出窗口未出现"); return; }
      // 控件是窗口创建后逐个加进去的，等一下再枚举，避免抓到空表
      List<IntPtr> dk = new List<IntPtr>();
      for (int i = 0; i < 40; i++) {
        Thread.Sleep(150);
        dk = Kids(dlg);
        if (dk.Count > 0) break;
      }
      Thread.Sleep(300);
      L("导出窗口 hwnd=" + dlg + " 标题=[" + Txt(dlg) + "] 矩形=" + RectStr(dlg));
      L("导出窗口子控件 " + dk.Count + " 个：");
      foreach (IntPtr c in dk)
        L(string.Format("      id={0,-5} cls={1,-20} text=[{2}] 矩形={3}", GetDlgCtrlID(c), Cls(c), Txt(c), RectStr(c)));
      TypeInto(Kid(dk, 3001), mp4Out);
      Thread.Sleep(200);
      L("导出前：路径=[" + Txt(Kid(dk, 3001)) + "] 信息=[" + Txt(Kid(dk, 3016)) + "] ffmpeg=[" + Txt(Kid(dk, 3018)) + "]");
      PM(dlg, WM_COMMAND, (IntPtr)3011, IntPtr.Zero);   // 开始导出
      Thread.Sleep(300);
      IntPtr st = Kid(dk, 3014), pb = Kid(dk, 3013);
      string last = "";
      int spent = 0;
      while (spent < 240000) {
        PumpDialogs(pid, null, 150);
        string s = Txt(st);
        long pos = (long)SM(pb, PBM_GETPOS, IntPtr.Zero, IntPtr.Zero);
        string cur = "[" + pos + "%] " + s;
        if (cur != last) { L("      进度 " + cur); last = cur; }
        if (s == "导出完成" || s == "导出失败" || s == "已取消导出") break;
        Thread.Sleep(250); spent += 400;
      }
      Thread.Sleep(600);
      // 点掉“导出结果”消息框，然后关掉导出窗口（它自己的模态循环才能退出）
      L("      导出结果对话框清理=" + DismissAll(pid, 8000, "导出结果"));
      PM(dlg, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
      for (int i = 0; i < 40; i++) { if (!IsWindow(dlg)) break; Thread.Sleep(150); }
      L("      导出窗口已关闭=" + (!IsWindow(dlg)));
    });
    t3.IsBackground = true; t3.Start();
    PM(main, WM_COMMAND, (IntPtr)1005, IntPtr.Zero);   // 打开导出窗口（窗口在自己的模态循环里跑）
    bool mp4Ok = WaitFile(mp4Out, 120000);
    t3.Join(30000);
    WaitNoDialog(pid, 5000);
    Thread.Sleep(600);
    L("导出视频：存在=" + mp4Ok + " 大小=" + (mp4Ok ? new FileInfo(mp4Out).Length : 0) + " 状态栏=" + SbAll(status));

    // 11. 关于框（先清掉上一步可能残留的消息框）
    L("残留消息框清理=" + DismissAll(pid, 6000, "残留"));
    PM(main, WM_COMMAND, (IntPtr)2030, IntPtr.Zero);
    bool about = DismissAll(pid, 15000, "关于");
    L("关于框：已弹出并关闭=" + about);

    // 12. 关闭主窗口
    PM(main, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
    bool exited = proc.WaitForExit(8000);
    L("主窗口 WM_CLOSE 后进程退出=" + exited + " 退出码=" + (exited ? proc.ExitCode.ToString() : "-"));
    if (!exited) { try { proc.Kill(); } catch { } }
    return string.Join("\r\n", log);
  }
}
'@
Add-Type -TypeDefinition $src -Language CSharp
$root = Split-Path $PSScriptRoot -Parent
$outDir = Join-Path $root 'build\ui_test_out'
# 日志逐行落盘：即使中途卡住也能看到已经跑到哪一步
$report = Join-Path $PSScriptRoot 'ui_test_out.txt'
[UiTest]::logFile = New-Object System.IO.StreamWriter($report, $false, (New-Object System.Text.UTF8Encoding($false)))
[UiTest]::logFile.AutoFlush = $true
$text = [UiTest]::Run((Join-Path $root $Exe), (Join-Path $root $Image), (Join-Path $root $Video), $outDir)
[UiTest]::logFile.Close()
Write-Output ("-> " + $report)
