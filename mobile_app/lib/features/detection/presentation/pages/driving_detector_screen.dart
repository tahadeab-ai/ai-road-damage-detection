import '../../../../settings_screen.dart';
import 'dart:io';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../../core/lifecycle/permission_state_machine.dart';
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
  late AnimationController _animController;
  int _debugLogFrameCount = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 1),
    )..repeat();

    _verifyPermissionsAndSetupCamera();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Re-verify sequential permissions before instantiating hardware controller
      _verifyPermissionsAndSetupCamera();
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _stopAndDisposeCamera();
    }
  }

  bool _checkingPermissions = false;
  Future<void> _verifyPermissionsAndSetupCamera({bool request = false}) async {
    if (_checkingPermissions) return;
    _checkingPermissions = true;
    try {
      await _permissionMachine.check(request: request);
      if (!mounted) return;
      setState(() {});
      if (_permissionMachine.isReady && _cameraController == null) {
        await _initializeCamera();
      }
    } finally {
      _checkingPermissions = false;
    }
  }

  Future<void> _stopAndDisposeCamera() async {
    try {
      if (_cameraController != null) {
        final ctrl = _cameraController;
        _cameraController = null;
        if (ctrl!.value.isStreamingImages) {
          await ctrl.stopImageStream();
        }
        await ctrl.dispose();
      }
    } catch (e) {
      debugPrint('[DrivingDetectorScreen] Camera disposal notice: $e');
    } finally {
      if (mounted) {
        setState(() => _isCameraReady = false);
      }
    }
  }

  /// Cleanly instantiates and streams CameraController.
  Future<void> _initializeCamera() async {
    if (_isInitializingCamera) return;
    _isInitializingCamera = true;
    context.read<DetectionBloc>().gpsService.initialize();
    await _stopAndDisposeCamera();

    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (mounted) setState(() => _isCameraReady = false);
        return;
      }

      // Select back-facing camera
      final backCamera = cameras.firstWhere(
        (cam) => cam.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );

      // Support multi-stream surface combinations across diverse Android HALs (e.g. Samsung Note 10)
      final candidatePresets = [
        ResolutionPreset.high,
        ResolutionPreset.medium,
        ResolutionPreset.low,
      ];

      CameraController? selectedController;

      for (final preset in candidatePresets) {
        CameraController? tempController;
        try {
          debugPrint('[DrivingDetectorScreen] Testing camera preset: $preset');
          tempController = CameraController(
            backCamera,
            preset,
            enableAudio: false,
            imageFormatGroup: Platform.isAndroid
                ? ImageFormatGroup.yuv420
                : ImageFormatGroup.bgra8888,
          );

          await tempController.initialize();

          if (!mounted) {
            await tempController.dispose();
            return;
          }

          _debugLogFrameCount = 0;
          await tempController.startImageStream((CameraImage image) {
            if (!mounted) return;
            final bloc = context.read<DetectionBloc>();
            if (!bloc.state.isInitialized || bloc.isProcessingFrame) return;

            if (_debugLogFrameCount < 5) {
              _debugLogFrameCount++;
              debugPrint(
                '[CameraStream] Frame received: ${image.width}x${image.height}, format=${image.format.group}, planes=${image.planes.length}',
              );
            }

            bloc.add(ProcessCameraFrame(image));
          });

          selectedController = tempController;
          debugPrint(
              '[DrivingDetectorScreen] Camera stream active with preset: $preset');
          break;
        } catch (e) {
          debugPrint(
              '[DrivingDetectorScreen] Preset $preset failed to stream: $e');
          if (tempController != null) {
            try {
              await tempController.dispose();
            } catch (_) {}
          }
        }
      }

      if (selectedController == null) {
        throw Exception(
            'No supported camera resolution preset could be initialized.');
      }

      _cameraController = selectedController;

      if (mounted) {
        setState(() => _isCameraReady = true);
      }
    } catch (e) {
      debugPrint('[DrivingDetectorScreen] Camera initialization notice: $e');
      if (mounted) setState(() => _isCameraReady = false);
    } finally {
      if (mounted) setState(() => _isInitializingCamera = false);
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
    _stopAndDisposeCamera();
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
                      _isInitializingCamera ? null : _initializeCamera);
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
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => StatisticsScreen(state: state),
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
      VoidCallback? retry) {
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
                  if (retry == null)
                    const Padding(
                        padding: EdgeInsets.all(16),
                        child: CircularProgressIndicator())
                  else
                    FilledButton(onPressed: retry, child: Text(action)),
                  _settingsButton(),
                ]))));
  }
}
