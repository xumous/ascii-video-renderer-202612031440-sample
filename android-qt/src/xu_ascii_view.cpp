#include "xu_ascii_view.h"

#include <QColor>
#include <QPaintEvent>
#include <QPainter>

XuAsciiView::XuAsciiView(QWidget* parent)
    : QWidget(parent)
      // 初始空状态提示；打开文件后会被替换。
      , m_hint(QStringLiteral("请打开一个视频或图片\n可点右上“打开视频”，也可以从文件管理器分享到本应用"))
{
    // 自己画满整个背景，避免 Qt 先擦一遍造成闪烁。
    setAttribute(Qt::WA_OpaquePaintEvent, true);
    // 关闭自动填充背景，统一在 paintEvent 里画黑色。
    setAutoFillBackground(false);
    // 最小尺寸给小一点，手机竖屏也能放得下。
    setMinimumSize(240, 160);
    // 随父容器伸展，占满剩余空间。
    setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Expanding);
}

void XuAsciiView::setImage(const QImage& image)
{
    // 保存当前字符画（隐式共享，拷贝开销极小）。
    m_image = image;
    // 请求重绘。
    update();
}

void XuAsciiView::setHintText(const QString& text)
{
    // 更新提示文字。
    m_hint = text;
    // 提示文字只在空状态显示，重绘一次即可。
    update();
}

QSize XuAsciiView::sizeHint() const
{
    // 有图时用图尺寸，无图给一个合理的初始内容尺寸。
    return m_image.isNull() ? QSize(1000, 560) : m_image.size();
}

QSize XuAsciiView::minimumSizeHint() const
{
    // 与 minimumSize 保持一致。
    return QSize(240, 160);
}

void XuAsciiView::paintEvent(QPaintEvent* event)
{
    // 事件对象未使用，显式标记避免编译告警。
    Q_UNUSED(event)
    // 构造画笔。
    QPainter painter(this);
    // 黑底（略带蓝调，和原版桌面版一致）。
    painter.fillRect(rect(), QColor(6, 7, 9));
    // 空状态：居中绘制提示文字后返回。
    if (m_image.isNull())
    {
        // 提示文字用灰蓝色，不刺眼。
        painter.setPen(QColor(110, 118, 130));
        // 自动换行 + 居中。
        painter.drawText(rect().adjusted(16, 16, -16, -16),
                         Qt::AlignCenter | Qt::TextWordWrap, m_hint);
        return;
    }
    // 当前控件可见尺寸。
    const QSize view = size();
    // 等比缩放到窗口内（KeepAspectRatio 保证不变形）。
    const QSize fit = m_image.size().scaled(view, Qt::KeepAspectRatio);
    // 计算居中位置。
    const QRect target(QPoint((view.width() - fit.width()) / 2,
                              (view.height() - fit.height()) / 2),
                       fit);
    // 打开平滑缩放，字符块放大后不会出现锯齿边缘。
    painter.setRenderHint(QPainter::SmoothPixmapTransform, true);
    // 绘制字符画。
    painter.drawImage(target, m_image);
}