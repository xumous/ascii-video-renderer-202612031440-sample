#ifndef XUASCIIVIEW_H
#define XUASCIIVIEW_H

// ============================================================================
// 字符画显示控件：黑底、等比最大填充、窗口缩放自适应、空状态提示。
// 与 Python tkinter 版、Java Swing 版等保持一致的观感。
// ============================================================================

#include <QImage>
#include <QWidget>

class XuAsciiView : public QWidget
{
    Q_OBJECT

public:
    // 构造：设置不透明绘制、最小尺寸与扩展策略。
    explicit XuAsciiView(QWidget* parent = nullptr);
    // 设置要显示的字符画并触发重绘。
    void setImage(const QImage& image);
    // 当前字符画。
    QImage image() const { return m_image; }
    // 建议尺寸：有图时按图尺寸，无图时 1200×672。
    QSize sizeHint() const override;
    // 最小尺寸 480×300，避免窗口缩到看不见。
    QSize minimumSizeHint() const override;

protected:
    // 绘制：黑底 + 居中等比缩放 + 空状态提示。
    void paintEvent(QPaintEvent* event) override;

private:
    QImage m_image; // 当前字符画
};

#endif // XUASCIIVIEW_H