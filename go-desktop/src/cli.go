//go:build windows

// 徐某 ASCII 视频渲染器 —— 命令行入口（无界面自检与批量处理）。
//
// 与 SPEC 第 7 节一致：
//
//	程序 --selftest
//	程序 --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
//	程序 --export-text <图片> <输出txt> [列数]
//	程序 --probe <视频>
//	程序 --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
//	程序 --ui-snapshot <图片> <输出png> [列数]
//
// 这些命令既方便自动化验证，也方便和其它 22 个平台版本做逐像素对比。
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// xuPrintErr 把错误写到 stderr，便于脚本捕获。
func xuPrintErr(format string, a ...interface{}) {
	fmt.Fprintf(os.Stderr, format+"\n", a...)
}

// xuCmdRender 实现 --render：把一张图片渲染成字符画 PNG。
func xuCmdRender(args []string) int {
	if len(args) < 2 {
		xuPrintErr("用法：--render 输入图片 输出图片 [列数] [格宽] [格高] [填充0/1]")
		return 2
	}
	src, dst := args[0], args[1]
	columns := 300
	cw, ch := xuCellW, xuCellH
	fill := true
	// 可选参数逐个解析，非法数字直接用默认值（命令行场景不必太严格）。
	if len(args) > 2 {
		if v, err := strconv.Atoi(args[2]); err == nil {
			columns = v
		}
	}
	if len(args) > 3 {
		if v, err := strconv.Atoi(args[3]); err == nil {
			cw = v
		}
	}
	if len(args) > 4 {
		if v, err := strconv.Atoi(args[4]); err == nil {
			ch = v
		}
	}
	if len(args) > 5 {
		fill = args[5] != "0"
	}
	// 读图。
	pix, w, h, err := xuLoadImageRGB(src)
	if err != nil {
		xuPrintErr("无法读取图片：%s（%v）", src, err)
		return 2
	}
	// 渲染。
	out, ow, oh := xuRender(pix, w, h, columns, cw, ch, fill)
	if out == nil {
		xuPrintErr("渲染失败：%s", dst)
		return 3
	}
	// 保存 PNG。
	if err := xuSavePNG(out, ow, oh, dst); err != nil {
		xuPrintErr("保存失败：%v", err)
		return 3
	}
	fmt.Printf("rendered %s %dx%d\n", dst, ow, oh)
	return 0
}

// xuCmdExportText 实现 --export-text：把图片转成 TXT 字符画。
func xuCmdExportText(args []string) int {
	if len(args) < 2 {
		xuPrintErr("用法：--export-text 输入图片 输出txt [列数]")
		return 2
	}
	src, dst := args[0], args[1]
	columns := 300
	if len(args) > 2 {
		if v, err := strconv.Atoi(args[2]); err == nil {
			columns = v
		}
	}
	pix, w, h, err := xuLoadImageRGB(src)
	if err != nil {
		xuPrintErr("无法读取图片：%s（%v）", src, err)
		return 2
	}
	text := xuTextArt(pix, w, h, columns)
	if text == "" {
		xuPrintErr("生成字符文本失败")
		return 3
	}
	if err := writeAllBytes(dst, []byte(text)); err != nil {
		xuPrintErr("导出 TXT 失败：%v", err)
		return 3
	}
	fmt.Printf("exported %s (%d chars)\n", dst, len(text))
	return 0
}

// xuCmdProbe 实现 --probe：打印分辨率、时长、是否有音频。
func xuCmdProbe(args []string) int {
	if len(args) < 1 {
		xuPrintErr("用法：--probe 输入视频")
		return 2
	}
	info := xuProbeMedia(args[0])
	if info.Width <= 0 {
		xuPrintErr("读取视频信息失败：%s", info.Err)
		return 5
	}
	audio := 0
	if info.HasAudio {
		audio = 1
	}
	fmt.Printf("video %dx%d duration=%.3f audio=%d\n", info.Width, info.Height, info.Duration, audio)
	return 0
}

// xuCmdExportVideo 实现 --export-video：整段导出字符视频。
func xuCmdExportVideo(args []string) int {
	if len(args) < 2 {
		xuPrintErr("用法：--export-video 输入 输出 [列数] [帧率] [auto|cpu|nvenc|qsv|amf] " +
			"[h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]")
		return 2
	}
	cfg := xuExportConfig{InputPath: args[0], OutputPath: args[1], Columns: 300, FPS: 24,
		EncoderPref: "auto", Quality: 1, FillBackground: true, IncludeAudio: true}
	if len(args) > 2 {
		if v, err := strconv.Atoi(args[2]); err == nil {
			cfg.Columns = v
		}
	}
	if len(args) > 3 {
		if v, err := strconv.Atoi(args[3]); err == nil {
			cfg.FPS = v
		}
	}
	if len(args) > 4 {
		cfg.EncoderPref = strings.ToLower(args[4])
	}
	if len(args) > 5 {
		cfg.HEVC = strings.EqualFold(args[5], "hevc")
	}
	if len(args) > 6 {
		if v, err := strconv.Atoi(args[6]); err == nil {
			cfg.Quality = v
		}
	}
	if len(args) > 7 {
		cfg.FillBackground = args[7] != "0"
	}
	if len(args) > 8 {
		cfg.Matroska = strings.EqualFold(args[8], "mkv")
	}
	if xuFindFfmpeg() == "" {
		xuPrintErr("未找到 ffmpeg")
		return 4
	}
	// 命令行模式下不响应 Ctrl+C 的优雅取消，但取消标志仍传进去以便扩展。
	var cancel atomic.Bool
	last := time.Now()
	res, err := xuExportVideo(cfg, func(cur, total int64, msg string) {
		// 进度节流：命令行每 2 秒打一行，避免刷屏。
		if time.Since(last) > 2*time.Second {
			last = time.Now()
			fmt.Println(msg)
		}
	}, &cancel)
	if err != nil {
		xuPrintErr("导出失败：%v", err)
		return 4
	}
	fmt.Printf("exported %s encoder=%s frames=%d\n", res.Path, res.Encoder, res.Frames)
	return 0
}

// xuCmdSelftest 实现 --selftest：渲染、TXT、长视频修复、防覆盖全链路自检。
// 返回值：0 全部通过；非 0 表示失败（便于 CI/批处理判断）。
func xuCmdSelftest() int {
	fmt.Println("== 徐某 ASCII 自检开始（Go 桌面版）==")
	// 0) 图集必须能正常解码。
	xuInitAtlas()
	if xuAtlasErr != nil {
		xuPrintErr("[fail] 图集加载失败：%v", xuAtlasErr)
		return 1
	}
	fmt.Printf("[ok] 图集加载 %d 字节，95 个字符，字符格 %dx%d\n", xuAtlasBlobSize, xuCellW, xuCellH)
	// 1) 合成一张 640x360 渐变测试图（不依赖任何外部素材）。
	const tw, th = 640, 360
	frame := make([]byte, tw*th*3)
	for y := 0; y < th; y++ {
		for x := 0; x < tw; x++ {
			i := (y*tw + x) * 3
			// R 横向渐变、G 纵向渐变、B 取两者平均，和 Python 版自检图完全一样。
			frame[i] = byte(x * 255 / (tw - 1))
			frame[i+1] = byte(y * 255 / (th - 1))
			frame[i+2] = byte((x*255/(tw-1) + y*255/(th-1)) / 2)
		}
	}
	// 2) 渲染 120 列，校验尺寸符合 rows = round(cols*srcH*4/(srcW*8))。
	art, aw, ah := xuRender(frame, tw, th, 120, xuCellW, xuCellH, true)
	rows := xuRowCount(tw, th, 120, xuCellW, xuCellH)
	if art == nil || aw != 120*xuCellW || ah != rows*xuCellH {
		xuPrintErr("[fail] 渲染尺寸异常：%dx%d（期望 %dx%d）", aw, ah, 120*xuCellW, rows*xuCellH)
		return 1
	}
	// 输出必须非空（全黑也算失败：说明图集查表没生效）。
	nonZero := 0
	for _, v := range art {
		if v != 0 {
			nonZero++
			break
		}
	}
	if nonZero == 0 {
		xuPrintErr("[fail] 渲染结果全黑")
		return 1
	}
	fmt.Printf("[ok] 渲染尺寸 %dx%d（120 列 × %d 行）\n", aw, ah, rows)
	// 3) TXT 字符画：行数必须等于字符行数，且内容非空。
	text := xuTextArt(frame, tw, th, 80)
	wantLines := xuRowCount(tw, th, 80, xuCellW, xuCellH)
	if text == "" || strings.Count(text, "\n") != wantLines {
		xuPrintErr("[fail] TXT 行数异常：%d（期望 %d）", strings.Count(text, "\n"), wantLines)
		return 1
	}
	fmt.Printf("[ok] TXT 字符画 %d 字符，%d 行\n", len(text), wantLines)
	// 4) 错误路径：不存在的文件必须报错而不是崩溃。
	if _, _, _, err := xuLoadImageRGB(filepath.Join(os.TempDir(), "xu-not-exist-xyz.png")); err == nil {
		xuPrintErr("[fail] 读取不存在的文件居然成功了")
		return 1
	}
	fmt.Println("[ok] 错误路径（不存在的图片）已正确报错")
	// 5) 长视频修复验证：造 4 秒视频 + 1 秒音频，导出后必须约 4 秒。
	ffmpeg := xuFindFfmpeg()
	if ffmpeg == "" {
		fmt.Println("[warn] 未找到 ffmpeg，跳过导出与长视频自检")
		fmt.Println("== 自检结束（部分跳过）==")
		return 0
	}
	tmp, err := os.MkdirTemp("", "xu-selftest-")
	if err != nil {
		xuPrintErr("[fail] 创建临时目录失败：%v", err)
		return 1
	}
	defer os.RemoveAll(tmp)
	src := filepath.Join(tmp, "long.mp4")
	// testsrc2 出画面、sine 出 440Hz 音，音轨故意只有 1 秒（正是原版 bug 的触发条件）。
	code, out, errb := xuRunCapture(120*time.Second, ffmpeg, "-hide_banner", "-v", "error", "-y",
		"-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=4",
		"-f", "lavfi", "-i", "sine=frequency=440:duration=1",
		"-map", "0:v:0", "-map", "1:a:0", "-c:v", "libx264", "-pix_fmt", "yuv420p",
		"-c:a", "aac", src)
	if code != 0 {
		xuPrintErr("[fail] 生成测试视频失败：%s%s", out, errb)
		return 1
	}
	info := xuProbeMedia(src)
	if info.Width != 320 || !info.HasAudio || info.Duration < 3.5 {
		xuPrintErr("[fail] 测试视频信息异常：%dx%d audio=%v duration=%.2f",
			info.Width, info.Height, info.HasAudio, info.Duration)
		return 1
	}
	fmt.Printf("[ok] 测试视频 %dx%d %.2fs 含音频（音频仅 1 秒）\n", info.Width, info.Height, info.Duration)
	// 导出：CPU 编码，保证自检在任何机器上都能跑通。
	outPath := filepath.Join(tmp, "out.mp4")
	cfg := xuExportConfig{InputPath: src, OutputPath: outPath, Columns: 80, FPS: 10,
		EncoderPref: "cpu", Quality: 2, FillBackground: true, IncludeAudio: true}
	var cancel atomic.Bool
	res, err := xuExportVideo(cfg, func(cur, total int64, msg string) {}, &cancel)
	if err != nil {
		xuPrintErr("[fail] 导出失败：%v", err)
		return 1
	}
	produced := xuProbeMedia(res.Path)
	// 关键断言：产物时长接近视频 4 秒，而不是音频 1 秒。
	if produced.Duration < 3.5 || produced.Duration > 4.5 {
		xuPrintErr("[fail] 长视频/短音频导出时长 %.2fs（期望约 4s）", produced.Duration)
		return 1
	}
	fmt.Printf("[ok] 长视频/短音频导出 %.2fs，%d 帧，编码器 %s\n", produced.Duration, res.Frames, res.Encoder)
	// 6) 防覆盖：再导出到同一个目标路径，必须生成 _1 且原文件不被改动。
	res2, err := xuExportVideo(cfg, func(cur, total int64, msg string) {}, &cancel)
	if err != nil {
		xuPrintErr("[fail] 第二次导出失败：%v", err)
		return 1
	}
	if res2.Path == res.Path {
		xuPrintErr("[fail] 第二次导出覆盖了原文件（路径相同：%s）", res2.Path)
		return 1
	}
	base := strings.TrimSuffix(outPath, filepath.Ext(outPath))
	want1 := base + "_1" + filepath.Ext(outPath)
	if _, err := os.Stat(res.Path); err != nil {
		xuPrintErr("[fail] 第一次导出的文件不见了：%v", err)
		return 1
	}
	if _, err := os.Stat(want1); err != nil {
		xuPrintErr("[fail] 没有生成防覆盖的 _1 文件：%v", err)
		return 1
	}
	fmt.Printf("[ok] 同名导出自动改名为 %s，未覆盖旧文件\n", filepath.Base(res2.Path))
	fmt.Println("== 自检全部通过 ==")
	return 0
}

// xuCmdUiSnapshot 实现 --ui-snapshot：打开真实窗口、载入图片、定时截图后退出。
func xuCmdUiSnapshot(args []string) int {
	if len(args) < 2 {
		xuPrintErr("用法：--ui-snapshot 输入图片 输出png [列数]")
		return 2
	}
	cols := 300
	if len(args) > 2 {
		if v, err := strconv.Atoi(args[2]); err == nil {
			cols = v
		}
	}
	// 把截图请求挂到全局，xuRunGui 建好窗口后会启动定时器。
	xuSnapPending = &xuSnapRequest{outPath: args[1], columns: cols}
	return xuRunGui(args[0])
}
