import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

/// Pinned from tahadeab-ai/edge-modelops-registry model-v1.0.7,
/// ai-road-damage-detection.json. Review tensor compatibility before updating.
class ModelStore {
  static const _source =
      'https://huggingface.co/tahadhiab/velopath-road-damage-yolo11/resolve/e9f0bda9f0295e964f0ac4de967f2e9b0660986d/yolo11n_int8.tflite';
  static const _digest =
      'c9e96a6c569aa28116ebd639bd7aa2d21f7239d84e74a717e3a0c08996a23595';
  static const _size = 3169867;

  static Future<File> _file() async =>
      File('${(await getApplicationSupportDirectory()).path}/$_digest.tflite');

  static Uint8List verify(Uint8List bytes) {
    if (bytes.length != _size || sha256.convert(bytes).toString() != _digest) {
      throw const FormatException('Invalid model');
    }
    return bytes;
  }

  static Future<Uint8List> read() async =>
      verify(await (await _file()).readAsBytes());

  static Future<void> download() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final data = await _fetch(client).timeout(const Duration(seconds: 60));
      final target = await _file();
      final temp = await File('${target.path}.part')
          .writeAsBytes(verify(data), flush: true);
      await temp.rename(target.path);
    } finally {
      client.close(force: true);
    }
  }

  static Future<Uint8List> _fetch(HttpClient client) async {
    var uri = Uri.parse(_source);
    for (var i = 0; i < 5; i++) {
      if (uri.scheme != 'https' ||
          !(uri.host == 'huggingface.co' ||
              uri.host.endsWith('.huggingface.co') ||
              uri.host.endsWith('.hf.co'))) {
        throw const FormatException('Unsafe redirect');
      }
      final request = await client.getUrl(uri)
        ..followRedirects = false;
      final response = await request.close();
      if (response.isRedirect) {
        uri = uri.resolve(response.headers.value(HttpHeaders.locationHeader)!);
        await response.drain<void>();
        continue;
      }
      if (response.statusCode != 200) throw HttpException('Model unavailable');
      final data = BytesBuilder();
      await for (final chunk in response) {
        if (data.length + chunk.length > _size) {
          throw const FormatException('Oversized model');
        }
        data.add(chunk);
      }
      return data.takeBytes();
    }
    throw HttpException('Too many redirects');
  }
}
