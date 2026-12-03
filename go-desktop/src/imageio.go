//go:build windows

// 徐某 ASCII 视频渲染器 —— 图片读写层。
//
// 纯 Go 标准库实现：PNG/JPEG/GIF 交给 image 包（内置解码器），BMP 自己解析
// （标准库没有 BMP），其它格式（webp/tiff…）兜底调用随包的 ffmpeg 转一帧。
// 这样既不多引第三方依赖，又能覆盖原版支持的全部图片格式。
package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"strings"

	// 下面几个空导入是“注册解码器”：image.Decode 靠 init 里注册的表识别格式，
	// 不写这几行，程序编译得过但运行时读不了 jpeg/gif（新手最容易踩的坑）。
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
)

// xuImageExts 是“按图片处理”的扩展名集合；用于判断拖入的文件走图片还是视频路径。
var xuImageExts = map[string]bool{
	".png": true, ".jpg": true, ".jpeg": true, ".bmp": true,
	".gif": true, ".webp": true, ".tif": true, ".tiff": true,
}

// xuIsImagePath 根据扩展名判断是否按图片打开（不看内容，速度快，够用）。
func xuIsImagePath(path string) bool {
	return xuImageExts[strings.ToLower(filepath.Ext(path))]
}

// xuLoadImageRGB 读取图片为 RGB 字节流（长度 w*h*3）。
// 顺序：先试标准库解码，再试自制 BMP 解码，最后用 ffmpeg 兜底。
func xuLoadImageRGB(path string) ([]byte, int, int, error) {
	// 文件必须存在，提前给出中文错误比让解码器报底层错误友好。
	if st, err := os.Stat(path); err != nil || st.IsDir() {
		return nil, 0, 0, errors.New("文件不存在或不是文件：" + path)
	}
	// 一次性读进内存：图片通常几 MB，比逐块读简单且不会被别的程序改坏。
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, 0, 0, err
	}
	// 1) 标准库：PNG/JPEG/GIF 都能直接识别（GIF 取第一帧）。
	if img, _, derr := image.Decode(bytes.NewReader(data)); derr == nil {
		return xuImageToRGB(img)
	}
	// 2) BMP：标准库不支持，用本文件的解析器。
	if len(data) > 2 && data[0] == 'B' && data[1] == 'M' {
		if pix, w, h, berr := xuDecodeBMP(data); berr == nil {
			return pix, w, h, nil
		}
	}
	// 3) 兜底：让 ffmpeg 解一帧（webp/tiff 等），失败才算真的读不了。
	if pix, w, h, ferr := xuFfmpegExtractFrame(path); ferr == nil {
		return pix, w, h, nil
	}
	return nil, 0, 0, errors.New("无法读取图片（格式不支持或文件损坏）：" + filepath.Base(path))
}

// xuImageToRGB 把 image.Image 转成 RGB 字节流。
//
// 关键细节：Go 的 image.Image.At().RGBA() 返回的是“预乘 alpha”的 16 位值，
// 对带透明通道的 PNG 会直接把颜色压暗（透明处变黑），而原版（PIL convert("RGB") /
// Qt convertToFormat）是“直接丢掉 alpha、保留原色”。所以这里对常见类型做非预乘转换。
func xuImageToRGB(img image.Image) ([]byte, int, int, error) {
	b := img.Bounds()
	w, h := b.Dx(), b.Dy()
	if w <= 0 || h <= 0 {
		return nil, 0, 0, errors.New("图片尺寸为 0")
	}
	pix := make([]byte, w*h*3)
	switch im := img.(type) {
	case *image.NRGBA:
		// 非预乘 RGBA（PNG 带 alpha 时最常见）：直接取 RGB，忽略 alpha。
		for y := 0; y < h; y++ {
			row := (y+b.Min.Y-im.Rect.Min.Y)*im.Stride + (b.Min.X-im.Rect.Min.X)*4
			for x := 0; x < w; x++ {
				d := (y*w + x) * 3
				pix[d] = im.Pix[row]
				pix[d+1] = im.Pix[row+1]
				pix[d+2] = im.Pix[row+2]
				row += 4
			}
		}
	case *image.RGBA:
		// 预乘 RGBA：按 alpha 反除，恢复原色；全透明像素直接算黑（与原版一致）。
		for y := 0; y < h; y++ {
			row := (y+b.Min.Y-im.Rect.Min.Y)*im.Stride + (b.Min.X-im.Rect.Min.X)*4
			for x := 0; x < w; x++ {
				d := (y*w + x) * 3
				a := int(im.Pix[row+3])
				if a == 0 {
					pix[d], pix[d+1], pix[d+2] = 0, 0, 0
				} else if a == 255 {
					pix[d], pix[d+1], pix[d+2] = im.Pix[row], im.Pix[row+1], im.Pix[row+2]
				} else {
					pix[d] = byte(int(im.Pix[row]) * 255 / a)
					pix[d+1] = byte(int(im.Pix[row+1]) * 255 / a)
					pix[d+2] = byte(int(im.Pix[row+2]) * 255 / a)
				}
				row += 4
			}
		}
	case *image.YCbCr:
		// JPEG 走这条：YUV 转 RGB。
		for y := 0; y < h; y++ {
			for x := 0; x < w; x++ {
				d := (y*w + x) * 3
				r, g, bb := color.YCbCrToRGB(im.YCbCrAt(x+b.Min.X, y+b.Min.Y).Y,
					im.YCbCrAt(x+b.Min.X, y+b.Min.Y).Cb, im.YCbCrAt(x+b.Min.X, y+b.Min.Y).Cr)
				pix[d], pix[d+1], pix[d+2] = r, g, bb
			}
		}
	case *image.Gray:
		// 灰度图：三个通道同值。
		for y := 0; y < h; y++ {
			row := (y+b.Min.Y-im.Rect.Min.Y)*im.Stride + (b.Min.X - im.Rect.Min.X)
			for x := 0; x < w; x++ {
				d := (y*w + x) * 3
				v := im.Pix[row]
				pix[d], pix[d+1], pix[d+2] = v, v, v
				row++
			}
		}
	default:
		// 其它类型（调色板、16 位等）：统一走 color.NRGBAModel，得到非预乘 8 位值。
		for y := 0; y < h; y++ {
			for x := 0; x < w; x++ {
				c := color.NRGBAModel.Convert(img.At(x+b.Min.X, y+b.Min.Y)).(color.NRGBA)
				d := (y*w + x) * 3
				pix[d], pix[d+1], pix[d+2] = c.R, c.G, c.B
			}
		}
	}
	return pix, w, h, nil
}

// xuDecodeBMP 解析常见 BMP：24/32 位真彩色、8 位调色板，未压缩（BI_RGB）。
// 知识点：BMP 的行长度按 4 字节对齐（stride = ((w*bpp+31)/32)*4），
// 且默认是“自下而上”存储，高度为负时才是自上而下；这两点写错就会得到倒置/斜纹图。
func xuDecodeBMP(data []byte) ([]byte, int, int, error) {
	// 最小长度：14 字节文件头 + 40 字节信息头。
	if len(data) < 54 {
		return nil, 0, 0, errors.New("BMP 长度不足")
	}
	// 像素数据偏移（文件头第 10 字节起 4 字节）。
	off := int(binary.LittleEndian.Uint32(data[10:14]))
	// 信息头长度，必须 >= 40 才是我们支持的 BITMAPINFOHEADER。
	hdr := int(binary.LittleEndian.Uint32(data[14:18]))
	if hdr < 40 {
		return nil, 0, 0, errors.New("BMP 信息头版本过低")
	}
	// 宽高、位深、压缩方式。
	w := int(int32(binary.LittleEndian.Uint32(data[18:22])))
	hh := int(int32(binary.LittleEndian.Uint32(data[22:26])))
	bpp := int(binary.LittleEndian.Uint16(data[28:30]))
	comp := binary.LittleEndian.Uint32(data[30:34])
	if w <= 0 || hh == 0 || comp != 0 {
		return nil, 0, 0, errors.New("BMP 尺寸非法或使用了压缩")
	}
	// 只支持 8/24/32 位；其它位深（1/4/16）很少见，直接退回 ffmpeg 路径。
	if bpp != 8 && bpp != 24 && bpp != 32 {
		return nil, 0, 0, errors.New("BMP 位深不支持")
	}
	// 负高度表示自上而下。
	topDown := hh < 0
	h := hh
	if topDown {
		h = -hh
	}
	// 行对齐后的字节数。
	stride := ((w*bpp + 31) / 32) * 4
	// 数据区必须完整，否则说明文件被截断。
	if off+stride*h > len(data) {
		return nil, 0, 0, errors.New("BMP 像素数据不完整")
	}
	// 8 位图需要调色板（位置在 14+hdr，每项 4 字节 BGRx）。
	var palette []byte
	if bpp == 8 {
		palOff := 14 + hdr
		if palOff+256*4 > len(data) {
			return nil, 0, 0, errors.New("BMP 调色板不完整")
		}
		palette = data[palOff : palOff+256*4]
	}
	pix := make([]byte, w*h*3)
	for y := 0; y < h; y++ {
		// 源行：自上而下直接用 y，自下而上要翻转。
		srcRow := y
		if !topDown {
			srcRow = h - 1 - y
		}
		base := off + srcRow*stride
		for x := 0; x < w; x++ {
			d := (y*w + x) * 3
			switch bpp {
			case 24:
				pix[d] = data[base+x*3+2]   // BMP 存的是 BGR
				pix[d+1] = data[base+x*3+1] // G
				pix[d+2] = data[base+x*3]   // R
			case 32:
				pix[d] = data[base+x*4+2] // BGRA → 丢 alpha
				pix[d+1] = data[base+x*4+1]
				pix[d+2] = data[base+x*4]
			case 8:
				p := int(data[base+x]) * 4
				pix[d] = palette[p+2]
				pix[d+1] = palette[p+1]
				pix[d+2] = palette[p]
			}
		}
	}
	return pix, w, h, nil
}

// xuSavePNG 把 RGB 字节流写成 PNG（用标准库 image/png，无损）。
func xuSavePNG(pix []byte, w, h int, path string) error {
	// 尺寸/长度校验：不合法就别生成 0 字节文件。
	if w <= 0 || h <= 0 || len(pix) < w*h*3 {
		return errors.New("像素数据为空，无法保存")
	}
	// image.RGBA 是 4 通道；把 RGB 展开并补 alpha=255。
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		src := y * w * 3
		dst := y * img.Stride
		for x := 0; x < w; x++ {
			img.Pix[dst] = pix[src]
			img.Pix[dst+1] = pix[src+1]
			img.Pix[dst+2] = pix[src+2]
			img.Pix[dst+3] = 255 // 不透明
			src += 3
			dst += 4
		}
	}
	// 先写临时文件再改名，避免磁盘满时留下半个 PNG。
	tmp := path + ".part"
	f, err := os.Create(tmp)
	if err != nil {
		return err
	}
	// BestSpeed：字符画是大色块，压缩率高、速度优先，保存时不会卡界面。
	enc := png.Encoder{CompressionLevel: png.BestSpeed}
	if err := enc.Encode(f, img); err != nil {
		f.Close()
		os.Remove(tmp)
		return err
	}
	// 关闭文件句柄后再改名（Windows 上文件被占用时改名会失败）。
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return err
	}
	// 目标已存在时 os.Rename 会覆盖，这是“保存当前字符画”的预期行为（用户主动选的路径）。
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return err
	}
	return nil
}

// xuRGBToBGRA 把 RGB 转成 32 位 BGRA（Win32 StretchDIBits 用的就是这种顺序）。
// alpha 一律填 255；复用 dst 缓冲（长度必须是 w*h*4），减少每帧内存分配。
func xuRGBToBGRA(pix []byte, w, h int, dst []byte) []byte {
	need := w * h * 4
	if len(dst) != need {
		dst = make([]byte, need)
	}
	n := w * h
	for i := 0; i < n; i++ {
		s := i * 3
		d := i * 4
		dst[d] = pix[s+2]   // B
		dst[d+1] = pix[s+1] // G
		dst[d+2] = pix[s]   // R
		dst[d+3] = 255      // A（BI_RGB 32bpp 下系统会忽略，但填满更安全）
	}
	return dst
}
