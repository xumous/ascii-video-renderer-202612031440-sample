package com.xumou.ascii;

import android.graphics.Bitmap;
import android.opengl.EGL14;
import android.opengl.EGLExt;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES20;
import android.opengl.GLUtils;
import android.view.Surface;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;

/**
 * 徐某字符视频播放/导出器 —— OpenGL 绘制器（把字符画位图刷到编码器的输入 Surface 上）。
 * <p>
 * 知识点：
 * 1. MediaCodec 的“Surface 输入”模式不允许用 Canvas/lockCanvas 直接画（那是给 GL 用的生产者），
 * 标准做法是建一套 EGL 环境：EGLSurface 绑定 MediaCodec.createInputSurface()，
 * 然后把位图当纹理贴到一个铺满视口的四边形上，eglSwapBuffers 就等于“提交一帧”。
 * 2. 每帧提交前必须调用 eglPresentationTimeANDROID 设置时间戳，否则编码器会自己按“到达时间”
 * 打时间戳，帧率就乱了（长视频会出现音画不同步）。
 * 3. 顶点坐标用 (-1,-1)~(1,1) 的裁剪空间，纹理坐标上下翻转一次，位图才不会倒着显示。
 */
final class EglDrawer {

    /**
     * 目标宽（编码宽）。
     */
    private final int width;
    /**
     * 目标高（编码高）。
     */
    private final int height;
    /**
     * EGL 显示连接（整个进程一般只有一个默认显示）。
     */
    private EGLDisplay eglDisplay = EGL14.EGL_NO_DISPLAY;
    /**
     * EGL 上下文。
     */
    private EGLContext eglContext = EGL14.EGL_NO_CONTEXT;
    /**
     * 绑定到编码器输入 Surface 的 EGL 表面。
     */
    private EGLSurface eglSurface = EGL14.EGL_NO_SURFACE;
    /**
     * 选中的 EGL 配置。
     */
    private EGLConfig eglConfig;
    /**
     * 着色器程序句柄。
     */
    private int program;
    /**
     * 顶点位置属性句柄。
     */
    private int aPosition;
    /**
     * 纹理坐标属性句柄。
     */
    private int aTexCoord;
    /**
     * 纹理采样器 uniform 句柄。
     */
    private int uTexture;
    /**
     * 纹理对象句柄。
     */
    private int textureId;

    /**
     * 构造并初始化 EGL（绑定到给定的编码器输入 Surface）。
     *
     * @param surface 编码器输入 Surface（MediaCodec.createInputSurface() 的返回值）
     * @param width   编码宽
     * @param height  编码高
     */
    EglDrawer(Surface surface, int width, int height) {
        // 保存宽度，glViewport 要用。
        this.width = width;
        // 保存高度。
        this.height = height;
        // 初始化 EGL 环境。
        initEgl(surface);
        // 编译着色器并创建纹理。
        initGl();
    }

    /**
     * 初始化 EGL 显示、上下文与窗口表面。
     */
    private void initEgl(Surface surface) {
        // 取默认显示（绝大多数 Android 设备只有一个）。
        eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        // 拿不到显示就没法继续，直接抛错让上层提示导出失败。
        if (eglDisplay == EGL14.EGL_NO_DISPLAY) {
            // 抛出运行时异常（导出线程会捕获并提示）。
            throw new RuntimeException("无法获取 EGL 显示");
        }
        // 初始化显示，版本号写进数组（这里不需要，传 0 偏移即可）。
        int[] version = new int[2];
        // 初始化失败同样致命。
        if (!EGL14.eglInitialize(eglDisplay, version, 0, version, 1)) {
            // 抛出异常。
            throw new RuntimeException("EGL 初始化失败");
        }
        // 配置属性：RGBA8888、可渲染到窗口表面、ES2 渲染。
        int[] attribList = {
                EGL14.EGL_RED_SIZE, 8,
                EGL14.EGL_GREEN_SIZE, 8,
                EGL14.EGL_BLUE_SIZE, 8,
                EGL14.EGL_ALPHA_SIZE, 8,
                EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT,
                EGL14.EGL_NONE
        };
        // 返回的配置数组（只需要 1 个）。
        EGLConfig[] configs = new EGLConfig[1];
        // 实际匹配到的配置数量。
        int[] numConfigs = new int[1];
        // 选择配置，失败说明设备 GL 能力异常。
        if (!EGL14.eglChooseConfig(eglDisplay, attribList, 0, configs, 0, 1, numConfigs, 0)
                || numConfigs[0] <= 0) {
            // 抛出异常。
            throw new RuntimeException("找不到合适的 EGL 配置");
        }
        // 记录配置。
        eglConfig = configs[0];
        // 上下文属性：OpenGL ES 2.0。
        int[] contextAttribs = {EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE};
        // 创建上下文。
        eglContext = EGL14.eglCreateContext(eglDisplay, eglConfig, EGL14.EGL_NO_CONTEXT, contextAttribs, 0);
        // 创建失败就没法画。
        if (eglContext == EGL14.EGL_NO_CONTEXT) {
            // 抛出异常。
            throw new RuntimeException("创建 EGL 上下文失败");
        }
        // 表面属性：不需要额外属性。
        int[] surfaceAttribs = {EGL14.EGL_NONE};
        // 把 EGL 表面绑定到编码器的输入 Surface（这一步是关键：直接画进编码器缓冲）。
        eglSurface = EGL14.eglCreateWindowSurface(eglDisplay, eglConfig, surface, surfaceAttribs, 0);
        // 创建失败说明该编码器不支持（极少数机型）。
        if (eglSurface == EGL14.EGL_NO_SURFACE) {
            // 抛出异常。
            throw new RuntimeException("无法把 EGL 表面绑定到编码器输入 Surface");
        }
        // 把上下文设为当前（之后所有 GL 调用都作用于它）。
        if (!EGL14.eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)) {
            // 抛出异常。
            throw new RuntimeException("eglMakeCurrent 失败");
        }
    }

    /**
     * 编译着色器、建纹理、准备顶点数据。
     */
    private void initGl() {
        // 顶点着色器：直接把裁剪空间坐标透传，纹理坐标传给片元着色器。
        String vertexShader =
                "attribute vec4 aPosition;\n" +
                        "attribute vec2 aTexCoord;\n" +
                        "varying vec2 vTexCoord;\n" +
                        "void main() {\n" +
                        "    gl_Position = aPosition;\n" +
                        "    vTexCoord = aTexCoord;\n" +
                        "}\n";
        // 片元着色器：采样纹理，输出到编码器画面。
        String fragmentShader =
                "precision mediump float;\n" +
                        "varying vec2 vTexCoord;\n" +
                        "uniform sampler2D sTexture;\n" +
                        "void main() {\n" +
                        "    gl_FragColor = texture2D(sTexture, vTexCoord);\n" +
                        "}\n";
        // 编译顶点着色器。
        int vs = compileShader(GLES20.GL_VERTEX_SHADER, vertexShader);
        // 编译片元着色器。
        int fs = compileShader(GLES20.GL_FRAGMENT_SHADER, fragmentShader);
        // 创建程序对象。
        program = GLES20.glCreateProgram();
        // 挂上两个着色器。
        GLES20.glAttachShader(program, vs);
        // 挂上片元着色器。
        GLES20.glAttachShader(program, fs);
        // 链接程序。
        GLES20.glLinkProgram(program);
        // 查询链接结果。
        int[] linkStatus = new int[1];
        // 读取链接状态。
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linkStatus, 0);
        // 链接失败说明驱动异常，抛错。
        if (linkStatus[0] != GLES20.GL_TRUE) {
            // 取出错误日志。
            String log = GLES20.glGetProgramInfoLog(program);
            // 清理程序对象。
            GLES20.glDeleteProgram(program);
            // 抛出异常带上日志，便于排查。
            throw new RuntimeException("着色器链接失败：" + log);
        }
        // 取得属性与 uniform 的位置。
        aPosition = GLES20.glGetAttribLocation(program, "aPosition");
        // 纹理坐标属性位置。
        aTexCoord = GLES20.glGetAttribLocation(program, "aTexCoord");
        // 纹理采样器位置。
        uTexture = GLES20.glGetUniformLocation(program, "sTexture");
        // 生成一个纹理对象。
        int[] tex = new int[1];
        // 生成纹理。
        GLES20.glGenTextures(1, tex, 0);
        // 记录句柄。
        textureId = tex[0];
        // 绑定纹理。
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textureId);
        // 放大过滤用最近邻：字符画要像素锐利，不能让 GL 做双线性糊化。
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_NEAREST);
        // 缩小过滤同样用最近邻（编码分辨率通常与字符画分辨率不同，但锐利更重要）。
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_NEAREST);
        // 横向平铺模式：夹边，避免边缘采样到对侧像素。
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE);
        // 纵向同样夹边。
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE);
        // 设置视口为编码尺寸。
        GLES20.glViewport(0, 0, width, height);
    }

    /**
     * 编译单个着色器，失败抛异常。
     */
    private int compileShader(int type, String source) {
        // 创建着色器对象。
        int shader = GLES20.glCreateShader(type);
        // 上传源码。
        GLES20.glShaderSource(shader, source);
        // 编译。
        GLES20.glCompileShader(shader);
        // 查询编译结果。
        int[] status = new int[1];
        // 读取状态。
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, status, 0);
        // 编译失败。
        if (status[0] != GLES20.GL_TRUE) {
            // 取日志。
            String log = GLES20.glGetShaderInfoLog(shader);
            // 删除着色器。
            GLES20.glDeleteShader(shader);
            // 抛出异常。
            throw new RuntimeException("着色器编译失败：" + log);
        }
        // 返回着色器句柄。
        return shader;
    }

    /**
     * 把一张位图画到编码器 Surface 上（铺满整帧）。
     *
     * @param bitmap 要显示的字符画位图
     */
    void drawBitmap(Bitmap bitmap) {
        // 清屏为黑色：字符画四周留白也是黑的，符合观感。
        GLES20.glClearColor(0f, 0f, 0f, 1f);
        // 执行清屏。
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT);
        // 使用着色器程序。
        GLES20.glUseProgram(program);
        // 绑定纹理。
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textureId);
        // 把位图上传成纹理（每帧重建纹理，位图尺寸一致时开销很小）。
        GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bitmap, 0);
        // 铺满视口的四个顶点（裁剪空间坐标）。
        float[] vertices = {
                -1f, -1f,
                1f, -1f,
                -1f, 1f,
                1f, 1f
        };
        // 对应纹理坐标：注意上下翻转，否则画面倒置。
        float[] texCoords = {
                0f, 1f,
                1f, 1f,
                0f, 0f,
                1f, 0f
        };
        // 顶点数据转 FloatBuffer（GL 只认直接缓冲）。
        FloatBuffer vb = ByteBuffer.allocateDirect(vertices.length * 4)
                .order(ByteOrder.nativeOrder()).asFloatBuffer();
        // 写入顶点。
        vb.put(vertices);
        // 复位到起点，准备读取。
        vb.position(0);
        // 启用顶点属性数组。
        GLES20.glEnableVertexAttribArray(aPosition);
        // 指定顶点数据（2 个 float 一组）。
        GLES20.glVertexAttribPointer(aPosition, 2, GLES20.GL_FLOAT, false, 0, vb);
        // 纹理坐标转缓冲。
        FloatBuffer tb = ByteBuffer.allocateDirect(texCoords.length * 4)
                .order(ByteOrder.nativeOrder()).asFloatBuffer();
        // 写入纹理坐标。
        tb.put(texCoords);
        // 复位。
        tb.position(0);
        // 启用纹理坐标数组。
        GLES20.glEnableVertexAttribArray(aTexCoord);
        // 指定纹理坐标数据。
        GLES20.glVertexAttribPointer(aTexCoord, 2, GLES20.GL_FLOAT, false, 0, tb);
        // 绑定纹理单元 0。
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0);
        // 再绑一次纹理（activeTexture 之后要重新绑定到该单元）。
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textureId);
        // 告诉采样器用 0 号纹理单元。
        GLES20.glUniform1i(uTexture, 0);
        // 画两个三角形组成的矩形（三角形带）。
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4);
        // 关闭顶点属性数组，避免状态泄漏。
        GLES20.glDisableVertexAttribArray(aPosition);
        // 关闭纹理坐标数组。
        GLES20.glDisableVertexAttribArray(aTexCoord);
        // 绑定空纹理，解除引用。
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0);
    }

    /**
     * 设置当前帧的显示时间戳（纳秒），编码器据此写 PTS。
     */
    void setPresentationTime(long nanoSeconds) {
        // 用 EGL 扩展把时间戳直接挂到这一帧上。
        EGLExt.eglPresentationTimeANDROID(eglDisplay, eglSurface, nanoSeconds);
    }

    /**
     * 提交这一帧（相当于“送进编码器”）。
     */
    void swapBuffers() {
        // 交换缓冲，编码器会立刻收到这一帧。
        if (!EGL14.eglSwapBuffers(eglDisplay, eglSurface)) {
            // 交换失败说明编码器输入面已关闭（例如编码器出错）。
            throw new RuntimeException("eglSwapBuffers 失败，编码器可能已异常");
        }
    }

    /**
     * 释放全部 GL/EGL 资源（幂等）。
     */
    void release() {
        // 先解除当前上下文，避免释放后仍被使用。
        if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
            // 解绑当前上下文。
            EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
            // 销毁表面。
            if (eglSurface != EGL14.EGL_NO_SURFACE) {
                // 销毁 EGL 窗口表面。
                EGL14.eglDestroySurface(eglDisplay, eglSurface);
                // 置空。
                eglSurface = EGL14.EGL_NO_SURFACE;
            }
            // 销毁上下文。
            if (eglContext != EGL14.EGL_NO_CONTEXT) {
                // 销毁上下文。
                EGL14.eglDestroyContext(eglDisplay, eglContext);
                // 置空。
                eglContext = EGL14.EGL_NO_CONTEXT;
            }
            // 终止显示连接。
            EGL14.eglTerminate(eglDisplay);
            // 置空。
            eglDisplay = EGL14.EGL_NO_DISPLAY;
        }
        // 删除纹理。
        if (textureId != 0) {
            // 删除 GL 纹理对象。
            GLES20.glDeleteTextures(1, new int[]{textureId}, 0);
            // 复位句柄。
            textureId = 0;
        }
        // 删除着色器程序。
        if (program != 0) {
            // 删除程序对象。
            GLES20.glDeleteProgram(program);
            // 复位句柄。
            program = 0;
        }
    }
}
