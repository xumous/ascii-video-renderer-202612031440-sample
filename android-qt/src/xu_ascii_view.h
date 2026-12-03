#ifndef XU_ASCII_VIEW_H
#define XU_ASCII_VIEW_H

// =============================================================================
// 字符画画布控件：只负责“把一张 QImage 等比居中画出来”以及空状态提示。
// 真正的渲染在图集引擎里完成，这里刻意保持极薄，方便替换/复用到别的界面。
// =============================================================================

#include <QImage>
#include <QString>
#include <QWidget>

class XuAsciiView : public QWidget
{
    Q_OBJECT

public:
    // 构造函数只设置绘制相关属性，不做耗时操作。
    explicit XuAsciiView(QWidget* parent = nullptr);

    // 设置要显示的字符画；传空图则回到空状态提示。
    void setImage(const QImage& image);

    // 设置空状态提示文字（例如“请打开一个视频”）。
    void setHintText(const QString& text);

    // 当前显示的字符画（导出视频/PNG 时用得到）。
    const QImage& image() const { return m_image; }

    // 自适应尺寸建议。
    QSize sizeHint() const override;
    QSize minimumSizeHint() const override;

protected:
    // 所有绘制都在这里完成。
    void paintEvent(QPaintEvent* event) override;

private:
    QImage m_image; // 当前字符画
    QString m_hint; // 空状态提示
};

#endif // XU_ASCII_VIEW_H