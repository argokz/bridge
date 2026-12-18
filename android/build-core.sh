#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
NDK=${ANDROID_NDK_HOME:-$(ls -d "$HOME"/Android/Sdk/ndk/* | sort -V | tail -1)}
TC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
cargo build --locked -q -p mostik-core --lib --features ffi
cargo run --locked -q -p mostik-core --features cli --bin uniffi-bindgen -- \
  generate --library target/debug/libmostik_core.so --language kotlin --out-dir android/app/src/main/kotlin --no-format
for target in ${MOSTIK_TARGETS:-aarch64-linux-android}; do
    case "$target" in
        aarch64-linux-android) abi=arm64-v8a; compiler=aarch64-linux-android;;
        x86_64-linux-android) abi=x86_64; compiler=x86_64-linux-android;;
        armv7-linux-androideabi) abi=armeabi-v7a; compiler=armv7a-linux-androideabi;;
        *) echo "Неизвестная архитектура $target" >&2; exit 1;;
    esac
    key=${target//-/_}
    export "CC_$key=$TC/${compiler}26-clang" "AR_$key=$TC/llvm-ar" "CARGO_TARGET_${key^^}_LINKER=$TC/${compiler}26-clang"
    cargo build --locked --release -p mostik-core --lib --features ffi --target "$target"
    install -Dm755 "target/$target/release/libmostik_core.so" "android/app/src/main/jniLibs/$abi/libmostik_core.so"
done
