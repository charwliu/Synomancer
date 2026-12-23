# Sourced by standalone swiftc test runners. Compile the same module boundaries
# as SwiftPM for the runner's SDK, including when cross-compiling for simctl.
build_reader_module() {
    local out="$1" package="$2" module="$3"
    shift 3
    local file sources=()
    while IFS= read -r file; do
        sources+=("$file")
    done < <(find "Libraries/$package/Sources/$module" -type f -name '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 6 "$@" -parse-as-library -package-name "$package" -module-name "$module" \
        -I "$out" -emit-module -emit-module-path "$out/$module.swiftmodule" \
        -emit-library -static "${sources[@]}" -o "$out/lib$module.a"
}

build_ebook_modules() {
    local out="$1" module
    shift
    mkdir -p "$out"
    ebook_flags=(-I "$out")
    local package
    for module in GraphicsCore GraphicsCoreCG GraphicsCoreCT CSS SwiftMath SVG SVGSystemRenderer; do
        case "$module" in
            GraphicsCore*) package=GraphicsCore ;;
            SVG*) package=SVG ;;
            *) package="$module" ;;
        esac
        build_reader_module "$out" "$package" "$module" "$@"
        ebook_flags+=("$out/lib$module.a")
    done
    for module in BookCompression PublicationCore EBookStyles EPUBCore KindleCore KindleKF8 KindleMOBI EBookLayout EBook EBookSystemRenderer EBookRenderer; do
        build_reader_module "$out" EBook "$module" "$@"
        ebook_flags+=("$out/lib$module.a")
    done
}
