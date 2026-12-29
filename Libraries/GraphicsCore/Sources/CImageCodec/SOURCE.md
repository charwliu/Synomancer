# Raster codec sources

Only CImageCodec.h is exported. The C adapters consume bounded in-memory inputs.
All codec sources are built into CImageCodec for macOS and iOS. Deflate uses
the SDK zlib. No external codec installation is needed.

- [OpenJPEG 2.5.4](https://github.com/uclouvain/openjpeg/archive/refs/tags/v2.5.4.tar.gz)
  SHA-256 a695fbe19c0165f295a8531b1e4e855cd94d0875d2f88ec4b61080677e27188a.
  The openjpeg/ directory contains the default OPENJPEG_SRCS library C files,
  headers, CMake-generated opj_config.h and opj_config_private.h for Darwin
  (BUILD_CODEC=OFF, BUILD_SHARED_LIBS=OFF), and LICENSE. No command-line
  tools or file-backed streams are used by the adapter. Includes upstream
  backports 91d08b11a72764f6d199f32fa0c1b1abd4edc2ad (j2k.c) and
  839936aa33eb8899bbbd80fda02796bb65068951 (pi.c).
  Local change in jp2.c: reject palettes with more than four columns before
  expanding a single component into multiple full-size image planes.
- stb_image.h 2.30 moved unchanged from EBook/CBookRaster. See the license
  at the end of the file. Used for PNG, GIF, BMP and JPEG header inspection.
- [libjpeg-turbo 3.2.2](https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.2.2/libjpeg-turbo-3.2.2.tar.gz)
  SHA-256 6d47c2b56790451c118a7a5d6a905c7a0f0ca51ba7adeaf5321f576d95ed385a.
  This software is based in part on the work of the Independent JPEG Group.
  See jpeg/README.ijg and jpeg/LICENSE.md. Selected the jpeg-static CMake
  target sources with WITH_SIMD, WITH_TURBOJPEG and ENABLE_SHARED disabled,
  plus their headers and generated jconfig.h, jconfigint.h and jversion.h.
  Included C templates use .inc with matching include directives to keep
  SwiftPM from compiling them separately. Both encoder and decoder objects
  are needed by LibTIFF’s JPEG codec.
- [libwebp 1.6.0](https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz)
  SHA-256 e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564.
  Decoder, demuxer, common utilities, decoder DSP for scalar, ARM and x86.
  WEBP_USE_THREAD protects concurrent DSP initialization.
  See webp/COPYING, webp/PATENTS and webp/AUTHORS.
- [LibTIFF 4.7.2](https://download.osgeo.org/libtiff/tiff-4.7.2.tar.gz)
  SHA-256 672bd7d10aee4606171afb864f3570b83340f6a33e2c186dc0512f7145ffdf6a.
  libtiff C sources and headers, excluding Windows and disabled codecs.
  Generated tif_config.h, tiffconf.h and tiffvers.h with CMake on 64-bit
  little-endian Darwin. Enabled JPEG_SUPPORT, OJPEG_SUPPORT and
  HAVE_JPEGTURBO_DUAL_MODE_8_12 in the generated headers. LERC, JBIG,
  libdeflate, LZMA, WebP and Zstandard remain disabled. See tiff/LICENSE.md.
- [Little CMS 2.20](https://downloads.sourceforge.net/project/lcms/lcms/2.20/lcms2-2.20.tar.gz)
  SHA-256 18ff5504fa9cc8a2b1f3591180d90ead16c8a2ea78e530523b46eab70e1ca6b9.
  C sources, private header and public headers together in lcms/.
  See lcms/LICENSE.

The default frame index is zero. GIF, animated WebP and APNG reconstruct
the selected canvas without retaining an array of decoded frames. Each
TIFF directory has independent dimensions, orientation and color metadata.
Limits are 48 MiB of input, 32 million pixels, 32768 pixels per edge, 4096
frames and 256 million cumulative canvas pixels per animation request.

Little CMS converts RGB, gray and CMYK ICC profiles up to 4 MiB to sRGB
using relative colorimetric intent. CMYK JPEG (including Adobe inversion
and YCCK) and four-channel 8/16-bit separated TIFF use native ink samples.
Without a usable profile, conventional CMYK uses multiplicative ink-to-RGB
conversion. Other samples default to sRGB.
