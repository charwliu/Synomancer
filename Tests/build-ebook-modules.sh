# Sourced by standalone swiftc test runners. Compile the same module boundaries
# as SwiftPM for the runner's SDK, including when cross-compiling for simctl.
build_reader_module() {
    local out="$1" package="$2" module="$3"
    shift 3
    local file source_dir="$module" sources=()
    if [[ "$module" == SVGHBRenderer ]]; then source_dir=SVGSystemRenderer; fi
    while IFS= read -r file; do
        sources+=("$file")
    done < <(find "Libraries/$package/Sources/$source_dir" -type f -name '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 6 "$@" -parse-as-library -package-name "$package" -module-name "$module" \
        -I "$out" -emit-module -emit-module-path "$out/$module.swiftmodule" \
        -emit-library -static "${sources[@]}" -o "$out/lib$module.a"
}

# Mirror the GraphicsCore package's Clang targets for standalone swiftc builds.
build_reader_hb_dependencies() {
    local out="$1" root="$PWD/Libraries/GraphicsCore/Sources" module
    shift
    local flags=(-O2)
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -target) flags+=(-target "$2"); shift ;;
            -sdk) flags+=(-isysroot "$2"); shift ;;
        esac
        shift
    done
    for module in CHarfBuzz CTextBoundary; do
        mkdir -p "$out/$module"
        printf 'module %s { header "%s" export * }\n' "$module" "$root/$module/include/$module.h" \
            > "$out/$module/module.modulemap"
    done
    local raster="$PWD/Libraries/EBook/Sources/CBookRaster"
    mkdir -p "$out/CBookRaster"
    printf 'module CBookRaster { header "%s" export * }\n' "$raster/include/BookRaster.h" > "$out/CBookRaster/module.modulemap"
    xcrun clang "${flags[@]}" -I "$raster/include" -c "$raster/BookRaster.c" -o "$out/CBookRaster.o"
    xcrun clang++ "${flags[@]}" -std=c++17 -I "$root/CHarfBuzz/include" \
        -c "$root/CHarfBuzz/upstream/harfbuzz.cc" -o "$out/CHarfBuzz.o"
    xcrun clang "${flags[@]}" -I "$root/CTextBoundary/include" \
        -c "$root/CTextBoundary/Boundary.c" -o "$out/CTextBoundary.o"
}

build_ebook_modules() {
    local out="$1" module
    shift
    mkdir -p "$out"
    build_reader_hb_dependencies "$out" "$@"
    ebook_flags=(-I "$out" "$out/CHarfBuzz.o" "$out/CTextBoundary.o" "$out/CBookRaster.o" -lc++ -licucore)
    local package
    for module in GraphicsCore GraphicsCoreCG GraphicsCoreHB GraphicsCoreHBCG CSS SwiftMathCore SwiftMath SVG SVGHBText SVGHBRenderer; do
        case "$module" in
            GraphicsCore*) package=GraphicsCore ;;
            SwiftMath*) package=SwiftMath ;;
            SVG*) package=SVG ;;
            *) package="$module" ;;
        esac
        build_reader_module "$out" "$package" "$module" "$@"
        ebook_flags+=("$out/lib$module.a")
    done
    for module in BookCompression PublicationCore EBookStyles EPUBCore KindleCore KindleKF8 KindleMOBI EBookLayout EBook EBookRenderer EBookSystemRenderer; do
        build_reader_module "$out" EBook "$module" "$@"
        ebook_flags+=("$out/lib$module.a")
    done
}
