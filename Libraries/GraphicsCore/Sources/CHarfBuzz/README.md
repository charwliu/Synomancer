HarfBuzz 15.2.0 source subset from https://github.com/harfbuzz/harfbuzz/tree/15.2.0.
SwiftPM compiles the upstream src/harfbuzz.cc amalgamation with HAVE_CORETEXT for installed font access. The Swift bridge requests only the OpenType shaper.
See COPYING for the upstream license.

Source archive SHA-256
`4e0a74d85b38a5ade5e4556e00d07fbfb9fa6b0ef24816949d46518fea89e2df`.
The vendored files are the source dependencies of the amalgamation on Darwin.

Local change in `hb-ot-cff1-table.hh` locates CFF1 supplements after the full
counted array so that an encoding with zero primary codes or ranges can still
provide glyphs through supplemental records.
