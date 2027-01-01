import 'package:flutter/material.dart';
import '../../../../core/localization/app_localizations.dart';
import '../bloc/detection_state.dart';

enum _WorkspaceAction {
  bench,
  sample,
  gate,
  torch,
  mute,
  language,
  history,
  analytics,
}

/// Inspection overlay deliberately keeps the live camera visible. Large
/// primary controls stay in thumb reach; setup and review are secondary.
class CameraHudOverlay extends StatelessWidget {
  final DetectionState state;
  final VoidCallback onToggleStreaming;
  final VoidCallback onPauseInspection;
  final VoidCallback onToggleMute;
  final VoidCallback onToggleTorch;
  final VoidCallback onOpenHistory;
  final VoidCallback onOpenAnalytics;
  final VoidCallback onToggleBenchMode;
  final VoidCallback onToggleRoadGate;
  final VoidCallback onCycleSampleTest;

  const CameraHudOverlay({
    super.key,
    required this.state,
    required this.onToggleStreaming,
    required this.onPauseInspection,
    required this.onToggleMute,
    required this.onToggleTorch,
    required this.onOpenHistory,
    required this.onOpenAnalytics,
    required this.onToggleBenchMode,
    required this.onToggleRoadGate,
    required this.onCycleSampleTest,
  });

  // A camera backdrop is variable even when the app uses its light theme.
  // Opaque, restrained high-contrast panels avoid continuous backdrop blur.
  static const _panel = Color(0xF21A2632);
  static const _line = Color(0xFF465565);
  static const _ink = Color(0xFFF2F6FA);
  static const _muted = Color(0xFFC0CBD5);
  static const _accent = Color(0xFF74DCC5);

  String _text(String en, String ar) => AppStrings.isArabic ? ar : en;
  bool get _preview => state.sampleTestMode != 0 || state.isBenchTestMode;

  String get _mode {
    if (state.sampleTestMode != 0) {
      return _text('Sample preview', 'معاينة عينة');
    }
    if (state.isBenchTestMode) {
      return _text('Bench preview', 'معاينة تجريبية');
    }
    return _text('Road inspection', 'فحص الطريق');
  }

  String get _status {
    final scene = state.sceneStatusText;
    if (state.lastPipelineError != null || scene.contains('UNAVAILABLE')) {
      return _text('Inspection unavailable', 'الفحص غير متاح');
    }
    if (state.sampleTestMode != 0 && scene.contains('PREPARING')) {
      return _text('Preparing sample', 'جارٍ تجهيز العينة');
    }
    if (_preview) {
      return _text(
        'Preview only · not recorded',
        'معاينة فقط · دون تسجيل',
      );
    }
    if (!state.isStreaming || scene == 'PAUSED') {
      return _text('Inspection paused', 'الفحص متوقف مؤقتًا');
    }
    if (!state.isInitialized) {
      return _text('Preparing detector', 'جارٍ تجهيز الكاشف');
    }
    if (scene.contains('OCCLUDED')) {
      return _text('Check camera view', 'تحقق من مجال رؤية الكاميرا');
    }
    if (scene.contains('NON-ROAD')) {
      return _text('Road surface not detected', 'لم يُرصد سطح الطريق');
    }
    // Initialization/streaming and a raw FPS sample do not prove a
    // current frame has reached the accepted live detection result. The
    // frame owner sets isRoadDetected on that result and clears it on reset.
    if (!state.isRoadDetected) {
      return _text('Waiting for frame result', 'بانتظار نتيجة الإطار');
    }
    return state.detections.isNotEmpty
        ? _text('Detections on screen', 'اكتشافات على الشاشة')
        : _text('Inspecting road surface', 'جارٍ فحص سطح الطريق');
  }

  String get _speed {
    if (!state.gpsData.isGpsLocked) return _text('Speed —', 'السرعة —');
    return _text('${state.gpsData.speedKmh.toStringAsFixed(0)} km/h',
        '${state.gpsData.speedKmh.toStringAsFixed(0)} كم/س');
  }

  String get _processing {
    if (state.inferenceLatencyMs <= 0 || state.fps <= 0) {
      return _text('Processing estimate —', 'تقدير المعالجة —');
    }
    return _text(
      '${state.inferenceLatencyMs} ms · ${state.fps.toStringAsFixed(1)} FPS (est.)',
      '${state.inferenceLatencyMs} مللي ثانية · ${state.fps.toStringAsFixed(1)} إطار/ث (تقريبي)',
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AppLanguage>(
      valueListenable: AppLanguageNotifier.instance,
      builder: (context, lang, child) => Directionality(
        textDirection: AppStrings.direction,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                // Reserve the natural primary-action height first, including
                // wrapped large text. Only the remaining panels can scroll.
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final height = constraints.maxHeight;
                      return Column(
                        children: [
                          ConstrainedBox(
                            constraints:
                                BoxConstraints(maxHeight: height * 0.52),
                            child: SingleChildScrollView(
                              child: _overview(),
                            ),
                          ),
                          const Spacer(),
                          ConstrainedBox(
                            constraints:
                                BoxConstraints(maxHeight: height * 0.43),
                            child: SingleChildScrollView(
                              reverse: true,
                              child: _controls(context),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),
                _primaryAction(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _surface(Widget child) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: _panel,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: _line),
        ),
        child: child,
      );

  Widget _overview() {
    final warning = state.criticalHazardAlert;
    return _surface(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                _preview ? Icons.science_outlined : Icons.route_outlined,
                color: _accent,
                size: 22,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(_mode,
                    style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: _ink)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(_status,
              key: const ValueKey('inspection-status'),
              style: const TextStyle(
                  color: _ink, fontSize: 15, fontWeight: FontWeight.w500)),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _metric(Icons.speed_outlined, _speed),
              _metric(
                state.gpsData.isGpsLocked
                    ? Icons.location_on_outlined
                    : Icons.location_off_outlined,
                state.gpsData.isGpsLocked
                    ? _text('Location received', 'تم استلام الموقع')
                    : _text('Location unavailable', 'الموقع غير متاح'),
              ),
              _metric(Icons.timer_outlined, _processing),
            ],
          ),
          if (!_preview && warning != null) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF3B3127),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _text(
                  'Review detected defect: ${AppStrings.getDefectName(warning.classId)} · model score ${(warning.confidence * 100).round()}%',
                  'راجع الضرر المكتشف: ${AppStrings.getDefectName(warning.classId)} · درجة النموذج ${(warning.confidence * 100).round()}%',
                ),
                style: const TextStyle(color: Color(0xFFFFD39A), fontSize: 14),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _metric(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFF293846),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: _muted, size: 16),
          const SizedBox(width: 6),
          Flexible(
            child:
                Text(label, style: const TextStyle(color: _ink, fontSize: 13)),
          ),
        ],
      ),
    );
  }

  Widget _controls(BuildContext context) => _surface(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _text('Session records: ${state.totalLoggedCount}',
                  'سجلات الجلسة: ${state.totalLoggedCount}'),
              style: const TextStyle(color: _muted, fontSize: 14),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const ValueKey('inspection-tools'),
              style: OutlinedButton.styleFrom(
                foregroundColor: _ink,
                side: const BorderSide(color: _line),
                minimumSize: const Size(48, 48),
                padding:
                    const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
              ),
              onPressed: () => _openTools(context),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.tune_rounded),
                  const SizedBox(width: 8),
                  Flexible(
                      child: Text(_text('Session tools', 'أدوات الجلسة'),
                          textAlign: TextAlign.center)),
                ],
              ),
            ),
          ],
        ),
      );

  Widget _primaryAction() => SizedBox(
        width: double.infinity,
        child: FilledButton(
          key: const ValueKey('inspection-stream'),
          style: FilledButton.styleFrom(
            backgroundColor: _accent,
            foregroundColor: const Color(0xFF11232B),
            minimumSize: const Size(48, 56),
            padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
          ),
          onPressed: onToggleStreaming,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(state.isStreaming
                  ? Icons.pause_rounded
                  : Icons.play_arrow_rounded),
              const SizedBox(width: 8),
              Flexible(
                  child: Text(
                      state.isStreaming
                          ? _text('Pause inspection', 'إيقاف الفحص مؤقتًا')
                          : _text('Start inspection', 'بدء الفحص'),
                      textAlign: TextAlign.center)),
            ],
          ),
        ),
      );

  Future<void> _openTools(BuildContext context) async {
    final direction = AppStrings.direction;
    final action = await showModalBottomSheet<_WorkspaceAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) => Directionality(
        textDirection: direction,
        child: FractionallySizedBox(
          heightFactor: 0.88,
          child: SafeArea(
            top: false,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 20),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_text('Session tools', 'أدوات الجلسة'),
                          style:
                              Theme.of(sheetContext).textTheme.headlineSmall),
                      const SizedBox(height: 8),
                      Text(_text(
                        'Adjust settings and review records only while parked. This is an inspection aid, not a driving safety system.',
                        'غيّر الإعدادات وراجع السجلات أثناء التوقف فقط. هذا التطبيق أداة فحص وليس نظام أمان للقيادة.',
                      )),
                    ],
                  ),
                ),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.bench,
                    Icons.science_outlined,
                    _text('Bench mode', 'الوضع التجريبي'),
                    state.isBenchTestMode
                        ? _text('On · preview only', 'مفعّل · معاينة فقط')
                        : _text('Off · inspect road', 'متوقف · فحص الطريق'),
                    state.isBenchTestMode),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.sample,
                    Icons.image_outlined,
                    _text('Cycle sample', 'تبديل العينة'),
                    state.sampleTestMode == 0
                        ? _text('Live camera → pothole sample',
                            'الكاميرا ← عينة حفرة')
                        : state.sampleTestMode == 1
                            ? _text(
                                'Pothole → crack sample', 'حفرة ← عينة تشقق')
                            : _text('Crack sample → live camera',
                                'تشقق ← الكاميرا')),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.gate,
                    Icons.filter_alt_outlined,
                    _text('Road-surface filter', 'فلتر سطح الطريق'),
                    state.isRoadGateEnabled
                        ? _text('On', 'مفعّل')
                        : _text('Off', 'متوقف'),
                    state.isRoadGateEnabled),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.torch,
                    Icons.flashlight_on_outlined,
                    _text('Camera light', 'إضاءة الكاميرا'),
                    state.isTorchOn
                        ? _text('On', 'مفعّلة')
                        : _text('Off', 'متوقفة'),
                    state.isTorchOn),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.mute,
                    state.isMuted
                        ? Icons.volume_off_outlined
                        : Icons.volume_up_outlined,
                    _text('Alert sound', 'صوت التنبيه'),
                    state.isMuted
                        ? _text('Muted', 'مكتوم')
                        : _text('Enabled', 'مفعّل'),
                    !state.isMuted),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.language,
                    Icons.language_rounded,
                    _text('العربية', 'English'),
                    _text('Change interface language', 'تغيير لغة الواجهة')),
                const Divider(),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.history,
                    Icons.history_rounded,
                    _text('Review records', 'مراجعة السجلات'),
                    _text('Requests pause before opening',
                        'يطلب إيقاف الفحص مؤقتًا قبل الفتح')),
                _sheetOption(
                    sheetContext,
                    _WorkspaceAction.analytics,
                    Icons.assessment_outlined,
                    _text('Session summary', 'ملخص الجلسة'),
                    _text('Requests pause before opening',
                        'يطلب إيقاف الفحص مؤقتًا قبل الفتح')),
              ],
            ),
          ),
        ),
      ),
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case _WorkspaceAction.bench:
        onToggleBenchMode();
        break;
      case _WorkspaceAction.sample:
        onCycleSampleTest();
        break;
      case _WorkspaceAction.gate:
        onToggleRoadGate();
        break;
      case _WorkspaceAction.torch:
        onToggleTorch();
        break;
      case _WorkspaceAction.mute:
        onToggleMute();
        break;
      case _WorkspaceAction.language:
        AppLanguageNotifier.instance.toggleLanguage();
        break;
      case _WorkspaceAction.history:
        onPauseInspection();
        onOpenHistory();
        break;
      case _WorkspaceAction.analytics:
        onPauseInspection();
        onOpenAnalytics();
        break;
    }
  }

  Widget _sheetOption(BuildContext context, _WorkspaceAction action,
      IconData icon, String title, String subtitle,
      [bool? selected]) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        key: ValueKey('inspection-option-${action.name}'),
        borderRadius: BorderRadius.circular(12),
        onTap: () => Navigator.pop(context, action),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              children: [
                Icon(icon, color: theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: theme.textTheme.titleMedium),
                      const SizedBox(height: 4),
                      Text(subtitle, style: theme.textTheme.bodyMedium),
                    ],
                  ),
                ),
                if (selected == true) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check_rounded, color: theme.colorScheme.primary),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
