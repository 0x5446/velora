# Contributing to Velora

Thank you for your interest in contributing to **Velora** — 100% on-device voice dictation, polishing, and translation for Apple Silicon!

## Prerequisites

- macOS 14+ (Sonoma or newer) on Apple Silicon (`arm64`)
- Xcode 26+ (Swift 6.3 toolchain)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Building from Source (No Apple Developer Account Required)

Velora defaults to ad-hoc signing (`CODE_SIGN_IDENTITY="-"`) so any external contributor can build and run out of the box:

```bash
git clone https://github.com/0x5446/velora.git
cd velora

# Run Swift package unit tests (fast, no model downloads needed)
cd Velora && swift test && cd ..

# Run Python & localization contract tests
python3 -W error -m unittest -v scripts/finetune/test_v7_pipeline.py
python3 -W error -m unittest -v scripts/test_localization.py

# Generate Xcode project and build Release Velora.app
xcodegen generate
xcodebuild -project Velora.xcodeproj \
  -scheme Velora \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build-xcode \
  -skipPackagePluginValidation \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  build
```

### Optional: Stable macOS Accessibility Grants Across Rebuilds

If you rebuild frequently and want macOS Accessibility permissions to persist across builds, copy `LocalSigning.xcconfig.example` to `LocalSigning.xcconfig` (gitignored) and set your own `DEVELOPMENT_TEAM`:

```bash
cp LocalSigning.xcconfig.example LocalSigning.xcconfig
# Edit LocalSigning.xcconfig with your Apple Team ID, then run:
./scripts/install_mac_app.sh
```

Never commit `LocalSigning.xcconfig` or personal team IDs.

## Privacy & Architecture Invariants

Every pull request must preserve Velora's core guarantees:

1. **100% On-Device Inference**: Dictation, polishing, translation, and voice commands must never make background network requests or send audio/text to cloud APIs.
2. **Zero Screen Recording Permission**: `Apps/VeloraMac/VeloraMacApp.entitlements` and `Info.plist` must never request Screen Recording, Camera, Contacts, or Location permissions.
3. **Bilingual EN / ZH UI**: All new user-facing strings in `Apps/VeloraMac/` should use `MacL10n.tr("...")` with both `en` and `zh-Hans` entries in `Apps/VeloraMac/Localizable.xcstrings` (verified automatically by `scripts/test_localization.py`).
4. **Tests & CI**: Keep `swift test`, `test_localization.py`, and the macOS Release build green in GitHub Actions.

## License

By contributing to Velora, you agree that your contributions will be licensed under the [Apache License 2.0](LICENSE).
