# Adobe Source Han collections

The iOS package includes the three original OpenType collections supplied
from the local font library. They are unmodified. See OFL.txt and the
copyright and license fields in each collection.

| File | Version | Faces | SHA-256 |
| --- | --- | ---: | --- |
| SourceHanSans.ttc | 2.005 | 45 | 1382ea173f57af2ef9de32b41ce24d9c33fe69b8f4f2eae7cf05e64a4efd8aef |
| SourceHanSerif.ttc | 2.003 | 35 | ec4bb0925499e1a71bc5829e8b5235ae14cbe7f956c1d9f3e9424f8f8d91820d |
| SourceHanMono.ttc | 1.002 | 70 | 0c192448de90848f11eb8336876883a9a36dc65b8965e489600cfcc7a67358c1 |

Use Git LFS to check out the collections before building or archiving
the app. Each resource must start with the four bytes `ttcf`. The reader
maps the collections as read-only data and shares one mapping across
the faces in each file. No system font registration is required.
