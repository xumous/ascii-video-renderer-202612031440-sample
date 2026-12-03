#include "xu_jni.h"

#include <QDir>
#include <QFile>
#include <QStandardPaths>
#include <QStringList>
// QImage::transformed 需要 QTransform（竖拍视频旋转用）。
#include <QTransform>

#if defined(Q_OS_ANDROID)
// Qt 的 JNI 封装：QJniEnvironment 负责把递归引用表、当前线程 attach 等琐事处理好。
#include <QJniEnvironment>
#include <QJniObject>
// 原生 JNI 头，前面这些函数需要直接操作 jbyteArray / jintArray。
#include <jni.h>
#endif

namespace
{
#if defined(Q_OS_ANDROID)

    // 缓存的全局类引用：每帧取帧都会用，不能每次都向上查找类（那会非常慢）。
    jclass g_grabberClass = nullptr; // com.xumou.ascii.XuFrameGrabber
    jclass g_encoderClass = nullptr; // com.xumou.ascii.XuMp4Encoder

    // 取得（并缓存）一个 Java 类的全局引用；失败返回 nullptr。
    jclass cachedClass(QJniEnvironment& env, jclass* slot, const char* name)
    {
        // 已经缓存过就直接用。
        if (*slot)
            return *slot;
        // 向上查找类；这个类的 class loader 与 Qt 应用一致，所以能找到。
        jclass local = env.findClass(name);
        // 查找失败（混淆/包名写错）直接返回。
        if (!local)
            return nullptr;
        // 转成全局引用，跨线程跨函数都有效。
        *slot = static_cast<jclass>(env->NewGlobalRef(local));
        // 释放局部引用。
        env->DeleteLocalRef(local);
        // 返回缓存。
        return *slot;
    }

    // 把 jstring 转成 QString（UTF-16），不受中文路径影响。
    QString fromJString(QJniEnvironment& env, jstring s)
    {
        // 空指针直接返回空串。
        if (!s)
            return QString();
        // 取出字符指针。
        const jchar* chars = env->GetStringChars(s, nullptr);
        // 长度（UTF-16 码元个数）。
        const jsize len = env->GetStringLength(s);
        // 用 QString::fromUtf16 构造，长度按码元数传。
        QString result = QString::fromUtf16(reinterpret_cast<const char16_t*>(chars), len);
        // 释放 JNI 缓冲。
        env->ReleaseStringChars(s, chars);
        // 返回结果。
        return result;
    }

    // 若上一次 JNI 调用抛了 Java 异常，把它转成可读字符串并清除异常状态。
    // 返回 true 表示“确实发生了异常”，调用方据此判定失败。
    bool takeException(QJniEnvironment& env, QString* outError)
    {
        // 没有异常就立即返回，热路径的开销只有一次函数调用。
        if (!env->ExceptionCheck())
            return false;
        // 取出异常对象并清除挂起状态，否则后续 JNI 调用都会失败。
        jthrowable ex = env->ExceptionOccurred();
        env->ExceptionClear();
        // 默认错误文本。
        QString message = QStringLiteral("Java 层抛出异常");
        // 有异常对象时调用 toString() 拿到详细信息。
        if (ex)
        {
            // Throwable.toString() 是标准方法，任何异常都能拿到描述。
            jclass throwableClass = env->FindClass("java/lang/Throwable");
            if (throwableClass)
            {
                // 取方法 id。
                jmethodID toStringId = env->GetMethodID(throwableClass, "toString",
                                                        "()Ljava/lang/String;");
                if (toStringId)
                {
                    // 调用并转成 QString。
                    jstring text = static_cast<jstring>(env->CallObjectMethod(ex, toStringId));
                    if (text)
                    {
                        message = fromJString(env, text);
                        env->DeleteLocalRef(text);
                    }
                }
                // 释放局部引用。
                env->DeleteLocalRef(throwableClass);
            }
            // 释放异常对象。
            env->DeleteLocalRef(ex);
        }
        // 写回错误信息。
        if (outError)
            *outError = message;
        // 告诉调用方发生了异常。
        return true;
    }
#endif // Q_OS_ANDROID
} // namespace

namespace XuJni
{
    bool available()
    {
#if defined(Q_OS_ANDROID)
        // Android 上 JVM 一定存在，但类必须能找到（包名写错会返回 false）。
        QJniEnvironment env;
        // 用探测类做一次存在性检查。
        return cachedClass(env, &g_grabberClass, "com/xumou/ascii/XuFrameGrabber") != nullptr;
#else
        // 桌面构建仅用于算法验证，没有 Android 运行时。
        return false;
#endif
    }

    QString materializeUri(const QString& uri, QString* outError)
    {
        // 清理错误输出。
        if (outError)
            outError->clear();
#if defined(Q_OS_ANDROID)
        QJniEnvironment env;
        // 缓存目录：content:// 内容会被复制到这里再按普通文件处理。
        QString cacheDir = QStandardPaths::writableLocation(QStandardPaths::CacheLocation);
        // 缓存目录为空时退回到临时目录。
        if (cacheDir.isEmpty())
            cacheDir = QDir::tempPath();
        // 确保目录存在，否则 Java 侧写文件会失败。
        QDir().mkpath(cacheDir);
        // 用 URI 最后一段作为文件名（可能没有扩展名，后面按内容猜）。
        QString baseName = uri.section(QLatin1Char('/'), -1);
        // 去掉可能出现的查询参数。
        baseName = baseName.section(QLatin1Char('?'), 0, 0);
        // 文件名太短或为空时用固定名。
        if (baseName.size() < 2)
            baseName = QStringLiteral("input_media");
        // 静态方法调用：XuBridge.materialize(String uri, String cacheDir, String name)
        QJniObject uriObj = QJniObject::fromString(uri);
        QJniObject dirObj = QJniObject::fromString(cacheDir);
        QJniObject nameObj = QJniObject::fromString(baseName);
        // 执行调用；返回值是落地后的绝对路径（失败返回 null）。
        QJniObject result = QJniObject::callStaticObjectMethod(
            "com/xumou/ascii/XuBridge", "materialize",
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;",
            uriObj.object<jstring>(), dirObj.object<jstring>(), nameObj.object<jstring>());
        // 先检查异常。
        if (takeException(env, outError))
            return QString();
        // 结果为空表示失败。
        if (!result.isValid())
        {
            if (outError)
                *outError = QStringLiteral("无法读取所选文件（ContentResolver 打开失败）");
            return QString();
        }
        // 返回落地后的真实路径。
        return result.toString();
#else
        // 非 Android 平台不支持 content://。
        if (outError)
            *outError = QStringLiteral("当前平台不支持 content:// 路径");
        return QString();
#endif
    }

    bool probe(const QString& path, XuMediaInfo* info)
    {
        // 调用方必须提供输出结构。
        if (!info)
            return false;
        // 先重置，避免残留上一次的数据。
        *info = XuMediaInfo();
#if defined(Q_OS_ANDROID)
        QJniEnvironment env;
        // XuBridge.probe(String) 返回 "宽|高|时长毫秒|是否有音频|旋转度"。
        QJniObject pathObj = QJniObject::fromString(path);
        QJniObject result = QJniObject::callStaticObjectMethod(
            "com/xumou/ascii/XuBridge", "probe", "(Ljava/lang/String;)Ljava/lang/String;",
            pathObj.object<jstring>());
        // 异常即失败。
        if (takeException(env, &info->error))
            return false;
        // 空结果表示探测失败。
        if (!result.isValid())
        {
            info->error = QStringLiteral("MediaMetadataRetriever 无法读取该文件");
            return false;
        }
        // 按竖线切分字段。
        const QStringList parts = result.toString().split(QLatin1Char('|'));
        // 字段不足说明 Java 侧返回了错误描述。
        if (parts.size() < 5)
        {
            info->error = result.toString();
            return false;
        }
        // 依次取出各字段。
        info->width = parts.at(0).toInt(); // 编码宽
        info->height = parts.at(1).toInt(); // 编码高
        info->durationMs = parts.at(2).toLongLong(); // 时长（毫秒）
        info->hasAudio = parts.at(3).toInt() != 0; // 是否有音频轨
        info->rotation = parts.at(4).toInt(); // 旋转元数据
        // 宽高必须有效，否则后面算行数会除零。
        if (info->width <= 0 || info->height <= 0)
        {
            info->error = QStringLiteral("媒体尺寸无效");
            return false;
        }
        // 探测成功。
        return true;
#else
        // 桌面构建没有 Android 媒体栈。
        info->error = QStringLiteral("桌面构建不支持 Android 媒体探测（仅用于算法验证）");
        return false;
#endif
    }
} // namespace XuJni

// -----------------------------------------------------------------------------
// XuFrameGrabber
// -----------------------------------------------------------------------------
XuFrameGrabber::XuFrameGrabber()
{
    // 成员 m_object 已在头文件里初始化为 nullptr。
}

XuFrameGrabber::~XuFrameGrabber()
{
    // 统一走 close() 释放全局引用，避免析构函数里写重复逻辑。
    close();
}

bool XuFrameGrabber::open(const QString& path, QString* outError)
{
    // 清理错误输出。
    if (outError)
        outError->clear();
#if defined(Q_OS_ANDROID)
    // 已打开时先释放，支持重复 open。
    close();
    QJniEnvironment env;
    // 取得缓存的类。
    jclass cls = cachedClass(env, &g_grabberClass, "com/xumou/ascii/XuFrameGrabber");
    // 类不存在：多半是 Java 源码没被打进 APK。
    if (!cls)
    {
        if (outError)
            *outError = QStringLiteral("找不到 Java 类 com.xumou.ascii.XuFrameGrabber");
        return false;
    }
    // 构造函数签名：(String path)
    jmethodID ctor = env->GetMethodID(cls, "<init>", "(Ljava/lang/String;)V");
    // 取不到构造函数说明 Java 侧签名被改了。
    if (!ctor)
    {
        if (outError)
            *outError = QStringLiteral("XuFrameGrabber 构造函数签名不匹配");
        return false;
    }
    // 构造 jstring 参数（用 UTF 变体，中文路径安全）。
    jstring jPath = env->NewStringUTF(path.toUtf8().constData());
    // 创建 Java 对象。
    jobject obj = env->NewObject(cls, ctor, jPath);
    // 释放参数局部引用。
    env->DeleteLocalRef(jPath);
    // 构造失败或 Java 内部捕获了异常，都通过 error() 字段报告。
    if (!obj)
    {
        if (!takeException(env, outError) && outError)
            *outError = QStringLiteral("XuFrameGrabber 创建失败");
        return false;
    }
    // 读取 Java 侧的 error 字段（构造里用 try/catch 把异常存下来了）。
    jmethodID errId = env->GetMethodID(cls, "error", "()Ljava/lang/String;");
    if (errId)
    {
        // 调用 error()。
        jstring errText = static_cast<jstring>(env->CallObjectMethod(obj, errId));
        if (errText)
        {
            // 有错误文本说明打开失败。
            if (outError)
                *outError = fromJString(env, errText);
            env->DeleteLocalRef(errText);
            env->DeleteLocalRef(obj);
            return false;
        }
    }
    // 转成全局引用，供后续所有 grab 调用使用（可能在不同线程）。
    m_object = env->NewGlobalRef(obj);
    // 释放局部引用。
    env->DeleteLocalRef(obj);
    // 打开成功。
    return true;
#else
    // 桌面构建不支持。
    if (outError)
        *outError = QStringLiteral("桌面构建不支持逐帧取帧");
    return false;
#endif
}

QImage XuFrameGrabber::grab(qint64 timeUs, int width, int height, int rotation, QString* outError)
{
    // 清理错误输出。
    if (outError)
        outError->clear();
    // 未打开或尺寸非法时返回空图。
    if (!m_object || width <= 0 || height <= 0)
        return QImage();
#if defined(Q_OS_ANDROID)
    QJniEnvironment env;
    // 类引用在上一次 open() 时已经缓存。
    jclass cls = g_grabberClass;
    // 没有类引用说明调用顺序错了。
    if (!cls)
        return QImage();
    // 方法签名：(long timeUs, int w, int h) -> int[]
    jmethodID grabId = env->GetMethodID(cls, "grab", "(JII)[I");
    // 取不到方法直接失败。
    if (!grabId)
        return QImage();
    // 竖拍视频（90/270）取帧时要把目标宽高互换，取到后再在 C++ 侧旋转回来。
    const bool swapped = (rotation == 90 || rotation == 270);
    // 实际向 Java 请求的宽高。
    const int reqW = swapped ? height : width;
    const int reqH = swapped ? width : height;
    // 调用 Java：内部用 MediaMetadataRetriever.getScaledFrameAtTime 精确取帧并缩放。
    jintArray pixels = static_cast<jintArray>(
        env->CallObjectMethod(static_cast<jobject>(m_object), grabId, jlong(timeUs), jint(reqW),
                              jint(reqH)));
    // 异常按失败处理。
    if (takeException(env, outError))
        return QImage();
    // 返回 null 表示该时间点没有取到帧（通常是超出视频末尾）。
    if (!pixels)
        return QImage();
    // 校验长度，防止 Java 侧尺寸与自己以为的不一致导致越界。
    const jsize len = env->GetArrayLength(pixels);
    if (len != reqW * reqH)
    {
        env->DeleteLocalRef(pixels);
        if (outError)
            *outError = QStringLiteral("取帧返回尺寸不符");
        return QImage();
    }
    // 申请 RGB32 图像；该格式每行字节数恰好 width*4，可直接整块拷入。
    QImage image(reqW, reqH, QImage::Format_RGB32);
    // 一次性把 int[] 拷进 QImage 缓冲区（Bitmap 的 ARGB_8888 与 RGB32 内存布局一致）。
    env->GetIntArrayRegion(pixels, 0, len, reinterpret_cast<jint*>(image.bits()));
    // 释放局部引用，避免每帧累积导致引用表溢出。
    env->DeleteLocalRef(pixels);
    // 竖拍需要顺时针旋转 90 度（270 度等价于逆时针 90）。
    if (swapped)
    {
        // QImage::transformed 会返回新的图像对象。
        image = image.transformed(QTransform().rotate(rotation));
    }
    // 极端情况下（旋转后尺寸不符）再做一次保险缩放。
    if (image.width() != width || image.height() != height)
    {
        image = image.scaled(width, height, Qt::IgnoreAspectRatio, Qt::SmoothTransformation);
    }
    // 返回网格尺寸的帧。
    return image.convertToFormat(QImage::Format_RGB32);
#else
    // 桌面构建不支持。
    if (outError)
        *outError = QStringLiteral("桌面构建不支持逐帧取帧");
    return QImage();
#endif
}

void XuFrameGrabber::close()
{
#if defined(Q_OS_ANDROID)
    // 只有真正持有全局引用时才需要释放。
    if (m_object)
    {
        QJniEnvironment env;
        // 先调用 close() 让 Java 侧释放 MediaMetadataRetriever（Native 资源很贵）。
        jclass cls = g_grabberClass;
        if (cls)
        {
            // 方法签名：()V
            jmethodID closeId = env->GetMethodID(cls, "close", "()V");
            if (closeId)
                env->CallVoidMethod(static_cast<jobject>(m_object), closeId);
            // 忽略释放过程中的异常，避免析构函数里再抛。
            if (env->ExceptionCheck())
                env->ExceptionClear();
        }
        // 删除全局引用。
        env->DeleteGlobalRef(static_cast<jobject>(m_object));
    }
#endif
    // 无论哪个平台，都清空指针。
    m_object = nullptr;
}

// -----------------------------------------------------------------------------
// XuMp4Encoder
// -----------------------------------------------------------------------------
XuMp4Encoder::XuMp4Encoder()
{
    // 成员初始化在头文件里完成。
}

XuMp4Encoder::~XuMp4Encoder()
{
    // 析构时如果还没释放，就调用 abort() 收尾。
    abort();
}

bool XuMp4Encoder::open(const QString& outPath, int width, int height, int fps, int bitrate,
                        const QString& audioSource, QString* outError)
{
    // 清理错误输出。
    if (outError)
        outError->clear();
    // 尺寸太小无法编码。
    if (width < 16 || height < 16 || fps <= 0)
    {
        if (outError)
            *outError = QStringLiteral("编码参数非法");
        return false;
    }
#if defined(Q_OS_ANDROID)
    // 重复 open 时先释放旧资源。
    abort();
    QJniEnvironment env;
    // 取得缓存的编码器类。
    jclass cls = cachedClass(env, &g_encoderClass, "com/xumou/ascii/XuMp4Encoder");
    // 类不存在说明 Java 源码没打进 APK。
    if (!cls)
    {
        if (outError)
            *outError = QStringLiteral("找不到 Java 类 com.xumou.ascii.XuMp4Encoder");
        return false;
    }
    // 构造函数签名：(String outPath, int w, int h, int fps, int bitrate, String audioSource)
    jmethodID ctor = env->GetMethodID(cls, "<init>",
                                      "(Ljava/lang/String;IIIILjava/lang/String;)V");
    // 签名不匹配直接失败。
    if (!ctor)
    {
        if (outError)
            *outError = QStringLiteral("XuMp4Encoder 构造函数签名不匹配");
        return false;
    }
    // 构造参数：输出路径与音频源路径（没有音频时传 null）。
    jstring jOut = env->NewStringUTF(outPath.toUtf8().constData());
    jstring jAudio = audioSource.isEmpty()
                         ? nullptr
                         : env->NewStringUTF(audioSource.toUtf8().constData());
    // 创建 Java 编码器对象（内部创建 MediaCodec 与 MediaMuxer）。
    jobject obj = env->NewObject(cls, ctor, jOut, jint(width), jint(height), jint(fps),
                                 jint(bitrate), jAudio);
    // 释放参数局部引用。
    env->DeleteLocalRef(jOut);
    if (jAudio)
        env->DeleteLocalRef(jAudio);
    // 构造失败。
    if (!obj)
    {
        if (!takeException(env, outError) && outError)
            *outError = QStringLiteral("编码器创建失败");
        return false;
    }
    // 读取 Java 侧的 error() 字段，判断内部初始化是否成功。
    jmethodID errId = env->GetMethodID(cls, "error", "()Ljava/lang/String;");
    if (errId)
    {
        // 调用 error()。
        jstring errText = static_cast<jstring>(env->CallObjectMethod(obj, errId));
        if (errText)
        {
            // 有错误文本即失败，把原因带回界面。
            if (outError)
                *outError = fromJString(env, errText);
            env->DeleteLocalRef(errText);
            env->DeleteLocalRef(obj);
            return false;
        }
    }
    // 转成全局引用，导出线程后续都用它。
    m_object = env->NewGlobalRef(obj);
    // 释放局部引用。
    env->DeleteLocalRef(obj);
    // 计数清零。
    m_pushed = 0;
    // 打开成功。
    return true;
#else
    // 桌面构建不支持 Android 编码器。
    if (outError)
        *outError = QStringLiteral("桌面构建不支持视频编码（仅用于算法验证）");
    return false;
#endif
}

bool XuMp4Encoder::pushFrame(const QByteArray& nv12, qint64 ptsUs, QString* outError)
{
    // 清理错误输出。
    if (outError)
        outError->clear();
    // 未打开或数据为空视为失败。
    if (!m_object || nv12.isEmpty())
    {
        if (outError)
            *outError = QStringLiteral("编码器未初始化");
        return false;
    }
#if defined(Q_OS_ANDROID)
    QJniEnvironment env;
    // 类引用在 open() 时缓存。
    jclass cls = g_encoderClass;
    if (!cls)
        return false;
    // 方法签名：pushFrame(byte[] nv12, long ptsUs) -> void
    jmethodID pushId = env->GetMethodID(cls, "pushFrame", "([BJ)V");
    // 取不到方法直接失败。
    if (!pushId)
    {
        if (outError)
            *outError = QStringLiteral("XuMp4Encoder.pushFrame 签名不匹配");
        return false;
    }
    // 把 C++ 侧生成的 NV12 拷贝成 Java byte[]（约 1~2 MB，每帧一次，开销可接受）。
    jbyteArray data = env->NewByteArray(jsize(nv12.size()));
    if (!data)
    {
        if (outError)
            *outError = QStringLiteral("内存不足：无法分配帧缓冲");
        return false;
    }
    // 整块写入（SetByteArrayRegion 是一次 memcpy）。
    env->SetByteArrayRegion(data, 0, jsize(nv12.size()),
                            reinterpret_cast<const jbyte*>(nv12.constData()));
    // 调用 Java 侧编码并写入封装器。
    env->CallVoidMethod(static_cast<jobject>(m_object), pushId, data, jlong(ptsUs));
    // 释放局部引用。
    env->DeleteLocalRef(data);
    // 任何 Java 异常都说明编码中断，必须让上层停止并删除半成品。
    if (takeException(env, outError))
        return false;
    // 累计成功送入的帧数。
    ++m_pushed;
    // 成功。
    return true;
#else
    // 桌面构建不会走到这里。
    if (outError)
        *outError = QStringLiteral("桌面构建不支持视频编码");
    return false;
#endif
}

bool XuMp4Encoder::finish(qint64* framesWritten, QString* outError)
{
    // 清理错误输出。
    if (outError)
        outError->clear();
    // 初始化输出参数。
    if (framesWritten)
        *framesWritten = 0;
    // 未打开时直接失败。
    if (!m_object)
    {
        if (outError)
            *outError = QStringLiteral("编码器未初始化");
        return false;
    }
#if defined(Q_OS_ANDROID)
    QJniEnvironment env;
    jclass cls = g_encoderClass;
    if (!cls)
        return false;
    // 方法签名：finish() -> long（实际写入的视频帧数）
    jmethodID finId = env->GetMethodID(cls, "finish", "()J");
    if (!finId)
    {
        if (outError)
            *outError = QStringLiteral("XuMp4Encoder.finish 签名不匹配");
        return false;
    }
    // 调用结束流程（内部会 dequeue 到 EOS、写完剩余音频、stop/release）。
    jlong frames = env->CallLongMethod(static_cast<jobject>(m_object), finId);
    // 异常说明封装失败，半成品需要删除。
    if (takeException(env, outError))
        return false;
    // 写回实际帧数。
    if (framesWritten)
        *framesWritten = qint64(frames);
    // 释放 Java 对象（此后不再使用）。
    env->DeleteGlobalRef(static_cast<jobject>(m_object));
    m_object = nullptr;
    // 成功。
    return true;
#else
    if (outError)
        *outError = QStringLiteral("桌面构建不支持视频编码");
    return false;
#endif
}

void XuMp4Encoder::abort()
{
#if defined(Q_OS_ANDROID)
    // 只有持有全局引用时才需要清理。
    if (m_object)
    {
        QJniEnvironment env;
        jclass cls = g_encoderClass;
        if (cls)
        {
            // 调用 cancel()：停止编码器、停止封装器、忽略所有异常。
            jmethodID cancelId = env->GetMethodID(cls, "cancel", "()V");
            if (cancelId)
                env->CallVoidMethod(static_cast<jobject>(m_object), cancelId);
            // 清理 cancel 过程中可能产生的异常。
            if (env->ExceptionCheck())
                env->ExceptionClear();
        }
        // 删除全局引用。
        env->DeleteGlobalRef(static_cast<jobject>(m_object));
    }
#endif
    // 无论哪个平台都清空指针与计数。
    m_object = nullptr;
    m_pushed = 0;
}