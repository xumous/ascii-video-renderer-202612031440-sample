package com.xumou.ascii;

/**
 * 徐某 ASCII 图集数据（与 Qt / Python / C# / Java Swing 各版本逐字节相同，请勿手改）。
 * <p>
 * 知识点：图集是一段 3391 字节的二进制 blob，用 base64 编码后内嵌在源码里，避免额外资源文件
 * 在打包/解包时被压缩变形。布局（详见 shared/ascii_atlas.json）：
 * 1. 前 95×4×8 = 3040 字节：95 个可打印 ASCII（32~126）各自 4×8 的 alpha 蒙版；
 * 2. 接着 95 字节：按墨量（coverage）升序排列的字符顺序表；
 * 3. 最后 256 字节：亮度 0~255 → 字符序号的查找表。
 * 这份数据来自 shared/AtlasData.java（由 shared/emit_atlas.py 一致生成），
 * 所有平台共用同一份，才能做到跨平台“逐像素一致”的字符画。
 */
public final class AtlasData {
    /**
     * 3391 字节图集的 base64 文本；Java 端启动时解码并校验长度。
     */
    public static final String BASE64 =
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACclggCKKRCAAAAAAABBAAAAAAAAAAAAAAA" +
                    "AAAAAAAAAAABAQAAAAAAAAACAAK42A8CuNgPAAACAAAAAAAAAQEAAHOXAACg1wAAfa0AAAgMAAAA" +
                    "AAAAAQEAAAAAAAAAAAACBAQDAAAAAGi6uo45ZmZNAAAAAAIEBAMAAAAAAAAAAAAAAAABAQEBAAAA" +
                    "ABUVFRXd3d3dFhYWFgAAAAABAQEBAAAAAACAnwcAs+AJAAAAAAAPFgAAyfkLAGmHBAAAAAAAAAMB" +
                    "BgMAAOXoQyaSdPrzAAAwUgADAAABAAIDAAAAAAABAgAAAAAAAauzBgCO/x4YhtUFlqwfAAAAAAAA" +
                    "AwIAAD5OABvW6jfGbVDruAgAqgAAAQABAQACAAAAAAAAAACJeFStwKlv9paEUcUKCQUNAAAAAAEB" +
                    "AAEAAAAAAAAAAAAAAAA7Ozs7yMjIyDU1NTXU1NTUAAAAAAAAAAAAAAAAAGN8BADH9wsABgwAACYv" +
                    "AAPF/BkATP8nS7KnAW5sAAAAAAABg5sAADjiwRAAA7roAB7PxFX4nABxdAABAAACAQB2nAAAp98A" +
                    "AJbKAACOwwAAjsYAACo9AACTvwAAbZEAAQIAAAIAdqwAmvdYzN0UAKTnPAAAcv+ABABRkwADAAAA" +
                    "AAAAA1x9AwCLxgC53eq5ZrfVZgCKxQAELz8EAAAAAABNcwClpbagcvv/mLK5xLQKWYAGAAEAAAEA" +
                    "AAEAAAAATeomEU7mAABO5wcBTucGAE7nBgBO5wcBTuYAAE3qJhHwagAEhdYAAhH1QQEAobgAASv5" +
                    "IgIAx54EAVD9AQAH0xAi51QAAONVAQPkVQAC5FUAAuRVAQPkVQAA41UQIudUAIq+AACKvgAAir4A" +
                    "AIq+AACKvgAAir4AAIq+AACKvgADATj+BACnwgAW+DwAgdIABedfAF7sBwHfhgAE9iEBAhmZygEA" +
                    "S+AAAUvuAAELztQBJN9+AVPmAABJ4gMZmMwAAAAAAJdtq6T/7Vrr+3UANvlsAwD/dwAHpUkAAwAA" +
                    "AAAASvgyA92EAEH7FAF34QAAd+MAAEL/GAEE4YsAAE77ORTijAAASf8iAgDghgQBr7kEAa26AgDb" +
                    "hABD+h4S3oYAAJrFJAO7hQAAyIYBxOYmAXDiSAAAvo0BBL6DAACcxCMAAQIARgAAHIcRHD2LltRP" +
                    "x8nirf+uhf+mRiOmAAAAAAAAAACCAgBW/ycA2PNyJP+RxZDRIff/VQB8oAYBAAAAAAAAAIGob6nN" +
                    "sOyRbWunMnJ2qEB7frZDS01vKQAAAABwZF9wjdjxjQCPxwAEm84EAJnNAACYywAAoNYAADdKAE3I" +
                    "oyMpdtzgAAAz/wdty+MD/a0bAG4WABbZbQIMqU0AAAAAABWa2cXM62p//0oAAP9KAADg6mp/Jaja" +
                    "wwAAAABtbWtbt7e//wAAXPwFCOybAF/+GADfnQBp/x8BSEwAAAAAAACnHQSY/y8H+PsvBOP+GQ/w" +
                    "/7fN/1OuXlwAAAAAVTEAAvaOAAXqhwAF7IgABeyIAQbqgwAA5fTa3E1hZmdFAAAu/iQC2+WOWP9S" +
                    "8euCAMftCgCXwgAApdEBADhIACgCAxF+AAA8di1ONnSW30CbstqC5JWJ4P9cN/9bEQZZAAACAKwi" +
                    "AI7gv27/E+X/Rh7m/lTvn27/pREAkgAAAQAAAAAAk3K3kP/Sf//8LwDj+ywI4/8yBPanHgOWAAAA" +
                    "AFsWCFr/bED/4qmT2pnI0X1zqbVMeSYnUYAAAFUpAgIadQUAXeYLALfXCgCr2goArtcMBKroAQC/" +
                    "8bmi8CyLjzEAAFBrtrWke2llyewAAIbgCAST4gYCkeIAAJHjSCrVqgl+GwA6/0sV4/zk3jj+SBUh" +
                    "/TQAJ/8tAAzjx5MAKYyRACm2uwDDxkMA6WEA1Pro1jrsjzoA4mUAAvF0AgCkTgAAAAAATLvSn/+e" +
                    "LVnX7IoiAF7L/GYsbf/I1MdtAAAAAAVxnJq0+Jqh/00AAO8XBAXwFwME/2IAAK7/wscBV5eAAAAA" +
                    "AE7F1X//nHn/3QAAq9oAAK//mnz/Ys3SbgAAAABRBgBC7BABwN8IALT74d/27Wlg094AALHsEwTB" +
                    "UQUAQgSCzgUAX6oEhoFeAobK8gQAX+gDAGfnADmQ9Drj4d/jAEZYBcT58xJzZPIPAE75DgRU+A8A" +
                    "TfYH2+v/3mdjXGYAAAAAuLurqZKJ6v8AL/hJH+9kAOX/i5Otp7q5AAAAAAAAAAA3v9N59Xc9+fyR" +
                    "gvL2bF5J/IopTEPC0rsAAAAAAAAAAIfL0oR0M1T/EW2L8PGTXvD/T3D/ltKLhQAAAAC1v5gEW6vt" +
                    "AwBg6QEDb+oBBG/qBQBg5gBkq/1lxr+3xi0AADK2AAHD7xAa9v89T//piJrHjeHkZTL/9xYDVkkA" +
                    "cGRgcI3X8Y0AjsYABJrNBAOZzQMAj8YAtuj5tm1jX22XBQBp/zEC5OmBOP972LS3F+b/OQDC0QCL" +
                    "9TkBuEUAAo+dlHuFkMj+AABl+QgEdvkGBHH5AAB8/7mZ8pdnmWABUmVtbfffurz6XQAA7saVl+/E" +
                    "kpT4ZwAA/3wECFkqAAFcbGw1/6Cv+P0gAMT/Lhjp/9jjv/xhKAD/KgAEXBQCAdWHAD8/0ybUrqar" +
                    "j1psvAAAy1hcsJywsrgxzUcjAKDSXm9nI/iOx/DUAADU2Q8CmdkOAJ7VABjw/bjjvF5rPwAwk5td" +
                    "8b+n/94AAK2wAQR9swABfukKAMLq3c3yIYOKKFsiATT/sgCX7PwdgbjClna6RO6pyQDL+dYAWv9J" +
                    "AAhYbW1oWre3y/8AAK7RAGT/JRn9bwDAwAAA/+jc3FljZ2eImpU/j2+v9gAAOf8+wPyhJWqS5QAA" +
                    "AOeilMfpm5x3H7YnAQX/JgAA85TYoP3Rev//LwDj/C0I5P8xBPG2IQOkVgUATv9TL/+Q4MywA+D6" +
                    "ECfu/ErPspfw/ysT+UgAAD8EAAaiAAMh73Dd4Pn/ZSDs3AAD4eUAF+//rsn/X79nY/uVof23AADT" +
                    "gwMCqIsAAK3WCh7x9OTp0hvcvgAAb/CqKoiEJOfI5ecoAC7/AABs/wA5/3M06GMA//+uvIuKnZpP" +
                    "vLy3/Y1J++QAAN/dAArr/4Wz/oDZlNoAAADtBAEOowhaUAFI//0pqbbXf/VRldn+LGj/+t3i/ocV" +
                    "GMsXAAA0EXycmtLtm637JAAAwwCAicQAf+v9LwCgzPbC9glnmHO2LAIG/0MAAP0xHbT9QNS/9ujE" +
                    "APW26Cr/MKzztiUMsgIMW0sAjv/VQuqh2eVcYOfnMJfq6vT5/BYQjvAAACxRWw8AWP8cbf/zTvpg" +
                    "8e2iAPDJ0Ar3M+ym/x9K/1sRAE/FjAB/0ihPT4zF9K+ms5qbrpyjiI3s7etqYUxu0wkAJH2Vmpr8" +
                    "1bq+9kEAAPHm0XsxPH//AAAA8qSTz9ebm2sOO5WcjfS8lLr/TQAAx//OWQdYzf8AAAPu177Z7YWZ" +
                    "fSage8ii/9F5/f05AK7/JgC0/2Jj//vazW3/LwAAtiQCBrYmAAL/KAoA87Txyv+7SfH/MACo/CIA" +
                    "wf+GjfyLwLVKADmMnIHwoZP/SgAA+MHXqPl6Te3/EQCy1s+k9RR+kjckiIon67O97d0AAOj/X1bo" +
                    "lNe87gAALv+9w/immY1JAFxtajH/oL7z/QAE//+iusL7r/9j/AaF+v8nGf1bEABGKpKcWOype/Pk" +
                    "ABHoqE7v1+nvSXP/JgDH3Lmx7BuHjCRSZW1t9965u/lfAADs27y+8qxmafllAAD0897gUmJmZxxI" +
                    "BVZlvxP56PPb/LOOX9vYvanq763M1ukhkIxWDz8tXG1tQf+er/z7AAD1/8Lf3f5+euX6BQDQ/8LN" +
                    "7VtrXR0+mJxp8o1y+P87Au6I//2turOw5/8AANnwtaLvMIyRO4fCphf1SduY5CPkder/fArN6Xuj" +
                    "VBTy+Nhp2P+XxXRhSLH0te+s0o/5k5cAtf/vggCaxfYqtmXc7/r0wDjWLgBfzsy2/0pC//dKSv/c" +
                    "tK5W9IJjOOm6s/PyIhXPptLOnSBgLictXzp+LF4iPTs+ITwrKltcXXwvfXIoKXt3dm1UP2M3dUxZ" +
                    "V3huTVVqdGZzQ29IaTF6ZWFsVkl5SkZQJURPTlozaFhkUTJxQUdrNEtANVNwYjY5UjBFI0I4JiRn" +
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAEBAQEBAQEBAgICAgQEBAUFBQUFBQUFBQUFBQYHCAgICAkJCQkJ" +
                    "CQoKCgoKCgoKCwsLCwsLDAwNDg8QEBAQEBUVFhYWFhgYGRoaHB0eHh8gICAhISIlJSYoKSssLS4x" +
                    "MjI1NTY4Ojs7PT9AQEBBREVHSUpLTk5OT1BTVFRVVVVVV1lZWVlZWVlZWVpbW1xcXV1dXl5eXl5e" +
                    "Xl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5e" +
                    "Xl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXl5eXg==" +
                    "";

    /**
     * 构造工具类实例没有意义，私有化构造器。
     */
    private AtlasData() {
    }
}
