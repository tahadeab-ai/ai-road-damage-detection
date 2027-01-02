import '../../../../settings_screen.dart';
import 'dart:io';
import 'dart:async';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../../core/lifecycle/permission_state_machine.dart';
import '../../../../core/lifecycle/camera_source_lifetime.dart';
import '../../../../core/localization/app_localizations.dart';
import '../bloc/detection_bloc.dart';
import '../bloc/detection_event.dart';
import '../bloc/detection_state.dart';
import '../widgets/bbox_painter.dart';
import '../widgets/camera_hud_overlay.dart';
import '../../../history/presentation/pages/hazard_log_screen.dart';
import '../../../analytics/presentation/screens/statistics_screen.dart';

class DrivingDetectorScreen extends StatefulWidget {
  const DrivingDetectorScreen({super.key});

  @override
  State<DrivingDetectorScreen> createState() => _DrivingDetectorScreenState();
}

class _DrivingDetectorScreenState extends State<DrivingDetectorScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  CameraController? _cameraController;
  final PermissionStateMachine _permissionMachine = PermissionStateMachine();
  bool _isCameraReady = false;
  bool _isInitializingCamera = false;
  final CameraSourceLifetime _cameraLifetime = CameraSourceLifetime();
  bool _disposedCamera = false;
  late final DetectionBloc _detectionBloc;
  late AnimationController _animController;
  int _debugLogFrameCount = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _detectionBloc = context.read<DetectionBloc>();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      _cameraLifetime.pause();
    }
    _detectionBloc.setCameraSourceActive(false);
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 1),
    )..repeat();

    unawaited(_verifyPermissionsAndSetupCamera());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _cameraLifetime.resume();
      unawaited(_verifyPermissionsAndSetupCamera());
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _retireCameraSource();
      unawaited(_stopAndDisposeCamera());
    }
  }

  void _retireCameraSource() {
    _cameraLifetime.pause();
    _detectionBloc.setCameraSourceActive(false);
  }

  bool _ownsCameraGeneration(int generation) =>
      mounted && !_disposedCamera && _cameraLifetime.isCurrent(generation);

  bool _canAcquireCamera(int generation) =>
      mounted && !_disposedCamera && _cameraLifetime.canAcquire(generation);

  bool _checkingPermissions = false;
  Future<void> _verifyPermissionsAndSetupCamera({bool request = false}) async {
    if (_checkingPermissions ||
        !_cameraLifetime.foreground ||
        !mounted ||
        _cameraLifetime.retirementUncertain) {
      return;
    }
    _checkingPermissions = true;
    final generation = _cameraLifetime.generation;
    try {
      await _permissionMachine.check(request: request);
      if (!_ownsCameraGeneration(generation)) return;
      setState(() {});
      if (_permissionMachine.isReady && _cameraController == null) {
        await _initializeCamera(generation);
      }
    } catch (e) {
      debugPrint('[DrivingDetectorScreen] Permission check unavailable: $e');
      if (_ownsCameraGeneration(generation)) {
        setState(() => _isCameraReady = false);
      }
    } finally {
      _checkingPermissions = false;
      // A resume may have arrived while an old permission/controller
      // operation was draining. Recheck only the new foreground generation.
      if (mounted &&
          _cameraLifetime.foreground &&
          !_cameraLifetime.retirementUncertain &&
          generation != _cameraLifetime.generation) {
        unawaited(_verifyPermissionsAndSetupCamera());
      }
    }
  }

  Future<bool> _releaseController(CameraController ctrl) async {
    final clean = await _cameraLifetime.retire(
      stop: () async {
        if (ctrl.value.isStreamingImages) await ctrl.stopImageStream();
      },
      dispose: ctrl.dispose,
    );
    if (!clean) {
      debugPrint(
          '[DrivingDetectorScreen] Camera retirement could not be verified.');
      if (mounted && !_disposedCamera) setState(() {});
    }
    return clean;
  }

  Future<bool> _stopAndDisposeCamera() async {
    final ctrl = _cameraController;
    _cameraController = null;
    if (mounted && !_disposedCamera && _isCameraReady) {
      setState(() => _isCameraReady = false);
    }
    if (ctrl != null) await _releaseController(ctrl);
    return _cameraLifetime.drain();
  }

  Future<void> _initializeCamera(int generation) async {
    if (_isInitializingCamera || !_ownsCameraGeneration(generation)) return;
    _isInitializingCamera = true;
    _detectionBloc.setCameraSourceActive(false);
    unawaited(_detectionBloc.gpsService.initialize());

    try {
      final retired = await _stopAndDisposeCamera();
      if (!retired || !_canAcquireCamera(generation)) return;
      final cameras = await availableCameras();
      if (!_canAcquireCamera(generation)) return;
      if (cameras.isEmpty) {
        setState(() => _isCameraReady = false);
        return;
      }
      final backCamera = cameras.firstWhere(
        (cam) => cam.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final candidatePresets = [
        ResolutionPreset.high,
        ResolutionPreset.medium,
        ResolutionPreset.low,
      ];

      for (final preset in candidatePresets) {
        if (!_canAcquireCamera(generation)) return;
        CameraController? provisional;
        try {
          final controller = CameraController(
            backCamera,
            preset,
            enableAudio: false,
            imageFormatGroup: Platform.isAndroid
                ? ImageFormatGroup.yuv420
                : ImageFormatGroup.bgra8888,
          );
          provisional = controller;
          await controller.initialize();
          if (!_canAcquireCamera(generation)) {
            await _releaseController(controller);
            return;
          }
          _debugLogFrameCount = 0;
          await controller.startImageStream((CameraImage image) {
            if (!_canAcquireCamera(generation) ||
                !identical(_cameraController, controller)) {
              return;
            }
            if (_debugLogFrameCount < 5) {
              _debugLogFrameCount++;
              debugPrint(
                  '[CameraStream] Frame received: ${image.width}x${image.height}');
            }
            _detectionBloc.submitCameraFrame(image);
          });
          if (!_canAcquireCamera(generation)) {
            await _releaseController(controller);
            return;
          }
          // Publish only the controller that belongs to the current source.
          _cameraController = controller;
          _detectionBloc.setCameraSourceActive(true);
          setState(() => _isCameraReady = true);
          return;
        } catch (e) {
          debugPrint('[DrivingDetectorScreen] Preset failed: $e');
          if (provisional != null && !await _releaseController(provisional)) {
            return;
          }
          if (!_canAcquireCamera(generation)) return;
        }
      }
      if (_ownsCameraGeneration(generation)) {
        setState(() => _isCameraReady = false);
      }
    } catch (e) {
      debugPrint('[DrivingDetectorScreen] Camera initialization notice: $e');
      if (_ownsCameraGeneration(generation)) {
        setState(() => _isCameraReady = false);
      }
    } finally {
      _isInitializingCamera = false;
    }
  }

  double _getSampleAspectRatio(int mode) {
    if (mode == 1) return 408.0 / 271.0; // sample_pothole.jpg (408x271)
    if (mode == 2) return 1.0; // sample_cracks.jpg (640x640)
    return 9.0 / 16.0;
  }

  double _getPreviewAspectRatio(BuildContext context) {
    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      return 9.0 / 16.0;
    }
    final rawAspect = _cameraController!.value.aspectRatio;
    final isPortrait =
        MediaQuery.of(context).orientation == Orientation.portrait;
    if (isPortrait) {
      return rawAspect > 1.0 ? (1.0 / rawAspect) : rawAspect;
    } else {
      return rawAspect < 1.0 ? (1.0 / rawAspect) : rawAspect;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disposedCamera = true;
    _cameraLifetime.close();
    _detectionBloc.setCameraSourceActive(false);
    unawaited(_stopAndDisposeCamera());
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AppLanguage>(
      valueListenable: AppLanguageNotifier.instance,
      builder: (context, lang, child) {
        return Directionality(
          textDirection: AppStrings.direction,
          child: Scaffold(
            body: BlocConsumer<DetectionBloc, DetectionState>(
              listenWhen: (prev, curr) => prev.isTorchOn != curr.isTorchOn,
              listener: (context, state) async {
                if (_cameraController != null &&
                    _cameraController!.value.isInitialized) {
                  try {
                    await _cameraController!.setFlashMode(
                      state.isTorchOn ? FlashMode.torch : FlashMode.off,
                    );
                  } catch (e) {
                    debugPrint(
                        '[DrivingDetectorScreen] Flash mode toggle notice: $e');
                  }
                }
              },
              builder: (context, state) {
                final previewAspect = _getPreviewAspectRatio(context);

                if (!_permissionMachine.isReady) {
                  final denied = _permissionMachine.currentStep ==
                      PermissionStep.permanentlyDenied;
                  final waiting = !denied &&
                      _permissionMachine.currentStep != PermissionStep.denied;
                  return _status(
                      Icons.camera_alt_outlined,
                      AppStrings.permissionTitle,
                      denied
                          ? localized(
                              'Enable camera and location in system settings.',
                              'فعّل الكاميرا والموقع في إعدادات النظام.')
                          : AppStrings.permissionSubtitle,
                      denied
                          ? AppStrings.openSettings
                          : AppStrings.grantPermissions,
                      waiting
                          ? null
                          : denied
                              ? _permissionMachine.openAppSettingsMenu
                              : () => _verifyPermissionsAndSetupCamera(
                                  request: true));
                }
                if (!state.isInitialized) {
                  final failed = state.lastPipelineError != null;
                  return _status(
                      Icons.memory,
                      failed
                          ? localized('Model unavailable', 'النموذج غير متاح')
                          : localized(
                              'Loading road model…', 'جارٍ تحميل النموذج…'),
                      failed
                          ? localized(
                              'Retry or download the backup in Settings.',
                              'حاول مجددًا أو نزّل النموذج الاحتياطي من الإعدادات.')
                          : '',
                      localized('Retry', 'إعادة المحاولة'),
                      failed
                          ? () => context
                              .read<DetectionBloc>()
                              .add(const InitializeDetectionSystem())
                          : null);
                }
                if (_cameraLifetime.retirementUncertain &&
                    state.sampleTestMode == 0) {
                  return _status(
                    Icons.warning_amber_rounded,
                    localized('Camera unavailable', 'الكاميرا غير متاحة'),
                    localized(
                      'The previous camera could not be released. Restart the app while parked.',
                      'تعذر تحرير الكاميرا السابقة. أعد تشغيل التطبيق أثناء التوقف.',
                    ),
                    '',
                    null,
                    showProgress: false,
                  );
                }

                if (!_isCameraReady && state.sampleTestMode == 0) {
                  return _status(
                      Icons.videocam_outlined,
                      _isInitializingCamera
                          ? localized(
                              'Starting camera…', 'جارٍ تشغيل الكاميرا…')
                          : localized(
                              'Camera unavailable', 'الكاميرا غير متاحة'),
                      _isInitializingCamera
                          ? ''
                          : localized('Close other camera apps and try again.',
                              'أغلق التطبيقات الأخرى التي تستخدم الكاميرا وحاول مجددًا.'),
                      localized('Retry', 'إعادة المحاولة'),
                      _isInitializingCamera
                          ? null
                          : () =>
                              unawaited(_verifyPermissionsAndSetupCamera()));
                }

                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // 1. Viewport: Sample Image Viewport OR Live Camera Viewport
                    if (state.sampleTestMode > 0 &&
                        state.sampleImagePath != null)
                      Center(
                        child: AspectRatio(
                          aspectRatio:
                              _getSampleAspectRatio(state.sampleTestMode),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              Image.asset(
                                state.sampleImagePath!,
                                fit: BoxFit.fill,
                              ),
                              AnimatedBuilder(
                                animation: _animController,
                                builder: (context, _) {
                                  return CustomPaint(
                                    painter: BBoxOverlayPainter(
                                      trackedDetections: [],
                                      fallbackDetections: state.detections,
                                      animationValue: _animController.value,
                                      cameraAspectRatio:
                                          null, // 100% pixel-perfect scaling over sample image
                                      roadRoiTop: 0.0,
                                      isRoadDetected: true,
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                      )
                    else ...[
                      // Fullscreen Camera Viewport with BoxFit.cover
                      if (_isCameraReady && _cameraController != null)
                        ClipRect(
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final screenAspect =
                                  constraints.maxWidth / constraints.maxHeight;
                              double scale = 1.0;
                              if (screenAspect > previewAspect) {
                                scale = screenAspect / previewAspect;
                              } else {
                                scale = previewAspect / screenAspect;
                              }

                              return Transform.scale(
                                scale: scale,
                                child: Center(
                                  child: AspectRatio(
                                    aspectRatio: previewAspect,
                                    child: CameraPreview(_cameraController!),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),

                      // Temporally Smoothed Bounding Box Overlay with Subpixel Geometry Alignment
                      AnimatedBuilder(
                        animation: _animController,
                        builder: (context, _) {
                          return CustomPaint(
                            painter: BBoxOverlayPainter(
                              trackedDetections: state.isStreaming
                                  ? state.trackedDetections
                                  : [],
                              fallbackDetections:
                                  state.isStreaming ? state.detections : [],
                              animationValue: _animController.value,
                              cameraAspectRatio: previewAspect,
                              roadRoiTop: state.isBenchTestMode ? 0.0 : 0.25,
                              isRoadDetected: state.isRoadDetected ||
                                  state.isBenchTestMode ||
                                  !state.isRoadGateEnabled,
                            ),
                          );
                        },
                      ),
                    ],

                    // 3. Automotive Heads-Up Display (HUD)
                    CameraHudOverlay(
                      state: state,
                      onToggleStreaming: () {
                        context
                            .read<DetectionBloc>()
                            .add(ToggleDetectionStreaming(!state.isStreaming));
                      },
                      // A modal may outlive the state that opened it. Always
                      // request an explicit pause before review, never toggle.
                      // This dispatch does not claim that native work drained.
                      onPauseInspection: () {
                        context
                            .read<DetectionBloc>()
                            .add(const ToggleDetectionStreaming(false));
                      },
                      onToggleMute: () {
                        context.read<DetectionBloc>().add(ToggleMuteAudio());
                      },
                      onToggleTorch: () {
                        context.read<DetectionBloc>().add(ToggleTorchMode());
                      },
                      onToggleBenchMode: () {
                        context
                            .read<DetectionBloc>()
                            .add(ToggleBenchTestMode());
                      },
                      onToggleRoadGate: () {
                        context.read<DetectionBloc>().add(ToggleRoadGateMode());
                      },
                      onCycleSampleTest: () {
                        context
                            .read<DetectionBloc>()
                            .add(CycleSampleTestMode());
                      },
                      onOpenHistory: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const HazardLogScreen(),
                          ),
                        );
                      },
                      onOpenAnalytics: () {
                        // Read once at selection, not when the HUD or route
                        // widget was built. The summary remains a snapshot.
                        final summaryState =
                            context.read<DetectionBloc>().state;
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) =>
                                StatisticsScreen(state: summaryState),
                          ),
                        );
                      },
                    ),
                    Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: SafeArea(child: _settingsButton())),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }

  Widget _settingsButton() => IconButton.filledTonal(
      tooltip: localized('Settings & About', 'الإعدادات وحول التطبيق'),
      icon: const Icon(Icons.settings_outlined),
      onPressed: () {
        final engine = context.read<DetectionBloc>().tfliteEngine;
        Navigator.push(
            context,
            MaterialPageRoute(
                builder: (_) => SettingsScreen(
                    modelReady: engine.isInitialized,
                    fallback: engine.usingBackup)));
      });

  Widget _status(IconData icon, String title, String detail, String action,
      VoidCallback? retry,
      {bool showProgress = true}) {
    final theme = Theme.of(context);
    return SafeArea(
        child: Center(
            child: SingleChildScrollView(
                padding: const EdgeInsets.all(28),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(icon, size: 56, color: theme.colorScheme.primary),
                  const SizedBox(height: 20),
                  Text(title,
                      style: theme.textTheme.headlineSmall,
                      textAlign: TextAlign.center),
                  if (detail.isNotEmpty)
                    Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(detail, textAlign: TextAlign.center)),
                  if (retry != null)
                    FilledButton(onPressed: retry, child: Text(action))
                  else if (showProgress)
                    const Padding(
                        padding: EdgeInsets.all(16),
                        child: CircularProgressIndicator()),
                  _settingsButton(),
                ]))));
  }
}
