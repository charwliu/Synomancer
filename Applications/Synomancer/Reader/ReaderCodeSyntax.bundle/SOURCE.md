# Highlight.js

The bundled engine contains Highlight.js 11.12.0 and its upstream language grammars from
[the official npm distribution](https://www.npmjs.com/package/highlight.js/v/11.12.0).
The tarball integrity is
`sha512-nbfWpyRMcMrPMmDwJB+dhX/eiaPKtc2RB+0QZskqJ3WjRA/FDS0e9hZrx8EC/lbEv8gXy98FcDbNa/dspAaJMg==`.

To regenerate the engine, run esbuild 0.28.2 on the unpacked package's `lib/index.js`:

```sh
esbuild lib/index.js --bundle --minify --platform=browser --format=iife \
  --global-name=readerHighlight --legal-comments=inline --target=safari17 --outfile=highlight.js
```

Synomancer's `tokens.js` adapter converts the engine's escaped HTML output into UTF-16
ranges. Notes display those ranges in native text views.
