import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:road_guard_mobile/core/constants/app_theme.dart';
import 'package:road_guard_mobile/core/constants/colors.dart';
import 'package:road_guard_mobile/core/localization/app_localizations.dart';
import 'package:road_guard_mobile/core/utils/temporal_filter.dart';
import 'package:road_guard_mobile/features/detection/presentation/bloc/detection_state.dart';
import 'package:road_guard_mobile/features/detection/presentation/widgets/bbox_painter.dart';
import 'package:road_guard_mobile/features/detection/presentation/widgets/camera_hud_overlay.dart';
import 'package:road_guard_mobile/features/telemetry/services/gps_service.dart';

const _captureKey = ValueKey('velopath-cockpit-fixture-capture');
const _fontFamily = 'CairoFixture';

ThemeData _theme(bool dark) {
  final theme = dark ? AppTheme.darkTheme : ThemeData(useMaterial3: true);
  if (!Platform.environment.containsKey('VELOPATH_UI_FIXTURE_DIR')) {
    return theme;
  }
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _fontFamily),
    primaryTextTheme: theme.primaryTextTheme.apply(fontFamily: _fontFamily),
  );
}

Future<void> _capture(WidgetTester tester, String name) async {
  final directory = Platform.environment['VELOPATH_UI_FIXTURE_DIR'];
  if (directory == null) return;
  expect(directory, isNotEmpty);
  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(_captureKey));
  expect(boundary.debugNeedsPaint, isFalse);
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      expect(data, isNotNull);
      final bytes =
          data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      expect(bytes.length, inInclusiveRange(256, 2 * 1024 * 1024));
      final file = File('$directory/$name.png');
      await file.create(exclusive: true);
      await file.writeAsBytes(bytes, flush: true);
    } finally {
      image.dispose();
    }
  });
  expect(tester.takeException(), isNull);
}

Widget _hud(DetectionState state, List<String> calls,
    {bool dark = true,
    ValueNotifier<DetectionState>? liveState,
    ValueNotifier<bool>? hudVisible,
    ValueChanged<int>? onSummaryCount}) {
  Widget content(DetectionState current) => CameraHudOverlay(
        state: current,
        onToggleStreaming: () => calls.add('stream'),
        onPauseInspection: () => calls.add('pause'),
        onToggleMute: () => calls.add('mute'),
        onToggleTorch: () => calls.add('torch'),
        onOpenHistory: () => calls.add('history'),
        onOpenAnalytics: () {
          calls.add('analytics');
          onSummaryCount?.call(current.totalHazardsCount);
        },
        onToggleBenchMode: () => calls.add('bench'),
        onToggleRoadGate: () => calls.add('gate'),
        onCycleSampleTest: () => calls.add('sample'),
      );
  Widget currentHud(DetectionState current) => hudVisible == null
      ? content(current)
      : ValueListenableBuilder<bool>(
          valueListenable: hudVisible,
          builder: (context, visible, child) => visible
              ? content(current)
              : const Center(child: Text('Inspection unavailable fixture')),
        );
  return RepaintBoundary(
    key: _captureKey,
    child: MaterialApp(
      theme: _theme(dark),
      home: Scaffold(
        body: liveState == null
            ? currentHud(state)
            : ValueListenableBuilder<DetectionState>(
                valueListenable: liveState,
                builder: (context, current, child) => currentHud(current),
              ),
      ),
    ),
  );
}

DetectionState _ready() =>
    DetectionState.initial().copyWith(isInitialized: true);

// Official file reporter captures only these fixed fixture stages. The
// workflow reports the validated prefix, never a raw test failure message.
void _staleStage(String stage) {
  // ignore: avoid_print
  print('VELOPATH_STALE_MODAL_STAGE_$stage');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final directory = Platform.environment['VELOPATH_UI_FIXTURE_DIR'];
    if (directory == null) return;
    final path = Platform.environment['VELOPATH_UI_FIXTURE_FONT'];
    expect(path, isNotNull);
    final font = File(path!);
    expect(font.lengthSync(), 599548);
    final loader = FontLoader(_fontFamily);
    final bytes = font.readAsBytesSync();
    loader.addFont(Future.value(
        bytes.buffer.asByteData(bytes.offsetInBytes, bytes.lengthInBytes)));
    await loader.load();
    final icons = FontLoader('MaterialIcons');
    icons.addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });
  group('Widget & CustomPainter Tests', () {
    setUp(() {
      AppLanguageNotifier.instance.setLanguage(AppLanguage.english);
    });
    tearDown(() {
      AppLanguageNotifier.instance.setLanguage(AppLanguage.arabic);
    });

    testWidgets(
        'CameraHudOverlay shows speed and qualified processing estimate, with accessible pause',
        (tester) async {
      final calls = <String>[];
      // A raw FPS sample may precede a completed result; neither it nor
      // initialization can justify the active inspection status.
      await tester.pumpWidget(_hud(_ready().copyWith(fps: 22.5), calls));
      expect(find.text('Waiting for frame result'), findsOneWidget);
      expect(find.text('Inspecting road surface'), findsNothing);
      final state = _ready().copyWith(
        isStreaming: true,
        isRoadDetected: true,
        sceneStatusText: 'ROAD SCANNING',
        inferenceLatencyMs: 14,
        fps: 22.5,
        gpsData: const GpsData(
          latitude: 37.7749,
          longitude: -122.4194,
          speedKmh: 58.0,
          address: 'Synthetic road',
          isGpsLocked: true,
        ),
      );
      await tester.pumpWidget(_hud(state, calls));
      expect(find.text('Waiting for frame result'), findsNothing);
      expect(find.text('Inspecting road surface'), findsOneWidget);
      expect(find.text('58 km/h'), findsOneWidget);
      expect(find.text('14 ms · 22.5 FPS (est.)'), findsOneWidget);
      // A valid accepted result need not have a positive rounded latency.
      await tester
          .pumpWidget(_hud(state.copyWith(inferenceLatencyMs: 0), calls));
      expect(find.text('Inspecting road surface'), findsOneWidget);
      expect(find.text('Waiting for frame result'), findsNothing);
      expect(find.text('Pause inspection'), findsOneWidget);
      final primary = find.byKey(const ValueKey('inspection-stream'));
      expect(tester.getSize(primary).height, greaterThanOrEqualTo(56));
      await tester.tap(primary);
      expect(calls, ['stream']);
      await tester.pumpWidget(_hud(_ready(), calls));
      expect(find.text('Waiting for frame result'), findsOneWidget);
      expect(find.text('Inspecting road surface'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    for (final arabic in [false, true]) {
      for (final dark in [false, true]) {
        testWidgets(
            'Compact 200% inspection layout: ${arabic ? 'Arabic' : 'English'} / ${dark ? 'dark' : 'light'}',
            (tester) async {
          AppLanguageNotifier.instance
              .setLanguage(arabic ? AppLanguage.arabic : AppLanguage.english);
          tester.view.physicalSize = const Size(320, 568);
          tester.view.devicePixelRatio = 1;
          tester.binding.platformDispatcher.textScaleFactorTestValue = 2;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
            tester.binding.platformDispatcher.clearTextScaleFactorTestValue();
          });
          final calls = <String>[];
          await tester.pumpWidget(_hud(_ready(), calls, dark: dark));
          expect(
              find.text(
                  arabic ? 'بانتظار نتيجة الإطار' : 'Waiting for frame result'),
              findsOneWidget);
          expect(
              find.text(
                  arabic ? 'جارٍ فحص سطح الطريق' : 'Inspecting road surface'),
              findsNothing);
          final primary = find.byKey(const ValueKey('inspection-stream'));
          final tools = find.byKey(const ValueKey('inspection-tools'));
          await tester.pumpAndSettle();
          final primaryLabel = find.descendant(
            of: primary,
            matching:
                find.text(arabic ? 'إيقاف الفحص مؤقتًا' : 'Pause inspection'),
          );
          final hud = find.byType(CameraHudOverlay);
          final viewport = tester.getRect(find.byKey(_captureKey));
          final insets = MediaQuery.paddingOf(tester.element(hud));
          final safe = Rect.fromLTRB(
            viewport.left + insets.left + 12,
            viewport.top + insets.top + 12,
            viewport.right - insets.right - 12,
            viewport.bottom - insets.bottom - 12,
          );
          Rect requirePinnedPrimary() {
            expect(primary, findsOneWidget);
            expect(primaryLabel, findsOneWidget);
            expect(
                find.ancestor(of: primary, matching: find.byType(Scrollable)),
                findsNothing);
            final button = tester.getRect(primary);
            final text = tester.getRect(primaryLabel);
            expect(button.height, greaterThanOrEqualTo(56));
            expect(button.left, greaterThanOrEqualTo(safe.left));
            expect(button.top, greaterThanOrEqualTo(safe.top));
            expect(button.right, lessThanOrEqualTo(safe.right));
            expect(button.bottom, lessThanOrEqualTo(safe.bottom));
            expect(text.left, greaterThanOrEqualTo(button.left));
            expect(text.top, greaterThanOrEqualTo(button.top));
            expect(text.right, lessThanOrEqualTo(button.right));
            expect(text.bottom, lessThanOrEqualTo(button.bottom));
            expect(primary.hitTestable(), findsOneWidget);
            expect(primary.hitTestable(at: const Alignment(0, -0.8)),
                findsOneWidget);
            expect(primary.hitTestable(at: const Alignment(0, 0.8)),
                findsOneWidget);
            return button;
          }

          // Capture the initial viewport without scrolling the primary or
          // secondary panel. The whole critical button must already fit.
          final initialPrimary = requirePinnedPrimary();
          expect(
              MediaQuery.textScalerOf(tester.element(primary)).scale(10), 20);
          expect(Directionality.of(tester.element(primary)),
              arabic ? TextDirection.rtl : TextDirection.ltr);
          final label = '${arabic ? 'ar' : 'en'}-${dark ? 'dark' : 'light'}';
          await _capture(tester, '$label-cockpit');
          await tester.tap(primary);
          await tester.pumpAndSettle();
          expect(calls, ['stream']);

          await tester.ensureVisible(tools);
          await tester.pumpAndSettle();
          // Scrolling a secondary panel cannot move or clip the footer.
          expect(requirePinnedPrimary(), initialPrimary);
          expect(tester.getSize(tools).height, greaterThanOrEqualTo(48));
          expect(tools.hitTestable(), findsOneWidget);
          await tester.tap(tools);
          await tester.pumpAndSettle();
          final option = find.byKey(const ValueKey('inspection-option-bench'));
          final modal = find.byType(ListView);
          expect(modal, findsOneWidget);
          final scrollable = find.descendant(
            of: modal,
            matching: find.byType(Scrollable),
          );
          expect(scrollable, findsOneWidget);
          await tester.scrollUntilVisible(option, 80,
              maxScrolls: 20, scrollable: scrollable);
          expect(option, findsOneWidget);
          expect(tester.getSize(option).height, greaterThanOrEqualTo(48));
          expect(Directionality.of(tester.element(option)),
              arabic ? TextDirection.rtl : TextDirection.ltr);
          expect(calls, ['stream']);
          await _capture(tester, '$label-tools');

          // Default widget-test font metrics can make a visible row taller
          // than the modal viewport. Merely finding it does not prove its
          // center is tappable. Center the same row once, then prove the hit.
          await Scrollable.ensureVisible(tester.element(option),
              alignment: 0.5);
          await tester.pumpAndSettle();
          expect(option, findsOneWidget);
          final center = tester.getCenter(option);
          expect(tester.getRect(modal).contains(center), isTrue);
          expect(viewport.contains(center), isTrue);
          expect(option.hitTestable(), findsOneWidget);
          expect(calls, ['stream']);
          await tester.tap(option);
          await tester.pumpAndSettle();
          expect(calls, ['stream', 'bench']);
          expect(tester.takeException(), isNull);
        });
      }
    }

    testWidgets('review action requests explicit pause before opening records',
        (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(_hud(_ready(), calls));
      await tester.tap(find.byKey(const ValueKey('inspection-tools')));
      await tester.pumpAndSettle();
      final history = find.byKey(const ValueKey('inspection-option-history'));
      await tester.scrollUntilVisible(history, 150,
          scrollable: find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ));
      await tester.tap(history);
      await tester.pumpAndSettle();
      expect(calls, ['pause', 'history']);
    });

    testWidgets(
        'stale paused modal still requests explicit pause before review',
        (tester) async {
      final calls = <String>[];
      final live =
          ValueNotifier<DetectionState>(_ready().copyWith(isStreaming: false));
      addTearDown(live.dispose);
      await tester.pumpWidget(_hud(live.value, calls, liveState: live));
      final hud = find.byType(CameraHudOverlay, skipOffstage: false);
      expect(hud, findsOneWidget);
      final hudElement = tester.element(hud);
      expect(tester.widget<CameraHudOverlay>(hud).state.isStreaming, isFalse);
      final tools = find.byKey(const ValueKey('inspection-tools'));
      await tester.ensureVisible(tools);
      await tester.pump();
      expect(tools.hitTestable(), findsOneWidget);
      _staleStage('PAUSED_READY');

      await tester.tap(tools);
      await tester.pumpAndSettle();
      final modal = find.byType(ListView);
      expect(modal, findsOneWidget);
      final modalElement = tester.element(modal);
      expect(calls, isEmpty);
      _staleStage('MODAL_OPEN');

      // Update the same route and HUD element just as a state listener would.
      // Never replace the MaterialApp/Navigator while the old sheet is open.
      live.value = live.value.copyWith(isStreaming: true);
      await tester.pumpAndSettle();
      expect(hud, findsOneWidget);
      expect(identical(tester.element(hud), hudElement), isTrue);
      expect(tester.widget<CameraHudOverlay>(hud).state.isStreaming, isTrue);
      expect(modal, findsOneWidget);
      expect(identical(tester.element(modal), modalElement), isTrue);
      expect(calls, isEmpty);
      _staleStage('SAME_MODAL_STREAMING');

      final analytics =
          find.byKey(const ValueKey('inspection-option-analytics'));
      final scrollable = find.descendant(
        of: modal,
        matching: find.byType(Scrollable),
      );
      expect(scrollable, findsOneWidget);
      await tester.scrollUntilVisible(analytics, 150, scrollable: scrollable);
      await tester.ensureVisible(analytics);
      await tester.pumpAndSettle();
      expect(analytics.hitTestable(), findsOneWidget);
      expect(calls, isEmpty);
      _staleStage('REVIEW_TOUCH_READY');

      await tester.tap(analytics);
      await tester.pumpAndSettle();
      expect(modal, findsNothing);
      expect(calls, ['pause', 'analytics']);
      expect(tester.takeException(), isNull);
      _staleStage('PAUSE_BEFORE_REVIEW');
    });

    testWidgets(
        'retiring the HUD dismisses its sheet and permits a fresh owner',
        (tester) async {
      final calls = <String>[];
      final visible = ValueNotifier<bool>(true);
      addTearDown(visible.dispose);
      await tester.pumpWidget(_hud(_ready(), calls, hudVisible: visible));
      final tools = find.byKey(const ValueKey('inspection-tools'));
      final modal = find.byType(ListView);
      await tester.ensureVisible(tools);
      await tester.pump();
      expect(tools.hitTestable(), findsOneWidget);
      await tester.tap(tools);
      await tester.pumpAndSettle();
      expect(modal, findsOneWidget);
      final oldHud =
          tester.element(find.byType(CameraHudOverlay, skipOffstage: false));

      visible.value = false;
      await tester.pumpAndSettle();
      expect(modal, findsNothing);
      expect(find.text('Inspection unavailable fixture'), findsOneWidget);
      expect(calls, isEmpty);
      expect(oldHud.mounted, isFalse);

      visible.value = true;
      await tester.pumpAndSettle();
      expect(identical(tester.element(find.byType(CameraHudOverlay)), oldHud),
          isFalse);
      await tester.ensureVisible(tools);
      await tester.pump();
      expect(tools.hitTestable(), findsOneWidget);
      await tester.tap(tools);
      await tester.pumpAndSettle();
      final history = find.byKey(const ValueKey('inspection-option-history'));
      await tester.scrollUntilVisible(history, 150,
          scrollable: find.descendant(
            of: modal,
            matching: find.byType(Scrollable),
          ));
      await tester.ensureVisible(history);
      await tester.pumpAndSettle();
      expect(history.hitTestable(), findsOneWidget);
      await tester.tap(history);
      await tester.pumpAndSettle();
      expect(calls, ['pause', 'history']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('retiring the HUD cannot pop a different route above its sheet',
        (tester) async {
      final calls = <String>[];
      final visible = ValueNotifier<bool>(true);
      addTearDown(visible.dispose);
      await tester.pumpWidget(_hud(_ready(), calls, hudVisible: visible));
      final tools = find.byKey(const ValueKey('inspection-tools'));
      await tester.ensureVisible(tools);
      await tester.pump();
      expect(tools.hitTestable(), findsOneWidget);
      await tester.tap(tools);
      await tester.pumpAndSettle();
      expect(find.byType(ListView), findsOneWidget);
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      navigator.push<void>(MaterialPageRoute(
          builder: (_) =>
              const Scaffold(body: Center(child: Text('Other route')))));
      await tester.pumpAndSettle();
      expect(find.text('Other route'), findsOneWidget);
      expect(find.byType(ListView, skipOffstage: false), findsOneWidget);

      visible.value = false;
      await tester.pumpAndSettle();
      expect(find.text('Other route'), findsOneWidget);
      expect(find.byType(ListView, skipOffstage: false), findsNothing);
      expect(calls, isEmpty);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.text('Inspection unavailable fixture'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('summary selection uses the latest mounted HUD counts',
        (tester) async {
      final calls = <String>[];
      final counts = <int>[];
      final live = ValueNotifier<DetectionState>(
          _ready().copyWith(d00Count: 1, d40Count: 1));
      addTearDown(live.dispose);
      await tester.pumpWidget(
          _hud(live.value, calls, liveState: live, onSummaryCount: counts.add));
      final tools = find.byKey(const ValueKey('inspection-tools'));
      await tester.ensureVisible(tools);
      await tester.pump();
      expect(tools.hitTestable(), findsOneWidget);
      await tester.tap(tools);
      await tester.pumpAndSettle();
      final modal = find.byType(ListView);
      final modalElement = tester.element(modal);

      live.value = live.value.copyWith(d00Count: 4, d40Count: 3);
      await tester.pumpAndSettle();
      expect(identical(tester.element(modal), modalElement), isTrue);
      expect(calls, isEmpty);
      expect(counts, isEmpty);
      final analytics =
          find.byKey(const ValueKey('inspection-option-analytics'));
      await tester.scrollUntilVisible(analytics, 150,
          scrollable: find.descendant(
            of: modal,
            matching: find.byType(Scrollable),
          ));
      await tester.ensureVisible(analytics);
      await tester.pumpAndSettle();
      expect(analytics.hitTestable(), findsOneWidget);
      await tester.tap(analytics);
      await tester.pumpAndSettle();
      expect(calls, ['pause', 'analytics']);
      expect(counts, [7]);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'missing fix and sample preview do not imply safe road or recorded evidence',
        (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(_hud(
          _ready().copyWith(
              sampleTestMode: 1,
              sceneStatusText: 'SAMPLE 1: POTHOLE • PREVIEW'),
          calls));
      expect(find.text('Sample preview'), findsOneWidget);
      expect(find.text('Preview only · not recorded'), findsOneWidget);
      expect(find.text('Speed —'), findsOneWidget);
      expect(find.text('Location unavailable'), findsOneWidget);
      expect(find.text('0 km/h'), findsNothing);
      expect(find.textContaining('safe road'), findsNothing);
      expect(calls, isEmpty);
    });

    test(
        'BBoxOverlayPainter calculates correct pixel mapping across aspect ratios',
        () {
      final track = TrackedDetection(
        trackingId: 1,
        classId: 3,
        className: 'Pothole',
        confidence: 0.85,
        smoothedRect: const Rect.fromLTWH(0.25, 0.50, 0.50, 0.25),
        streak: 3,
      );

      final painter = BBoxOverlayPainter(
        trackedDetections: [track],
        cameraAspectRatio: 9.0 / 16.0,
      );
      expect(painter.trackedDetections.length, equals(1));

      // Test on 1080x1920 portrait screen (exact 9:16 aspect)
      const portraitSize = Size(1080, 1920);
      final pixelRect = track.toDetectionResult().toPixelRect(portraitSize);

      expect(pixelRect.left, equals(270.0));
      expect(pixelRect.top, equals(960.0));
      expect(pixelRect.width, equals(540.0));
      expect(pixelRect.height, equals(480.0));
    });

    test('AppColors returns correct neon accents per defect class', () {
      expect(AppColors.getColorForDefect(0), equals(AppColors.d00Longitudinal));
      expect(AppColors.getColorForDefect(1), equals(AppColors.d10Transverse));
      expect(AppColors.getColorForDefect(2), equals(AppColors.d20Alligator));
      expect(AppColors.getColorForDefect(3), equals(AppColors.d40Pothole));
    });
  });
}
