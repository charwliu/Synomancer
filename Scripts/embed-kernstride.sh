#!/bin/bash
set -euo pipefail
[[ "$PLATFORM_NAME" == macosx ]] || exit 0
build="$KS_BUILD"
stage=$(mktemp -d "$TEMP_DIR/ks.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
frameworks="$stage/Frameworks"
helpers="$stage/Helpers"
mkdir -p "$frameworks" "$helpers"
cp "$build/libks_chat.dylib" "$frameworks/"
cp "$build/kernstride" "$build/ks_speech_worker" "$helpers/"
tool="$helpers/kernstride"
for path in $(otool -l "$tool" | awk '/cmd LC_RPATH/{getline;getline;print $2}'); do
    install_name_tool -delete_rpath "$path" "$tool"
done
install_name_tool -add_rpath '@executable_path/../Frameworks' "$tool"
for lib in c++/libc++.1.dylib c++/libc++abi.1.dylib unwind/libunwind.1.dylib; do
    cp -L "$KS_LLVM_ROOT/lib/$lib" "$frameworks/"
done
for file in "$tool" "$helpers/ks_speech_worker" "$frameworks"/lib{ks_chat,c++.1,c++abi.1,unwind.1}.dylib; do
    codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$file"
done
mkdir -p "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH" "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
cp "$frameworks"/* "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/"
cp "$helpers"/* "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/"
