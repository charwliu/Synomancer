# FontSelection.ttc

This synthetic collection contains six faces made from original polygons with a 1,000-unit em.
`GC Coverage Fixture` has two 400-weight italic faces with disjoint coverage of `A` and `B`,
followed by a 700-weight upright face covering both. The two italics have a 650-unit advance.

The remaining three faces use the standalone family names `Noto Sans SC`, `Noto Sans TC`
and `Noto Sans JP` so the fallback test exercises production family matching. They contain
different polygons for the same `漢カー` character set, with the Japanese face last in the
collection. No Noto outlines or Apple fonts are included in the fixture.
