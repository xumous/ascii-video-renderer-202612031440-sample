// 徐某 ASCII 渲染引擎的缩放器（三角形滤波 / 双线性，带抗锯齿支持域缩放）。
// 为什么单独一个文件：预览每帧、导出每帧都要把原视频帧缩到“列数×行数”的小网格，
// 这一步是整条渲染链路里最耗 CPU 的环节，单独拆出来方便优化与逐行注释。
// 用到的知识：可分离滤波（separable filter）——先横向缩、再纵向缩，把 O(W*H*K^2) 降成 O(W*H*K*2)；
// 缩放时把滤波核半径按缩放倍数放大（Pillow / Qt 平滑缩放的做法），降采样才不会丢细节、不会摩尔纹。

using System;
using System.Collections.Generic;

namespace XuMouAscii.Engine
{
    /// <summary>
    /// 徐某专用双线性（三角形核）缩放器：把 RGB24 字节流任意缩放，视觉效果与 PIL 的 BILINEAR 一致。
    /// 只缓存一套尺寸的权重，尺寸变化时重建；同一尺寸连续调用（播放/导出）零额外分配。
    /// </summary>
    internal sealed class BilinearResampler
    {
        // 上一次使用的源/目标尺寸；四个值都没变就复用权重，避免每帧重算。
        private int _srcW, _srcH, _dstW, _dstH;
        // 横向每个目标像素覆盖的源像素起始下标（长度 = dstW）。
        private int[] _hStart = Array.Empty<int>();
        // 横向每个目标像素覆盖的源像素个数（长度 = dstW）。
        private int[] _hCount = Array.Empty<int>();
        // 横向每个目标像素权重在 _hWeights 里的段起点（长度 = dstW），预计算避免热路径累加。
        private int[] _hOffset = Array.Empty<int>();
        // 横向权重展平表（所有段首尾相接）。
        private float[] _hWeights = Array.Empty<float>();
        // 纵向每个目标像素覆盖的源像素起始下标（长度 = dstH）。
        private int[] _vStart = Array.Empty<int>();
        // 纵向每个目标像素覆盖的源像素个数（长度 = dstH）。
        private int[] _vCount = Array.Empty<int>();
        // 纵向权重段起点（长度 = dstH）。
        private int[] _vOffset = Array.Empty<int>();
        // 纵向权重展平表。
        private float[] _vWeights = Array.Empty<float>();
        // 横向缩放中间结果缓冲（dstW × srcH × 3），尺寸变化时重新分配。
        private byte[] _tmp = Array.Empty<byte>();

        /// <summary>
        /// 把 RGB24 的 src（srcW×srcH×3）缩放到 dstW×dstH，返回新的字节数组（RGB24）。
        /// 调用方保证 src.Length ≥ srcW*srcH*3；内部不做长度校验，节省热路径开销。
        /// </summary>
        public byte[] Resize(byte[] src, int srcW, int srcH, int dstW, int dstH)
        {
            // 目标尺寸非法时返回空数组，调用方会当成“无图像”处理，避免后续除零。
            if (srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0 || src == null || src.Length == 0)
            {
                return Array.Empty<byte>();                          // 非法输入 → 空结果
            }
            // 尺寸没变则跳过缩放，直接复制一份，保证调用方拿到独立缓冲、不会误改原帧。
            if (srcW == dstW && srcH == dstH)
            {
                int need = srcW * srcH * 3;                          // 需要的字节数
                var copy = new byte[Math.Min(need, src.Length)];     // 按实际长度分配，防越界
                Buffer.BlockCopy(src, 0, copy, 0, copy.Length);      // 整块复制
                return copy;                                         // 返回副本
            }
            // 尺寸变化：重建权重与中间缓冲（只在首帧、改列数、换视频时发生）。
            if (_srcW != srcW || _srcH != srcH || _dstW != dstW || _dstH != dstH)
            {
                BuildWeights(srcW, srcH, dstW, dstH);                // 计算两轴权重 + 中间缓冲
            }
            // 横向缩放：一行里的每个目标像素由相邻若干源像素加权平均得到。
            for (int y = 0; y < srcH; y++)                           // 逐源行
            {
                int sRow = y * srcW * 3;                             // 源行字节偏移
                int dRow = y * dstW * 3;                             // 中间行字节偏移
                for (int x = 0; x < dstW; x++)                       // 逐目标列
                {
                    int start = _hStart[x];                          // 覆盖区首个源像素下标
                    int count = _hCount[x];                          // 覆盖的源像素个数
                    int wBase = _hOffset[x];                         // 权重段起点
                    float accR = 0f, accG = 0f, accB = 0f;           // 三通道累加器
                    for (int k = 0; k < count; k++)                  // 遍历覆盖到的源像素
                    {
                        float w = _hWeights[wBase + k];              // 归一化权重
                        int p = sRow + (start + k) * 3;              // 源像素字节偏移
                        accR += src[p] * w;                          // R 加权累加
                        accG += src[p + 1] * w;                      // G 加权累加
                        accB += src[p + 2] * w;                      // B 加权累加
                    }
                    int q = dRow + x * 3;                            // 中间结果像素偏移
                    _tmp[q] = ClampByte(accR);                       // 写入 R
                    _tmp[q + 1] = ClampByte(accG);                   // 写入 G
                    _tmp[q + 2] = ClampByte(accB);                   // 写入 B
                }
            }
            // 纵向缩放：把 (dstW × srcH) 的中间结果再压成 (dstW × dstH)。
            var dst = new byte[dstW * dstH * 3];                     // 最终输出缓冲
            for (int y = 0; y < dstH; y++)                           // 逐目标行
            {
                int start = _vStart[y];                              // 覆盖区首个中间行
                int count = _vCount[y];                              // 覆盖的中间行数
                int wBase = _vOffset[y];                             // 权重段起点
                int dRow = y * dstW * 3;                             // 输出行偏移
                for (int x = 0; x < dstW; x++)                       // 逐列
                {
                    float accR = 0f, accG = 0f, accB = 0f;           // 三通道累加器
                    int col = x * 3;                                 // 列字节偏移
                    for (int k = 0; k < count; k++)                  // 遍历覆盖到的中间行
                    {
                        float w = _vWeights[wBase + k];              // 归一化权重
                        int p = (start + k) * dstW * 3 + col;        // 中间结果像素偏移
                        accR += _tmp[p] * w;                         // R 加权累加
                        accG += _tmp[p + 1] * w;                     // G 加权累加
                        accB += _tmp[p + 2] * w;                     // B 加权累加
                    }
                    int q = dRow + col;                              // 输出像素偏移
                    dst[q] = ClampByte(accR);                        // 写入 R
                    dst[q + 1] = ClampByte(accG);                    // 写入 G
                    dst[q + 2] = ClampByte(accB);                    // 写入 B
                }
            }
            return dst;                                              // 返回缩放结果
        }

        /// <summary>构建两轴权重表、段偏移表、中间缓冲；只在尺寸变化时调用一次。</summary>
        private void BuildWeights(int srcW, int srcH, int dstW, int dstH)
        {
            _srcW = srcW; _srcH = srcH; _dstW = dstW; _dstH = dstH;   // 记录尺寸，供下次比对
            BuildAxis(srcW, dstW, out _hStart, out _hCount, out _hOffset, out _hWeights); // 横向权重
            BuildAxis(srcH, dstH, out _vStart, out _vCount, out _vOffset, out _vWeights); // 纵向权重
            _tmp = new byte[dstW * srcH * 3];                         // 中间缓冲：dstW × srcH × 3
        }

        /// <summary>构建单轴权重：三角形（线性）核，核半径随缩放倍数放大，降采样时等价于低通滤波。</summary>
        private static void BuildAxis(int srcLen, int dstLen, out int[] starts, out int[] counts,
                                      out int[] offsets, out float[] weights)
        {
            double scale = (double)srcLen / dstLen;                    // 每个目标像素对应多少源像素
            double support = Math.Max(1.0, scale);                     // 核半径：放大用 1，缩小按倍数放大
            var st = new int[dstLen];                                  // 每段起点表
            var ct = new int[dstLen];                                  // 每段长度表
            var of = new int[dstLen];                                   // 每段在权重表里的偏移
            var list = new List<float>(dstLen * ((int)Math.Ceiling(support) * 2 + 1)); // 权重展平表
            for (int i = 0; i < dstLen; i++)                           // 逐目标像素
            {
                double center = (i + 0.5) * scale - 0.5;               // 目标中心映射回源坐标（半像素对齐）
                int left = (int)Math.Round(center - support);          // 覆盖区左边界
                int right = (int)Math.Round(center + support);         // 覆盖区右边界
                if (left < 0) left = 0;                                // 左越界钳制
                if (right > srcLen - 1) right = srcLen - 1;            // 右越界钳制
                if (right < left) right = left;                        // 极端缩放保证至少 1 个源像素
                of[i] = list.Count;                                    // 记录本段偏移（此时等于段起点）
                float sum = 0f;                                        // 权重和，用于归一化
                for (int j = left; j <= right; j++)                    // 遍历覆盖区
                {
                    double d = Math.Abs(j - center) / support;         // 到中心的归一化距离
                    float w = (float)Math.Max(0.0, 1.0 - d);           // 三角形核
                    list.Add(w);                                       // 追加权重
                    sum += w;                                          // 累计权重和
                }
                if (sum <= 0f)                                          // 理论不会发生，兜底防除零
                {
                    list[of[i]] = 1f;                                   // 退化成单点最近邻
                    sum = 1f;                                           // 权重和修正
                }
                for (int k = of[i]; k < list.Count; k++)                // 归一化，保证整体亮度不漂移
                {
                    list[k] /= sum;                                     // 除以权重和
                }
                st[i] = left;                                           // 记录起点
                ct[i] = right - left + 1;                               // 记录覆盖数
            }
            starts = st;                                                // 返回起点表
            counts = ct;                                                // 返回长度表
            offsets = of;                                               // 返回偏移表
            weights = list.ToArray();                                   // 返回展平权重
        }

        /// <summary>把浮点累加值四舍五入并裁剪到 0~255，写成 byte。</summary>
        private static byte ClampByte(float v)
        {
            if (v <= 0f) return 0;                                      // 负数取 0
            if (v >= 255f) return 255;                                   // 超上限取 255
            return (byte)(v + 0.5f);                                     // 加 0.5 截断 = 四舍五入
        }
    }
}
