' 徐某 ASCII 图集常量（VB.NET 版）。
' 数据来源：shared/atlas_base64.txt（3391 字节二进制 blob 的 base64 编码），由脚本自动转写，请勿手改。
' 图集布局 = 95×32 字节字符蒙版 + 95 字节字符顺序 + 256 字节亮度查找表 = 3391 字节；
' 所有语言版本必须内嵌同一份数据，才能保证跨平台逐像素一致（SPEC 第 2 节）。

Namespace XuMouAscii.Engine
    ''' <summary>图集常量：4524 字符 base64 文本，运行时解码后校验长度为 3391。</summary>
    Friend NotInheritable Class AtlasData
        ' 私有构造：纯常量容器，禁止实例化（VB 里 NotInheritable + 私有构造 = 静态类）。
        Private Sub New()
        End Sub

        ' 常量表达式拼接：VB 编译器在编译期就把这些字符串接成一个 4524 字符的字面量，运行时零开销。
        Friend Const Base64 As String =
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACclggCKKRCAAAAAAABBA" &
            "AAAAAAAAAAAAAAAAAAAAAAAAABAQAAAAAAAAACAAK42A8CuNgPAAACAAAAAAAA" &
            "AQEAAHOXAACg1wAAfa0AAAgMAAAAAAAAAQEAAAAAAAAAAAACBAQDAAAAAGi6uo" &
            "45ZmZNAAAAAAIEBAMAAAAAAAAAAAAAAAABAQEBAAAAABUVFRXd3d3dFhYWFgAA" &
            "AAABAQEBAAAAAACAnwcAs+AJAAAAAAAPFgAAyfkLAGmHBAAAAAAAAAMBBgMAAO" &
            "XoQyaSdPrzAAAwUgADAAABAAIDAAAAAAABAgAAAAAAAauzBgCO/x4YhtUFlqwf" &
            "AAAAAAAAAwIAAD5OABvW6jfGbVDruAgAqgAAAQABAQACAAAAAAAAAACJeFStwK" &
            "lv9paEUcUKCQUNAAAAAAEBAAEAAAAAAAAAAAAAAAA7Ozs7yMjIyDU1NTXU1NTU" &
            "AAAAAAAAAAAAAAAAAGN8BADH9wsABgwAACYvAAPF/BkATP8nS7KnAW5sAAAAAA" &
            "ABg5sAADjiwRAAA7roAB7PxFX4nABxdAABAAACAQB2nAAAp98AAJbKAACOwwAA" &
            "jsYAACo9AACTvwAAbZEAAQIAAAIAdqwAmvdYzN0UAKTnPAAAcv+ABABRkwADAA" &
            "AAAAAAA1x9AwCLxgC53eq5ZrfVZgCKxQAELz8EAAAAAABNcwClpbagcvv/mLK5" &
            "xLQKWYAGAAEAAAEAAAEAAAAATeomEU7mAABO5wcBTucGAE7nBgBO5wcBTuYAAE" &
            "3qJhHwagAEhdYAAhH1QQEAobgAASv5IgIAx54EAVD9AQAH0xAi51QAAONVAQPk" &
            "VQAC5FUAAuRVAQPkVQAA41UQIudUAIq+AACKvgAAir4AAIq+AACKvgAAir4AAI" &
            "q+AACKvgADATj+BACnwgAW+DwAgdIABedfAF7sBwHfhgAE9iEBAhmZygEAS+AA" &
            "AUvuAAELztQBJN9+AVPmAABJ4gMZmMwAAAAAAJdtq6T/7Vrr+3UANvlsAwD/dw" &
            "AHpUkAAwAAAAAASvgyA92EAEH7FAF34QAAd+MAAEL/GAEE4YsAAE77ORTijAAA" &
            "Sf8iAgDghgQBr7kEAa26AgDbhABD+h4S3oYAAJrFJAO7hQAAyIYBxOYmAXDiSA" &
            "AAvo0BBL6DAACcxCMAAQIARgAAHIcRHD2LltRPx8nirf+uhf+mRiOmAAAAAAAA" &
            "AACCAgBW/ycA2PNyJP+RxZDRIff/VQB8oAYBAAAAAAAAAIGob6nNsOyRbWunMn" &
            "J2qEB7frZDS01vKQAAAABwZF9wjdjxjQCPxwAEm84EAJnNAACYywAAoNYAADdK" &
            "AE3IoyMpdtzgAAAz/wdty+MD/a0bAG4WABbZbQIMqU0AAAAAABWa2cXM62p//0" &
            "oAAP9KAADg6mp/JajawwAAAABtbWtbt7e//wAAXPwFCOybAF/+GADfnQBp/x8B" &
            "SEwAAAAAAACnHQSY/y8H+PsvBOP+GQ/w/7fN/1OuXlwAAAAAVTEAAvaOAAXqhw" &
            "AF7IgABeyIAQbqgwAA5fTa3E1hZmdFAAAu/iQC2+WOWP9S8euCAMftCgCXwgAA" &
            "pdEBADhIACgCAxF+AAA8di1ONnSW30CbstqC5JWJ4P9cN/9bEQZZAAACAKwiAI" &
            "7gv27/E+X/Rh7m/lTvn27/pREAkgAAAQAAAAAAk3K3kP/Sf//8LwDj+ywI4/8y" &
            "BPanHgOWAAAAAFsWCFr/bED/4qmT2pnI0X1zqbVMeSYnUYAAAFUpAgIadQUAXe" &
            "YLALfXCgCr2goArtcMBKroAQC/8bmi8CyLjzEAAFBrtrWke2llyewAAIbgCAST" &
            "4gYCkeIAAJHjSCrVqgl+GwA6/0sV4/zk3jj+SBUh/TQAJ/8tAAzjx5MAKYyRAC" &
            "m2uwDDxkMA6WEA1Pro1jrsjzoA4mUAAvF0AgCkTgAAAAAATLvSn/+eLVnX7Ioi" &
            "AF7L/GYsbf/I1MdtAAAAAAVxnJq0+Jqh/00AAO8XBAXwFwME/2IAAK7/wscBV5" &
            "eAAAAAAE7F1X//nHn/3QAAq9oAAK//mnz/Ys3SbgAAAABRBgBC7BABwN8IALT7" &
            "4d/27Wlg094AALHsEwTBUQUAQgSCzgUAX6oEhoFeAobK8gQAX+gDAGfnADmQ9D" &
            "rj4d/jAEZYBcT58xJzZPIPAE75DgRU+A8ATfYH2+v/3mdjXGYAAAAAuLurqZKJ" &
            "6v8AL/hJH+9kAOX/i5Otp7q5AAAAAAAAAAA3v9N59Xc9+fyRgvL2bF5J/IopTE" &
            "PC0rsAAAAAAAAAAIfL0oR0M1T/EW2L8PGTXvD/T3D/ltKLhQAAAAC1v5gEW6vt" &
            "AwBg6QEDb+oBBG/qBQBg5gBkq/1lxr+3xi0AADK2AAHD7xAa9v89T//piJrHje" &
            "HkZTL/9xYDVkkAcGRgcI3X8Y0AjsYABJrNBAOZzQMAj8YAtuj5tm1jX22XBQBp" &
            "/zEC5OmBOP972LS3F+b/OQDC0QCL9TkBuEUAAo+dlHuFkMj+AABl+QgEdvkGBH" &
            "H5AAB8/7mZ8pdnmWABUmVtbfffurz6XQAA7saVl+/EkpT4ZwAA/3wECFkqAAFc" &
            "bGw1/6Cv+P0gAMT/Lhjp/9jjv/xhKAD/KgAEXBQCAdWHAD8/0ybUrqarj1psvA" &
            "AAy1hcsJywsrgxzUcjAKDSXm9nI/iOx/DUAADU2Q8CmdkOAJ7VABjw/bjjvF5r" &
            "PwAwk5td8b+n/94AAK2wAQR9swABfukKAMLq3c3yIYOKKFsiATT/sgCX7Pwdgb" &
            "jClna6RO6pyQDL+dYAWv9JAAhYbW1oWre3y/8AAK7RAGT/JRn9bwDAwAAA/+jc" &
            "3FljZ2eImpU/j2+v9gAAOf8+wPyhJWqS5QAAAOeilMfpm5x3H7YnAQX/JgAA85" &
            "TYoP3Rev//LwDj/C0I5P8xBPG2IQOkVgUATv9TL/+Q4MywA+D6ECfu/ErPspfw" &
            "/ysT+UgAAD8EAAaiAAMh73Dd4Pn/ZSDs3AAD4eUAF+//rsn/X79nY/uVof23AA" &
            "DTgwMCqIsAAK3WCh7x9OTp0hvcvgAAb/CqKoiEJOfI5ecoAC7/AABs/wA5/3M0" &
            "6GMA//+uvIuKnZpPvLy3/Y1J++QAAN/dAArr/4Wz/oDZlNoAAADtBAEOowhaUA" &
            "FI//0pqbbXf/VRldn+LGj/+t3i/ocVGMsXAAA0EXycmtLtm637JAAAwwCAicQA" &
            "f+v9LwCgzPbC9glnmHO2LAIG/0MAAP0xHbT9QNS/9ujEAPW26Cr/MKzztiUMsg" &
            "IMW0sAjv/VQuqh2eVcYOfnMJfq6vT5/BYQjvAAACxRWw8AWP8cbf/zTvpg8e2i" &
            "APDJ0Ar3M+ym/x9K/1sRAE/FjAB/0ihPT4zF9K+ms5qbrpyjiI3s7etqYUxu0w" &
            "kAJH2Vmpr81bq+9kEAAPHm0XsxPH//AAAA8qSTz9ebm2sOO5WcjfS8lLr/TQAA" &
            "x//OWQdYzf8AAAPu177Z7YWZfSage8ii/9F5/f05AK7/JgC0/2Jj//vazW3/Lw" &
            "AAtiQCBrYmAAL/KAoA87Txyv+7SfH/MACo/CIAwf+GjfyLwLVKADmMnIHwoZP/" &
            "SgAA+MHXqPl6Te3/EQCy1s+k9RR+kjckiIon67O97d0AAOj/X1bolNe87gAALv" &
            "+9w/immY1JAFxtajH/oL7z/QAE//+iusL7r/9j/AaF+v8nGf1bEABGKpKcWOyp" &
            "e/PkABHoqE7v1+nvSXP/JgDH3Lmx7BuHjCRSZW1t9965u/lfAADs27y+8qxmaf" &
            "llAAD0897gUmJmZxxIBVZlvxP56PPb/LOOX9vYvanq763M1ukhkIxWDz8tXG1t" &
            "Qf+er/z7AAD1/8Lf3f5+euX6BQDQ/8LN7VtrXR0+mJxp8o1y+P87Au6I//2tur" &
            "Ow5/8AANnwtaLvMIyRO4fCphf1SduY5CPkder/fArN6XujVBTy+Nhp2P+XxXRh" &
            "SLH0te+s0o/5k5cAtf/vggCaxfYqtmXc7/r0wDjWLgBfzsy2/0pC//dKSv/ctK" &
            "5W9IJjOOm6s/PyIhXPptLOnSBgLictXzp+LF4iPTs+ITwrKltcXXwvfXIoKXt3" &
            "dm1UP2M3dUxZV3huTVVqdGZzQ29IaTF6ZWFsVkl5SkZQJURPTlozaFhkUTJxQU" &
            "drNEtANVNwYjY5UjBFI0I4JiRnAAAAAAAAAAAAAAAAAAAAAAAAAAEBAQEBAQEB" &
            "AgICAgQEBAUFBQUFBQUFBQUFBQYHCAgICAkJCQkJCQoKCgoKCgoKCwsLCwsLDA" &
            "wNDg8QEBAQEBUVFhYWFhgYGRoaHB0eHh8gICAhISIlJSYoKSssLS4xMjI1NTY4" &
            "Ojs7PT9AQEBBREVHSUpLTk5OT1BTVFRVVVVVV1lZWVlZWVlZWVpbW1xcXV1dXl" &
            "5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5e" &
            "Xl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXg=="
    End Class
End Namespace
