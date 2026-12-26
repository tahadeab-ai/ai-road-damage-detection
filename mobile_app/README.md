# VeloPath AI for Android

The Android package is `ai.velopath.roadguard`. Use Flutter 3.29.0 and Java 17 as in mobile CI. Run these commands from `mobile_app/`.

```sh
flutter pub get
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
flutter test --dart-define=ENABLE_GITHUB_UPDATER=false test/github_update_service_test.dart
flutter build apk --release --target-platform android-arm64 --split-per-abi
python3 tool/check_apk.py build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

For GitHub and IzzyOnDroid keep the ARM64 split flag. Flutter 3.29 adds 2000 to the ARM64 version code. The published v2.4.0 APK uses 2007, so its upgrade must use 2008. The separate F-Droid recipe builds without splits to retain code 8 for its own signing and update channel.

Provide the release keystore through `ANDROID_KEYSTORE_PATH`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD`. Without these the local build uses a debug signing key. Never distribute that build as an upgrade. The size budget is 30,000,000 bytes for ARM64. Native libraries are compressed for download and extracted at install time.

Use `--dart-define=ENABLE_GITHUB_UPDATER=false` for F-Droid. The [draft recipe](../docs/fdroid/ai.velopath.roadguard.yml) omits the optional prebuilt Rust library. It needs a matching release tag and F-Droid source and dependency review. The updater accepts stable GitHub releases tagged `vX.Y.Z` with a repository-hosted APK. Publish a single compatible APK per release. Downloads open in the system browser after confirmation. Keep the version in `lib/core/services/github_update_service.dart` synchronized with pubspec.

## Model and privacy

Camera inference uses the bundled model offline. Android uses the system location manager. The system geocoder may use the network for street names. Users can export reports, including coordinates, via the share sheet.

The backup download in Settings uses the pinned URL, size and SHA-256 from [registry model-v1.0.7](https://github.com/tahadeab-ai/edge-modelops-registry/releases/download/model-v1.0.7/ai-road-damage-detection.json). Verify these fields and tensor shapes before changing the pin. The primary model accepts NHWC INT8 at 512 pixels. The backup accepts NCHW Float32 at 640 pixels. Model filenames alone do not identify input types. Test both on hardware before publication.
