@TestOn('vm')
library;

import 'dart:io';

import 'package:easy_cache_manager/src/core/storage/hive_cache_storage.dart';
import 'package:easy_cache_manager/src/core/storage/simple_cache_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/documents';

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  String cacheBox(String name) =>
      '${root.path}/cache/easy_cache_manager/$name.hive';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('easy_cache_location_');
    PathProviderPlatform.instance = _Paths(root.path);
  });

  tearDown(() => root.delete(recursive: true));

  test('cache boxes live in the cache directory; old Documents boxes go',
      () async {
    final legacy = File('${root.path}/documents/easy_cache_entries.hive')
      ..createSync(recursive: true);
    final storage = HiveCacheStorage();
    await storage.initialize();
    await storage.store('k', 'v', {});
    await storage.dispose();

    expect(File(cacheBox('easy_cache_entries')).existsSync(), isTrue);
    expect(legacy.existsSync(), isFalse);
  });

  test('SimpleCacheStorage stays in Documents after CacheManager storage',
      () async {
    final storage = HiveCacheStorage();
    await storage.initialize();
    final simple = SimpleCacheStorage();
    await simple.init();
    await simple.setString('k', 'v');
    await simple.close();
    await storage.dispose();

    expect(File('${root.path}/documents/simple_cache_box.hive').existsSync(),
        isTrue);
  });

  test('an unreadable cache box is dropped instead of failing forever',
      () async {
    File(cacheBox('easy_cache_entries')).createSync(recursive: true);
    await File('test/fixtures/unknown_type_id.hive')
        .copy(cacheBox('easy_cache_entries'));
    final storage = HiveCacheStorage();
    await storage.initialize();
    await storage.store('k', 'v', {});
    expect((await storage.retrieve('k'))?.data, 'v');
    await storage.dispose();
  });
}
