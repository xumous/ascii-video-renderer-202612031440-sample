//! 图片读取/保存：解码走 GDI+（系统自带，支持 bmp/png/jpg/gif/webp），
//! PNG 编码用手写的 `png` 模块，JPEG 编码用 GDI+ 内置编码器。
//!
//! 为什么解码用 GDI+ 而不是自己写：图片格式太多（jpg 的霍夫曼解码、
//! webp 的 VP8L 等），系统自带的 gdiplus.dll 从 Win7 起就有，零依赖且稳定。
//! PNG 自己写是因为“保存”只需要无损 RGB 一种情况，手写更可控、更可测。
use crate::ffi::*;
use crate::png;

/// 解码后的 RGB24 图像。
pub struct RgbImage {
    pub w: i32,
    pub h: i32,
    pub data: Vec<u8>,
}

/// GDI+ 初始化令牌（0 表示还没初始化）。整个进程只需要初始化一次。
static mut GP_TOKEN: usize = 0;

/// 初始化 GDI+（幂等）。返回 false 表示系统缺少 gdiplus.dll（极罕见）。
pub fn gdiplus_init() -> bool {
    unsafe {
        if GP_TOKEN != 0 {
            return true;
        }
        // GdiplusStartupInput：版本 1，其它字段全 0。
        let input = GdiplusStartupInput { gdiplus_version: 1, debug_event_callback: std::ptr::null_mut(), suppress_background_thread: 0, suppress_external_codecs: 0 };
        let mut token: usize = 0;
        let status = GdiplusStartup(&mut token, &input, std::ptr::null_mut());
        if status != 0 {
            return false;
        }
        GP_TOKEN = token;
        true
    }
}

/// 读取图片为 RGB24；失败返回 None（调用方负责提示，不 panic）。
pub fn load_image(path: &str) -> Option<RgbImage> {
    // 没有 GDI+ 就别继续，避免调用空函数指针。
    if !gdiplus_init() {
        return None;
    }
    let wide = to_wide(path);
    unsafe {
        // 1) 用文件名创建 GDI+ 位图（自动识别格式）。
        let mut bmp: *mut std::ffi::c_void = std::ptr::null_mut();
        if GdipCreateBitmapFromFile(wide.as_ptr(), &mut bmp) != 0 || bmp.is_null() {
            return None;
        }
        // 2) 取原始尺寸。
        let mut w: u32 = 0;
        let mut h: u32 = 0;
        GdipGetImageWidth(bmp, &mut w);
        GdipGetImageHeight(bmp, &mut h);
        if w == 0 || h == 0 {
            GdipDisposeImage(bmp);
            return None;
        }
        // 3) 建一张 32bpp 的目标位图，把原图 1:1 画上去（统一成同一种像素格式）。
        let mut bmp32: *mut std::ffi::c_void = std::ptr::null_mut();
        if GdipCreateBitmapFromScan0(w as i32, h as i32, 0, PIXEL_FORMAT_32BPP_ARGB, std::ptr::null_mut(), &mut bmp32) != 0 {
            GdipDisposeImage(bmp);
            return None;
        }
        // 4) 取绘图上下文。
        let mut g: *mut std::ffi::c_void = std::ptr::null_mut();
        if GdipGetImageGraphicsContext(bmp32, &mut g) != 0 {
            GdipDisposeImage(bmp32);
            GdipDisposeImage(bmp);
            return None;
        }
        // 5) 原位绘制（宽高一致，不缩放，保证像素精确）。
        GdipDrawImageRectI(g, bmp, 0, 0, w as i32, h as i32);
        GdipDeleteGraphics(g);
        // 6) 锁定像素，读出 BGRA。
        let rect = RECT::new(0, 0, w as i32, h as i32);
        let mut data: BitmapData = std::mem::zeroed();
        if GdipBitmapLockBits(bmp32, &rect, IMAGE_LOCK_MODE_READ, PIXEL_FORMAT_32BPP_ARGB, &mut data) != 0 {
            GdipDisposeImage(bmp32);
            GdipDisposeImage(bmp);
            return None;
        }
        // 7) BGRA → RGB（alpha 丢弃：字符画输出不透明，透明像素按原 RGB 处理）。
        let mut rgb = vec![0u8; (w as usize) * (h as usize) * 3];
        let stride = data.stride as isize;
        for y in 0..h as usize {
            // 每行首地址 = Scan0 + y*stride（stride 可能为负，故用 isize）。
            let row = (data.scan0 as isize + y as isize * stride) as *const u8;
            for x in 0..w as usize {
                let p = row.add(x * 4);
                let o = (y * w as usize + x) * 3;
                rgb[o] = *p.add(2); // R
                rgb[o + 1] = *p.add(1); // G
                rgb[o + 2] = *p; // B
            }
        }
        // 8) 解锁并释放 GDI+ 对象。
        GdipBitmapUnlockBits(bmp32, &mut data);
        GdipDisposeImage(bmp32);
        GdipDisposeImage(bmp);
        Some(RgbImage { w: w as i32, h: h as i32, data: rgb })
    }
}

/// 保存图片：.png 用自带编码器，其它扩展名（.jpg/.jpeg）走 GDI+ 的 JPEG 编码器。
pub fn save_image(path: &str, rgb: &[u8], w: i32, h: i32) -> bool {
    // 参数校验。
    if w <= 0 || h <= 0 || rgb.len() < (w as usize) * (h as usize) * 3 {
        return false;
    }
    let ext = ext_lower(path);
    if ext == "png" || ext.is_empty() {
        // PNG：自己写的编码器（确定性输出，方便跨版本逐字节比对）。
        return png::save_png(path, rgb, w as u32, h as u32);
    }
    // JPEG：GDI+ 只接受 4 字节对齐的 24bpp 扫描线，先补边。
    if !gdiplus_init() {
        return false;
    }
    let row = (w as usize) * 3;
    let stride = (row + 3) & !3;
    let mut padded = vec![0u8; stride * h as usize];
    for y in 0..h as usize {
        padded[y * stride..y * stride + row].copy_from_slice(&rgb[y * row..(y + 1) * row]);
    }
    let wide = to_wide(path);
    unsafe {
        let mut bmp: *mut std::ffi::c_void = std::ptr::null_mut();
        if GdipCreateBitmapFromScan0(w, h, stride as i32, PIXEL_FORMAT_24BPP_RGB, padded.as_mut_ptr(), &mut bmp) != 0 {
            return false;
        }
        // 传 NULL 参数表示使用编码器默认质量。
        let status = GdipSaveImageToFile(bmp, wide.as_ptr(), &CLSID_JPEG, std::ptr::null_mut());
        GdipDisposeImage(bmp);
        status == 0
    }
}
