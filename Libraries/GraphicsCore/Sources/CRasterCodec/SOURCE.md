# Raster codec sources

Only GCRaster.h is exported. The C adapters consume bounded in-memory inputs.
All codec sources are built into CRasterCodec for macOS and iOS. Deflate uses
the SDK zlib. No external codec installation is needed.

- stb_image.h 2.30 moved unchanged from EBook/CBookRaster. See the license
  at the end of the file. Only PNG, JPEG, GIF and BMP are enabled.
- [libwebp 1.6.0](https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz)
  SHA-256 e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564.
  Decoder, demuxer, common utilities, decoder DSP for scalar, ARM and x86.
  WEBP_USE_THREAD protects concurrent DSP initialization.
  See webp/COPYING, webp/PATENTS and webp/AUTHORS.
- [LibTIFF 4.7.2](https://download.osgeo.org/libtiff/tiff-4.7.2.tar.gz)
  SHA-256 672bd7d10aee4606171afb864f3570b83340f6a33e2c186dc0512f7145ffdf6a.
  libtiff C sources and headers, excluding Windows and disabled codecs.
  Generated tif_config.h, tiffconf.h and tiffvers.h with CMake on 64-bit
  little-endian Darwin, setting jpeg, old-jpeg, lerc, jbig, libdeflate,
  lzma, webp and zstd to OFF. See tiff/LICENSE.md.
- [Little CMS 2.20](https://downloads.sourceforge.net/project/lcms/lcms/2.20/lcms2-2.20.tar.gz)
  SHA-256 18ff5504fa9cc8a2b1f3591180d90ead16c8a2ea78e530523b46eab70e1ca6b9.
  C sources, private header and public headers together in lcms/.
  See lcms/LICENSE.

Only the first frame or directory is used. The maximum input is 48 MiB,
32 million pixels and 32768 pixels per edge. RGB and gray ICC profiles up
to 4 MiB are converted to sRGB using relative colorimetric intent. Missing,
invalid or unsupported profiles leave samples in the default sRGB space.
