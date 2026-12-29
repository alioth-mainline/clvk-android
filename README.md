# clvk-android

Build script for cross-compiling [`kpet/clvk`](https://github.com/kpet/clvk) (OpenCL 3.0 over Vulkan with in-process `clspv` compiler) into a standalone `libclvk.so` for Android `arm64-v8a` (used as the GPU compute backend behind `hardware/mainline/xiaomi/camera/opencl` on Mesa Turnip / Adreno A650).

## Requirements

- Linux x86_64 host with ~35 GB free disk space and 16+ GB RAM
- Packages: `git cmake ninja-build python3 curl unzip build-essential`

## Build

```bash
git clone https://github.com/alioth-mainline/clvk-android.git
cd clvk-android
./build.sh
```

`build.sh` automatically:
1. Downloads Android NDK `r27c` (or uses your existing `$ANDROID_NDK` if set).
2. Clones `kpet/clvk` and fetches `clspv` + `LLVM` shallowly.
3. Configures `SONAME=libclvk.so`, `-DANDROID_STL=c++_static`, and `-DCLVK_CLSPV_ONLINE_COMPILER=1`.
4. Builds and strips `out/libclvk.so`.
