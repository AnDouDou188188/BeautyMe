cmake_minimum_required(VERSION 3.5.0)
project(beautyme)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
set(LIBYUV_DIR ${NATIVERENDER_ROOT_PATH}/third_party/libyuv)
set(OPENCV_DIR ${NATIVERENDER_ROOT_PATH}/third_party/opencv)
set(ONNXRT_DIR ${NATIVERENDER_ROOT_PATH}/third_party/onnxruntime)

include_directories(
    ${NATIVERENDER_ROOT_PATH}
    ${LIBYUV_DIR}/include
    ${LIBYUV_DIR}/include/libyuv
    ${LIBYUV_DIR}
    ${OPENCV_DIR}/include/opencv5
    ${ONNXRT_DIR}/include
)

# ─────────────── libyuv ───────────────
file(GLOB LIBYUV_RAW ${LIBYUV_DIR}/source/*.cc)
set(LIBYUV_SOURCES "")
foreach(src ${LIBYUV_RAW})
    get_filename_component(fname ${src} NAME)
    if(fname MATCHES "mips|msa|sve|lsx|lasx|rvv|x86|_win|_gcc|_jpeg|mjpeg")
    else()
        list(APPEND LIBYUV_SOURCES ${src})
    endif()
endforeach()

add_library(yuv STATIC ${LIBYUV_SOURCES})
target_include_directories(yuv PRIVATE ${LIBYUV_DIR} ${LIBYUV_DIR}/include ${LIBYUV_DIR}/include/libyuv)
# ★ -O3：libyuv 像素循环为主，O3 相比 O2 提升 5~10%（每帧多趟缩放/转换的绝对热点）
target_compile_options(yuv PRIVATE -O3 -std=c++17 -DLIBYUV_NEON)
target_link_libraries(yuv PRIVATE libhilog_ndk.z.so)

# ─────────────── libface.so（人脸 AI 独立动态库）───────────────
# 仅 FaceNet.cpp：SCRFD 检测 + 106 关键点 + 性别年龄 + 几何颜值评分。
# 运行时由 libentry.so 内 FaceBridge dlopen，避免 entry 模块加载期
# 依赖 libonnxruntime.so 的重定位问题。
add_library(face SHARED
    FaceNet.cpp
)
target_include_directories(face PRIVATE
    ${NATIVERENDER_ROOT_PATH}
    ${OPENCV_DIR}/include/opencv5
    ${ONNXRT_DIR}/include
)
target_link_libraries(face PRIVATE
    ${OPENCV_DIR}/lib/libopencv_imgproc.a
    ${OPENCV_DIR}/lib/libopencv_core.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libtegra_hal.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libkleidicv_hal.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libkleidicv.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libkleidicv_thread.a
    ${NATIVERENDER_ROOT_PATH}/../../../libs/arm64-v8a/libonnxruntime.so
    libhilog_ndk.z.so
    pthread
)
target_compile_options(face PRIVATE -O2 -std=c++17)

# ─────────────── 主库 ───────────────
add_library(entry SHARED
    napi_init.cpp
    FaceBridge.cpp
    yuv_pipeline.cpp
    beauty_ops.cpp
    celeb_db.cpp
)

target_link_libraries(entry PUBLIC
    yuv
    ${OPENCV_DIR}/lib/libopencv_imgproc.a
    ${OPENCV_DIR}/lib/libopencv_core.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libtegra_hal.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libkleidicv_hal.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libkleidicv.a
    ${OPENCV_DIR}/lib/opencv5/3rdparty/libkleidicv_thread.a
    libace_napi.z.so
    libhilog_ndk.z.so
    libohimage.so
    libimage_receiver.so
    libnative_buffer.so
    libnative_window.so
    pthread
)

target_compile_options(entry PRIVATE -O3 -std=c++17)
