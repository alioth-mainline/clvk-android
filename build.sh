#!/usr/bin/env bash
set -euo pipefail

# Build libclvk.so (OpenCL 3.0 over Vulkan with in-process clspv compiler)
# for Android arm64-v8a (POCO F3 / alioth_mainline, Mesa Turnip Adreno A650).
#
# Usage:
#   ./build.sh
#
# Optional environment overrides:
#   ANDROID_NDK   Path to an existing Android NDK (r26d or r27c+).
#                 If unset, Android NDK r27c is downloaded into ./ndk/.
#   ANDROID_API   Android API level (default: 31)
#   JOBS          Parallel ninja jobs (default: nproc)
#   WORK_DIR      Working directory for sources & build (default: $PWD/work)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${WORK_DIR:-$SCRIPT_DIR/work}"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/out}"
ANDROID_API="${ANDROID_API:-31}"
JOBS="${JOBS:-$(nproc)}"
NDK_VERSION="r27c"

mkdir -p "$WORK_DIR" "$OUT_DIR"

echo "==> Checking host build prerequisites..."
for tool in git ninja python3 curl unzip tar gcc g++; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: Missing required host tool: $tool" >&2
        echo "Install on Ubuntu/Debian: sudo apt-get install -y git ninja-build python3 curl unzip tar build-essential" >&2
        exit 1
    fi
done

# 0. Ensure CMake >= 3.31 (LLVM main requires CMake 3.31+)
CMAKE_VERSION_MIN="3.31.0"
CMAKE_DL_VERSION="3.31.6"
CMAKE_BIN="$(command -v cmake || true)"
NEED_CMAKE_DL=1
if [ -n "$CMAKE_BIN" ]; then
    CUR_CMAKE="$("$CMAKE_BIN" --version | head -n1 | awk '{print $3}')"
    if [ "$(printf '%s\n%s\n' "$CMAKE_VERSION_MIN" "$CUR_CMAKE" | sort -V | head -n1)" = "$CMAKE_VERSION_MIN" ]; then
        NEED_CMAKE_DL=0
    fi
fi
if [ "$NEED_CMAKE_DL" = "1" ]; then
    CMAKE_DIR="$WORK_DIR/cmake-${CMAKE_DL_VERSION}-linux-x86_64"
    if [ ! -x "$CMAKE_DIR/bin/cmake" ]; then
        CMAKE_TGZ="$WORK_DIR/cmake-${CMAKE_DL_VERSION}-linux-x86_64.tar.gz"
        echo "==> Host CMake < ${CMAKE_VERSION_MIN}; downloading portable CMake ${CMAKE_DL_VERSION}..."
        curl -fSL -o "$CMAKE_TGZ" \
            "https://github.com/Kitware/CMake/releases/download/v${CMAKE_DL_VERSION}/cmake-${CMAKE_DL_VERSION}-linux-x86_64.tar.gz"
        tar -xzf "$CMAKE_TGZ" -C "$WORK_DIR"
        rm -f "$CMAKE_TGZ"
    fi
    CMAKE_BIN="$CMAKE_DIR/bin/cmake"
fi
echo "==> Using CMake: $CMAKE_BIN ($("$CMAKE_BIN" --version | head -n1))"

# 1. Android NDK
if [ -z "${ANDROID_NDK:-}" ]; then
    NDK_DIR="$WORK_DIR/android-ndk-${NDK_VERSION}"
    if [ ! -d "$NDK_DIR" ]; then
        NDK_ZIP="$WORK_DIR/android-ndk-${NDK_VERSION}-linux.zip"
        echo "==> Downloading Android NDK ${NDK_VERSION}..."
        curl -fSL -o "$NDK_ZIP" \
            "https://dl.google.com/android/repository/android-ndk-${NDK_VERSION}-linux.zip"
        echo "==> Extracting Android NDK ${NDK_VERSION}..."
        unzip -q "$NDK_ZIP" -d "$WORK_DIR"
        rm -f "$NDK_ZIP"
    fi
    ANDROID_NDK="$NDK_DIR"
fi
echo "==> Using Android NDK: $ANDROID_NDK"

TOOLCHAIN_FILE="$ANDROID_NDK/build/cmake/android.toolchain.cmake"
SYSROOT_LIB="$ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/${ANDROID_API}"
VULKAN_LIB="${SYSROOT_LIB}/libvulkan.so"
STRIP_BIN="$ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"
READELF_BIN="$ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf"

if [ ! -f "$TOOLCHAIN_FILE" ] || [ ! -f "$VULKAN_LIB" ]; then
    echo "ERROR: Invalid ANDROID_NDK ($ANDROID_NDK) or ANDROID_API ($ANDROID_API)." >&2
    exit 1
fi

# 2. Clone clvk + submodules + LLVM/clspv dependencies
CLVK_DIR="$WORK_DIR/clvk"
if [ ! -d "$CLVK_DIR/.git" ]; then
    echo "==> Cloning kpet/clvk..."
    git clone --depth 1 https://github.com/kpet/clvk.git "$CLVK_DIR"
fi

echo "==> Updating clvk submodules..."
git -C "$CLVK_DIR" submodule update --init --recursive --depth 1

# Fetch up-to-date Khronos Vulkan-Headers (NDK r27c sysroot headers are older
# than what clvk requires, e.g. VK_KHR_shader_fma).
VULKAN_HEADERS_DIR="$WORK_DIR/Vulkan-Headers"
if [ ! -d "$VULKAN_HEADERS_DIR/include/vulkan" ]; then
    echo "==> Cloning KhronosGroup/Vulkan-Headers..."
    git clone --depth 1 https://github.com/KhronosGroup/Vulkan-Headers.git "$VULKAN_HEADERS_DIR"
fi

echo "==> Fetching clspv/LLVM dependencies (shallow)..."
(
    cd "$CLVK_DIR"
    python3 ./external/clspv/utils/fetch_sources.py --deps llvm --shallow
)

# Patch clvk's src/CMakeLists.txt so the shared library is named libclvk.so
# with SONAME=libclvk.so (no .so.1 SOVERSION, avoids colliding with
# /vendor/lib64/libOpenCL.so wrapper on Android).
if ! grep -q "OUTPUT_NAME clvk" "$CLVK_DIR/src/CMakeLists.txt"; then
    echo "==> Setting library OUTPUT_NAME to clvk (SONAME libclvk.so)..."
    python3 - "$CLVK_DIR/src/CMakeLists.txt" <<'PY'
import sys
path = sys.argv[1]
txt = open(path).read()
old = """  set_target_properties(OpenCL PROPERTIES
    VERSION ${PROJECT_VERSION}
    SOVERSION 1)"""
new = """  set_target_properties(OpenCL PROPERTIES
    OUTPUT_NAME clvk)"""
if old not in txt:
    sys.exit("ERROR: Could not find OpenCL set_target_properties block in src/CMakeLists.txt")
txt = txt.replace(old, new, 1)
open(path, "w").write(txt)
PY
fi

# 3. Build architecture-independent libclc bitcode (spirv32/spirv64-unknown-vulkan)
#    natively on the x86_64 host using the exact same LLVM/Clang revision from clspv,
#    because cross-compiling libclc tries to execute arm64 clang/opt on the host.
HOST_LIBCLC_BUILD="$WORK_DIR/build-host-libclc"
HOST_LIBCLC_DIR="$(find "$HOST_LIBCLC_BUILD/lib/clang" -maxdepth 2 -type d -name lib 2>/dev/null | head -n1 || true)"
if [ -z "$HOST_LIBCLC_DIR" ] || [ ! -f "$HOST_LIBCLC_DIR/spirv32-unknown-vulkan/libclc.bc" ] || [ ! -f "$HOST_LIBCLC_DIR/spirv64-unknown-vulkan/libclc.bc" ]; then
    echo "==> Building host libclc bitcode (spirv32/spirv64-unknown-vulkan)..."
    mkdir -p "$HOST_LIBCLC_BUILD"
    "$CMAKE_BIN" -G Ninja \
        -S "$CLVK_DIR/external/clspv/third_party/llvm/llvm" \
        -B "$HOST_LIBCLC_BUILD" \
        -C "$CLVK_DIR/external/clspv/third_party/llvm/libclc/cmake/caches/spirv-vulkan.cmake" \
        -DCMAKE_BUILD_TYPE=Release \
        -DLLVM_ENABLE_PROJECTS=clang \
        -DCLANG_ENABLE_CIR=OFF \
        -DLLVM_TARGETS_TO_BUILD=Native \
        -DLLVM_ENABLE_ASSERTIONS=OFF \
        -DLLVM_INCLUDE_TESTS=OFF \
        -DLLVM_INCLUDE_EXAMPLES=OFF \
        -DLLVM_INCLUDE_BENCHMARKS=OFF \
        -DCLANG_INCLUDE_TESTS=OFF
    ninja -C "$HOST_LIBCLC_BUILD" -j"$JOBS" libclc
    HOST_LIBCLC_DIR="$(find "$HOST_LIBCLC_BUILD/lib/clang" -maxdepth 2 -type d -name lib | head -n1)"
fi
if [ ! -f "$HOST_LIBCLC_DIR/spirv32-unknown-vulkan/libclc.bc" ] || [ ! -f "$HOST_LIBCLC_DIR/spirv64-unknown-vulkan/libclc.bc" ]; then
    echo "ERROR: Host libclc.bc not found under $HOST_LIBCLC_BUILD/lib/clang/*/lib" >&2
    exit 1
fi
echo "==> Using host-built libclc bitcode: $HOST_LIBCLC_DIR"

# 4. Configure CMake (arm64-v8a, static C++ STL, in-process clspv compiler)
BUILD_DIR="$WORK_DIR/build-arm64"
mkdir -p "$BUILD_DIR"

echo "==> Configuring clvk for Android arm64-v8a (API ${ANDROID_API})..."
"$CMAKE_BIN" -G Ninja \
    -S "$CLVK_DIR" \
    -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_EXTENSIONS=OFF \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_FILE" \
    -DANDROID_ABI=arm64-v8a \
    -DANDROID_PLATFORM="android-${ANDROID_API}" \
    -DANDROID_STL=c++_static \
    -DCLVK_VULKAN_IMPLEMENTATION=custom \
    -DVulkan_INCLUDE_DIRS="$VULKAN_HEADERS_DIR/include" \
    -DVulkan_LIBRARIES="$VULKAN_LIB" \
    -DCLVK_CLSPV_ONLINE_COMPILER=1 \
    -DCLSPV_EXTERNAL_LIBCLC_DIR="$HOST_LIBCLC_DIR" \
    -DCLVK_BUILD_TESTS=OFF \
    -DCLVK_ENABLE_ASSERTIONS=OFF \
    -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DCLANG_INCLUDE_TESTS=OFF \
    -DSPIRV_SKIP_TESTS=ON \
    -DSPIRV_SKIP_EXECUTABLES=ON \
    -DCLSPV_BUILD_TESTS=OFF

# 5. Build libclvk.so
echo "==> Building libclvk.so with ${JOBS} jobs (this compiles LLVM + clspv + clvk)..."
ninja -C "$BUILD_DIR" -j"$JOBS" OpenCL

BUILT_SO="$BUILD_DIR/libclvk.so"
if [ ! -f "$BUILT_SO" ]; then
    echo "ERROR: Expected $BUILT_SO not found!" >&2
    exit 1
fi

cp -f "$BUILT_SO" "$OUT_DIR/libclvk.so.unstripped"
"$STRIP_BIN" --strip-unneeded -o "$OUT_DIR/libclvk.so" "$BUILT_SO"

echo ""
echo "==> Build succeeded!"
ls -lh "$OUT_DIR/libclvk.so"
echo "==> ELF dynamic dependencies (should only need libvulkan/liblog/libm/libdl/libc):"
"$READELF_BIN" -d "$OUT_DIR/libclvk.so" | grep -E "SONAME|NEEDED"
echo ""
echo "Output binary: $OUT_DIR/libclvk.so"
echo "Test on device:"
echo "  adb root && adb remount"
echo "  adb push $OUT_DIR/libclvk.so /vendor/lib64/libclvk.so"
echo "  adb shell chcon u:object_r:same_process_hal_file:s0 /vendor/lib64/libclvk.so"
