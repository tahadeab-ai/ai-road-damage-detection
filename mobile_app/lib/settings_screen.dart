import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'core/localization/app_localizations.dart';
import 'core/services/github_update_service.dart';
import 'core/services/model_store.dart';

String localized(String english, String arabic) =>
    AppStrings.isArabic ? arabic : english;

class SettingsScreen extends StatefulWidget {
  const SettingsScreen(
      {super.key, required this.modelReady, required this.fallback});
  final bool modelReady;
  final bool fallback;
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool busy = false;
  String? message;
  bool automatic = false;

  @override
  void initState() {
    super.initState();
    if (GitHubUpdateService.enabled &&
        defaultTargetPlatform == TargetPlatform.android) {
      _loadPreferences();
    }
  }

  Future<void> _loadPreferences() async {
    try {
      final box = await Hive.openBox<String>('updates');
      if (!mounted || busy) return;
      setState(() => automatic = box.get('automatic') == 'true');
      final last = DateTime.tryParse(box.get('last') ?? '');
      if (automatic &&
          (last == null || DateTime.now().difference(last).inDays >= 1)) {
        await _run(_check);
      }
    } catch (_) {
      // A manual check can retry opening storage and report any error.
    }
  }

  Future<void> _setAutomatic(bool value) async {
    final box = await Hive.openBox<String>('updates');
    await box.put('automatic', value.toString());
    automatic = value;
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      busy = true;
      message = null;
    });
    try {
      await action();
    } catch (_) {
      message = localized(
          'Could not complete request. Check your connection and try again.',
          'تعذر إكمال الطلب. تحقق من الاتصال وحاول مجددًا.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _check() async {
    if (!GitHubUpdateService.enabled) return;
    final box = await Hive.openBox<String>('updates');
    final update = await GitHubUpdateService().check(skipped: box.get('skip'));
    await box.put('last', DateTime.now().toIso8601String());
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    if (update == null) {
      message =
          localized('No new updates to show.', 'لا توجد تحديثات جديدة لعرضها.');
      return;
    }
    final download = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: Text('VeloPath ${update.tag}'),
              content: Text(localized(
                  'Open the APK download on GitHub in your browser?',
                  'فتح رابط تنزيل التطبيق من GitHub في المتصفح؟')),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(localized('Skip version', 'تخطي الإصدار'))),
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(localized('Later', 'لاحقًا'))),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(localized('Download', 'تنزيل'))),
              ],
            ));
    if (!mounted) return;
    if (download == false) await box.put('skip', update.tag);
    if (download == true &&
        !await launchUrl(update.apk, mode: LaunchMode.externalApplication)) {
      message = localized('No browser available.', 'لا يوجد متصفح متاح.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = widget.modelReady;
    return Directionality(
        textDirection: AppStrings.direction,
        child: Scaffold(
          appBar: AppBar(
              title: Text(
                  localized('Settings & About', 'الإعدادات وحول التطبيق'))),
          body: ListView(padding: const EdgeInsets.all(16), children: [
            ListTile(
                leading: const Icon(Icons.route),
                title: const Text('VeloPath AI'),
                subtitle: const Text('$appVersion • Apache-2.0'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => showLicensePage(
                    context: context,
                    applicationName: 'VeloPath AI',
                    applicationVersion: appVersion)),
            Card(
                child: Column(children: [
              ListTile(
                  leading: Icon(
                      ready ? Icons.check_circle_outline : Icons.error_outline,
                      color: ready
                          ? Theme.of(context).colorScheme.primary
                          : Theme.of(context).colorScheme.error),
                  title:
                      Text(localized('Road damage model', 'نموذج أضرار الطرق')),
                  subtitle: Text(!ready
                      ? localized('Unavailable', 'غير متاح')
                      : widget.fallback
                          ? localized('Backup active', 'النموذج الاحتياطي نشط')
                          : localized('Ready offline', 'جاهز دون اتصال'))),
              if (!widget.fallback)
                ListTile(
                    leading: const Icon(Icons.cloud_download_outlined),
                    title: Text(localized(
                        'Download backup model', 'تنزيل نموذج احتياطي')),
                    subtitle:
                        const Text('Hugging Face • INT8 • 3.2 MB • SHA-256'),
                    onTap: busy
                        ? null
                        : () => _run(() async {
                              await ModelStore.download();
                              message = localized(
                                  'Backup verified. It will load if the primary model fails on startup.',
                                  'تم التحقق. يُستخدم النموذج عند فشل الأساسي في بدء التشغيل.');
                            })),
            ])),
            if (GitHubUpdateService.enabled &&
                defaultTargetPlatform == TargetPlatform.android) ...[
              ListTile(
                  leading: const Icon(Icons.system_update),
                  title: Text(
                      localized('Check for Updates', 'التحقق من التحديثات')),
                  subtitle: const Text('GitHub Releases'),
                  onTap: busy ? null : () => _run(_check)),
              SwitchListTile(
                  value: automatic,
                  onChanged:
                      busy ? null : (value) => _run(() => _setAutomatic(value)),
                  title:
                      Text(localized('Check automatically', 'التحقق التلقائي')),
                  subtitle: Text(localized('Once a day when you open Settings',
                      'مرة يوميًا عند فتح الإعدادات'))),
            ],
            if (busy) const LinearProgressIndicator(),
            if (message != null)
              Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(message!, semanticsLabel: message)),
          ]),
        ));
  }
}
