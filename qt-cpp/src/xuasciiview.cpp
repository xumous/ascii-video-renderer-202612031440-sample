#include "xuasciiview.h"

#include <QColor>
#include <QPainter>
#include <QPaintEvent>

XuAsciiView::XuAsciiView(QWidget* parent)
    : QWidget(parent)
{
    // 自己绘制整个背景，避免 Qt 先擦一遍造成闪烁。
    setAttribute(Qt::WA_OpaquePaintEvent, true);
    // 关闭自动填充背景，统一在 paintEvent 里画黑色。
    setAutoFillBackground(false);
    // 最小尺寸，保证字符画可见。
    setMinimumSize(480, 300);
    // 随窗口伸展。
    setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Expanding);
}

void XuAsciiView::setImage(const QImage& image)
{
    m_image = image; // 保存当前字符画
    update(); // 请求重绘
}

QSize XuAsciiView::sizeHint() const
{
    // 有图时用图尺寸，无图给一个合理的初始窗口内容尺寸。
    return m_image.isNull() ? QSize(1200, 672) : m_image.size();
}

QSize XuAsciiView::minimumSizeHint() const
{
    // 与最小尺寸一致。
    return QSize(480, 300);
}

void XuAsciiView::paintEvent(QPaintEvent* event)
{
    Q_UNUSED(event) // 事件对象未使用
    QPainter painter(this); // 画笔
    painter.fillRect(rect(), QColor(6, 7, 9)); // 黑底（略带蓝调，和原版一致）
    if (m_image.isNull())
    {
        // 空状态提示，文字居中。
        painter.setPen(QColor(110, 118, 130));
        painter.drawText(rect(), Qt::AlignCenter,
                         QStringLiteral("请打开一个视频文件\n可直接把视频拖入窗口，或菜单“文件→打开视频”"));
        return;
    }
    // 等比缩放到窗口内，居中绘制。
    const QSize view = size();
    const QSize fit = m_image.size().scaled(view, Qt::KeepAspectRatio);
    const QRect target(QPoint((view.width() - fit.width()) / 2,
                              (view.height() - fit.height()) / 2), fit);
    painter.setRenderHint(QPainter::SmoothPixmapTransform, true); // 平滑缩放
    painter.drawImage(target, m_image); // 绘制
}