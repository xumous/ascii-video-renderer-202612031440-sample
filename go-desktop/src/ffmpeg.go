//go:build windows

// 徐某 ASCII 视频渲染器 —— ffmpeg 工具层（Go 版）。
//
// 设计要点：
//   - 播放与导出全部基于随程序分发的 ffmpeg / ffprobe / ffplay，目标机器无需安装任何东西；
//   - 导出采用“解码进程 → 本程序渲染 → 编码进程”的流式管道，逐帧处理，长视频不占内存；
//   - 针对原版“长视频导出中途截断却提示完成、同名文件被覆盖”的 bug 做了强制修复
//     （apad + shortest、帧数校验、时长校验、临时文件原子改名、同名自动加序号）。
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// xuCreateNoWindow 是 CreateProcess 的 CREATE_NO_WINDOW 标志：子进程不弹黑框。
// 本程序是 GUI 子系统，不加这个标志每次调 ffmpeg 都会闪一下黑色控制台窗口。
const xuCreateNoWindow = 0x08000000

// xuBaseFlags 是所有 ffmpeg 调用共用的参数：
// -hide_banner 去掉版本横幅，-nostdin 禁止它从键盘读命令（后台运行时会卡住）。
var xuBaseFlags = []string{"-hide_banner", "-nostdin"}

// xuHiddenProcAttr 返回隐藏窗口的进程属性，配合 exec.Cmd.SysProcAttr 使用。
func xuHiddenProcAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{HideWindow: true, CreationFlags: xuCreateNoWindow}
}

// xuExeName 按平台补可执行文件后缀（本版本固定 Windows，保留函数以便对照）。
func xuExeName(name string) string { return name + ".exe" }

// xuAppDir 返回程序所在目录：单文件发行版里就是解压出来的 _runtime 目录。
func xuAppDir() string {
	// os.Executable 拿到的永远是真实 exe 路径（不是快捷方式），正是我们要的。
	exe, err := os.Executable()
	if err != nil {
		// 极端情况下退化成当前工作目录，保证程序还能跑。
		wd, _ := os.Getwd()
		return wd
	}
	return filepath.Dir(exe)
}

// xuCandidateDirs 按优先级列出可能存放 ffmpeg 的目录：
// 程序目录自带 > 环境变量 > 常见安装目录（PATH 由 exec.LookPath 兜底）。
func xuCandidateDirs() []string {
	base := xuAppDir()
	dirs := []string{
		filepath.Join(base, "ffmpeg"),        // 随包分发（build.ps1 复制到这里）
		filepath.Join(base, "ffmpeg", "bin"), // 有些发行包多一层 bin
		base,                                 // exe 同级
		filepath.Join(base, "bin"),           // bin 子目录
		filepath.Join(base, "..", "ffmpeg"),  // 开发态：从 src 目录向上一级找
	}
	// 环境变量 XU_FFMPEG 可以指目录，也可以直接指 ffmpeg.exe。
	if env := os.Getenv("XU_FFMPEG"); env != "" {
		if st, err := os.Stat(env); err == nil && !st.IsDir() {
			dirs = append([]string{filepath.Dir(env)}, dirs...)
		} else {
			dirs = append([]string{env}, dirs...)
		}
	}
	// 用户上次“定位 ffmpeg”记住的目录（写在 exe 同级 xu_ffmpeg.conf），优先级最高。
	if conf := filepath.Join(base, "xu_ffmpeg.conf"); conf != "" {
		if data, err := os.ReadFile(conf); err == nil {
			saved := strings.TrimSpace(strings.SplitN(string(data), "\n", 2)[0])
			if saved != "" {
				dirs = append([]string{saved}, dirs...)
			}
		}
	}
	// Windows 常见安装位置；不存在时 os.Stat 失败会自动跳过。
	dirs = append(dirs, `C:\ffmpeg\bin`, `C:\Program Files\ffmpeg\bin`)
	return dirs
}

// xuFindTool 在候选目录和 PATH 中查找某个 ffmpeg 工具，返回绝对路径；找不到返回空串。
func xuFindTool(name string) string {
	exe := xuExeName(name)
	for _, d := range xuCandidateDirs() {
		p := filepath.Join(d, exe)
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			if abs, aerr := filepath.Abs(p); aerr == nil {
				return abs
			}
			return p
		}
	}
	// PATH 兜底：exec.LookPath 自动处理 PATHEXT 与相对路径。
	if p, err := exec.LookPath(name); err == nil {
		if abs, aerr := filepath.Abs(p); aerr == nil {
			return abs
		}
		return p
	}
	return ""
}

// xuFindFfmpeg 定位 ffmpeg；空串表示没找到（界面会引导用户手动指定）。
func xuFindFfmpeg() string { return xuFindTool("ffmpeg") }

// xuFindFfprobe 定位 ffprobe：优先与 ffmpeg 同目录，保证两者版本匹配。
func xuFindFfprobe(ffmpeg string) string {
	if ffmpeg != "" {
		p := filepath.Join(filepath.Dir(ffmpeg), xuExeName("ffprobe"))
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			if abs, aerr := filepath.Abs(p); aerr == nil {
				return abs
			}
			return p
		}
	}
	return xuFindTool("ffprobe")
}

// xuFindFfplay 定位 ffplay（只用于播放原视频声音）。
func xuFindFfplay(ffmpeg string) string {
	if ffmpeg != "" {
		p := filepath.Join(filepath.Dir(ffmpeg), xuExeName("ffplay"))
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			if abs, aerr := filepath.Abs(p); aerr == nil {
				return abs
			}
			return p
		}
	}
	return xuFindTool("ffplay")
}

// xuMediaInfo 是探测结果；Duration=0 表示未知（例如流式输入）。
type xuMediaInfo struct {
	Width    int
	Height   int
	Duration float64
	HasAudio bool
	Err      string
}

// xuRunCapture 同步执行命令并返回 (退出码, stdout, stderr)，带超时保护，界面不会被卡死。
func xuRunCapture(timeout time.Duration, args ...string) (int, []byte, []byte) {
	if len(args) == 0 {
		return -1, nil, []byte("空命令")
	}
	// context 超时到点会杀掉子进程。
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, args[0], args[1:]...)
	cmd.SysProcAttr = xuHiddenProcAttr()
	var out, errb bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errb
	err := cmd.Run()
	code := 0
	if err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			code = ee.ExitCode()
		} else {
			// 可执行文件不存在/无权限等，统一算失败。
			code = -1
			errb.WriteString(err.Error())
		}
	}
	return code, out.Bytes(), errb.Bytes()
}

// xuNum 把 ffprobe JSON 里可能是字符串也可能是数字的字段转成 float64。
func xuNum(v interface{}) float64 {
	switch t := v.(type) {
	case string:
		f, _ := strconv.ParseFloat(strings.TrimSpace(t), 64)
		return f
	case float64:
		return t
	}
	return 0
}

// xuDurationRe 用于从 `ffmpeg -i` 文本里解析 "Duration: 00:01:23.45"。
var xuDurationRe = regexp.MustCompile(`Duration:\s*(\d+):(\d{1,2}):(\d{1,2}(?:[.,]\d+)?)`)

// xuSizeRe 用于解析 "1920x1080"。
var xuSizeRe = regexp.MustCompile(`(\d{2,5})x(\d{2,5})[\s,\[(]`)

// xuRotateRe 用于解析旋转角度（手机竖屏拍摄的视频常见）。
var xuRotateRe = regexp.MustCompile(`rotation\s+of\s+(-?\d+)`)

// xuParseFfmpegInfo 没有 ffprobe 时的兜底：从 `ffmpeg -i` 的文本里解析分辨率、时长、音频。
func xuParseFfmpegInfo(text string) xuMediaInfo {
	info := xuMediaInfo{}
	// 1) 时长：HH:MM:SS.ss
	if m := xuDurationRe.FindStringSubmatch(text); m != nil {
		h, _ := strconv.Atoi(m[1])
		mi, _ := strconv.Atoi(m[2])
		sec, _ := strconv.ParseFloat(strings.Replace(m[3], ",", ".", 1), 64)
		info.Duration = float64(h)*3600 + float64(mi)*60 + sec
	}
	// 2) 逐行找第一条 Video 流；跳过 attached pic（封面图，不是视频画面）。
	videoFound := false
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if strings.Contains(line, "Audio:") {
			info.HasAudio = true
		}
		if !videoFound && strings.Contains(line, "Video:") && !strings.Contains(line, "attached pic") {
			videoFound = true
			if sm := xuSizeRe.FindStringSubmatch(line + " "); sm != nil {
				info.Width, _ = strconv.Atoi(sm[1])
				info.Height, _ = strconv.Atoi(sm[2])
			}
		}
	}
	// 3) 旋转 90/270 度时交换宽高，保证后续比例计算正确。
	if m := xuRotateRe.FindStringSubmatch(text); m != nil {
		deg, _ := strconv.Atoi(m[1])
		deg = ((deg % 360) + 360) % 360
		if deg == 90 || deg == 270 {
			info.Width, info.Height = info.Height, info.Width
		}
	}
	if !videoFound || info.Width <= 0 || info.Height <= 0 {
		info.Err = "文件中没有可用的视频流"
	}
	return info
}

// xuProbeMedia 读取媒体信息：优先 ffprobe（JSON，字段齐全），失败再用 `ffmpeg -i` 文本兜底。
func xuProbeMedia(path string) xuMediaInfo {
	ffmpeg := xuFindFfmpeg()
	ffprobe := xuFindFfprobe(ffmpeg)
	if ffprobe != "" {
		code, out, _ := xuRunCapture(30*time.Second, ffprobe, "-v", "error", "-show_entries",
			"stream=codec_type,width,height,duration:stream_tags=rotate:stream_side_data=rotation:format=duration",
			"-of", "json", path)
		if code == 0 && len(out) > 0 {
			// JSON 结构用匿名结构体解析，字段名与 ffprobe 输出一一对应。
			var js struct {
				Streams []struct {
					CodecType string      `json:"codec_type"`
					Width     int         `json:"width"`
					Height    int         `json:"height"`
					Duration  interface{} `json:"duration"`
					Tags      struct {
						Rotate string `json:"rotate"`
					} `json:"tags"`
					SideDataList []struct {
						Rotation float64 `json:"rotation"`
					} `json:"side_data_list"`
				} `json:"streams"`
				Format struct {
					Duration interface{} `json:"duration"`
				} `json:"format"`
			}
			if err := json.Unmarshal(out, &js); err == nil {
				info := xuMediaInfo{}
				// format.duration 通常最准，优先使用。
				info.Duration = xuNum(js.Format.Duration)
				rotation := 0.0
				found := false
				for _, s := range js.Streams {
					switch s.CodecType {
					case "audio":
						info.HasAudio = true
					case "video":
						if found {
							continue // 只要第一条视频流
						}
						found = true
						info.Width, info.Height = s.Width, s.Height
						// 流级时长兜底（有些容器 format.duration 为空）。
						if info.Duration <= 0 {
							info.Duration = xuNum(s.Duration)
						}
						// 老式 tags.rotate 与新式 side_data.rotation 都认。
						if s.Tags.Rotate != "" {
							if f, err := strconv.ParseFloat(s.Tags.Rotate, 64); err == nil {
								rotation = f
							}
						}
						for _, sd := range s.SideDataList {
							rotation = sd.Rotation
						}
					}
				}
				// 归一化旋转角，90/270 时交换宽高。
				deg := int(math.Round(rotation)) % 360
				if deg < 0 {
					deg += 360
				}
				if deg == 90 || deg == 270 {
					info.Width, info.Height = info.Height, info.Width
				}
				if found && info.Width > 0 {
					return info
				}
				info.Err = "文件中没有可用的视频流"
				return info
			}
		}
	}
	// ffmpeg -i 兜底：只读输入时退出码非 0 是正常的，能否解析出信息才是判据。
	if ffmpeg != "" {
		// 先把通用参数复制出来再追加，避免 append 复用底层数组改坏全局 xuBaseFlags。
		args := append([]string{}, xuBaseFlags...)
		args = append(args, "-v", "info", "-i", path)
		_, out, errb := xuRunCapture(30*time.Second, append([]string{ffmpeg}, args...)...)
		info := xuParseFfmpegInfo(string(errb) + string(out))
		if info.Width > 0 {
			return info
		}
		if info.Err == "" {
			info.Err = "无法解析视频信息"
		}
		return info
	}
	return xuMediaInfo{Err: "未找到可用的 ffmpeg / ffprobe"}
}

// xuProbeEncoder 用 1 帧黑画面实测编码器是否真的可用（比查 -encoders 列表可靠）。
// 为什么必须实测：显卡驱动不匹配时编码器虽然出现在列表里，初始化仍会失败，
// 只有跑一遍才敢说“能用”，也才能安全地回退 CPU。
func xuProbeEncoder(ffmpeg, encoder string, width, height int) bool {
	w, h := width, height
	if w < 2 {
		w = 2
	}
	if h < 2 {
		h = 2
	}
	code, _, _ := xuRunCapture(20*time.Second, ffmpeg,
		"-hide_banner", "-nostdin", "-v", "error",
		"-f", "lavfi", "-i", fmt.Sprintf("color=c=black:s=%dx%d:r=1:d=0.1", w, h),
		"-frames:v", "1", "-c:v", encoder, "-pix_fmt", "yuv420p", "-f", "null", "-")
	return code == 0
}

// xuEncoderCandidates 按“用户偏好 → 显卡 → CPU”的顺序给出编码器候选列表。
func xuEncoderCandidates(pref string, hevc bool) []string {
	prefix := "h264_"
	cpu := "libx264"
	if hevc {
		prefix = "hevc_"
		cpu = "libx265"
	}
	pref = strings.ToLower(strings.TrimSpace(pref))
	if pref == "" {
		pref = "auto"
	}
	out := make([]string, 0, 4)
	// 用户明确要求 CPU 时只测 CPU；否则按偏好（或自动）依次尝试三种显卡编码器。
	if pref != "cpu" {
		auto := pref == "auto"
		if auto || pref == "nvenc" {
			out = append(out, prefix+"nvenc")
		}
		if auto || pref == "qsv" {
			out = append(out, prefix+"qsv")
		}
		if auto || pref == "amf" {
			out = append(out, prefix+"amf")
		}
	}
	// CPU 永远放在最后，保证一定有一个能用的。
	out = append(out, cpu)
	// 去重但保持顺序。
	seen := map[string]bool{}
	res := out[:0]
	for _, e := range out {
		if !seen[e] {
			seen[e] = true
			res = append(res, e)
		}
	}
	return res
}

// xuQualityArgs 把 0/1/2 三档质量翻译成 CRF（CPU）或码率（显卡编码器）。
func xuQualityArgs(encoder string, quality int) []string {
	if quality < 0 {
		quality = 0
	}
	if quality > 2 {
		quality = 2
	}
	if strings.HasPrefix(encoder, "libx") {
		// H.265 同画质下 CRF 要比 H.264 高 2~5，这里分别取值。
		crf := []string{"18", "23", "28"}
		if encoder == "libx265" {
			crf = []string{"20", "26", "30"}
		}
		return []string{"-preset", "medium", "-crf", crf[quality]}
	}
	// NVENC/QSV/AMF 统一用码率，兼容性最好。
	return []string{"-b:v", []string{"10M", "6M", "3M"}[quality]}
}

// xuUniquePath 目标已存在时自动追加 _1/_2…，绝不覆盖已有文件（修复同名覆盖问题）。
func xuUniquePath(path string) string {
	if _, err := os.Stat(path); os.IsNotExist(err) {
		return path
	}
	ext := filepath.Ext(path)
	base := strings.TrimSuffix(path, ext)
	for i := 1; i < 10000; i++ {
		cand := fmt.Sprintf("%s_%d%s", base, i, ext)
		if _, err := os.Stat(cand); os.IsNotExist(err) {
			return cand
		}
	}
	// 极端情况用时间戳兜底（同一目录下有上万同名文件时才会走到）。
	return fmt.Sprintf("%s_%d%s", base, time.Now().Unix(), ext)
}

// xuErrCancelled 表示用户主动取消导出（不是错误，界面单独提示）。
var xuErrCancelled = errors.New("已取消")

// xuExportConfig 导出参数，字段与原版 AsciiExportConfig 一一对应。
type xuExportConfig struct {
	InputPath      string // 源视频
	OutputPath     string // 目标视频（已存在会自动加 _1）
	Columns        int    // 字符列数
	FPS            int    // 输出帧率
	EncoderPref    string // auto / cpu / nvenc / qsv / amf
	HEVC           bool   // true = H.265，false = H.264
	Quality        int    // 0 高 / 1 中 / 2 低
	FillBackground bool   // 是否背景颜色填充
	Matroska       bool   // true = mkv，false = mp4
	IncludeAudio   bool   // 是否保留音频
}

// xuKillCmd 安全终止子进程并回收句柄（先 Kill 再 Wait，避免僵尸进程）。
func xuKillCmd(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	_ = cmd.Process.Kill()
	_ = cmd.Wait()
}

// xuTailFile 读日志文件末尾一段，作为错误详情展示给用户。
func xuTailFile(path string, limit int) string {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return "无详细信息"
	}
	if len(data) > limit {
		data = data[len(data)-limit:]
	}
	s := strings.TrimSpace(string(data))
	if s == "" {
		return "无详细信息"
	}
	return s
}

// xuRemoveFiles 删除临时文件/日志；任何异常都吞掉（清理失败不该掩盖真正的错误）。
func xuRemoveFiles(paths ...string) {
	for _, p := range paths {
		if p != "" {
			_ = os.Remove(p)
		}
	}
}

// xuFastrand 生成一个短随机串（用于临时文件名），避免两次导出撞名。
func xuFastrand() string {
	return strconv.FormatInt(time.Now().UnixNano()&0xFFFFFFF, 16)
}

// xuBuildDecoderArgs 构造解码进程参数：把源视频按 fps 缩放到“列×行”小网格，输出原始 RGB 流。
func xuBuildDecoderArgs(ffmpeg, input string, columns, rows, fps int) []string {
	return append(xuBaseFlags,
		"-v", "error",
		"-i", input,
		"-map", "0:v:0", // 只要视频流，音频交给 ffplay / 编码进程
		"-an", // 解码侧不要音频，省带宽也省 CPU
		"-vf", fmt.Sprintf("scale=%d:%d:flags=lanczos,fps=%d", columns, rows, fps),
		"-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")
}

// xuBuildEncoderArgs 构造编码进程参数：从 stdin 读原始帧，按需从第二个输入取音频。
func xuBuildEncoderArgs(ffmpeg, input, tempPath, encoder string, width, height, fps int,
	cfg xuExportConfig, withAudio bool) []string {
	args := []string{"-hide_banner", "-v", "error", "-y",
		"-f", "rawvideo", "-pix_fmt", "rgb24",
		"-s", fmt.Sprintf("%dx%d", width, height),
		"-r", strconv.Itoa(fps), "-i", "pipe:0"}
	if withAudio {
		// 关键修复 1：-af apad 让音频“无限补静音”，再配合 -shortest。
		// 这样输出长度由视频输入结束决定，绝不会像原版那样被较短的音轨提前截断。
		args = append(args, "-i", input,
			"-map", "0:v:0", "-map", "1:a:0?",
			"-c:a", "aac", "-b:a", "192k",
			"-af", "apad", "-shortest")
	} else {
		// 没有音频时只映射视频流，避免把封面图等附加流当成输入。
		args = append(args, "-map", "0:v:0")
	}
	// 视频编码器与质量档位。
	args = append(args, "-c:v", encoder)
	args = append(args, xuQualityArgs(encoder, cfg.Quality)...)
	// yuv420p 兼容性最好（浏览器/手机都能播）。
	args = append(args, "-pix_fmt", "yuv420p")
	if cfg.HEVC && !cfg.Matroska {
		// hvc1 标签让 QuickTime/Safari 更兼容。
		args = append(args, "-tag:v", "hvc1")
	}
	if !cfg.Matroska {
		// faststart 把索引放到文件头，网页/播放器可以边下边播。
		args = append(args, "-movflags", "+faststart")
	}
	container := "mp4"
	if cfg.Matroska {
		container = "matroska"
	}
	args = append(args, "-f", container, tempPath)
	return args
}

// xuExportResult 是导出的成功结果：实际使用的编码器、总帧数、最终落盘路径。
// 为什么要带最终路径：目标同名时程序会自动改名成 _1/_2…，界面必须显示真实文件名。
type xuExportResult struct {
	Encoder string // 实际使用的编码器（可能是 CPU 回退后的 libx264/libx265）
	Frames  int64  // 写入的字符画帧数（64 位，长视频不会溢出）
	Path    string // 最终产物路径（已改名后的真实路径）
}

// xuExportVideo 导出字符视频，返回 (实际使用的编码器, 帧数, 最终路径)。
// 失败返回 error（含“导出中断”），用户取消返回 xuErrCancelled。
//
// 核心修复（对照原版 bug）：
//  1. 音频 -af apad + -shortest：由视频长度收尾，不再被短音轨截断；
//  2. 逐帧计数，结束帧数不足期望的 98% 判为“导出中断”，绝不报完成；
//  3. 写临时文件 + 原子改名，目标同名自动加序号，不覆盖旧文件；
//  4. 完成后二次探测产物时长，容差 1.5% + 0.5 秒，防止封装异常导致文件残缺；
//  5. 全部子进程隐藏窗口，出错立刻杀掉并清理临时文件。
func xuExportVideo(cfg xuExportConfig, onProgress func(cur, total int64, msg string), cancel *atomic.Bool) (xuExportResult, error) {
	// 1) 基本参数校验。
	if cfg.InputPath == "" {
		return xuExportResult{}, errors.New("输入视频路径为空")
	}
	if st, err := os.Stat(cfg.InputPath); err != nil || st.IsDir() {
		return xuExportResult{}, errors.New("输入视频不存在：" + cfg.InputPath)
	}
	if strings.TrimSpace(cfg.OutputPath) == "" {
		return xuExportResult{}, errors.New("输出文件路径为空")
	}
	// 输出不能覆盖输入本身（否则用户等于删了原片）。
	inAbs, _ := filepath.Abs(cfg.InputPath)
	outAbs, _ := filepath.Abs(cfg.OutputPath)
	if strings.EqualFold(inAbs, outAbs) {
		return xuExportResult{}, errors.New("输出文件不能与原视频相同")
	}
	ffmpeg := xuFindFfmpeg()
	if ffmpeg == "" {
		return xuExportResult{}, errors.New("未找到 ffmpeg，无法导出视频")
	}
	// 2) 探测源视频，算出输出布局。
	info := xuProbeMedia(cfg.InputPath)
	if info.Width <= 0 || info.Height <= 0 {
		return xuExportResult{}, fmt.Errorf("无法读取视频信息：%s", info.Err)
	}
	columns := xuClampStdColumns(cfg.Columns)
	rows := xuRowCount(info.Width, info.Height, columns, xuCellW, xuCellH)
	width, height := columns*xuCellW, rows*xuCellH
	fps := cfg.FPS
	if fps < 1 {
		fps = 1
	}
	if fps > 60 {
		fps = 60
	}
	// 期望帧数用于“是否被截断”的判定；时长未知时置 0，跳过比例校验。
	var expected int64
	if info.Duration > 0 {
		expected = int64(math.Round(info.Duration * float64(fps)))
	}
	frameBytes := columns * rows * 3
	// 音频只在源视频真的有音轨且用户勾选时保留。
	withAudio := cfg.IncludeAudio && info.HasAudio && info.Duration > 0
	// 3) 临时文件与目标同目录，保证最后 os.Rename 是同一磁盘上的原子操作。
	outDir := filepath.Dir(outAbs)
	if st, err := os.Stat(outDir); err != nil || !st.IsDir() {
		return xuExportResult{}, errors.New("输出目录不存在：" + outDir)
	}
	ext := "mp4"
	if cfg.Matroska {
		ext = "mkv"
	}
	base := strings.TrimSuffix(filepath.Base(outAbs), filepath.Ext(outAbs))
	tempPath := filepath.Join(outDir, fmt.Sprintf(".%s-ascii-%s.%s", base, xuFastrand(), ext))
	decLog := filepath.Join(os.TempDir(), "xu-decode-"+xuFastrand()+".log")
	encLog := filepath.Join(os.TempDir(), "xu-encode-"+xuFastrand()+".log")
	// 无论成功失败，最后都要清理日志。
	defer xuRemoveFiles(decLog, encLog)

	decoderArgs := xuBuildDecoderArgs(ffmpeg, inAbs, columns, rows, fps)
	var failures []string
	// 4) 按候选编码器依次尝试；显卡失败自动回退 CPU。
	for _, encoder := range xuEncoderCandidates(cfg.EncoderPref, cfg.HEVC) {
		if cancel != nil && cancel.Load() {
			return xuExportResult{}, xuErrCancelled
		}
		if onProgress != nil {
			onProgress(0, max64(expected, 1), "正在检测编码器 "+encoder+"（GPU 失败自动回退 CPU）")
		}
		if !xuProbeEncoder(ffmpeg, encoder, width, height) {
			failures = append(failures, encoder+" 不可用")
			continue
		}
		encoderArgs := xuBuildEncoderArgs(ffmpeg, inAbs, tempPath, encoder, width, height, fps, cfg, withAudio)
		// 日志写文件而不是管道：长视频导出几小时，stderr 接管道会塞满导致双方卡死。
		dlog, err := os.Create(decLog)
		if err != nil {
			return xuExportResult{}, err
		}
		elog, err := os.Create(encLog)
		if err != nil {
			dlog.Close()
			return xuExportResult{}, err
		}
		// 启动解码进程。
		dec := exec.Command(ffmpeg, decoderArgs...)
		dec.SysProcAttr = xuHiddenProcAttr()
		dec.Stderr = dlog
		stdout, err := dec.StdoutPipe()
		if err != nil {
			dlog.Close()
			elog.Close()
			return xuExportResult{}, err
		}
		if err := dec.Start(); err != nil {
			dlog.Close()
			elog.Close()
			return xuExportResult{}, err
		}
		// 启动编码进程。
		enc := exec.Command(ffmpeg, encoderArgs...)
		enc.SysProcAttr = xuHiddenProcAttr()
		enc.Stderr = elog
		stdin, err := enc.StdinPipe()
		if err != nil {
			xuKillCmd(dec)
			dlog.Close()
			elog.Close()
			return xuExportResult{}, err
		}
		if err := enc.Start(); err != nil {
			xuKillCmd(dec)
			dlog.Close()
			elog.Close()
			return xuExportResult{}, err
		}
		if onProgress != nil {
			onProgress(0, max64(expected, 1), "使用 "+encoder+" 导出")
		}
		// 5) 逐帧循环：读一帧 → 渲染 → 写一帧，形成天然背压。
		buf := make([]byte, frameBytes)
		var frames int64
		var runErr error
		lastReport := time.Now()
		for {
			// 用户取消：立刻两条管道都停。
			if cancel != nil && cancel.Load() {
				runErr = xuErrCancelled
				break
			}
			// io.ReadFull 会一直阻塞到读满一帧或遇到 EOF，正好对上 ffmpeg 的 rawvideo 输出。
			if _, rerr := io.ReadFull(stdout, buf); rerr != nil {
				// EOF 或半个帧都按“解码结束”处理，后面还有帧数校验兜底。
				break
			}
			// 一帧正好是 rows×columns×3，直接渲染成字符画位图。
			pix := xuRenderGrid(buf, columns, rows, cfg.FillBackground)
			if pix == nil {
				runErr = errors.New("渲染失败：帧尺寸异常")
				break
			}
			// 阻塞写入形成背压；管道满时这里会等编码器消费。
			if _, werr := stdin.Write(pix); werr != nil {
				// 写管道失败通常意味着编码器已经退出（例如参数被驱动拒绝）。
				runErr = errors.New("写入编码器失败：" + xuTailFile(encLog, 400))
				break
			}
			frames++
			// 进度每 0.4 秒上报一次，避免高频刷新拖慢界面。
			if now := time.Now(); now.Sub(lastReport) > 400*time.Millisecond {
				lastReport = now
				if onProgress != nil {
					total := expected
					if total <= 0 {
						total = frames
					}
					onProgress(frames, total, fmt.Sprintf("正在渲染第 %d / %d 帧", frames, max64(expected, frames)))
				}
			}
		}
		// 6) 收尾：先关 stdin 让编码器冲洗，再分别等待两个进程。
		_ = stdin.Close()
		decCode := 0
		if werr := dec.Wait(); werr != nil {
			var ee *exec.ExitError
			if errors.As(werr, &ee) {
				decCode = ee.ExitCode()
			} else {
				decCode = -1
			}
		}
		encCode := 0
		if werr := enc.Wait(); werr != nil {
			var ee *exec.ExitError
			if errors.As(werr, &ee) {
				encCode = ee.ExitCode()
			} else {
				encCode = -1
			}
		}
		dlog.Close()
		elog.Close()
		// 取消：清理临时文件，返回特殊错误让界面提示“已取消”。
		if runErr == xuErrCancelled {
			xuRemoveFiles(tempPath)
			return xuExportResult{}, xuErrCancelled
		}
		// 各种失败统一处理：删临时文件、记录原因，再试下一个编码器。
		// 注意：“写入编码器失败”多半是这个编码器（显卡）不可用，继续试下一个是对的。
		if runErr != nil {
			xuRemoveFiles(tempPath)
			failures = append(failures, encoder+" 失败："+runErr.Error())
			continue
		}
		// 7) 解码器必须正常退出。
		if decCode != 0 {
			xuRemoveFiles(tempPath)
			failures = append(failures, encoder+" 失败：视频解码失败："+xuTailFile(decLog, 400))
			continue
		}
		// 8) 帧数校验：长视频截断的核心防线。
		if frames <= 0 {
			xuRemoveFiles(tempPath)
			failures = append(failures, encoder+" 失败：解码器没有输出任何视频帧")
			continue
		}
		if expected > 0 && float64(frames) < float64(expected)*0.98 {
			// 明确是“截断”，不再尝试其它编码器，直接把真实原因抛给用户。
			xuRemoveFiles(tempPath)
			return xuExportResult{Frames: frames}, fmt.Errorf("导出中断：只得到 %d 帧，期望约 %d 帧（视频未导出完整）", frames, expected)
		}
		// 9) 编码器退出码与产物基本检查。
		if encCode != 0 {
			xuRemoveFiles(tempPath)
			failures = append(failures, encoder+" 失败：视频编码失败："+xuTailFile(encLog, 400))
			continue
		}
		if st, err := os.Stat(tempPath); err != nil || st.Size() < 1024 {
			xuRemoveFiles(tempPath)
			failures = append(failures, encoder+" 失败：编码器没有生成有效的输出文件")
			continue
		}
		// 10) 二次探测产物时长：与“写入帧数/帧率”比对，容差 1.5% + 0.5 秒。
		produced := xuProbeMedia(tempPath)
		want := float64(frames) / float64(fps)
		tol := math.Max(0.5, want*0.015)
		if produced.Duration > 0 && math.Abs(produced.Duration-want) > tol {
			xuRemoveFiles(tempPath)
			return xuExportResult{Frames: frames}, fmt.Errorf("导出结果时长异常：%.2fs，应为 %.2fs（文件不完整）", produced.Duration, want)
		}
		// 11) 原子改名；目标同名自动加序号，绝不覆盖旧文件。
		target := xuUniquePath(outAbs)
		if err := os.Rename(tempPath, target); err != nil {
			xuRemoveFiles(tempPath)
			return xuExportResult{Frames: frames}, fmt.Errorf("重命名输出文件失败：%v", err)
		}
		if onProgress != nil {
			onProgress(frames, max64(frames, 1), fmt.Sprintf("导出完成，共 %d 帧 → %s", frames, filepath.Base(target)))
		}
		return xuExportResult{Encoder: encoder, Frames: frames, Path: target}, nil
	}
	// 所有编码器都失败。
	return xuExportResult{}, errors.New("所有编码器均失败：\n" + strings.Join(failures, "\n"))
}

// max64 返回两个 int64 的较大值（Go 1.21 起有内置 max，这里显式写一个方便阅读）。
func max64(a, b int64) int64 {
	if a > b {
		return a
	}
	return b
}

// xuFfmpegExtractFrame 用 ffmpeg 解出图片的第一帧（给 webp/tiff 等标准库不支持的格式兜底）。
func xuFfmpegExtractFrame(path string) ([]byte, int, int, error) {
	ffmpeg := xuFindFfmpeg()
	if ffmpeg == "" {
		return nil, 0, 0, errors.New("未找到 ffmpeg")
	}
	info := xuProbeMedia(path)
	if info.Width <= 0 || info.Height <= 0 {
		return nil, 0, 0, errors.New("无法获取图片尺寸")
	}
	code, out, errb := xuRunCapture(30*time.Second, ffmpeg,
		"-hide_banner", "-nostdin", "-v", "error",
		"-i", path, "-frames:v", "1",
		"-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")
	if code != 0 {
		return nil, 0, 0, fmt.Errorf("ffmpeg 解码图片失败：%s", strings.TrimSpace(string(errb)))
	}
	need := info.Width * info.Height * 3
	if len(out) < need {
		return nil, 0, 0, errors.New("ffmpeg 返回的图片数据不完整")
	}
	pix := make([]byte, need)
	copy(pix, out[:need])
	return pix, info.Width, info.Height, nil
}

// ---------------------------------------------------------------------------
// 播放引擎：ffmpeg 解码视频帧 + ffplay 播放原声。
//
// 为什么不用系统播放器：跨格式支持全靠 ffmpeg，且天然复用随包分发的三个 exe，
// 行为与导出链路完全一致（同一套 scale/fps 参数），预览与成片不会有差异。
// ---------------------------------------------------------------------------
type xuPlayer struct {
	mu          sync.Mutex                        // 保护下面所有状态（GUI 线程与读帧线程都会访问）
	path        string                            // 当前视频路径
	info        xuMediaInfo                       // 媒体信息
	columns     int                               // 当前列数（改变需要重启解码）
	fps         int                               // 播放帧率
	volume      int                               // 音量 0~100
	dec         *exec.Cmd                         // 解码进程
	aud         *exec.Cmd                         // 音频进程（ffplay）
	gen         int                               // 代次：每次 start/stop 自增，用于让旧读帧协程失效
	frames      int64                             // 本轮已解码帧数（用于暂停后续播定位）
	startOffset float64                           // 本轮起始秒数
	playing     bool                              // 是否正在播放
	stopCh      chan struct{}                     // 停止信号
	onFrame     func(grid []byte, cols, rows int) // 新帧回调（在工作线程调用）
	onEnd       func()                            // 自然播放结束回调（用于循环播放）
}

// xuNewPlayer 创建一个播放器，并绑定回调。
func xuNewPlayer(onFrame func(grid []byte, cols, rows int), onEnd func()) *xuPlayer {
	return &xuPlayer{columns: 300, fps: 24, volume: 50, onFrame: onFrame, onEnd: onEnd}
}

// xuOpen 打开视频并读取信息；不自动播放。
func (p *xuPlayer) xuOpen(path string, columns, fps, volume int) xuMediaInfo {
	p.xuStop()
	p.mu.Lock()
	p.path = path
	p.columns = xuClampStdColumns(columns)
	p.fps = fps
	if p.fps < 1 {
		p.fps = 1
	}
	if p.fps > 60 {
		p.fps = 60
	}
	p.volume = volume
	p.frames = 0
	p.startOffset = 0
	p.mu.Unlock()
	info := xuProbeMedia(path)
	p.mu.Lock()
	p.info = info
	p.mu.Unlock()
	return info
}

// xuRows 按当前列数和源分辨率计算字符行数。
func (p *xuPlayer) xuRows() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return xuRowCount(p.info.Width, p.info.Height, p.columns, xuCellW, xuCellH)
}

// xuInfoCopy 取一份媒体信息副本（避免外部直接改内部状态）。
func (p *xuPlayer) xuInfoCopy() xuMediaInfo {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.info
}

// xuIsPlaying 返回当前是否在播放。
func (p *xuPlayer) xuIsPlaying() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.playing
}

// xuStart 从 offset 秒开始播放（暂停后恢复也走这里）。
func (p *xuPlayer) xuStart(offset float64) bool {
	// 先停掉上一轮（可能还在跑）。
	p.xuStop()
	p.mu.Lock()
	if p.path == "" || p.info.Width <= 0 {
		p.mu.Unlock()
		return false
	}
	columns, fps, volume := p.columns, p.fps, p.volume
	rows := xuRowCount(p.info.Width, p.info.Height, columns, xuCellW, xuCellH)
	if rows <= 0 {
		p.mu.Unlock()
		return false
	}
	ffmpeg := xuFindFfmpeg()
	if ffmpeg == "" {
		p.mu.Unlock()
		return false
	}
	// 代次加一，旧协程读到不同代次会自己退出。
	p.gen++
	gen := p.gen
	stopCh := make(chan struct{})
	p.stopCh = stopCh
	p.frames = 0
	p.startOffset = offset
	p.playing = true
	path := p.path
	hasAudio := p.info.HasAudio
	p.mu.Unlock()

	// 解码参数与导出完全一致（scale + fps），只是把 -re 加上按实时速度读。
	args := append(xuBaseFlags,
		"-v", "error",
		"-ss", fmt.Sprintf("%.3f", offset), // -ss 放在 -i 前是快速定位（关键帧级，足够续播用）
		"-re", // 按原始速度读，避免瞬间读完几十 GB 视频
		"-i", path,
		"-map", "0:v:0", "-an",
		"-vf", fmt.Sprintf("scale=%d:%d:flags=bilinear,fps=%d", columns, rows, fps),
		"-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1")
	dec := exec.Command(ffmpeg, args...)
	dec.SysProcAttr = xuHiddenProcAttr()
	stdout, err := dec.StdoutPipe()
	if err != nil {
		return false
	}
	if err := dec.Start(); err != nil {
		return false
	}
	p.mu.Lock()
	p.dec = dec
	p.mu.Unlock()
	// 原声：ffplay 只播声音，-volume 0~100（命令行音量无法热改，改音量后需重新开始）。
	if hasAudio {
		if ffplay := xuFindFfplay(ffmpeg); ffplay != "" {
			aud := exec.Command(ffplay, "-nodisp", "-autoexit", "-loglevel", "error",
				"-ss", fmt.Sprintf("%.3f", offset), "-volume", strconv.Itoa(volume), path)
			aud.SysProcAttr = xuHiddenProcAttr()
			if err := aud.Start(); err == nil {
				p.mu.Lock()
				p.aud = aud
				p.mu.Unlock()
			}
		}
	}
	// 读帧协程：GUI 线程只负责画，解码/渲染都在这里做，界面不会被卡住。
	go p.xuReader(gen, dec, stdout, columns, rows, stopCh)
	return true
}

// xuReader 读帧协程：读满一帧 → 计数 → 交给回调渲染，直到 EOF / 停止 / 代次失效。
func (p *xuPlayer) xuReader(gen int, dec *exec.Cmd, stdout io.ReadCloser, columns, rows int, stopCh chan struct{}) {
	frameBytes := columns * rows * 3
	buf := make([]byte, frameBytes)
	for {
		// 每帧检查一次停止信号：一帧的等待时间就是响应延迟，通常只有几十毫秒。
		select {
		case <-stopCh:
			return
		default:
		}
		if _, err := io.ReadFull(stdout, buf); err != nil {
			break // EOF 或管道被关闭
		}
		// 复制一份交出去：buf 下一轮会被覆盖。
		grid := make([]byte, frameBytes)
		copy(grid, buf)
		// 代次校验：停止/重开后旧协程读到不同代次，立刻丢弃这一帧。
		p.mu.Lock()
		if p.gen != gen {
			p.mu.Unlock()
			return
		}
		p.frames++
		playing := p.playing
		p.mu.Unlock()
		if !playing {
			return
		}
		if p.onFrame != nil {
			p.onFrame(grid, columns, rows)
		}
	}
	// 自然结束（不是被停止）：通知界面决定是否循环播放。
	p.mu.Lock()
	ended := p.gen == gen && p.playing
	if ended {
		p.playing = false
	}
	p.mu.Unlock()
	if ended && p.onEnd != nil {
		p.onEnd()
	}
	// 回收进程句柄（被 stop 抢先回收时会返回错误，忽略即可）。
	_ = dec.Wait()
}

// xuStop 停止播放并回收所有子进程。
func (p *xuPlayer) xuStop() {
	p.mu.Lock()
	p.playing = false
	// 代次自增让读帧协程立即失效。
	p.gen++
	if p.stopCh != nil {
		close(p.stopCh)
		p.stopCh = nil
	}
	dec, aud := p.dec, p.aud
	p.dec, p.aud = nil, nil
	p.mu.Unlock()
	// 进程回收放在锁外：Wait 可能耗时，不能阻塞其它线程。
	xuKillCmd(dec)
	xuKillCmd(aud)
}

// xuPosition 当前播放位置（秒），用于暂停后继续。
func (p *xuPlayer) xuPosition() float64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.startOffset + float64(p.frames)/float64(maxInt(p.fps, 1))
}

// xuPause 暂停并返回当前位置。
func (p *xuPlayer) xuPause() float64 {
	pos := p.xuPosition()
	p.xuStop()
	return pos
}

// xuSetVolume 调整音量；下次 start 生效（ffplay 命令行音量不能热改）。
func (p *xuPlayer) xuSetVolume(v int) {
	if v < 0 {
		v = 0
	}
	if v > 100 {
		v = 100
	}
	p.mu.Lock()
	p.volume = v
	p.mu.Unlock()
}

// xuClose 关闭当前视频（等同 stop + 清空状态）。
func (p *xuPlayer) xuClose() {
	p.xuStop()
	p.mu.Lock()
	p.path = ""
	p.info = xuMediaInfo{}
	p.frames = 0
	p.startOffset = 0
	p.mu.Unlock()
}

// xuCurrentPath 返回当前视频路径（空串表示没打开）。
func (p *xuPlayer) xuCurrentPath() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.path
}

// maxInt 返回两个 int 的较大值。
func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
