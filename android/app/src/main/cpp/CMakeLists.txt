cmake_minimum_required(VERSION 3.10.2)

project(panelshift_core)

# Strip non-dynamic symbol tables and optimize release builds
set(CMAKE_CXX_FLAGS_RELEASE "${CMAKE_CXX_FLAGS_RELEASE} -O3 -s")

# 1. Point OpenCV_DIR to the jni folder where OpenCVConfig.cmake resides
set(OpenCV_DIR "C:/deps/opencv_android/sdk/native/jni")

# 2. Find OpenCV package required for compilation
find_package(OpenCV REQUIRED COMPONENTS core imgproc dnn)

# 3. Explicitly include OpenCV header search directories
include_directories(${OpenCV_INCLUDE_DIRS})

# Add your native C++ source file (residing in the same folder as CMakeLists.txt)
add_library(
        panelshift_core
        SHARED
        panelshift_core.cpp
        panel_layout_align.cpp
        panel_overlap_carve.cpp
        panel_bubble_fusion.cpp
        panel_postprocess.h
        panelshift_internal.h
        panel_layout_align.h
        panel_overlap_carve.h
        panel_bubble_fusion.h
        panel_irregular_order.cpp
        panel_irregular_order.h
        panel_border_trim.cpp
        panel_border_trim.h
        panel_bubble_crop.cpp
        panel_bubble_crop.h
)

# Find Android system libraries needed for logging and bitmap manipulation
find_library(
        log-lib
        log
)

find_library(
        bitmap-lib
        jnigraphics
)

# Link OpenCV modules and Android system libraries
target_link_libraries(
        panelshift_core
        ${OpenCV_LIBS}
        ${log-lib}
        ${bitmap-lib}
)