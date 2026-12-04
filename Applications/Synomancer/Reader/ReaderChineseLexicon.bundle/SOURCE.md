The offline Simplified and Traditional Chinese word frequencies come from
[Jieba v0.42.1, extra_dict/dict.txt.big](https://github.com/fxsjy/jieba/blob/v0.42.1/extra_dict/dict.txt.big).
The MIT license is included in this bundle.

`Scripts/build-reader-chinese-lexicon.py` checks the original SHA-256, retains
Han words with positive frequencies, and stores sorted UTF-8 words with integer
log-frequency costs. No dictionary entries are added from the device or the
user's personal dictionary.

To rebuild with the original dictionary in the current directory:

```sh
python3 Scripts/build-reader-chinese-lexicon.py dict.txt.big \
  Applications/Synomancer/Reader/ReaderChineseLexicon.bundle/Words.v1
```
