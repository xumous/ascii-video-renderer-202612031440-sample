package com.xumou.ascii;

import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.media.MediaScannerConnection;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;

/**
 * 徐某字符视频播放/导出器 —— 公共目录写入工具（PNG / TXT / MP4）。
 * <p>
 * 知识点：
 * 1. Android 10（API 29）起启用“分区存储”：应用不能直接往 /sdcard/Pictures 写文件，
 * 必须通过 MediaStore 申请一条记录再拿到输出流。API 28 及以下则直接写公共目录 +
 * 发一个媒体扫描广播，相册/文件管理器才能立刻看到。
 * 2. 本项目不做“覆盖同名文件”这种危险操作：写之前先查同名记录，冲突就自动追加 _1、_2…
 * （与 SPEC 中“长视频修复”的要求一致，任何情况下都不覆盖用户已有文件）。
 * 3. 视频先编码到应用私有缓存目录（MediaMuxer 只能写真实路径，不能写 ContentResolver 流），
 * 编码并校验通过后再整体复制进公共目录，最后删掉临时文件——这样失败时公共目录不会留半成品。
 */
public final class MediaStoreHelper {

    /**
     * 图片子目录名（Pictures 下）。
     */
    public static final String SUB_DIR_PICTURES = "徐某字符画";
    /**
     * 视频子目录名（Movies 下）。
     */
    public static final String SUB_DIR_MOVIES = "徐某字符画";
    /**
     * 文本子目录名（Download 下）。
     */
    public static final String SUB_DIR_DOWNLOADS = "徐某字符画";

    /**
     * 工具类，禁止实例化。
     */
    private MediaStoreHelper() {
    }

    /**
     * 生成带时间戳的默认文件名前缀，例如 xumou-ascii-20261202-101530。
     */
    public static String timestampPrefix() {
        // 用固定格式的时间戳，排序友好且不会重名（同秒冲突由 _1 兜底）。
        return "xumou-ascii-" + new SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(new Date());
    }

    /**
     * 保存 PNG 到公共 Pictures/徐某字符画 目录。
     *
     * @return 写入后的 Uri；失败抛 IOException
     */
    public static Uri savePng(Context ctx, Bitmap bmp, String baseName) throws IOException {
        // 空图不写，避免产生 0 字节文件。
        if (bmp == null || bmp.isRecycled()) {
            // 抛出可读错误。
            throw new IOException("没有可保存的字符画");
        }
        // 新系统（API 29+）走 MediaStore。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // 目标集合：图片库。
            Uri collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
            // 目标相对路径：Pictures/徐某字符画。
            String relPath = Environment.DIRECTORY_PICTURES + "/" + SUB_DIR_PICTURES;
            // 查重后得到不冲突的文件名。
            String name = uniqueName(ctx, collection, baseName, ".png");
            // 构造插入参数。
            ContentValues values = new ContentValues();
            // 显示名（带扩展名）。
            values.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
            // MIME 类型，系统据此归类。
            values.put(MediaStore.MediaColumns.MIME_TYPE, "image/png");
            // 相对路径（API 29+ 的分区存储写法）。
            values.put(MediaStore.MediaColumns.RELATIVE_PATH, relPath);
            // 先标记为“正在写入”，其他应用暂时看不到，写完再取消标记。
            values.put(MediaStore.MediaColumns.IS_PENDING, 1);
            // 插入一条空记录，拿到 Uri。
            Uri uri = ctx.getContentResolver().insert(collection, values);
            // 插入失败（权限/空间）直接报错。
            if (uri == null) {
                // 抛出可读错误。
                throw new IOException("无法在相册中创建文件（请检查存储空间与权限）");
            }
            try {
                // 打开输出流。
                try (OutputStream os = ctx.getContentResolver().openOutputStream(uri)) {
                    // 流为空说明系统没给到句柄。
                    if (os == null) {
                        // 抛出错误，进入 catch 清理。
                        throw new IOException("无法打开输出流");
                    }
                    // 压缩成 PNG（质量参数对 PNG 无效，传 100 即可）。
                    if (!bmp.compress(Bitmap.CompressFormat.PNG, 100, os)) {
                        // 压缩失败也要清理记录。
                        throw new IOException("PNG 编码失败");
                    }
                }
                // 写入完成，清除 pending 标记让文件对其它应用可见。
                ContentValues done = new ContentValues();
                // 0 = 已完成。
                done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                // 更新记录。
                ctx.getContentResolver().update(uri, done, null, null);
                // 返回 Uri 供界面提示。
                return uri;
            } catch (IOException | RuntimeException e) {
                // 失败时删掉半成品记录，绝不留下空文件。
                ctx.getContentResolver().delete(uri, null, null);
                // 原样上抛，界面提示失败原因。
                throw (e instanceof IOException) ? (IOException) e : new IOException(e.getMessage(), e);
            }
        }
        // 老系统（API 28）：直接写公共目录。
        File dir = new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), SUB_DIR_PICTURES);
        // 目录不存在就递归创建。
        if (!dir.exists() && !dir.mkdirs()) {
            // 创建失败说明没有写权限。
            throw new IOException("无法创建目录：" + dir.getAbsolutePath());
        }
        // 查重后得到文件名。
        String name = uniqueFileName(dir, baseName, ".png");
        // 目标文件。
        File out = new File(dir, name);
        // 写文件。
        try (FileOutputStream fos = new FileOutputStream(out)) {
            // 压缩成 PNG。
            if (!bmp.compress(Bitmap.CompressFormat.PNG, 100, fos)) {
                // 压缩失败抛错。
                throw new IOException("PNG 编码失败");
            }
        }
        // 通知媒体库扫描，相册立刻可见。
        scan(ctx, out, "image/png");
        // 返回文件 Uri。
        return Uri.fromFile(out);
    }

    /**
     * 保存 UTF-8 文本到公共 Download/徐某字符画 目录。
     */
    public static Uri saveText(Context ctx, String text, String baseName) throws IOException {
        // 空内容不写。
        if (text == null || text.isEmpty()) {
            // 抛出可读错误。
            throw new IOException("没有可导出的字符画文本");
        }
        // 文本字节（UTF-8，保证中文注释/字符不丢）。
        byte[] data = text.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        // 新系统走 MediaStore。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // 目标集合：下载目录（系统对 Download 有专门集合）。
            Uri collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
            // 相对路径。
            String relPath = Environment.DIRECTORY_DOWNLOADS + "/" + SUB_DIR_DOWNLOADS;
            // 查重后的文件名。
            String name = uniqueName(ctx, collection, baseName, ".txt");
            // 插入参数。
            ContentValues values = new ContentValues();
            // 显示名。
            values.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
            // MIME 类型。
            values.put(MediaStore.MediaColumns.MIME_TYPE, "text/plain");
            // 相对路径。
            values.put(MediaStore.MediaColumns.RELATIVE_PATH, relPath);
            // 写入中标记。
            values.put(MediaStore.MediaColumns.IS_PENDING, 1);
            // 插入记录。
            Uri uri = ctx.getContentResolver().insert(collection, values);
            // 插入失败直接报错。
            if (uri == null) {
                // 抛出错误。
                throw new IOException("无法在下载目录创建文件");
            }
            try {
                // 打开输出流。
                try (OutputStream os = ctx.getContentResolver().openOutputStream(uri)) {
                    // 流为空则失败。
                    if (os == null) {
                        // 抛出错误。
                        throw new IOException("无法打开输出流");
                    }
                    // 写入 UTF-8 文本。
                    os.write(data);
                    // 刷新缓冲。
                    os.flush();
                }
                // 清除 pending 标记。
                ContentValues done = new ContentValues();
                // 0 = 完成。
                done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                // 更新记录。
                ctx.getContentResolver().update(uri, done, null, null);
                // 返回 Uri。
                return uri;
            } catch (IOException | RuntimeException e) {
                // 失败删除半成品。
                ctx.getContentResolver().delete(uri, null, null);
                // 上抛。
                throw (e instanceof IOException) ? (IOException) e : new IOException(e.getMessage(), e);
            }
        }
        // 老系统直接写 Download 公共目录。
        File dir = new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), SUB_DIR_DOWNLOADS);
        // 创建目录。
        if (!dir.exists() && !dir.mkdirs()) {
            // 失败说明没权限。
            throw new IOException("无法创建目录：" + dir.getAbsolutePath());
        }
        // 查重文件名。
        String name = uniqueFileName(dir, baseName, ".txt");
        // 目标文件。
        File out = new File(dir, name);
        // 写文件。
        try (FileOutputStream fos = new FileOutputStream(out)) {
            // 写入字节。
            fos.write(data);
            // 刷新。
            fos.flush();
        }
        // 通知媒体库（文本不进相册，但文件管理器能看到）。
        scan(ctx, out, "text/plain");
        // 返回文件 Uri。
        return Uri.fromFile(out);
    }

    /**
     * 把编码好的 MP4 从私有缓存复制到公共 Movies/徐某字符画 目录。
     *
     * @param tempFile 已完成并校验通过的临时视频文件
     * @return 公共目录里的 Uri
     */
    public static Uri publishVideo(Context ctx, File tempFile, String baseName) throws IOException {
        // 临时文件必须存在且非空。
        if (tempFile == null || !tempFile.exists() || tempFile.length() <= 0) {
            // 抛出可读错误。
            throw new IOException("临时视频文件无效");
        }
        // 新系统走 MediaStore。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // 目标集合：视频库。
            Uri collection = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY);
            // 相对路径：Movies/徐某字符画。
            String relPath = Environment.DIRECTORY_MOVIES + "/" + SUB_DIR_MOVIES;
            // 查重后的文件名。
            String name = uniqueName(ctx, collection, baseName, ".mp4");
            // 插入参数。
            ContentValues values = new ContentValues();
            // 显示名。
            values.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
            // MIME 类型。
            values.put(MediaStore.MediaColumns.MIME_TYPE, "video/mp4");
            // 相对路径。
            values.put(MediaStore.MediaColumns.RELATIVE_PATH, relPath);
            // 写入中标记：扫描器不会索引半成品。
            values.put(MediaStore.MediaColumns.IS_PENDING, 1);
            // 插入记录。
            Uri uri = ctx.getContentResolver().insert(collection, values);
            // 失败直接报错。
            if (uri == null) {
                // 抛出错误。
                throw new IOException("无法在视频库创建文件");
            }
            try {
                // 打开输出流并复制。
                try (OutputStream os = ctx.getContentResolver().openOutputStream(uri);
                     InputStream is = new FileInputStream(tempFile)) {
                    // 任一流为空都视为失败。
                    if (os == null || is == null) {
                        // 抛出错误。
                        throw new IOException("无法打开输出流");
                    }
                    // 8KB 缓冲逐块复制（视频可能上百 MB，不能一次读进内存）。
                    byte[] buf = new byte[8192];
                    // 读到的字节数。
                    int n;
                    // 循环复制直到读完。
                    while ((n = is.read(buf)) > 0) {
                        // 写入目标。
                        os.write(buf, 0, n);
                    }
                    // 刷新缓冲。
                    os.flush();
                }
                // 清除 pending 标记，视频库立即可见。
                ContentValues done = new ContentValues();
                // 0 = 完成。
                done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                // 更新记录。
                ctx.getContentResolver().update(uri, done, null, null);
                // 返回 Uri。
                return uri;
            } catch (IOException | RuntimeException e) {
                // 失败删除半成品记录。
                ctx.getContentResolver().delete(uri, null, null);
                // 上抛。
                throw (e instanceof IOException) ? (IOException) e : new IOException(e.getMessage(), e);
            }
        }
        // 老系统：直接复制到 Movies 公共目录。
        File dir = new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES), SUB_DIR_MOVIES);
        // 创建目录。
        if (!dir.exists() && !dir.mkdirs()) {
            // 失败说明没权限。
            throw new IOException("无法创建目录：" + dir.getAbsolutePath());
        }
        // 查重文件名。
        String name = uniqueFileName(dir, baseName, ".mp4");
        // 目标文件。
        File out = new File(dir, name);
        // 复制文件。
        try (InputStream is = new FileInputStream(tempFile);
             FileOutputStream fos = new FileOutputStream(out)) {
            // 8KB 缓冲。
            byte[] buf = new byte[8192];
            // 读到的字节数。
            int n;
            // 循环复制。
            while ((n = is.read(buf)) > 0) {
                // 写入目标。
                fos.write(buf, 0, n);
            }
            // 刷新。
            fos.flush();
        }
        // 通知媒体库扫描，相册/播放器立刻能看到。
        scan(ctx, out, "video/mp4");
        // 返回文件 Uri。
        return Uri.fromFile(out);
    }

    /**
     * 在指定 MediaStore 集合里生成不冲突的显示名。
     * 规则：base + ext 已存在 → base_1 + ext → base_2 + ext …
     */
    private static String uniqueName(Context ctx, Uri collection, String base, String ext) {
        // 收集已存在的同名文件（用 LIKE 前缀查询，避免全表扫描）。
        Set<String> existing = new HashSet<>();
        // 查询要用的列。
        String[] projection = {MediaStore.MediaColumns.DISPLAY_NAME};
        // 条件：显示名以 base 开头。
        String selection = MediaStore.MediaColumns.DISPLAY_NAME + " LIKE ?";
        // LIKE 参数（% 是通配符）。
        String[] args = {base + "%"};
        // 执行查询；个别机型不支持某些条件时会抛异常，这里兜底成“没有冲突”。
        try (Cursor c = ctx.getContentResolver().query(collection, projection, selection, args, null)) {
            // 游标可能为 null（没有匹配）。
            if (c != null) {
                // 逐行读名字。
                while (c.moveToNext()) {
                    // 第 0 列就是显示名。
                    existing.add(c.getString(0));
                }
            }
        } catch (Exception ignored) {
            // 查询失败时按“无冲突”处理，后面插入时如果真冲突再加后缀（MediaStore 允许同名，风险可控）。
        }
        // 先试原名。
        String candidate = base + ext;
        // 冲突计数器从 1 开始。
        int index = 1;
        // 循环直到找到不冲突的名字。
        while (existing.contains(candidate)) {
            // 追加 _1、_2…
            candidate = base + "_" + index + ext;
            // 计数递增。
            index++;
        }
        // 返回可用名字。
        return candidate;
    }

    /**
     * 老系统上用 File.exists 判重生成文件名（规则同上）。
     */
    private static String uniqueFileName(File dir, String base, String ext) {
        // 先试原名。
        String candidate = base + ext;
        // 冲突计数器。
        int index = 1;
        // 循环直到文件不存在。
        while (new File(dir, candidate).exists()) {
            // 追加 _1、_2…
            candidate = base + "_" + index + ext;
            // 递增。
            index++;
        }
        // 返回可用名字。
        return candidate;
    }

    /**
     * 通知系统媒体库扫描新文件（仅 API 28 及以下需要，API 29+ 由 MediaStore 自动处理）。
     */
    private static void scan(Context ctx, File file, String mime) {
        // 扫描单个文件，回调传 null（不需要结果）。
        try {
            MediaScannerConnection.scanFile(ctx, new String[]{file.getAbsolutePath()},
                    new String[]{mime}, null);
        } catch (Exception ignored) {
            // 扫描失败不影响文件本身，最多相册里晚一点出现。
        }
    }

    /**
     * 取 ContentResolver 的便捷方法（保持调用方代码简洁）。
     */
    public static ContentResolver resolver(Context ctx) {
        // 直接返回系统的解析器。
        return ctx.getContentResolver();
    }
}
