# Sourced by standalone swiftc test runners. Compile the same module boundaries
# as SwiftPM for the runner's SDK, including when cross-compiling for simctl.
build_reader_module() {
    local out="$1" package="$2" module="$3"
    shift 3
    xcrun swiftc -swift-version 6 "$@" -parse-as-library -package-name "$package" -module-name "$module" \
        -I "$out" -emit-module -emit-module-path "$out/$module.swiftmodule" \
        -emit-library -static Libraries/"$package"/Sources/"$module"/*.swift -o "$out/lib$module.a"
}

build_ebook_modules() {
    local out="$1" module
    shift
    mkdir -p "$out"
    ebook_flags=(-I "$out")
    build_reader_module "$out" SwiftMath SwiftMath "$@"
    ebook_flags+=("$out/libSwiftMath.a")
    for module in BookCompression PublicationCore EBookStyles EPUBCore KindleCore KindleKF8 KindleMOBI EBookLayout EBook EBookSystemRenderer EBookRenderer; do
        build_reader_module "$out" EBook "$module" "$@"
        ebook_flags+=("$out/lib$module.a")
    done
}
