# -*- coding: utf-8 -*-
# 徐某 拖放（Drag & Drop）支持模块，作者：徐某
#
# 为什么需要单独一个文件：
#   Tk 8.6 本身没有实现 Windows 的资源管理器拖放协议，官方要做拖放得额外编译 tkdnd 扩展。
#   本项目不想给“零依赖”再添一个二进制扩展，所以直接用 Fiddle 调 Win32 API：
#     1) 找到 Tk 顶层窗口真正的 HWND（Tk 内部窗口外面还套了一层 wrapper）；
#     2) DragAcceptFiles 打开接收 WM_DROPFILES；
#     3) SetWindowSubclass 挂一个自己的窗口过程，收到 WM_DROPFILES 就把文件路径取出来，
#        其余消息原样交给 DefSubclassProc（不破坏 Tk 自己的消息处理）。
#   取到的路径不直接操作界面，而是放进队列，由界面的定时轮询取走执行——保证所有 UI 动作
#   都发生在主线程、也避免在窗口过程里做耗时操作。
#
# 安全性说明：
#   * 整个模块被 rescue 包住，任何一步失败（系统太老、Fiddle 不可用）都只是“没有拖放”，
#     绝不会影响程序其他功能；
#   * 窗口过程只做三件事：读路径、DragFinish、返回 0，不会阻塞消息循环。
require 'rbconfig' # 判断是不是 Windows（其他平台直接跳过）

module XuDnd
  # 只有 Windows 才有 WM_DROPFILES 这套机制
  WINDOWS = RbConfig::CONFIG['host_os'] =~ /mswin|mingw|cygwin/ ? true : false
  # WM_DROPFILES 消息号（winuser.h）
  WM_DROPFILES = 0x0233
  # 64 位下 GetWindowLongPtr 的索引（这里只在需要兜底时用）
  GWLP_WNDPROC = -4

  # 拖入的文件路径队列（窗口过程写、界面轮询读）
  @queue = []
  # 保护队列的互斥锁（当前实现里读写都在主线程，但显式加锁更稳妥）
  @mutex = Mutex.new
  # Fiddle 回调对象必须被持有，否则会被 GC 回收导致野指针崩溃
  @callback = nil
  # 是否已经安装成功
  @installed = false

  # available?：本平台是否可能支持拖放
  def self.available?
    # 非 Windows 一律不支持
    return false unless WINDOWS
    # 已安装过就直接返回结果
    @installed
  end

  # take：取出所有已拖入的路径（界面轮询用），没有则返回空数组
  def self.take
    # 加锁取走并清空，避免重复处理同一个文件
    @mutex.synchronize do
      # 复制一份
      list = @queue
      # 队列清空
      @queue = []
      # 返回副本
      list
    end
  end

  # load_api：声明本模块要用的 Win32 函数原型（只执行一次）
  def self.load_api
    # 已经声明过就直接返回
    return if @api_loaded
    # 加载 Fiddle（Ruby 自带，不需要 gem）
    require 'fiddle'
    # Fiddle::Importer 用来声明 Win32 函数原型
    require 'fiddle/import'
    # 逐个声明要用的 API：全部来自系统 DLL，目标机器无需额外安装任何东西
    extend Fiddle::Importer
    # 只加载这几个系统库：user32 管窗口、comctl32 管子类化、shell32 管 DragQueryFile
    dlload 'user32.dll', 'comctl32.dll', 'shell32.dll', 'kernel32.dll'
    # 取父窗口：用来从 Tk 的内部窗口爬到真正的顶层窗口
    extern 'void* GetParent(void*)'
    # 声明“我接受文件拖放”（第二个参数 TRUE，会把窗口加入拖放目标列表）
    extern 'void DragAcceptFiles(void*, int)'
    # 子类化窗口过程：比 SetWindowLongPtr 更安全（可叠加多个子类，且能安全卸载）
    extern 'long long SetWindowSubclass(void*, void*, unsigned long long, unsigned long long)'
    # 卸载子类过程：程序退出前必须调用，否则残留的函数指针会在进程结束时崩溃
    extern 'long long RemoveWindowSubclass(void*, void*, unsigned long long)'
    # 调用原来的窗口过程（Tk 自己的 WndProc），保证其它消息照常处理
    extern 'long long DefSubclassProc(void*, unsigned int, unsigned long long, long long)'
    # 查拖入文件个数（第三参数传 nil、第四传 0 时返回 0xFFFFFFFF 表示“个数”）
    extern 'unsigned int DragQueryFileW(void*, unsigned int, void*, unsigned int)'
    # 释放拖放数据句柄
    extern 'void DragFinish(void*)'
    # 标记已声明
    @api_loaded = true
  end

  # enable：为目标 Tk 窗口装上拖放接收，成功返回 true
  #   root：TkRoot（或任意顶层窗口）
  def self.enable(root)
    # 非 Windows 直接跳过（Linux/macOS 用命令行参数打开文件即可）
    return false unless WINDOWS
    # 已经装过就不重复挂（重复挂会产生两个窗口过程，容易出问题）
    return true if @installed
    # 声明需要的 Win32 API（只会执行一次）
    load_api
    # 取得窗口句柄（Tk 的 winfo id 是十六进制字符串，需要自己转成整数）
    hwnd = toplevel_hwnd(root)
    # 拿不到句柄就放弃
    return false if hwnd.zero?
    # 窗口过程函数指针：签名是 LRESULT (HWND, UINT, WPARAM, LPARAM)
    @callback = Fiddle::Closure::BlockCaller.new(
      Fiddle::TYPE_LONG_LONG,
      [Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT, Fiddle::TYPE_LONG_LONG, Fiddle::TYPE_LONG_LONG]
    ) do |h, msg, wparam, lparam|
      # 只有拖放消息才自己处理
      if msg == WM_DROPFILES
        # 取出全部文件路径
        collect_paths(wparam)
        # 已处理，返回 0（表示“我搞定了”）
        0
      else
        # 其它消息原样交给 Tk 的处理过程
        DefSubclassProc(h, msg, wparam, lparam)
      end
    end
    # 挂上子类过程（第三个参数是子类 ID，随便给一个固定值即可）
    ok = SetWindowSubclass(hwnd, @callback, 1, 0)
    # 挂载失败就放弃（不报错，程序照常用按钮打开文件）
    return false if ok.to_i.zero?
    # 记住句柄，卸载时不必重新推算（窗口重排后句柄可能变化）
    @hwnd = hwnd
    # 打开“接收拖放”开关
    DragAcceptFiles(hwnd, 1)
    # 标记安装成功
    @installed = true
    # 成功
    true
  rescue StandardError => e
    # 任何异常都只降级为“不支持拖放”，并在 stderr 留一行说明
    warn "[徐某ASCII] 拖放初始化失败（不影响其它功能）：#{e.class}: #{e.message}"
    # 失败
    false
  end

  # disable：卸载子类过程（退出前调用，避免函数指针失效导致崩溃）
  def self.disable(root = nil)
    # 没装过就什么都不用做
    return unless @installed
    # 优先用安装时记住的句柄；没有再用传入的窗口推算
    hwnd = @hwnd || (root ? toplevel_hwnd(root) : 0)
    # 句柄有效才卸载
    RemoveWindowSubclass(hwnd, @callback, 1) unless hwnd.to_i.zero?
    # 标记已卸载
    @installed = false
    # 句柄清空
    @hwnd = nil
  rescue StandardError
    # 卸载失败也不影响退出流程（进程马上就结束了）
    nil
  end

  # hwnd：当前挂载的窗口句柄（调试/自动化测试用）
  def self.hwnd
    # 直接返回记住的值
    @hwnd
  end

  # toplevel_hwnd：从 Tk 控件的 winfo id 爬到真正的顶层窗口句柄
  def self.toplevel_hwnd(root)
    # 先确保 API 已经声明（自动化测试可能直接调用本方法）
    load_api
    # Tk 返回的是 "0x..." 十六进制字符串，hex 转成整数
    hwnd = root.winfo_id.to_s.hex
    # 沿着父窗口一路向上，直到没有父窗口
    loop do
      # 取父窗口
      parent = GetParent(hwnd)
      # 没有父窗口说明已经是顶层
      break if parent.to_i.zero?
      # 继续向上
      hwnd = parent.to_i
    end
    # 返回整数句柄
    hwnd
  end

  # collect_paths：把 HDROP 里的所有路径解析出来放进队列
  def self.collect_paths(hdrop)
    # 0xFFFFFFFF 是“查询文件个数”的特殊下标
    count = DragQueryFileW(hdrop, 0xFFFFFFFF, nil, 0).to_i
    # 逐个取路径
    count.times do |i|
      # 先问长度（不含结尾 0）
      len = DragQueryFileW(hdrop, i, nil, 0).to_i
      # 分配 UTF-16 缓冲（长度 + 1 个结尾 0，每字符 2 字节）
      buf = Fiddle::Pointer.malloc((len + 1) * 2)
      # 真正取路径（第四参数是字符数，要含结尾 0）
      DragQueryFileW(hdrop, i, buf, len + 1)
      # 转成 UTF-8 的 Ruby 字符串并去掉结尾 0
      path = buf.to_s((len + 1) * 2).force_encoding('UTF-16LE').encode('UTF-8').delete("\x00")
      # 非空路径才收
      @mutex.synchronize { @queue << path } unless path.empty?
    end
    # 释放系统分配的拖放数据
    DragFinish(hdrop)
  rescue StandardError => e
    # 解析失败只记一行日志（例如用户拖的是虚拟文件）
    warn "[徐某ASCII] 解析拖入文件失败：#{e.message}"
  end
end
