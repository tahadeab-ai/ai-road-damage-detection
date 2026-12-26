import 'package:hive_flutter/hive_flutter.dart';
import 'package:flutter/material.dart';
import 'package:road_guard_mobile/settings_screen.dart';
import 'package:road_guard_mobile/core/localization/app_localizations.dart';
import 'dart:typed_data';
import 'package:road_guard_mobile/features/detection/data/datasources/tflite_engine.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:road_guard_mobile/core/services/github_update_service.dart';
import 'package:road_guard_mobile/core/services/model_store.dart';

Map release(String tag,
        {String asset = 'road.apk',
        bool draft = false,
        bool preview = false,
        String host = 'github.com'}) =>
    {
      'tag_name': tag,
      'draft': draft,
      'prerelease': preview,
      'assets': [
        {
          'name': asset,
          'browser_download_url':
              'https://$host/tahadeab-ai/ai-road-damage-detection/releases/download/$tag/$asset'
        }
      ]
    };

void main() {
  test('installed version matches release metadata', () {
    expect(File('pubspec.yaml').readAsLinesSync(),
        contains('version: $appVersion+8'));
  });

  testWidgets('settings reflects the build flag and model state in both themes',
      (tester) async {
    final preferences =
        await Hive.openBox<String>('updates', bytes: Uint8List(0));
    addTearDown(preferences.close);
    final previous = AppStrings.currentLanguage;
    addTearDown(() => AppStrings.currentLanguage = previous);
    AppStrings.currentLanguage = AppLanguage.english;
    for (final brightness in Brightness.values) {
      await tester.pumpWidget(MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: const SettingsScreen(modelReady: true, fallback: false)));
      await tester.pumpAndSettle();
      expect(find.text('Check for Updates'),
          GitHubUpdateService.enabled ? findsOneWidget : findsNothing);
      expect(find.text('Ready offline'), findsOneWidget);
      expect(find.text('$appVersion • Apache-2.0'), findsOneWidget);
    }
  });

  test('backup input preserves RGB planes, scale and opposite corners', () {
    final rgb = Int8List(512 * 512 * 3)
      ..setAll(0, [-128, 0, 127])
      ..last = -128;
    const plane = 640 * 640;
    final output = Float32List(plane * 3);
    TfliteEngine.prepareBackupInput(rgb, output);
    expect(output.first, 0);
    expect(output[plane], closeTo(128 / 255, 1e-6));
    expect(output[2 * plane], 1);
    expect(output.last, 0);
  });
  test('only stable newer releases with same-repository APK links qualify', () {
    expect(
        GitHubUpdateService.select([
          null,
          {},
          release('v2.5.0'),
          release('v1.12.4'),
          release('v3.0.0', draft: true),
          release('v3.0.0', preview: true),
          release('v3.0.0-beta'),
          release('v03.0.0'),
          release('3.0.0'),
          release('v3.0.0', asset: 'app.apk.sha256'),
          release('v3.0.0', host: 'github.com.example.org'),
        ]),
        isNull);
  });
  test('numeric ordering, skip and subsequent releases', () {
    final releases = [release('v2.10.0'), release('v2.9.9')];
    expect(GitHubUpdateService.select(releases)?.tag, 'v2.10.0');
    expect(GitHubUpdateService.select(releases, skipped: 'v2.10.0'), isNull);
    releases.add(release('v3.0.0'));
    expect(GitHubUpdateService.select(releases, skipped: 'v2.10.0')?.tag,
        'v3.0.0');
  });
  test(
      'disabled builds never make requests, enabled builds surface HTTP errors',
      () async {
    var calls = 0;
    final result =
        GitHubUpdateService().check(client: MockClient((request) async {
      calls++;
      expect(request.url.host, 'api.github.com');
      return http.Response('', 403);
    }));
    if (GitHubUpdateService.enabled) {
      await expectLater(result, throwsA(isA<http.ClientException>()));
      expect(calls, 1);
    } else {
      expect(await result, isNull);
      expect(calls, 0);
    }
  });
  test('registry backup rejects same-length corruption', () {
    final data = File('assets/models/yolo11n_int8.tflite').readAsBytesSync();
    ModelStore.verify(data);
    data[42] ^= 1;
    expect(() => ModelStore.verify(data), throwsFormatException);
  });
}
