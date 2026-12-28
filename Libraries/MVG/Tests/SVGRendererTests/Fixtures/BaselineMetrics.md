# BaselineMetrics.ttf

This synthetic test font uses two original polygon outlines mapped to `A` and `水`.
The em is 1000 units. The horizontal font ascender, descender and x-height are
800, −200 and 500 units. The vertical advance of both glyphs is 1000 units.

The font was built with fontTools FontBuilder and a synthetic OpenType BASE 1.0
table. Both axes use format 1 coordinates and distinct `DFLT`, `hani` and `latn`
records. The horizontal Latin `hang` coordinate is 700. The vertical Latin
`hang` and `romn` coordinates are 710 and 250. The vertical Han `ideo` and
`idtp` coordinates are 125 and 875. The inset edges distinguish the table
coordinates from the synthesized em edges. The comparisons use explicit SVG
positions independently of the parser and renderer.
