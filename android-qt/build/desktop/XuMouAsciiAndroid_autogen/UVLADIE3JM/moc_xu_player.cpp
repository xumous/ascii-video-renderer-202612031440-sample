/****************************************************************************
** Meta object code from reading C++ file 'xu_player.h'
**
** Created by: The Qt Meta Object Compiler version 69 (Qt 6.9.2)
**
** WARNING! All changes made in this file will be lost!
*****************************************************************************/

#include "../../../../src/xu_player.h"
#include <QtCore/qmetatype.h>

#include <QtCore/qtmochelpers.h>

#include <memory>


#include <QtCore/qxptype_traits.h>
#if !defined(Q_MOC_OUTPUT_REVISION)
#error "The header file 'xu_player.h' doesn't include <QObject>."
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
    struct qt_meta_tag_ZN8XuPlayerE_t
    {
    };
} // unnamed namespace

template <>
constexpr inline auto XuPlayer::qt_create_metaobjectdata<qt_meta_tag_ZN8XuPlayerE_t>()
{
    namespace QMC = QtMocConstants;
    QtMocHelpers::StringRefStorage qt_stringData{
        "XuPlayer",
        "frameReady",
        "",
        "frame",
        "playingChanged",
        "playing",
        "positionChanged",
        "positionMs",
        "durationMs",
        "errorOccurred",
        "message",
        "onVideoFrame",
        "QVideoFrame",
        "onPlaybackStateChanged",
        "state",
        "onPositionChanged",
        "onErrorOccurred",
        "error",
        "errorString",
        "onMediaStatusChanged",
        "status"
    };

    QtMocHelpers::UintData qt_methods{
        // Signal 'frameReady'
        QtMocHelpers::SignalData < void(const QImage &) > (1, 2, QMC::AccessPublic, QMetaType::Void, {
            {
                {QMetaType::QImage, 3},
            }
        }),
        // Signal 'playingChanged'
        QtMocHelpers::SignalData < void(bool) > (4, 2, QMC::AccessPublic, QMetaType::Void, {
            {
                {QMetaType::Bool, 5},
            }
        }),
        // Signal 'positionChanged'
        QtMocHelpers::SignalData < void(qint64, qint64) > (6, 2, QMC::AccessPublic, QMetaType::Void, {
            {
                {QMetaType::LongLong, 7}, {QMetaType::LongLong, 8},
            }
        }),
        // Signal 'errorOccurred'
        QtMocHelpers::SignalData < void(const QString &) > (9, 2, QMC::AccessPublic, QMetaType::Void, {
            {
                {QMetaType::QString, 10},
            }
        }),
        // Slot 'onVideoFrame'
        QtMocHelpers::SlotData < void(const QVideoFrame &) > (11, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {0x80000000 | 12, 3},
            }
        }),
        // Slot 'onPlaybackStateChanged'
        QtMocHelpers::SlotData < void(int) > (13, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 14},
            }
        }),
        // Slot 'onPositionChanged'
        QtMocHelpers::SlotData < void(qint64) > (15, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::LongLong, 7},
            }
        }),
        // Slot 'onErrorOccurred'
        QtMocHelpers::SlotData < void(int, const QString &) > (16, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 17}, {QMetaType::QString, 18},
            }
        }),
        // Slot 'onMediaStatusChanged'
        QtMocHelpers::SlotData < void(int) > (19, 2, QMC::AccessPrivate, QMetaType::Void, {
            {
                {QMetaType::Int, 20},
            }
        }),
    };
    QtMocHelpers::UintData qt_properties{
    };
    QtMocHelpers::UintData qt_enums{
    };
    return QtMocHelpers::metaObjectData<XuPlayer, qt_meta_tag_ZN8XuPlayerE_t>(QMC::MetaObjectFlag{}, qt_stringData,
                                                                              qt_methods, qt_properties, qt_enums);
}

Q_CONSTINIT const QMetaObject XuPlayer::staticMetaObject = {
    {
        QMetaObject::SuperData::link<QObject::staticMetaObject>(),
        qt_staticMetaObjectStaticContent<qt_meta_tag_ZN8XuPlayerE_t>.stringdata,
        qt_staticMetaObjectStaticContent<qt_meta_tag_ZN8XuPlayerE_t>.data,
        qt_static_metacall,
        nullptr,
        qt_staticMetaObjectRelocatingContent<qt_meta_tag_ZN8XuPlayerE_t>.metaTypes,
        nullptr
    }
};

void XuPlayer::qt_static_metacall(QObject* _o, QMetaObject::Call _c, int _id, void** _a)
{
    auto* _t = static_cast<XuPlayer*>(_o);
    if (_c == QMetaObject::InvokeMetaMethod)
    {
        switch (_id)
        {
        case 0: _t->frameReady((*reinterpret_cast<std::add_pointer_t<QImage>>(_a[1])));
            break;
        case 1: _t->playingChanged((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])));
            break;
        case 2: _t->positionChanged((*reinterpret_cast<std::add_pointer_t<qint64>>(_a[1])),
                                    (*reinterpret_cast<std::add_pointer_t<qint64>>(_a[2])));
            break;
        case 3: _t->errorOccurred((*reinterpret_cast<std::add_pointer_t<QString>>(_a[1])));
            break;
        case 4: _t->onVideoFrame((*reinterpret_cast<std::add_pointer_t<QVideoFrame>>(_a[1])));
            break;
        case 5: _t->onPlaybackStateChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        case 6: _t->onPositionChanged((*reinterpret_cast<std::add_pointer_t<qint64>>(_a[1])));
            break;
        case 7: _t->onErrorOccurred((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])),
                                    (*reinterpret_cast<std::add_pointer_t<QString>>(_a[2])));
            break;
        case 8: _t->onMediaStatusChanged((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])));
            break;
        default: ;
        }
    }
    if (_c == QMetaObject::IndexOfMethod)
    {
        if (QtMocHelpers::indexOfMethod < void(XuPlayer:: *)(const QImage&)
        >
        (_a, &XuPlayer::frameReady, 0)
        )
        return;
        if (QtMocHelpers::indexOfMethod < void(XuPlayer:: *)(bool)
        >
        (_a, &XuPlayer::playingChanged, 1)
        )
        return;
        if (QtMocHelpers::indexOfMethod < void(XuPlayer:: *)(qint64, qint64) > (_a, &XuPlayer::positionChanged, 2)
        )
        return;
        if (QtMocHelpers::indexOfMethod < void(XuPlayer:: *)(const QString&)
        >
        (_a, &XuPlayer::errorOccurred, 3)
        )
        return;
    }
}

const QMetaObject* XuPlayer::metaObject() const
{
    return QObject::d_ptr->metaObject ? QObject::d_ptr->dynamicMetaObject() : &staticMetaObject;
}

void* XuPlayer::qt_metacast(const char* _clname)
{
    if (!_clname) return nullptr;
    if (!strcmp(_clname, qt_staticMetaObjectStaticContent<qt_meta_tag_ZN8XuPlayerE_t>.strings))
        return static_cast<void*>(this);
    return QObject::qt_metacast(_clname);
}

int XuPlayer::qt_metacall(QMetaObject::Call _c, int _id, void** _a)
{
    _id = QObject::qt_metacall(_c, _id, _a);
    if (_id < 0)
        return _id;
    if (_c == QMetaObject::InvokeMetaMethod)
    {
        if (_id < 9)
            qt_static_metacall(this, _c, _id, _a);
        _id -= 9;
    }
    if (_c == QMetaObject::RegisterMethodArgumentMetaType)
    {
        if (_id < 9)
            *reinterpret_cast<QMetaType*>(_a[0]) = QMetaType();
        _id -= 9;
    }
    return _id;
}

// SIGNAL 0
void XuPlayer::frameReady(const QImage& _t1)
{
    QMetaObject::activate<void>(this, &staticMetaObject, 0, nullptr, _t1);
}

// SIGNAL 1
void XuPlayer::playingChanged(bool _t1)
{
    QMetaObject::activate<void>(this, &staticMetaObject, 1, nullptr, _t1);
}

// SIGNAL 2
void XuPlayer::positionChanged(qint64 _t1, qint64 _t2)
{
    QMetaObject::activate<void>(this, &staticMetaObject, 2, nullptr, _t1, _t2);
}

// SIGNAL 3
void XuPlayer::errorOccurred(const QString& _t1)
{
    QMetaObject::activate<void>(this, &staticMetaObject, 3, nullptr, _t1);
}

QT_WARNING_POP
