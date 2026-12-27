#!/usr/bin/env bash
# One process per file, scale and backend. Keep reference pixels and text local.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --package-path Libraries/PDFMVGRenderer -c release --product PDFBench --jobs 5
bench=Libraries/PDFMVGRenderer/.build/release/PDFBench
out=.build/PDFReplayQA
status=0
if [[ ! -d output/pdf ]] || ! compgen -G "output/pdf/*.pdf" >/dev/null; then
    echo "Missing output/pdf/*.pdf" >&2
    exit 1
fi
if [[ $# == 0 ]]; then set -- all; fi
for file in output/pdf/*.pdf; do
    for scale in 1 2; do
        dir="$out/$(basename "$file")/$scale"
        mkdir -p "$dir"
        shasum -a 256 "$file" >"$dir/source.sha256"
        for backend in quartz mvg; do
            "$bench" "$backend" "$file" "$scale" "$@" "$dir" >"$dir/$backend.log" || { if [[ "$backend" == quartz ]]; then exit 1; fi; status=1; }
            shasum -c "$dir/source.sha256"
        done
    done
done
python3 Tests/pdf-replay-report.py "$out"
exit "$status"
