// ==========================================================================
// 徐某 ASCII 视频渲染器（仓颉 Cangjie 桌面版）—— 子进程封装
// 文件名：xu_proc.cj
// 作用：用 Win32 的 CreateProcessW + 匿名管道启动 ffmpeg/ffprobe，并读写管道。
// 为什么不用标准库 std.process：标准库的管道流无法显式关闭 stdin（子进程会一直
// 等 EOF），也没有终止进程的方法，长视频导出必须能随时杀掉解码/编码进程。
// 知识点：匿名管道、句柄继承、STARTUPINFOW 重定向、进程退出码。
// 难度：偏高 —— 句柄继承与非继承设置错了，会导致管道读不到数据或死锁。
// ==========================================================================

// 动态数组，读管道时用来累积数据。
import std.collection.*

// 文件读写（读日志尾巴）。
import std.fs.*

// 子进程对象：持有进程句柄与三根管道。
class XuProc {
    // 进程句柄。
    var hProcess: CPointer<Unit>
    // 主线程句柄（创建后立即关闭，不参与等待）。
    var hThread: CPointer<Unit>
    // 标准输入“写端”（父进程写，子进程读）；不需要时为 null。
    var hStdin: CPointer<Unit>
    // 标准输出“读端”（子进程写，父进程读）；不需要时为 null。
    var hStdout: CPointer<Unit>
    // 进程 ID。
    var pid: UInt32
    // 是否已经等待过（避免重复 wait 造成句柄错误）。
    var reaped: Bool
    // 记录退出码。
    var exitCode: Int32
    // stderr 重定向到的文件路径（空串表示重定向到 NUL）。
    var errPath: String

    // 最近一次写管道失败的系统错误码（诊断用）。
    var lastWriteError: UInt32 = 0

    // 构造函数只允许内部工厂调用。
    init(hProcess: CPointer<Unit>, hThread: CPointer<Unit>, hStdin: CPointer<Unit>,
         hStdout: CPointer<Unit>, pid: UInt32, errPath: String) {
        this.hProcess = hProcess
        this.hThread = hThread
        this.hStdin = hStdin
        this.hStdout = hStdout
        this.pid = pid
        this.errPath = errPath
        this.reaped = false
        this.exitCode = -1
    }

    // 读标准输出：最多读 buf.size 字节，返回实际读到的字节数（0 表示 EOF）。
    func read(buf: Array<UInt8>): Int64 {
        // 没有 stdout 管道直接返回 0。
        if (hStdout.isNull() || buf.size == 0) {
            return 0
        }
        // 读到的字节数放在堆上（ReadFile 需要指针）。
        let pn = unsafe { LibC.malloc<UInt32>(count: 1) }
        // 初值 0。
        unsafe { pn.write(0u32) }
        // 固定缓冲区。
        let handle = unsafe { acquireArrayRawData(buf) }
        // 调用 ReadFile。
        let ok = unsafe { ReadFile(hStdout, handle.pointer, UInt32(buf.size), pn, CPointer<Unit>()) }
        // 解除固定。
        unsafe { releaseArrayRawData(handle) }
        // 取读到的字节数。
        let n = unsafe { Int64(pn.read()) }
        // 释放计数内存。
        unsafe { LibC.free(pn) }
        // 读失败（管道关闭/进程退出）按 EOF 处理。
        if (ok == 0) {
            return 0
        }
        // 返回字节数。
        n
    }

    // 读标准输出到缓冲的指定区间（避免切片拷贝，逐帧读取时很关键）。
    // offset 是写入起点，length 是最多读多少字节。
    func readRange(buf: Array<UInt8>, offset: Int64, length: Int64): Int64 {
        // 管道不存在或参数非法时返回 0。
        if (hStdout.isNull() || length <= 0 || offset < 0 || offset + length > buf.size) {
            return 0
        }
        // 读到的字节数放堆上。
        let pn = unsafe { LibC.malloc<UInt32>(count: 1) }
        // 清零。
        unsafe { pn.write(0u32) }
        // 固定缓冲区。
        let handle = unsafe { acquireArrayRawData(buf) }
        // 从 offset 处开始读。
        let ok = unsafe {
            ReadFile(hStdout, handle.pointer + offset, UInt32(length), pn, CPointer<Unit>())
        }
        // 解除固定。
        unsafe { releaseArrayRawData(handle) }
        // 取字节数。
        let n = unsafe { Int64(pn.read()) }
        // 释放计数。
        unsafe { LibC.free(pn) }
        // 失败按 EOF。
        if (ok == 0) {
            return 0
        }
        // 返回。
        n
    }

    // 非阻塞取退出码（进程未结束时返回 -1）。
    func peekExitCode(): Int32 {
        // 已回收就直接返回。
        if (reaped) {
            return exitCode
        }
        // 没结束返回 -1。
        if (!isDead()) {
            return -1
        }
        // 取退出码。
        let pc = unsafe { LibC.malloc<UInt32>(count: 1) }
        // 清零。
        unsafe { pc.write(0u32) }
        // 查询。
        unsafe { GetExitCodeProcess(hProcess, pc) }
        // 读回。
        let code = Int32(unsafe { pc.read() })
        // 释放。
        unsafe { LibC.free(pc) }
        // 返回。
        code
    }

    // 进程是否已经结束（非阻塞探测，用于导出循环检测编码器提前退出）。
    func isDead(): Bool {
        // 已经 wait 过，当然结束了。
        if (reaped) {
            return true
        }
        // 0 超时探测。
        let r = unsafe { WaitForSingleObject(hProcess, 0u32) }
        // WAIT_OBJECT_0 表示已结束。
        r == XU_WAIT_OBJECT_0
    }

    // 把整块数据写入标准输入；返回 false 表示管道已断开。
    func writeAll(buf: Array<UInt8>): Bool {
        // 没有 stdin 管道直接失败。
        if (hStdin.isNull()) {
            return false
        }
        // 已经写入的字节数。
        var off: Int64 = 0
        // 写入计数放在堆上。
        let pn = unsafe { LibC.malloc<UInt32>(count: 1) }
        // 固定缓冲区。
        let handle = unsafe { acquireArrayRawData(buf) }
        // 循环直到写完。
        while (off < buf.size) {
            // 清零计数。
            unsafe { pn.write(0u32) }
            // 计算本次要写的字节数（指针偏移用 CPointer + Int64）。
            let chunk = buf.size - off
            // 调用 WriteFile。
            let ok = unsafe {
                WriteFile(hStdin, handle.pointer + off, UInt32(chunk), pn, CPointer<Unit>())
            }
            // 取写出的字节数。
            let n = unsafe { Int64(pn.read()) }
            // 写失败或没写出任何字节：认为管道断开。
            if (ok == 0 || n <= 0) {
                // 立刻记录系统错误码，避免后续 API 调用把它冲掉。
                lastWriteError = unsafe { GetLastError() }
                // 解除固定。
                unsafe { releaseArrayRawData(handle) }
                // 释放计数内存。
                unsafe { LibC.free(pn) }
                // 返回失败，调用方会清理临时文件。
                return false
            }
            // 推进偏移。
            off = off + n
        }
        // 解除固定。
        unsafe { releaseArrayRawData(handle) }
        // 释放计数内存。
        unsafe { LibC.free(pn) }
        // 全部写完。
        true
    }

    // 关闭标准输入：ffmpeg 只有在 stdin 收到 EOF 后才会冲洗编码器并正常退出。
    func closeStdin(): Unit {
        // 已经关闭就跳过。
        if (!hStdin.isNull()) {
            // 关闭写端。
            unsafe { CloseHandle(hStdin) }
            // 置空，防止重复关闭。
            hStdin = CPointer<Unit>()
        }
    }

    // 等待进程结束并返回退出码（只等待一次）。
    func wait(): Int32 {
        // 已经等待过直接返回上次结果。
        if (reaped) {
            return exitCode
        }
        // 无限等待。
        unsafe { WaitForSingleObject(hProcess, XU_INFINITE) }
        // 退出码放在堆上。
        let pc = unsafe { LibC.malloc<UInt32>(count: 1) }
        // 初值 0。
        unsafe { pc.write(0u32) }
        // 查询退出码。
        unsafe { GetExitCodeProcess(hProcess, pc) }
        // 读回并转成 Int32（高位不会用到）。
        exitCode = Int32(unsafe { pc.read() })
        // 释放内存。
        unsafe { LibC.free(pc) }
        // 标记已回收。
        reaped = true
        // 关闭进程句柄。
        unsafe { CloseHandle(hProcess) }
        // 返回退出码。
        exitCode
    }

    // 强制终止进程（取消导出/停止播放时调用）。
    func terminate(): Unit {
        // 已经结束就不需要终止。
        if (reaped) {
            return
        }
        // 先尝试 TerminateProcess。
        unsafe { TerminateProcess(hProcess, 1u32) }
        // 等待它真正退出，避免僵尸句柄。
        wait()
    }

    // 关闭所有还开着的句柄（不终止进程，用于正常结束后的清理）。
    func closeAll(): Unit {
        // 关 stdin。
        closeStdin()
        // 关 stdout。
        if (!hStdout.isNull()) {
            unsafe { CloseHandle(hStdout) }
            hStdout = CPointer<Unit>()
        }
        // 关线程句柄。
        if (!hThread.isNull()) {
            unsafe { CloseHandle(hThread) }
            hThread = CPointer<Unit>()
        }
    }
}

// 给命令行参数加双引号：Windows 下含空格/中文的路径必须这样传。
func xuQuoteArg(s: String): String {
    // 简单策略：整体加引号，并把内部引号转义成 \"（ffmpeg 参数里几乎不会出现引号）。
    "\"" + s.replace("\"", "\\\"") + "\""
}

// 启动子进程。
// wantStdin/wantStdout 决定是否建立对应管道；errPath 为空时 stderr 丢弃到 NUL。
// 返回 null 表示启动失败。
func xuProcStart(exe: String, args: Array<String>, wantStdin: Bool, wantStdout: Bool,
                 errPath: String): ?XuProc {
    // 拼命令行：可执行文件 + 每个参数都加引号。
    var cmd = xuQuoteArg(exe)
    // 逐个追加参数。
    for (i in 0..args.size) {
        cmd = cmd + " " + xuQuoteArg(args[i])
    }
    // 安全属性：允许子进程继承句柄。
    let psa = unsafe { LibC.malloc<XuSecurityAttributes>(count: 1) }
    // 结构体大小（24 字节）。
    var sa = XuSecurityAttributes()
    // 填 nLength。
    sa.nLength = 24u32
    // 允许继承。
    sa.bInheritHandle = 1
    // 写入堆内存。
    unsafe { psa.write(sa) }
    // 两根管道读/写句柄的临时变量（在堆上，方便取指针）。
    let pInR = unsafe { LibC.malloc<CPointer<Unit>>(count: 1) }
    // stdin 写端。
    let pInW = unsafe { LibC.malloc<CPointer<Unit>>(count: 1) }
    // stdout 读端。
    let pOutR = unsafe { LibC.malloc<CPointer<Unit>>(count: 1) }
    // stdout 写端。
    let pOutW = unsafe { LibC.malloc<CPointer<Unit>>(count: 1) }
    // 初始化成空指针。
    unsafe {
        pInR.write(CPointer<Unit>())
        pInW.write(CPointer<Unit>())
        pOutR.write(CPointer<Unit>())
        pOutW.write(CPointer<Unit>())
    }
    // 建立 stdin 管道（子进程从 pInR 读）。
    var ok = true
    if (wantStdin) {
        // CreatePipe 返回 0 表示失败。
        if (unsafe { CreatePipe(pInR, pInW, psa, 0u32) } == 0) {
            ok = false
        }
        // 父进程持有的写端不允许被继承，否则子进程永远收不到 EOF。
        unsafe { SetHandleInformation(pInW.read(), XU_HANDLE_FLAG_INHERIT, 0u32) }
    }
    // 建立 stdout 管道（子进程写 pOutW）。
    if (ok && wantStdout) {
        // 创建管道。
        if (unsafe { CreatePipe(pOutR, pOutW, psa, 0u32) } == 0) {
            ok = false
        }
        // 父进程持有的读端不允许继承。
        unsafe { SetHandleInformation(pOutR.read(), XU_HANDLE_FLAG_INHERIT, 0u32) }
    }
    // 任何一步失败都要清理已创建的句柄。
    if (!ok) {
        unsafe {
            if (!pInR.read().isNull()) { CloseHandle(pInR.read()) }
            if (!pInW.read().isNull()) { CloseHandle(pInW.read()) }
            if (!pOutR.read().isNull()) { CloseHandle(pOutR.read()) }
            if (!pOutW.read().isNull()) { CloseHandle(pOutW.read()) }
            LibC.free(psa)
            LibC.free(pInR)
            LibC.free(pInW)
            LibC.free(pOutR)
            LibC.free(pOutW)
        }
        return None
    }
    // 打开 stderr 目标：有日志路径就写文件，否则写 NUL。
    let errTarget = if (errPath.size > 0) { errPath } else { "NUL" }
    // 转成宽字符。
    let pw = xuWide(errTarget)
    // CREATE_ALWAYS 覆盖写；FILE_SHARE_READ|WRITE 允许同时被别人读。
    // 注意：这里必须传“可继承”的安全属性，否则子进程拿到的 stderr 句柄无效，
    // ffmpeg 写日志失败会直接退出，表现为“写到一半管道断开”。
    let hErr = unsafe {
        CreateFileW(pw, XU_GENERIC_WRITE, XU_FILE_SHARE_READ_WRITE, psa,
                    XU_CREATE_ALWAYS, XU_FILE_ATTRIBUTE_NORMAL, CPointer<Unit>())
    }
    // 释放宽字符内存。
    xuFreeWide(pw)
    // 启动信息：104 字节。
    let psi = unsafe { LibC.malloc<XuStartupInfo>(count: 1) }
    // 构造并填字段。
    var si = XuStartupInfo()
    // cb 必须是结构体大小，否则 CreateProcess 直接失败。
    si.cb = 104u32
    // 使用自定义标准句柄 + 隐藏窗口。
    si.dwFlags = 0x00000100u32 | 0x00000001u32
    // SW_HIDE：绝不闪黑框。
    si.wShowWindow = 0u16
    // stdin 用管道的读端；没有管道时用当前进程的标准输入。
    si.hStdInput = if (wantStdin) { unsafe { pInR.read() } } else { unsafe { GetStdHandleSafe(-10) } }
    // stdout 用管道的写端。
    si.hStdOutput = if (wantStdout) { unsafe { pOutW.read() } } else { unsafe { GetStdHandleSafe(-11) } }
    // stderr 写日志文件。
    si.hStdError = hErr
    // 写入堆内存。
    unsafe { psi.write(si) }
    // 进程信息输出。
    let ppi = unsafe { LibC.malloc<XuProcessInfo>(count: 1) }
    // 初始化为空。
    unsafe { ppi.write(XuProcessInfo()) }
    // 命令行转宽字符（CreateProcessW 可能原地修改这块内存，所以用独立缓冲）。
    let pcmd = xuWide(cmd)
    // 调用 CreateProcessW（lpApplicationName 传 null，让系统按命令行第一个参数找 exe）。
    let created = unsafe {
        CreateProcessW(CPointer<UInt16>(), pcmd, CPointer<Unit>(), CPointer<Unit>(), 1,
                       XU_CREATE_NO_WINDOW, CPointer<Unit>(), CPointer<UInt16>(), psi, ppi)
    }
    // 释放命令行内存。
    xuFreeWide(pcmd)
    // 读取进程信息。
    let pi = unsafe { ppi.read() }
    // 释放结构体内存。
    unsafe {
        LibC.free(psi)
        LibC.free(ppi)
        LibC.free(psa)
    }
    // 启动失败：清理所有句柄并返回 null。
    if (created == 0) {
        unsafe {
            if (!pInR.read().isNull()) { CloseHandle(pInR.read()) }
            if (!pInW.read().isNull()) { CloseHandle(pInW.read()) }
            if (!pOutR.read().isNull()) { CloseHandle(pOutW.read()) }
            if (!pOutW.read().isNull()) { CloseHandle(pOutW.read()) }
            CloseHandle(hErr)
            LibC.free(pInR)
            LibC.free(pInW)
            LibC.free(pOutR)
            LibC.free(pOutW)
        }
        return None
    }
    // 父进程关掉“子进程那一端”：stdin 读端、stdout 写端。
    unsafe {
        if (wantStdin && !pInR.read().isNull()) { CloseHandle(pInR.read()) }
        if (wantStdout && !pOutW.read().isNull()) { CloseHandle(pOutW.read()) }
    }
    // 取父进程要用的句柄。
    let hWrite = if (wantStdin) { unsafe { pInW.read() } } else { CPointer<Unit>() }
    // stdout 读端。
    let hRead = if (wantStdout) { unsafe { pOutR.read() } } else { CPointer<Unit>() }
    // 释放临时指针内存。
    unsafe {
        LibC.free(pInR)
        LibC.free(pInW)
        LibC.free(pOutR)
        LibC.free(pOutW)
    }
    // 构造对象返回。
    Some(XuProc(pi.hProcess, pi.hThread, hWrite, hRead, pi.dwProcessId, errPath))
}

// 取标准句柄的辅助函数（CreateProcess 需要有效的 stdin/stdout）。
foreign func GetStdHandle(n: Int32): CPointer<Unit>

// 包装一下，避免直接调用时忘記 unsafe。
func GetStdHandleSafe(n: Int32): CPointer<Unit> {
    unsafe { GetStdHandle(n) }
}

// 运行一个短命令并把 stdout 全部读成文本（ffprobe 探测用）。
// 返回 (退出码, stdout 文本, stderr 文本)。stderr 通过临时文件收集。
func xuProcRun(exe: String, args: Array<String>, errPath: String): (Int32, String, String) {
    // 启动子进程：只读 stdout。
    let maybe = xuProcStart(exe, args, false, true, errPath)
    // 启动失败。
    if (maybe.isNone()) {
        return (-1, "", "无法启动进程：" + exe)
    }
    // 取出对象。
    let p = maybe.getOrThrow()
    // 累积输出。
    let acc = ArrayList<UInt8>()
    // 64KB 读缓冲。
    let buf = Array<UInt8>(65536, repeat: 0u8)
    // 循环读。
    while (true) {
        // 读一块。
        let n = p.read(buf)
        // EOF 结束。
        if (n <= 0) {
            break
        }
        // 逐个追加（块不大，够用）。
        for (i in 0..n) {
            acc.add(buf[i])
        }
    }
    // 等退出。
    let code = p.wait()
    // 清理句柄。
    p.closeAll()
    // stderr 文本（读文件尾巴）。
    let err = xuReadTextFile(errPath, 8192)
    // 返回三元组。
    (code, String.fromUtf8(acc.toArray()), err)
}

// 读文本文件（最多 limit 字节，超长取末尾）。
func xuReadTextFile(path: String, limit: Int64): String {
    // 路径为空直接返回空串。
    if (path.size == 0) {
        return ""
    }
    // 读文件，不存在时返回空串。
    try {
        // 读全部字节。
        let data = File.readFrom(path)
        // 长度不超过 limit 就整段返回。
        if (data.size <= limit) {
            return String.fromUtf8(data)
        }
        // 否则取末尾 limit 字节（错误信息通常在最后）。
        return String.fromUtf8(data[data.size - limit..data.size])
    } catch (e: Exception) {
        return ""
    }
}

// 判断路径是否存在（文件或目录）。
func xuExists(path: String): Bool {
    // 空路径视为不存在。
    if (path.size == 0) {
        return false
    }
    // 转宽字符。
    let p = xuWide(path)
    // 取属性。
    let attr = unsafe { GetFileAttributesW(p) }
    // 释放。
    xuFreeWide(p)
    // 0xFFFFFFFF 表示不存在。
    attr != 0xFFFFFFFFu32
}

// 删除文件（不存在时静默成功）。
func xuDeleteFile(path: String): Unit {
    // 空路径跳过。
    if (path.size == 0) {
        return
    }
    // 用标准库删除，异常吞掉（清理失败不该掩盖真正的错误）。
    try {
        removeIfExists(path)
    } catch (e: Exception) {
        // 忽略。
    }
}
