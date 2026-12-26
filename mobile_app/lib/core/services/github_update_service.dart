import 'dart:convert';
import 'package:http/http.dart' as http;

const appVersion = '2.5.0';
typedef AppUpdate = ({String tag, Uri apk});

class GitHubUpdateService {
  static const enabled =
      bool.fromEnvironment('ENABLE_GITHUB_UPDATER', defaultValue: true);
  static const _repo = 'tahadeab-ai/ai-road-damage-detection';
  static final _tag = RegExp(r'^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$');

  Future<AppUpdate?> check({String? skipped, http.Client? client}) async {
    if (!enabled) return null;
    final transport = client ?? http.Client();
    try {
      final request = http.Request(
          'GET',
          Uri.https(
              'api.github.com', '/repos/$_repo/releases', {'per_page': '100'}))
        ..followRedirects = false;
      final response = await transport
          .send(request)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 12));
      if (response.statusCode != 200) {
        throw http.ClientException('Release check failed');
      }
      return select(jsonDecode(utf8.decode(response.bodyBytes)) as List,
          skipped: skipped);
    } finally {
      if (client == null) transport.close();
    }
  }

  static AppUpdate? select(List releases, {String? skipped}) {
    AppUpdate? best;
    for (final release in releases.whereType<Map>()) {
      final tag = release['tag_name'];
      final assets = release['assets'];
      if (release['draft'] != false ||
          release['prerelease'] != false ||
          tag is! String ||
          !_tag.hasMatch(tag) ||
          assets is! List) {
        continue;
      }
      if (!_newer(tag, best?.tag ?? 'v$appVersion')) continue;
      for (final asset in assets.whereType<Map>()) {
        final name = asset['name'];
        if (name is! String ||
            !RegExp(r'^[a-zA-Z0-9_.+-]+\.apk$').hasMatch(name)) {
          continue;
        }
        final uri =
            Uri.https('github.com', '/$_repo/releases/download/$tag/$name');
        if (asset['browser_download_url'] == uri.toString()) {
          best = (tag: tag, apk: uri);
          break;
        }
      }
    }
    return best?.tag == skipped ? null : best;
  }

  static bool _newer(String a, String b) {
    final left = a.substring(1).split('.');
    final right = b.substring(1).split('.');
    for (var i = 0; i < 3; i++) {
      final order = BigInt.parse(left[i]).compareTo(BigInt.parse(right[i]));
      if (order != 0) return order > 0;
    }
    return false;
  }
}
