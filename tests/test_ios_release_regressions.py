"""Release packaging checks. Runtime regressions live in VoiceTypeTests and
in test_shared_transcript_store_runtime.py; avoid asserting exact Swift UI code shapes.
"""
import json
import plistlib
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def plist(path):
    with (ROOT / path).open('rb') as stream:
        return plistlib.load(stream)


def test_app_and_keyboard_share_versions_and_the_app_does_not_run_in_the_background():
    app = plist('VoiceType/Info.plist')
    keyboard = plist('VoiceTypeKeyboard/Info.plist')
    for key in ('CFBundleShortVersionString', 'CFBundleVersion'):
        assert app[key] == keyboard[key]
    assert 'UIBackgroundModes' not in app
    assert 'NSSupportsLiveActivities' not in app
    assert not (ROOT / 'VoiceTypeLiveActivity').exists()
    assert 'microphone' in app['NSMicrophoneUsageDescription'].lower()
    assert not app.get('NSAppTransportSecurity', {}).get('NSAllowsArbitraryLoads', False)


def test_keyboard_has_shared_container_and_correct_extension_permissions():
    app_group = plist('VoiceType/VoiceType.entitlements')['com.apple.security.application-groups']
    keyboard_group = plist('VoiceTypeKeyboard/VoiceTypeKeyboard.entitlements')['com.apple.security.application-groups']
    assert app_group == keyboard_group == ['group.com.kyleqi.voicetype']
    extension = plist('VoiceTypeKeyboard/Info.plist')['NSExtension']
    assert extension['NSExtensionPointIdentifier'] == 'com.apple.keyboard-service'
    assert extension['NSExtensionAttributes']['RequestsOpenAccess'] is True


def test_keyboard_does_not_bypass_extension_api_restrictions():
    source = (ROOT / 'VoiceTypeKeyboard/KeyboardViewController.swift').read_text()
    for forbidden in ('sharedApplication', 'NSClassFromString', 'unsafeBitCast', 'openURLThroughApplicationRuntime', 'openURLThroughResponderChain'):
        assert forbidden not in source
    assert 'advanceToNextInputMode' in source or 'handleInputModeList' in source


def test_local_storekit_catalog_matches_consumable_credit_products():
    catalog = json.loads((ROOT / 'StoreKit/Products.storekit').read_text())
    products = catalog['products']
    expected = {
        'com.kyleqi.voicetype.credits.small': '0.99',
        'com.kyleqi.voicetype.credits.medium': '4.99',
        'com.kyleqi.voicetype.credits.large': '19.99',
    }
    assert len(products) == len(expected)
    assert {p['productID']: p['displayPrice'] for p in products} == expected
    assert all(p['type'] == 'Consumable' for p in products)


def test_privacy_manifests_do_not_declare_tracking():
    for path in ('VoiceType/PrivacyInfo.xcprivacy', 'VoiceTypeKeyboard/PrivacyInfo.xcprivacy'):
        manifest = plist(path)
        assert manifest['NSPrivacyTracking'] is False
        for api in manifest.get('NSPrivacyAccessedAPITypes', []):
            assert api['NSPrivacyAccessedAPITypeReasons']


FILE_TIMESTAMP_API = re.compile(
    r'\b(?:creationDate|modificationDate|contentModificationDate|fileModificationDate'
    r'|creationDateKey|contentModificationDateKey|attributeModificationDateKey'
    r'|NSFileCreationDate|NSFileModificationDate)\b'
    r'|\b(?:stat|fstat|lstat|fstatat|getattrlist|getattrlistbulk|fgetattrlist|getattrlistat)\s*\('
)


def target_source_paths(target):
    lines = (ROOT / 'project.yml').read_text().splitlines()
    start = lines.index(f'  {target}:')
    paths, in_sources = [], False
    for line in lines[start + 1:]:
        if line.startswith('  ') and not line.startswith('   '):
            break
        if line.startswith('    ') and not line.startswith('     '):
            in_sources = line.strip() == 'sources:'
            continue
        match = re.match(r'\s+- path: (\S+)$', line)
        if in_sources and match:
            paths.append(ROOT / match.group(1))
    return paths


def target_code_files(target):
    for path in target_source_paths(target):
        candidates = [path] if path.is_file() else sorted(path.rglob('*'))
        for candidate in candidates:
            if candidate.suffix in ('.swift', '.m', '.c'):
                yield candidate


def declared_api_categories(manifest_path):
    return {api['NSPrivacyAccessedAPIType'] for api in plist(manifest_path).get('NSPrivacyAccessedAPITypes', [])}


def manifest_missing_file_timestamp(target, manifest_path):
    users = [str(f.relative_to(ROOT)) for f in target_code_files(target) if FILE_TIMESTAMP_API.search(f.read_text())]
    if users and 'NSPrivacyAccessedAPICategoryFileTimestamp' not in declared_api_categories(manifest_path):
        return users
    return []


def test_targets_that_read_file_timestamps_declare_the_file_timestamp_api():
    for target, manifest_path in (
        ('VoiceType', 'VoiceType/PrivacyInfo.xcprivacy'),
        ('VoiceTypeKeyboard', 'VoiceTypeKeyboard/PrivacyInfo.xcprivacy'),
    ):
        assert list(target_code_files(target))
        assert manifest_missing_file_timestamp(target, manifest_path) == [], target
        for api in plist(manifest_path).get('NSPrivacyAccessedAPITypes', []):
            if api['NSPrivacyAccessedAPIType'] == 'NSPrivacyAccessedAPICategoryFileTimestamp':
                assert api['NSPrivacyAccessedAPITypeReasons'] == ['C617.1']


def test_resizable_ipad_declares_all_multitasking_orientations():
    app = plist('VoiceType/Info.plist')
    if not app.get('UIRequiresFullScreen', False):
        orientations = app.get('UISupportedInterfaceOrientations~ipad', app['UISupportedInterfaceOrientations'])
        assert set(orientations) == {
            'UIInterfaceOrientationPortrait',
            'UIInterfaceOrientationPortraitUpsideDown',
            'UIInterfaceOrientationLandscapeLeft',
            'UIInterfaceOrientationLandscapeRight',
        }
