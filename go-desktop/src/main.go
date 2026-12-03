//go:build windows

// 徐某 ASCII 视频渲染器（Go 桌面版）—— 程序入口。
//
// 两种运行方式：
//  1. 双击 / 无参数：打开图形界面；
//  2. 带命令行参数：无界面渲染、导出、探测、自检，便于自动化验证与批量处理。
//
// 命令行参数与 Qt 原版 / Python 版的 main 保持一致，方便对照测试 23 个版本的行为。
package main

import (
	"fmt"
	"os"
	"strings"
)

// xuUsage 命令行帮助文本。
const xuUsage = `徐某 ASCII 视频渲染器（Go 桌面版）

用法：
  程序                                    打开图形界面
  程序 <视频或图片路径>                    打开图形界面并加载该文件
  程序 --selftest                          自检（渲染 / TXT / 长视频修复 / 防覆盖）
  程序 --render <图片> <输出png> [列数] [格宽] [格高] [填充0/1]
  程序 --export-text <图片> <输出txt> [列数]
  程序 --probe <视频>
  程序 --export-video <输入> <输出> [列数] [fps] [auto|cpu|nvenc|qsv|amf] [h264|hevc] [质量0-2] [填充0/1] [mp4|mkv]
  程序 --ui-snapshot <图片> <输出png> [列数]

说明：导出视频时，程序会逐帧计数并校验帧数与时长，任何不完整的产物都会被判失败；
      目标文件已存在时自动改名成 _1/_2…，绝不覆盖。作者：徐某。
`

// xuIndexOf 返回参数在列表中的位置，找不到返回 -1。
func xuIndexOf(args []string, name string) int {
	for i, a := range args {
		if strings.EqualFold(a, name) {
			return i
		}
	}
	return -1
}

// xuArgsAfter 取某个开关后面的全部参数（例如 --render 之后的输入/输出/列数）。
func xuArgsAfter(args []string, idx int) []string {
	if idx < 0 || idx+1 >= len(args) {
		return nil
	}
	return args[idx+1:]
}

func main() {
	args := os.Args[1:]
	// 1) 没有任何参数：直接进图形界面。
	if len(args) == 0 {
		os.Exit(xuRunGui(""))
	}
	// 2) 帮助。
	if xuIndexOf(args, "--help") >= 0 || xuIndexOf(args, "-h") >= 0 || xuIndexOf(args, "/?") >= 0 {
		fmt.Print(xuUsage)
		os.Exit(0)
	}
	// 3) 自检：优先级最高，便于打包脚本验证发行包是否可用。
	if idx := xuIndexOf(args, "--selftest"); idx >= 0 {
		os.Exit(xuCmdSelftest())
	}
	// 4) 单图渲染成 PNG。
	if idx := xuIndexOf(args, "--render"); idx >= 0 {
		os.Exit(xuCmdRender(xuArgsAfter(args, idx)))
	}
	// 5) 单图导出 TXT。
	if idx := xuIndexOf(args, "--export-text"); idx >= 0 {
		os.Exit(xuCmdExportText(xuArgsAfter(args, idx)))
	}
	// 6) 探测媒体信息。
	if idx := xuIndexOf(args, "--probe"); idx >= 0 {
		os.Exit(xuCmdProbe(xuArgsAfter(args, idx)))
	}
	// 7) 导出整段字符视频。
	if idx := xuIndexOf(args, "--export-video"); idx >= 0 {
		os.Exit(xuCmdExportVideo(xuArgsAfter(args, idx)))
	}
	// 8) 界面截图（自动化核对界面用）。
	if idx := xuIndexOf(args, "--ui-snapshot"); idx >= 0 {
		os.Exit(xuCmdUiSnapshot(xuArgsAfter(args, idx)))
	}
	// 9) 其余情况：把第一个不以 - 开头的参数当文件路径，进界面直接打开。
	path := ""
	for _, a := range args {
		if !strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "/") {
			path = a
			break
		}
	}
	os.Exit(xuRunGui(path))
}
