# Sourced by standalone swiftc test runners. Compile the same module boundaries
# as SwiftPM for the runner's SDK, including when cross-compiling for simctl.
build_swiftebook_modules() {
    local out="$1" module
    shift
    mkdir -p "$out"
    swiftebook_flags=(-I "$out")
    for module in BookCompression PublicationCore EBookStyles EPUBCore KindleCore KindleKF8 KindleMOBI EBookLayout SwiftEBook EBookSystemRenderer EBookRenderer; do
        xcrun swiftc -swift-version 6 "$@" -parse-as-library -package-name SwiftEBook -module-name "$module" \
            -I "$out" -emit-module -emit-module-path "$out/$module.swiftmodule" \
            -emit-library -static Libraries/SwiftEBook/Sources/"$module"/*.swift \
            -o "$out/lib$module.a"
        swiftebook_flags+=("$out/lib$module.a")
    done
}
