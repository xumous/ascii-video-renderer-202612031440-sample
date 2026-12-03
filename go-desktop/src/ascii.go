//go:build windows

// 徐某 ASCII 字符画渲染引擎（Go 版，与 Python/Qt 版逐像素一致）。
//
// 为什么单独一个文件：GUI 预览、PNG 保存、TXT 导出、视频导出四条路径都调用这里，
// 保证“预览看到的”和“导出的”完全一样；也方便 --selftest 单独校验。
//
// 用到的知识：
//   - Rec.709 亮度：Y = 0.2126R + 0.7152G + 0.0722B，与原版 QColor::luminance 一致；
//   - 字符墨量(coverage)：4x8 alpha 蒙版的平均不透明度，用来给 95 个字符从“淡”到“浓”排序；
//   - 亮度查表：luma 0~255 直接查 256 字节查找表得到字符序号，避免每帧重复二分；
//   - 并行：300 列 × 169 行一帧要算 5 万多个字符格，按 CPU 核数切行并行，24fps 才跟得上。
package main

import (
	"errors"
	"math"
	"runtime"
	"sync"
)

// 图集固定参数：字符格 4x8 像素，与原版 task6_3 完全一致。
const (
	xuCellW      = 4   // 字符格宽（像素）
	xuCellH      = 8   // 字符格高（像素）
	xuMinColumns = 10  // 列数下限，与界面滑块一致
	xuMaxColumns = 800 // 列数上限，与界面滑块一致
	xuGlyphCount = 95  // 可打印 ASCII 32..126 共 95 个
	// 图集总字节数：95*32 蒙版 + 95 字符顺序 + 256 查找表 = 3391。
	xuAtlasBlobSize = xuGlyphCount*xuCellW*xuCellH + xuGlyphCount + 256
)

// 图集解码后的三张表；程序启动时由 xuInitAtlas 填一次，之后所有渲染只读。
var (
	// xuMask[字符序号][像素下标] 是该字符 4x8 蒙版的 alpha（0~255），按行优先。
	xuMask [xuGlyphCount][xuCellW * xuCellH]byte
	// xuOrder[字符序号] 是排序后该位置的 ASCII 字符，TXT 导出直接用它。
	xuOrder [xuGlyphCount]byte
	// xuLookup[亮度0..255] = 字符序号，渲染时的“亮度→字符”映射。
	xuLookup [256]byte
	// xuCoverage[字符序号] 是蒙版平均不透明度（0~1），背景填充反解要用。
	xuCoverage [xuGlyphCount]float32
	// xuAtlasErr 记录图集加载失败原因；正常为 nil。
	xuAtlasErr error
	// xuAtlasOnce 保证图集只解码一次（即使被并发调用）。
	xuAtlasOnce sync.Once
)

// xuInitAtlas 把 3391 字节 blob 拆成蒙版表、字符顺序表、查找表，并计算每个字符的墨量。
func xuInitAtlas() {
	xuAtlasOnce.Do(func() {
		// 长度校验：长度不对说明数据被截断，宁可报错也不要算出花屏。
		if len(xuAtlasBlob) != xuAtlasBlobSize {
			xuAtlasErr = errors.New("图集数据长度不正确")
			return
		}
		// 1) 前 3040 字节是 95 个字符的 4x8 蒙版，逐个拷贝到二维数组。
		off := 0
		for g := 0; g < xuGlyphCount; g++ {
			for i := 0; i < xuCellW*xuCellH; i++ {
				xuMask[g][i] = xuAtlasBlob[off]
				off++
			}
		}
		// 2) 接下来 95 字节是字符顺序（已按墨量升序）。
		for g := 0; g < xuGlyphCount; g++ {
			xuOrder[g] = xuAtlasBlob[off]
			off++
		}
		// 3) 最后 256 字节是亮度查找表。
		for i := 0; i < 256; i++ {
			xuLookup[i] = xuAtlasBlob[off]
			off++
		}
		// 4) 预计算墨量：蒙版 32 个像素的平均值 / 255。
		for g := 0; g < xuGlyphCount; g++ {
			sum := 0
			for i := 0; i < xuCellW*xuCellH; i++ {
				sum += int(xuMask[g][i])
			}
			xuCoverage[g] = float32(sum) / float32(xuCellW*xuCellH) / 255.0
		}
	})
}

// xuVersionName 版本名，标题栏与“关于”共用，改一处即可全局生效（与 Python 版一致）。
const xuVersionName = "V6 字符视频·跨平台·视频/TXT导出"

// xuAppTitle 程序标题，署名徐某。
const xuAppTitle = "徐某 ASCII 视频渲染器 · Go 桌面版"

// xuVersionDetail 版本说明文字（“关于”对话框与右侧面板提示共用）。
const xuVersionDetail = "播放：内置 ffmpeg 解码，逐帧转换为彩色字符画，原视频声音同步输出。\n" +
	"帧率：字符画刷新帧率默认 24 fps，可调 1~60 fps。\n" +
	"显示：字符图像按原比例最大程度填满窗口；列数用滑块调整（10~800），" +
	"字符格固定 4×8 像素，画面比例不变。\n" +
	"导出视频：ffmpeg 编码，自动尝试 NVENC / QSV / AMF 显卡加速，" +
	"不可用时回退 libx264 / libx265；支持编码格式、封装格式、帧率、列数、质量、音频、背景填充。\n" +
	"导出文本：可把当前画面导出为 TXT 字符画。\n" +
	"长视频修复：音频补静音（apad）后再 -shortest，按视频帧数收尾；" +
	"帧数/时长双重校验，残缺文件绝不会报告“已完成”，也不会覆盖同名文件。"

// xuRowCount 按字符格宽高比换算字符行数，保证输出画面与原视频比例一致。
// 公式：rows = round(columns * srcH * cellW / (srcW * cellH))；
// 例：1920x1080、300 列、4x8 格 → 300*1080*4/(1920*8) ≈ 84 行。
func xuRowCount(srcW, srcH, columns, cw, ch int) int {
	// 参数非法直接返回 0，调用方显示“无图像”，避免除零崩溃。
	if srcW <= 0 || srcH <= 0 || columns <= 0 {
		return 0
	}
	// 字符格至少 1 像素，防止外部传入 0 导致除零。
	if cw < 1 {
		cw = 1
	}
	if ch < 1 {
		ch = 1
	}
	// 用 float64 计算再四舍五入，与原版一致。
	rows := int(math.Round(float64(columns) * float64(srcH) * float64(cw) / (float64(srcW) * float64(ch))))
	// 至少 1 行，否则输出高度为 0。
	if rows < 1 {
		rows = 1
	}
	return rows
}

// xuClampStdColumns 把列数限制在 10~800，任何外部输入都先过这里。
func xuClampStdColumns(columns int) int {
	if columns < xuMinColumns {
		return xuMinColumns
	}
	if columns > xuMaxColumns {
		return xuMaxColumns
	}
	return columns
}

// xuClampFloat 把浮点限制到 [lo, hi]，等价于 numpy.clip。
func xuClampFloat(v, lo, hi float32) float32 {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

// xuToByte 把 0~255 的浮点四舍五入成字节（超出范围先裁剪）。
func xuToByte(v float32) byte {
	if v <= 0 {
		return 0
	}
	if v >= 255 {
		return 255
	}
	return byte(v + 0.5)
}

// xuLuma01 计算 0~1 的 Rec.709 亮度（r/g/b 是 0~255 的浮点）。
func xuLuma01(r, g, b float32) float32 {
	return (0.2126*r + 0.7152*g + 0.0722*b) / 255.0
}

// xuLuma255 计算 0~255 的整数亮度，作为查找表下标。
// 注意用“四舍六入五取偶”（banker's rounding）而不是四舍五入：numpy 的 np.rint 就是这个规则，
// 与 Python 版保持一致后，两者在 0.5 边界上不会差 1 级亮度（否则会出现个别字符不同）。
func xuLuma255(r, g, b float32) int {
	v := 0.2126*r + 0.7152*g + 0.0722*b
	li := int(math.RoundToEven(float64(v)))
	if li < 0 {
		li = 0
	}
	if li > 255 {
		li = 255
	}
	return li
}

// xuScaleColor 保持色相把颜色缩放到指定亮度；峰值超过 255 时等比压回，避免偏色。
// 对应原版 Xyx::scaledColor，是“彩色字符画”颜色正确与否的关键函数。
func xuScaleColor(r, g, b, yTarget float32) (byte, byte, byte) {
	// 当前亮度（0~1）；用 1e-6 阈值避免除零，与原版 if (y < 1e-6) return 黑 一致。
	y := xuLuma01(r, g, b)
	if y < 1e-6 {
		return 0, 0, 0
	}
	// 三个通道同乘缩放系数，色相不变。
	scale := yTarget / y
	rr, gg, bb := r*scale, g*scale, b*scale
	// 找出最大通道，超过 255 就整体压回，避免某个通道先溢出造成偏色。
	peak := rr
	if gg > peak {
		peak = gg
	}
	if bb > peak {
		peak = bb
	}
	if peak > 255.0 {
		k := 255.0 / peak
		rr *= k
		gg *= k
		bb *= k
	}
	return xuToByte(rr), xuToByte(gg), xuToByte(bb)
}

// xuRenderGrid 把“列数×行数”的小网格渲染成 (rows*8) x (columns*4) x 3 的 RGB 字节流。
// grid 长度必须正好是 columns*rows*3（ffmpeg rawvideo 输出的格式）。
// 返回 nil 表示参数非法。
//
// 实现要点：先给每个字符格算出前景色 fg 与背景色 bg（都已是 0~255 的整数），
// 再用 4x8 蒙版在两个颜色之间做整数线性插值：
//
//	out = bg + (fg-bg) * mask/255
//
// 用整数是为了快（Go 的浮点转字节也有开销），精度与原版浮点结果最多差 1 级灰度，
// 且完全不改变色相。
func xuRenderGrid(grid []byte, columns, rows int, fillBackground bool) []byte {
	// 先确保图集已解码（幂等，多协程调用安全）。
	xuInitAtlas()
	// 尺寸校验：网格数据不足说明上游算错，直接返回 nil 由调用方处理。
	if columns <= 0 || rows <= 0 || len(grid) < columns*rows*3 {
		return nil
	}
	// 输出位图尺寸：宽 = 列数*4，高 = 行数*8。
	outW, outH := columns*xuCellW, rows*xuCellH
	// 一次性分配输出缓冲（RGB24，行优先，无行对齐填充）。
	out := make([]byte, outW*outH*3)
	// 按 CPU 核数切分字符行并行渲染；行数少于核数时退化成逐行。
	workers := runtime.NumCPU()
	if workers > rows {
		workers = rows
	}
	if workers < 1 {
		workers = 1
	}
	// chunk 是每个协程负责的行数。
	chunk := (rows + workers - 1) / workers
	var wg sync.WaitGroup
	for start := 0; start < rows; start += chunk {
		end := start + chunk
		if end > rows {
			end = rows
		}
		wg.Add(1)
		// 闭包只读 grid/out，不同协程写不同行区间，没有数据竞争。
		go func(y0, y1 int) {
			defer wg.Done()
			for gy := y0; gy < y1; gy++ {
				for gx := 0; gx < columns; gx++ {
					// 取出该字符格的源颜色（0~255）。
					o := (gy*columns + gx) * 3
					r := float32(grid[o])
					g := float32(grid[o+1])
					b := float32(grid[o+2])
					// 亮度（0~1）与整数亮度（查表用）。
					luma := xuLuma01(r, g, b)
					idx := xuLookup[xuLuma255(r, g, b)]
					// 前景亮度：原版 wantFg = min(1, luma + 0.26)，让笔画比底色亮一点，字符更清楚。
					wantFg := luma + 0.26
					if wantFg > 1 {
						wantFg = 1
					}
					fr, fg2, fb := xuScaleColor(r, g, b, wantFg)
					// 背景默认纯黑；勾选“背景颜色填充”时按覆盖率反推背景亮度。
					br, bg2, bb := byte(0), byte(0), byte(0)
					if fillBackground {
						// cov 是该格字符的墨量；由
						//   平均亮度 = 墨量*前景亮度 + (1-墨量)*背景亮度
						// 反解出背景亮度，再把背景色也缩放到该亮度（保持色相）。
						cov := xuCoverage[idx]
						den := 1.0 - cov
						if den < 1e-6 {
							den = 1e-6
						}
						bgY := xuClampFloat((luma-cov*wantFg)/den, 0, 1)
						br, bg2, bb = xuScaleColor(r, g, b, bgY)
					}
					// 把该字符格的 4x8 像素写进输出：逐像素在 bg→fg 之间插值。
					mask := &xuMask[idx]
					for py := 0; py < xuCellH; py++ {
						// 该字符格在输出图中的行首偏移。
						rowOff := (gy*xuCellH+py)*outW*3 + gx*xuCellW*3
						for px := 0; px < xuCellW; px++ {
							// m 是该像素的蒙版 alpha（0~255），越白表示笔画越实。
							m := int32(mask[py*xuCellW+px])
							// 整数插值：bg*255 + (fg-bg)*m，再四舍五入除 255；
							// 加 127 实现“四舍五入”，结果必然落在 [fg,bg] 内，不用再裁剪。
							o2 := rowOff + px*3
							out[o2] = byte((int32(br)*255 + (int32(fr)-int32(br))*m + 127) / 255)
							out[o2+1] = byte((int32(bg2)*255 + (int32(fg2)-int32(bg2))*m + 127) / 255)
							out[o2+2] = byte((int32(bb)*255 + (int32(fb)-int32(bb))*m + 127) / 255)
						}
					}
				}
			}
		}(start, end)
	}
	// 等所有协程写完再返回，否则调用方可能读到半张图。
	wg.Wait()
	return out
}

// xuTap 是一维重采样中“一个目标像素用到的源像素”描述：起点 + 归一化权重。
type xuTap struct {
	start int       // 源像素起始下标
	w     []float64 // 归一化权重（和恒为 1）
}

// xuTriangle 是三角（双线性）滤波核：|x|<1 时 1-|x|，否则 0。
// 知识点：与 PIL 的 Image.BILINEAR 用的是同一个核，所以本程序缩放结果与 Python 版一致。
func xuTriangle(x float64) float64 {
	if x < 0 {
		x = -x
	}
	if x < 1 {
		return 1 - x
	}
	return 0
}

// xuBuildTaps 预计算一维重采样权重。
//
// 为什么不是“取相邻 2 个像素加权”：缩小 6 倍时相邻 2 像素会丢掉大量细节（锯齿、闪烁），
// 正确做法是把滤波核按缩放比例放大（filterScale），对覆盖到的所有源像素加权平均，
// 这既是 PIL / Qt 平滑缩放的做法，也是字符画不出现摩尔纹的关键。
func xuBuildTaps(inSize, outSize int) []xuTap {
	taps := make([]xuTap, outSize)
	// scale > 1 表示缩小，此时把核支撑域放大到 scale 倍，实现面积平均效果。
	scale := float64(inSize) / float64(outSize)
	filterScale := 1.0
	if scale > 1 {
		filterScale = scale
	}
	support := filterScale // 三角核自身的半径为 1，乘上 filterScale 就是实际半径
	for i := 0; i < outSize; i++ {
		// 目标像素中心映射回源坐标（+0.5 是像素中心对齐的关键）。
		center := (float64(i) + 0.5) * scale
		// 覆盖范围 [lo, hi)，四舍五入后夹到源图边界内。
		lo := int(center - support + 0.5)
		if lo < 0 {
			lo = 0
		}
		hi := int(center + support + 0.5)
		if hi > inSize {
			hi = inSize
		}
		if hi <= lo {
			hi = lo + 1
			if hi > inSize {
				hi = inSize
				lo = hi - 1
			}
			if lo < 0 {
				lo = 0
			}
		}
		w := make([]float64, hi-lo)
		sum := 0.0
		for x := lo; x < hi; x++ {
			wv := xuTriangle((float64(x) - center + 0.5) / filterScale)
			w[x-lo] = wv
			sum += wv
		}
		// 归一化：权重和为 0 的极端情况退化成“取最近一个像素”，避免整段变黑。
		if sum <= 1e-12 {
			near := int(center)
			if near >= inSize {
				near = inSize - 1
			}
			if near < 0 {
				near = 0
			}
			taps[i] = xuTap{start: near, w: []float64{1}}
			continue
		}
		for j := range w {
			w[j] /= sum
		}
		taps[i] = xuTap{start: lo, w: w}
	}
	return taps
}

// xuResizeBilinear 用“分离式三角滤波”把任意尺寸的 RGB 帧缩到“列数×行数”，每像素对应一个字符格。
// 先横向再纵向，两趟一维卷积，复杂度 O(w*h*核宽)，比二维核快一个数量级。
func xuResizeBilinear(src []byte, sw, sh, dw, dh int) []byte {
	// 参数检查：任何一边为 0 都返回 nil。
	if sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 || len(src) < sw*sh*3 {
		return nil
	}
	// 1) 横向：sw → dw，同时保留全部行。
	xtaps := xuBuildTaps(sw, dw)
	tmp := make([]byte, dw*sh*3)
	for y := 0; y < sh; y++ {
		rowIn := y * sw * 3
		rowOut := y * dw * 3
		for x := 0; x < dw; x++ {
			t := xtaps[x]
			var r, g, b float64
			for k := 0; k < len(t.w); k++ {
				o := rowIn + (t.start+k)*3
				w := t.w[k]
				r += float64(src[o]) * w
				g += float64(src[o+1]) * w
				b += float64(src[o+2]) * w
			}
			tmp[rowOut+x*3] = xuToByte(float32(r))
			tmp[rowOut+x*3+1] = xuToByte(float32(g))
			tmp[rowOut+x*3+2] = xuToByte(float32(b))
		}
	}
	// 2) 纵向：sh → dh。
	ytaps := xuBuildTaps(sh, dh)
	dst := make([]byte, dw*dh*3)
	for y := 0; y < dh; y++ {
		t := ytaps[y]
		rowOut := y * dw * 3
		for x := 0; x < dw; x++ {
			var r, g, b float64
			for k := 0; k < len(t.w); k++ {
				o := ((t.start+k)*dw + x) * 3
				w := t.w[k]
				r += float64(tmp[o]) * w
				g += float64(tmp[o+1]) * w
				b += float64(tmp[o+2]) * w
			}
			dst[rowOut+x*3] = xuToByte(float32(r))
			dst[rowOut+x*3+1] = xuToByte(float32(g))
			dst[rowOut+x*3+2] = xuToByte(float32(b))
		}
	}
	return dst
}

// xuRender 把任意尺寸的 RGB 帧渲染成字符画；预览静态图、--render 都走这里。
// 返回 (RGB 像素, 宽, 高)；空帧返回 (nil,0,0)。
func xuRender(frame []byte, srcW, srcH, columns, cw, ch int, fillBackground bool) ([]byte, int, int) {
	xuInitAtlas()
	// 空帧或尺寸非法直接返回，调用方据此保持界面不变。
	if len(frame) < srcW*srcH*3 || srcW <= 0 || srcH <= 0 {
		return nil, 0, 0
	}
	// 列数限制在合法范围，防止外部传 0 或超大值拖垮内存。
	columns = xuClampStdColumns(columns)
	// 计算字符行数；为 0 说明源尺寸非法。
	rows := xuRowCount(srcW, srcH, columns, cw, ch)
	if rows <= 0 {
		return nil, 0, 0
	}
	// 先缩到“一格一像素”的小网格，再复用网格渲染，避免重复实现两套颜色逻辑。
	small := xuResizeBilinear(frame, srcW, srcH, columns, rows)
	if small == nil {
		return nil, 0, 0
	}
	pix := xuRenderGrid(small, columns, rows, fillBackground)
	if pix == nil {
		return nil, 0, 0
	}
	return pix, columns * cw, rows * ch
}

// xuTextArtGrid 把已经是“列×行”的网格直接转成 TXT 字符画（每格一个字符）。
// 播放/导出时用它避免二次缩放导致 TXT 与 PNG 构图不一致。
func xuTextArtGrid(grid []byte, columns, rows int) string {
	xuInitAtlas()
	// 尺寸校验：上游必须给出准确列行数。
	if columns <= 0 || rows <= 0 || len(grid) < columns*rows*3 {
		return ""
	}
	// 预估容量：每行 columns 个字符 + 换行。Go 的 strings.Builder 预分配后写入很快。
	var sb []byte
	sb = make([]byte, 0, (columns+1)*rows)
	for gy := 0; gy < rows; gy++ {
		for gx := 0; gx < columns; gx++ {
			o := (gy*columns + gx) * 3
			idx := xuLookup[xuLuma255(float32(grid[o]), float32(grid[o+1]), float32(grid[o+2]))]
			sb = append(sb, xuOrder[idx])
		}
		// 每行结尾一个换行；最后一行也带换行，与 Python 版一致（便于 diff）。
		sb = append(sb, '\n')
	}
	return string(sb)
}

// xuTextArt 把一帧完整图像转成 TXT 字符画（内部先缩放到网格）。
func xuTextArt(frame []byte, srcW, srcH, columns int) string {
	// 空帧返回空串，导出时提示失败。
	if len(frame) < srcW*srcH*3 || srcW <= 0 || srcH <= 0 {
		return ""
	}
	// 列数限制与渲染一致，保证 TXT 与 PNG 构图一致。
	columns = xuClampStdColumns(columns)
	rows := xuRowCount(srcW, srcH, columns, xuCellW, xuCellH)
	if rows <= 0 {
		return ""
	}
	// 缩到网格尺寸后查表取字符。
	small := xuResizeBilinear(frame, srcW, srcH, columns, rows)
	if small == nil {
		return ""
	}
	return xuTextArtGrid(small, columns, rows)
}
