# Additional clean files
cmake_minimum_required(VERSION 3.16)

if ("${CONFIG}" STREQUAL "" OR "${CONFIG}" STREQUAL "Release")
    file(REMOVE_RECURSE
            "CMakeFiles\\XuMouAsciiAndroid_autogen.dir\\AutogenUsed.txt"
            "CMakeFiles\\XuMouAsciiAndroid_autogen.dir\\ParseCache.txt"
            "XuMouAsciiAndroid_autogen"
    )
endif ()
