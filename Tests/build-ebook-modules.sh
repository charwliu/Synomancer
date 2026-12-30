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
    for module in CHarfBuzz CTextBoundary CImageCodec; do
        mkdir -p "$out/$module"
        printf 'module %s { header "%s" export * }\n' "$module" "$root/$module/include/$module.h" \
            > "$out/$module/module.modulemap"
    done
    local codec="$root/CImageCodec" objects
    objects=$(mktemp -d "$out/CImageCodec/objects.XXXXXX")
    (cd "$objects" && xcrun clang "${flags[@]}" -DWEBP_USE_THREAD -I "$codec/include" -I "$codec/webp" -I "$codec/lcms" -I "$codec/tiff" -I "$codec/jpeg" \
        -c "$codec"/*.c "$codec"/webp/src/{dec,demux,dsp,utils}/*.c "$codec"/{lcms,tiff,jpeg,jpeg/wrapper,openjpeg}/*.c &&
        xcrun libtool -static -o ../../libCImageCodec.a ./*.o && rm -- ./*.o)
    rmdir "$objects"
    xcrun clang++ "${flags[@]}" -std=c++17 -DHAVE_CORETEXT -I "$root/CHarfBuzz/include" \
        -c "$root/CHarfBuzz/GraphicsHarfBuzz.cc" -o "$out/CHarfBuzz.o"
    xcrun clang "${flags[@]}" -I "$root/CTextBoundary/include" \
        -c "$root/CTextBoundary/Boundary.c" -o "$out/CTextBoundary.o"
}

build_ebook_modules() {
    local out="$1" module
    shift
    mkdir -p "$out"
    build_reader_hb_dependencies "$out" "$@"
    ebook_flags=(-I "$out" "$out/CHarfBuzz.o" "$out/CTextBoundary.o" "$out/libCImageCodec.a" -lz -lc++ -licucore -framework CoreText -framework CoreGraphics)
    local package
    for module in GraphicsCore GraphicsCoreCG GraphicsCoreHB GraphicsCoreHBCG CSS SwiftMathCore SwiftMath SVG SVGHBText; do
        case "$module" in
            GraphicsCore*) package=GraphicsCore ;;
            SwiftMath*) package=SwiftMath ;;
            SVG*) package=SVG ;;
            *) package="$module" ;;
        esac
        if [[ $module == GraphicsCoreHB ]]; then
            build_reader_module "$out" "$package" "$module" "$@" -D AppleFontAccess
        else
            build_reader_module "$out" "$package" "$module" "$@"
        fi
        ebook_flags+=("$out/lib$module.a")
    done
    cat > "$out/MVGResources.swift" <<'SWIFT'
import Foundation
extension Bundle { static var module: Bundle { .main } }
SWIFT
    build_reader_module "$out" MVG MVG "$@" "$out/MVGResources.swift"
    ebook_flags+=("$out/libMVG.a")
    for module in SVGRenderer MVGCG; do
        build_reader_module "$out" MVG "$module" "$@"
        ebook_flags+=("$out/lib$module.a")
    done
    for module in BookCompression PublicationCore EBookStyles EPUBCore KindleCore KindleKF8 KindleMOBI EBookLayout EBook EBookRendering EBookSystemRenderer; do
        build_reader_module "$out" EBook "$module" "$@"
        ebook_flags+=("$out/lib$module.a")
    done
}
