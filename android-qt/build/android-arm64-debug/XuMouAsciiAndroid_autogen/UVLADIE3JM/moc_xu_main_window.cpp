/****************************************************************************
** Meta object code from reading C++ file 'xu_main_window.h'
**
** Created by: The Qt Meta Object Compiler version 69 (Qt 6.9.2)
**
** WARNING! All changes made in this file will be lost!
*****************************************************************************/

#include "../../../../src/xu_main_window.h"
#include <QtCore/qmetatype.h>

#include <QtCore/qtmochelpers.h>

#include <memory>


#include <QtCore/qxptype_traits.h>
#if !defined(Q_MOC_OUTPUT_REVISION)
#error "The header file 'xu_main_window.h' doesn't include <QObject>."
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
        "openVideo",
        "",
        "openImage",
        "togglePlay",
        "stopPlayback",
        "savePng",
        "exportTxt",
        "exportVideo",
        "showAbout",
        "onColumnsChanged",
        "columns",
        "onFpsChanged",
        "fps",
        "onVolumeChanged",
        "volume",
        "onFillChanged",
        "checked",
        "onFrameReady",
        "frame",
        "onPlayingChanged",
        "playing",
        "onPlayerError",
        "message",
        "togglePanel",
        "visible"
    };

    QtMocHelpers::UintData qt_methods{
        // Slot 'openVideo'
        QtMocHelpers::SlotData < void() > (1, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'openImage'
        QtMocHelpers::SlotData < void() > (3, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'togglePlay'
        QtMocHelpers::SlotData < void() > (4, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'stopPlayback'
        QtMocHelpers::SlotData < void() > (5, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'savePng'
        QtMocHelpers::SlotData < void() > (6, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'exportTxt'
        QtMocHelpers::SlotData < void() > (7, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'exportVideo'
        QtMocHelpers::SlotData < void() > (8, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'showAbout'
        QtMocHelpers::SlotData < void() > (9, 2, QMC::AccessPrivate, QMetaType::Void),
        // Slot 'onColumnsChanged'
        QtMocHelpers::SlotData < void(int) > (10, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 11},
            }
        }),
        // Slot 'onFpsChanged'
        QtMocHelpers::SlotData < void(int) > (12, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 13},
            }
        }),
        // Slot 'onVolumeChanged'
        QtMocHelpers::SlotData < void(int) > (14, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 15},
            }
        }),
        // Slot 'onFillChanged'
        QtMocHelpers::SlotData < void(bool) > (16, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Bool, 17},
            }
        }),
        // Slot 'onFrameReady'
        QtMocHelpers::SlotData < void(const QImage &) > (18, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::QImage, 19},
            }
        }),
        // Slot 'onPlayingChanged'
        QtMocHelpers::SlotData < void(bool) > (20, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Bool, 21},
            }
        }),
        // Slot 'onPlayerError'
        QtMocHelpers::SlotData < void(const QString &) > (22, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::QString, 23},
            }
        }),
        // Slot 'togglePanel'
        QtMocHelpers::SlotData < void(bool) > (24, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Bool, 25},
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
        case 0: _t->openVideo();
            break;
        case 1: _t->openImage();
            break;
        case 2: _t->togglePlay();
            break;
        case 3: _t->stopPlayback();
            break;
        case 4: _t->savePng();
            break;
        case 5: _t->exportTxt();
            break;
        case 6: _t->exportVideo();
            break;
        case 7: _t->showAbout();
            break;
        case 8: _t->onColumnsChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        case 9: _t->onFpsChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        case 10: _t->onVolumeChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        case 11: _t->onFillChanged((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])));
            break;
        case 12: _t->onFrameReady((*reinterpret_cast<std::add_pointer_t<QImage>>(_a[1])));
            break;
        case 13: _t->onPlayingChanged((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])));
            break;
        case 14: _t->onPlayerError((*reinterpret_cast<std::add_pointer_t<QString>>(_a[1])));
            break;
        case 15: _t->togglePanel((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])));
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
        if (_id < 16)
            qt_static_metacall(this, _c, _id, _a);
        _id -= 16;
    }
    if (_c == QMetaObject::RegisterMethodArgumentMetaType)
    {
        if (_id < 16)
            *reinterpret_cast<QMetaType*>(_a[0]) = QMetaType();
        _id -= 16;
    }
    return _id;
}

QT_WARNING_POP
