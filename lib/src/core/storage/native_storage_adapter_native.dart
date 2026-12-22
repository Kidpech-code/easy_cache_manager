import 'dart:io';
import 'package:path_provider/path_provider.dart';

/// Native (mobile/desktop) storage adapter
class NativeStorageAdapter {
  static String get systemTempPath => Directory.systemTemp.path;

  static Future<String> getDocumentsDirectory() async {
    final directory = await getApplicationDocumentsDirectory();
    return directory.path;
  }

  static Future<String> getSupportDirectory() async {
    final directory = await getApplicationSupportDirectory();
    return directory.path;
  }

  /// Not backed up to iCloud on iOS; the OS may purge it under pressure.
  static Future<String> getCacheDirectory() async {
    final directory = await getApplicationCacheDirectory();
    return directory.path;
  }
}
