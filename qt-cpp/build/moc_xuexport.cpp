/****************************************************************************
** Meta object code from reading C++ file 'xuexport.h'
**
** Created by: The Qt Meta Object Compiler version 69 (Qt 6.9.2)
**
** WARNING! All changes made in this file will be lost!
*****************************************************************************/

#include "../src/xuexport.h"
#include <QtCore/qmetatype.h>

#include <QtCore/qtmochelpers.h>

#include <memory>


#include <QtCore/qxptype_traits.h>
#if !defined(Q_MOC_OUTPUT_REVISION)
#error "The header file 'xuexport.h' doesn't include <QObject>."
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
    struct qt_meta_tag_ZN14XuExportWorkerE_t
    {
    };
} // unnamed namespace

template <>
constexpr inline auto XuExportWorker::qt_create_metaobjectdata<qt_meta_tag_ZN14XuExportWorkerE_t>()
{
    namespace QMC = QtMocConstants;
    QtMocHelpers::StringRefStorage qt_stringData{
        "XuExportWorker",
        "progress",
        "",
        "current",
        "total",
        "message",
        "finished",
        "ok",
        "encoderUsed",
        "cancel",
        "run"
    };

    QtMocHelpers::UintData qt_methods{
        // Signal 'progress'
        QtMocHelpers::SignalData < void(int, int, const QString &) > (1, 2, QMC::AccessPublic, QMetaType::Void, {
            {
                {QMetaType::Int, 3}, {QMetaType::Int, 4}, {QMetaType::QString, 5},
            }
        }),
        // Signal 'finished'
        QtMocHelpers::SignalData < void(bool, const QString &, const QString &) > (6, 2, QMC::AccessPublic,
            QMetaType::Void,
        {
            {
                {QMetaType::Bool, 7}, {QMetaType::QString, 5}, {QMetaType::QString, 8},
            }
        }),
        // Slot 'cancel'
        QtMocHelpers::SlotData < void() > (9, 2, QMC::AccessPublic, QMetaType::Void),
        // Slot 'run'
        QtMocHelpers::SlotData < void() > (10, 2, QMC::AccessPublic, QMetaType::Void),
    };
    QtMocHelpers::UintData qt_properties{
    };
    QtMocHelpers::UintData qt_enums{
    };
    return QtMocHelpers::metaObjectData<XuExportWorker, qt_meta_tag_ZN14XuExportWorkerE_t>(
        QMC::MetaObjectFlag{}, qt_stringData,
        qt_methods, qt_properties, qt_enums);
}

Q_CONSTINIT const QMetaObject XuExportWorker::staticMetaObject = {
    {
        QMetaObject::SuperData::link<QObject::staticMetaObject>(),
        qt_staticMetaObjectStaticContent<qt_meta_tag_ZN14XuExportWorkerE_t>.stringdata,
        qt_staticMetaObjectStaticContent<qt_meta_tag_ZN14XuExportWorkerE_t>.data,
        qt_static_metacall,
        nullptr,
        qt_staticMetaObjectRelocatingContent<qt_meta_tag_ZN14XuExportWorkerE_t>.metaTypes,
        nullptr
    }
};

void XuExportWorker::qt_static_metacall(QObject* _o, QMetaObject::Call _c, int _id, void** _a)
{
    auto* _t = static_cast<XuExportWorker*>(_o);
    if (_c == QMetaObject::InvokeMetaMethod)
    {
        switch (_id)
        {
        case 0: _t->progress((*reinterpret_cast<std::add_pointer_t<int>>(_a[1])),
                             (*reinterpret_cast<std::add_pointer_t<int>>(_a[2])),
                             (*reinterpret_cast<std::add_pointer_t<QString>>(_a[3])));
            break;
        case 1: _t->finished((*reinterpret_cast<std::add_pointer_t<bool>>(_a[1])),
                             (*reinterpret_cast<std::add_pointer_t<QString>>(_a[2])),
                             (*reinterpret_cast<std::add_pointer_t<QString>>(_a[3])));
            break;
        case 2: _t->cancel();
            break;
        case 3: _t->run();
            break;
        default: ;
        }
    }
    if (_c == QMetaObject::IndexOfMethod)
    {
        if (QtMocHelpers::indexOfMethod < void(XuExportWorker:: *)(int
        ,
 int
        ,
        const QString&

        
        )
        >
        (_a, &XuExportWorker::progress, 0)
        )
        return;
        if (QtMocHelpers::indexOfMethod < void(XuExportWorker:: *)(bool
        ,
        const QString&

        
        ,
        const QString&

        
        )
        >
        (_a, &XuExportWorker::finished, 1)
        )
        return;
    }
}

const QMetaObject* XuExportWorker::metaObject() const
{
    return QObject::d_ptr->metaObject ? QObject::d_ptr->dynamicMetaObject() : &staticMetaObject;
}

void* XuExportWorker::qt_metacast(const char* _clname)
{
    if (!_clname) return nullptr;
    if (!strcmp(_clname, qt_staticMetaObjectStaticContent<qt_meta_tag_ZN14XuExportWorkerE_t>.strings))
        return static_cast<void*>(this);
    return QObject::qt_metacast(_clname);
}

int XuExportWorker::qt_metacall(QMetaObject::Call _c, int _id, void** _a)
{
    _id = QObject::qt_metacall(_c, _id, _a);
    if (_id < 0)
        return _id;
    if (_c == QMetaObject::InvokeMetaMethod)
    {
        if (_id < 4)
            qt_static_metacall(this, _c, _id, _a);
        _id -= 4;
    }
    if (_c == QMetaObject::RegisterMethodArgumentMetaType)
    {
        if (_id < 4)
            *reinterpret_cast<QMetaType*>(_a[0]) = QMetaType();
        _id -= 4;
    }
    return _id;
}

// SIGNAL 0
void XuExportWorker::progress(int _t1, int _t2, const QString& _t3)
{
    QMetaObject::activate<void>(this, &staticMetaObject, 0, nullptr, _t1, _t2, _t3);
}

// SIGNAL 1
void XuExportWorker::finished(bool _t1, const QString& _t2, const QString& _t3)
{
    QMetaObject::activate<void>(this, &staticMetaObject, 1, nullptr, _t1, _t2, _t3);
}

QT_WARNING_POP
