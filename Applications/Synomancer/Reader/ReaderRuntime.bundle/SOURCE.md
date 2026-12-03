# Reader runtime sources

- Foliate-js is from revision `78914aef4466eb960965702401634c2cb348e9b1`. The copied modules retain the MIT license. The paginator accepts a `reader-columns` attribute for explicit one- or two-column layout. The two-column layout falls back to one column below 540 CSS pixels on the reading axis.
- The fixed-layout renderer reports the publication section for each loaded page and updates its active section when navigating within a spread. Synomancer uses these section IDs to resolve selections and extract the text of a fixed-layout page.
- Synomancer handles single-finger page swipes for both layout engines in `synomancer-reader.js`. The paginator exposes its reading direction and writing axis to the shared handler.
- The upstream `vendor/zip.js` and `vendor/fflate.js` are the bundled subsets corresponding to the upstream lockfile. Their zip.js 2.8.22 and fflate 0.8.2 licenses accompany the respective bundles.
- `index.html` and `synomancer-reader.js` provide Synomancer's reader bootstrap, archive limits, publication isolation and native message protocol.
