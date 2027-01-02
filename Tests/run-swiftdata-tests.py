#!/usr/bin/env python3
"""Compile standalone SwiftData regression checks."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
sources = [
    *sorted((root / 'Applications/Synomancer/Services/DataService').glob('*.swift')),
    *sorted((root / 'Applications/Synomancer/SwiftData/Models').glob('*.swift')),
    root / 'Applications/Synomancer/Extensions/ModelContext+Extension.swift',
    root / 'Applications/Synomancer/Utilities/Logging.swift',
    root / 'Applications/Synomancer/Models/LanguageModel.swift',
    root / 'Tests/SwiftDataServiceTests.swift',
    root / 'Applications/Synomancer/Services/AssistantMessageContent.swift',
]
with tempfile.TemporaryDirectory(prefix='synomancer-swiftdata-') as scratch:
    executable = Path(scratch) / 'swiftdata-tests'
    subprocess.run([
        'swiftc', '-swift-version', '6', '-parse-as-library',
        '-module-name', 'SynomancerProviderRegression',
        '-target', 'arm64-apple-macos15.0',
        *map(str, sources),
        '-o', str(executable),
    ], check=True, cwd=root)
    subprocess.run([str(executable)], check=True, cwd=root)
    store = str(Path(scratch) / 'providers.store')
    subprocess.run([str(executable), '--seed-providers', store], check=True, cwd=root)
    for _ in range(2):
        subprocess.run([str(executable), '--verify-providers', store], check=True, cwd=root)

    # Seed the actual prior schema in a separate process, then open it with the
    # new schema. In-memory containers cannot exercise this migration path.
    legacy_test = Path(scratch) / 'LegacyWriter.swift'
    test_source = (root / 'Tests/SwiftDataServiceTests.swift').read_text()
    test_source = '\n'.join(line for line in test_source.splitlines()
                            if not any(field in line for field in ('model.providerID = nil', '.mtpStatus',
                                        '.readerCitationData', '.cachedPromptTokens', '.compactedBookTurns')))
    legacy_message = Path(scratch) / 'MessageSD.swift'
    message_source = (root / 'Applications/Synomancer/SwiftData/Models/MessageSD.swift').read_text()
    legacy_message.write_text(message_source.replace('    var mtpStatus: String? = nil\n', '')
                              .replace('    var readerCitationData: Data? = nil\n', '')
                              .replace('    var cachedPromptTokens: Int? = nil\n', '')
                              .replace('    var compactedBookTurns: Int? = nil\n', ''))
    legacy_provider = Path(scratch) / 'LanguageModel.swift'
    legacy_provider.write_text((root / 'Applications/Synomancer/Models/LanguageModel.swift').read_text().replace('case kernstride', 'case mlx'))
    legacy_test.write_text(test_source.replace('.kernstride', '.mlx').replace('.provider', '.modelProvider').replace('"local-folder"', '"mlx-community/local-folder"'))
    legacy_sources = [root / 'Tests/Fixtures/LegacyLanguageModelSD.swift' if path.name == 'LanguageModelSD.swift'
                      else legacy_message if path.name == 'MessageSD.swift'
                      else legacy_provider if path.name == 'LanguageModel.swift'
                      else legacy_test if path.name == 'SwiftDataServiceTests.swift' else path for path in sources]
    legacy_executable = Path(scratch) / 'legacy-writer'
    subprocess.run([
        'swiftc', '-swift-version', '6', '-parse-as-library',
        '-module-name', 'SynomancerProviderRegression',
        '-target', 'arm64-apple-macos15.0',
        *map(str, legacy_sources),
        '-o', str(legacy_executable),
    ], check=True, cwd=root)
    legacy_store = str(Path(scratch) / 'legacy.store')
    subprocess.run([str(legacy_executable), '--seed-providers', legacy_store], check=True, cwd=root)
    for _ in range(2):
        subprocess.run([str(executable), '--verify-providers', legacy_store], check=True, cwd=root)
