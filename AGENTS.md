# Synomancer contributor guidelines

## Layout

- `Applications/Synomancer/`: SwiftUI app, actor-owned services, stores and SwiftData models.
- `Libraries/`: local packages and historical adapters. KernStride provides local inference.
  Build the device speech library from the adjacent KernStride checkout before an iPad device build.
- `Tests/`: standalone Swift regression executables, Python build runners and numerical fixtures.
- `Scripts/` and `Tools/`: build patches and offline model preparation tools.
- `docs/`: feature setup, supported formats and validation instructions.
- `.build/`: local dependencies, build products, generated fixtures and test output; never commit it.

## Build and validation

Use `python3 Scripts/build.py mac` or `python3 Scripts/build.py ipad` for Release builds.
Install from the corresponding `.build/LastSuccess/<target>/latest/Synomancer.app`.
Reuse stable per-task build directories. Use the managed runner for disposable QA
outputs and keep only the latest successful result per task. Never sweep unrelated
folders in `.build`. Keep Xcode derived data in `.build/DerivedData`
and package checkouts in `.build/SourcePackages`. Preserve pinned package versions unless
upgrading them is part of the task. Signing teams and credentials are local configuration.

Choose focused checks from the affected feature documentation. Common commands after building:

```sh
python3 Tests/run-swiftdata-tests.py
bash Tests/run-kernstride-tests.sh
bash Tests/run-translation-conversation-tests.sh
```

Run device speech tests sequentially. GPU tests require Metal;
missing hardware, unavailable downloads and skipped cases are limitations, not passes.
Clearly distinguish synthetic fixtures from full-model inference. Inspect generated media
when changing image behavior, and keep actual-model regressions for protocol/numerical changes.

## Implementation

Use four-space Swift indentation and the surrounding naming/style conventions. Keep model and
cache ownership inside the existing actors. Preserve serialization of chat/image GPU work,
cancellation cleanup, token accounting and immediate restart behavior. Do not replace native
Swift/KernStride inference with a Python runtime or external inference server.

SwiftData migration and model discovery must preserve existing conversations. Never erase a
database to recover from an open/migration failure. Keep upstream licenses and adaptation notes.

## Public repository hygiene

Before committing, inspect the staged paths and diff; run both `git diff --check` and
`git diff --cached --check`. Stage explicit paths and preserve unrelated local changes.
Use concise commit subjects that cover the affected components.

Do not commit private `.env` files, signing teams/profiles, Keychain exports, API/HF tokens,
SSH keys, personal filesystem paths, model weights, databases, recordings, generated media,
build caches, acceptance logs or raw validation output. Use generic paths and environment
variables in examples. Keep runtime secrets in the established Keychain/in-memory flows.
Small intentional synthetic source fixtures are allowed; downloaded assets remain local.

`.gitignore` does not remove files already tracked by Git. Audit the staged tree and the
history being published for sensitive data and generated artifacts before a push. When a
history rewrite is authorized, create a local backup, rewrite in an isolated repository,
verify the cleaned tree/history, and push with an explicit `--force-with-lease` expectation.
Never publish backups or private audit reports. Check the remote branch after pushing.
