/****************************************************************************
** Meta object code from reading C++ file 'xumainwindow.h'
**
** Created by: The Qt Meta Object Compiler version 69 (Qt 6.9.2)
**
** WARNING! All changes made in this file will be lost!
*****************************************************************************/

#include "../src/xumainwindow.h"
#include <QtCore/qmetatype.h>

#include <QtCore/qtmochelpers.h>

#include <memory>


#include <QtCore/qxptype_traits.h>
#if !defined(Q_MOC_OUTPUT_REVISION)
#error "The header file 'xumainwindow.h' doesn't include <QObject>."
#elif Q_MOC_OUTPUT_REVISION != 69
#error "This file was generated using the moc from 6.9.2. It"
#error "cannot be used with the include files from this version of Qt."
#error "(The moc has changed too much.)"
#endif

#ifndef Q_CONSTINIT
#define Q_CONSTINIT
#endif

QT_WARNING_PUSH
QT_WARNING_DISABLE_DEPRECATED
QT_WARNING_DISABLE_GCC (


"-Wuseless-cast"
)
namespace
{
    struct qt_meta_tag_ZN12XuMainWindowE_t
    {
    };
} // unnamed namespace

template <>
constexpr inline auto XuMainWindow::qt_create_metaobjectdata<qt_meta_tag_ZN12XuMainWindowE_t>()
{
    namespace QMC = QtMocConstants;
    QtMocHelpers::StringRefStorage qt_stringData{
        "XuMainWindow",
        "actionOpen",
        "",
        "actionPlayPause",
        "actionStop",
        "actionSaveImage",
        "actionExportVideo",
        "actionExportText",
        "actionToggleDock",
        "visible",
        "actionAbout",
        "columnsChanged",
        "value",
        "fpsChanged",
        "volumeChanged",
        "backgroundToggled",
        "checked",
        "onFrameReady",
        "grid",
        "onPlayingChanged",
        "playing",
        "renderTick",
        "startExport",
        "XuExportConfig",
        "config",
        "onExportFinished",
        "ok",
        "message",
        "encoder"
    };

    QtMocHelpers::UintData qt_methods{
        // Slot 'actionOpen'
        QtMocHelpers::SlotData < void() > (1, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'actionPlayPause'
        QtMocHelpers::SlotData < void() > (3, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'actionStop'
        QtMocHelpers::SlotData < void() > (4, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'actionSaveImage'
        QtMocHelpers::SlotData < void() > (5, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'actionExportVideo'
        QtMocHelpers::SlotData < void() > (6, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'actionExportText'
        QtMocHelpers::SlotData < void() > (7, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'actionToggleDock'
        QtMocHelpers::SlotData < void(bool) > (8, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Bool, 9},
            }
        }),
        // Slot 'actionAbout'
        QtMocHelpers::SlotData < void() > (10, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'columnsChanged'
        QtMocHelpers::SlotData < void(int) > (11, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 12},
            }
        }),
        // Slot 'fpsChanged'
        QtMocHelpers::SlotData < void(int) > (13, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 12},
            }
        }),
        // Slot 'volumeChanged'
        QtMocHelpers::SlotData < void(int) > (14, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 12},
            }
        }),
        // Slot 'backgroundToggled'
        QtMocHelpers::SlotData < void(bool) > (15, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Bool, 16},
            }
        }),
        // Slot 'onFrameReady'
        QtMocHelpers::SlotData < void(const QImage &) > (17, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::QImage, 18},
            }
        }),
        // Slot 'onPlayingChanged'
        QtMocHelpers::SlotData < void(bool) > (19, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Bool, 20},
            }
        }),
        // Slot 'renderTick'
        QtMocHelpers::SlotData < void() > (21, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'startExport'
        QtMocHelpers::SlotData < void(const XuExportConfig &) > (22, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {0x80000000 | 23, 24},
            }
        }),
        // Slot 'onExportFinished'
        QtMocHelpers::SlotData < void(bool, const QString &, const QString &) > (25, 2, QMC::AccessPrivate,
            QMetaType::Void,
        {
            {
                {QMetaType::Bool, 26}, {QMetaType::QString, 27}, {QMetaType::QString, 28},
            }
        }),
    };
    QtMocHelpers::UintData qt_properties{
    };
    QtMocHelpers::UintData qt_enums{
    };
    return QtMocHelpers::metaObjectData<XuMainWindow, qt_meta_tag_ZN12XuMainWindowE_t>(
        QMC::MetaObjectFlag{}, qt_stringData,
        qt_methods, qt_properties, qt_enums);
}

Q_CONSTINIT const QMetaObject XuMainWindow::staticMetaObject = {
    {
        QMetaObject::SuperData::link<QMainWindow::staticMetaObject>(),
        qt_staticMetaObjectStaticContent<qt_meta_tag_ZN12XuMainWindowE_t>.stringdata,
        qt_staticMetaObjectStaticContent<qt_meta_tag_ZN12XuMainWindowE_t>.data,
        qt_static_metacall,
        nullptr,
        qt_staticMetaObjectRelocatingContent<qt_meta_tag_ZN12XuMainWindowE_t>.metaTypes,
        nullptr
    }
};

void XuMainWindow::qt_static_metacall(QObject* _o, QMetaObject::Call _c, int _id, void** _a)
{
    auto* _t = static_cast<XuMainWindow*>(_o);
    if (_c == QMetaObject::InvokeMetaMethod)
    {
        switch (_id)
        {
        case 0: _t->actionOpen();
            break;
        case 1: _t->actionPlayPause();
            break;
        case 2: _t->actionStop();
            break;
        case 3: _t->actionSaveImage();
            break;
        case 4: _t->actionExportVideo();
            break;
        case 5: _t->actionExportText();
            break;
        case 6: _t->actionToggleDock((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])));
            break;
        case 7: _t->actionAbout();
            break;
        case 8: _t->columnsChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        case 9: _t->fpsChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        case 10: _t->volumeChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        case 11: _t->backgroundToggled((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])));
            break;
        case 12: _t->onFrameReady((*reinterpret_cast<std::add_pointer_t<QImage>>(_a[1])));
            break;
        case 13: _t->onPlayingChanged((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])));
            break;
        case 14: _t->renderTick();
            break;
        case 15: _t->startExport((*reinterpret_cast<std::add_pointer_t<XuExportConfig>>(_a[1])));
            break;
        case 16: _t->onExportFinished((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])),
                                      (*reinterpret_cast<std::add_pointer_t<QString>>(_a[2])),
                                      (*reinterpret_cast<std::add_pointer_t<QString>>(_a[3])));
            break;
        default: ;
        }
    }
}

const QMetaObject* XuMainWindow::metaObject() const
{
    return QObject::d_ptr->metaObject ? QObject::d_ptr->dynamicMetaObject() : &staticMetaObject;
}

void* XuMainWindow::qt_metacast(const char* _clname)
{
    if (!_clname) return nullptr;
    if (!strcmp(_clname, qt_staticMetaObjectStaticContent<qt_meta_tag_ZN12XuMainWindowE_t>.strings))
        return static_cast<void*>(this);
    return QMainWindow::qt_metacast(_clname);
}

int XuMainWindow::qt_metacall(QMetaObject::Call _c, int _id, void** _a)
{
    _id = QMainWindow::qt_metacall(_c, _id, _a);
    if (_id < 0)
        return _id;
    if (_c == QMetaObject::InvokeMetaMethod)
    {
        if (_id < 17)
            qt_static_metacall(this, _c, _id, _a);
        _id -= 17;
    }
    if (_c == QMetaObject::RegisterMethodArgumentMetaType)
    {
        if (_id < 17)
            *reinterpret_cast<QMetaType*>(_a[0]) = QMetaType();
        _id -= 17;
    }
    return _id;
}

QT_WARNING_POP
