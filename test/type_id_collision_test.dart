@TestOn('vm')
library;

import 'package:easy_cache_manager/src/core/storage/hive_cache_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'support/isolated_hive_directory.dart';

class _AppModel {}

class _AppAdapter extends TypeAdapter<_AppModel> {
  @override
  final int typeId = 0;

  @override
  _AppModel read(BinaryReader reader) => _AppModel();

  @override
  void write(BinaryWriter writer, _AppModel obj) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final hiveDirectory = IsolatedHiveDirectory();
  setUpAll(hiveDirectory.open);
  tearDownAll(hiveDirectory.close);

  test('an app adapter on typeId 0 is reported instead of misread', () async {
    Hive.registerAdapter(_AppAdapter());
    await expectLater(
      HiveCacheStorage().initialize(),
      throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('typeId'))),
    );
  });
}
