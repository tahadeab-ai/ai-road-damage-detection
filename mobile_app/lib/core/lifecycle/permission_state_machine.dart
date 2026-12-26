import 'package:permission_handler/permission_handler.dart';

enum PermissionStep { initial, allGranted, denied, permanentlyDenied }

class PermissionStateMachine {
  PermissionStep _currentStep = PermissionStep.initial;
  PermissionStep get currentStep => _currentStep;
  bool get isReady => _currentStep == PermissionStep.allGranted;

  // On resume only inspect permissions. Show OS prompts after an explicit tap.
  Future<void> check({required bool request}) async {
    try {
      for (final permission in [
        Permission.camera,
        Permission.locationWhenInUse
      ]) {
        var status = await permission.status;
        if (request && status.isDenied) status = await permission.request();
        if (!status.isGranted) {
          _currentStep = status.isPermanentlyDenied
              ? PermissionStep.permanentlyDenied
              : PermissionStep.denied;
          return;
        }
      }
      _currentStep = PermissionStep.allGranted;
    } catch (_) {
      _currentStep = PermissionStep.denied;
    }
  }

  Future<void> openAppSettingsMenu() async {
    await openAppSettings();
  }
}
