@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:easy_cache_manager/easy_cache_manager.dart' show CacheManager;
import 'package:easy_cache_manager/src/core/network/network_info.dart';
import 'package:easy_cache_manager/src/core/storage/hive_cache_storage.dart';
import 'package:easy_cache_manager/src/data/datasources/network_remote_data_source.dart';
import 'package:easy_cache_manager/src/data/repositories/cache_repository_impl.dart';
import 'package:easy_cache_manager/src/data/repositories/network_repository_impl.dart';
import 'package:easy_cache_manager/src/domain/entities/cache_config.dart';
import 'package:easy_cache_manager/src/domain/usecases/get_bytes_usecase.dart';
import 'package:easy_cache_manager/src/domain/usecases/get_json_usecase.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/isolated_hive_directory.dart';

class _StoreFails extends CacheRepositoryImpl {
  _StoreFails(HiveCacheStorage storage) : super(hiveCacheStorage: storage);

  @override
  Future<void> store(String key, dynamic data,
          {Duration? maxAge,
          Map<String, String>? headers,
          String? etag,
          int? statusCode,
          String contentType = ''}) =>
      throw StateError('disk full');

  @override
  Future<void> storeBytes(String key, Uint8List bytes,
          {Duration? maxAge,
          Map<String, String>? headers,
          String? etag,
          int? statusCode,
          String contentType = ''}) =>
      throw StateError('disk full');
}

class _NetworkStatus implements NetworkInfo {
  _NetworkStatus(this.connected);

  bool connected;

  @override
  Future<bool> get isConnected async => connected;

  @override
  Future<bool> isHostReachable(String host) async => connected;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final hiveDirectory = IsolatedHiveDirectory();
  setUpAll(hiveDirectory.open);
  tearDownAll(hiveDirectory.close);

  late HiveCacheStorage storage;
  var requests = 0;
  final client = MockClient((request) async {
    requests++;
    return http.Response('{"a":1,"nested":{"b":[{"c":2}]}}', 200);
  });

  GetJsonUseCase useCase(NetworkInfo network) => GetJsonUseCase(
        cacheRepository: CacheRepositoryImpl(hiveCacheStorage: storage),
        networkRepository: NetworkRepositoryImpl(
          remoteDataSource: NetworkRemoteDataSourceImpl(client: client),
        ),
        networkInfo: network,
        config: const CacheConfig(),
      );

  setUp(() async {
    requests = 0;
    storage = HiveCacheStorage();
    await storage.initialize();
    await storage.clear();
  });

  tearDown(() async {
    await storage.clear();
    await storage.dispose();
  });

  Future<void> restart() async {
    await storage.dispose();
    storage = HiveCacheStorage();
    await storage.initialize();
  }

  test('JSON from cache keeps its types after the boxes are reopened',
      () async {
    const url = 'https://example.test/restart.json';
    await useCase(_NetworkStatus(true)).execute(url);
    await restart();

    for (final online in [true, false]) {
      final result = await useCase(_NetworkStatus(online)).execute(url);
      expect(result.isFromCache, isTrue);
      final nested = result.data!['nested'] as Map<String, dynamic>;
      expect((nested['b'] as List).first, isA<Map<String, dynamic>>());
    }
    expect(requests, 1);
  });

  test('stale JSON fallback works after the boxes are reopened', () async {
    const url = 'https://example.test/stale.json';
    final failing = MockClient((_) async => throw http.ClientException('x'));
    await useCase(_NetworkStatus(true)).execute(url);
    await restart();

    final result = await GetJsonUseCase(
      cacheRepository: CacheRepositoryImpl(hiveCacheStorage: storage),
      networkRepository: NetworkRepositoryImpl(
        remoteDataSource: NetworkRemoteDataSourceImpl(client: failing),
      ),
      networkInfo: _NetworkStatus(true),
      config: const CacheConfig(),
    ).execute(url, forceRefresh: true);

    expect(result.data, {
      'a': 1,
      'nested': {
        'b': [
          {'c': 2}
        ]
      }
    });
  });

  test('URLs longer than 255 bytes are cached', () async {
    final url = 'https://example.test/${'ก' * 100}?q=${'x' * 300}';
    final first = await useCase(_NetworkStatus(true)).execute(url);
    final second = await useCase(_NetworkStatus(true)).execute(url);

    expect(first.isSuccess, isTrue);
    expect(second.isFromCache, isTrue);
    expect(requests, 1);
    expect(await storage.getAllKeys(), ['json_$url']);
  });

  test('a long manual key can be stored, read and removed', () async {
    final key = 'k' * 400;
    await storage.store(key, 'value', {});
    expect((await storage.retrieve(key))?.data, 'value');
    expect(await storage.exists(key), isTrue);
    await storage.remove(key);
    expect(await storage.exists(key), isFalse);
  });

  test('maxCacheEntries evicts the oldest entries', () async {
    await storage.dispose();
    storage = HiveCacheStorage(maxCacheEntries: 3);
    await storage.initialize();
    for (var i = 0; i < 5; i++) {
      await storage.store('k$i', 'v', {
        'created_at': DateTime.now().millisecondsSinceEpoch + i,
      });
    }
    expect((await storage.getAllKeys())..sort(), ['k2', 'k3', 'k4']);
  });

  test('maxCacheSize evicts the oldest entries', () async {
    await storage.dispose();
    storage = HiveCacheStorage(maxCacheSize: 25);
    await storage.initialize();
    for (var i = 0; i < 5; i++) {
      await storage.store('k$i', '0123456789', {
        'created_at': DateTime.now().millisecondsSinceEpoch + i,
      });
    }
    expect((await storage.getAllKeys())..sort(), ['k3', 'k4']);
    expect(await storage.getTotalSize(), 20);
  });

  test('statusCode and contentType metadata are kept', () async {
    await CacheRepositoryImpl(hiveCacheStorage: storage)
        .store('meta', {'a': 1}, statusCode: 201, contentType: 'text/x');
    final entry = await storage.retrieve('meta');
    expect(entry?.statusCode, 201);
    expect(entry?.contentType, 'text/x');
  });

  test('a failed cache write still returns the fetched data', () async {
    final repository = _StoreFails(storage);
    final network = NetworkRepositoryImpl(
      remoteDataSource: NetworkRemoteDataSourceImpl(client: client),
    );
    final json = await GetJsonUseCase(
      cacheRepository: repository,
      networkRepository: network,
      networkInfo: _NetworkStatus(true),
      config: const CacheConfig(),
    ).execute('https://example.test/a.json');
    final bytes = await GetBytesUseCase(
      cacheRepository: repository,
      networkRepository: network,
      networkInfo: _NetworkStatus(true),
      config: const CacheConfig(),
    ).execute('https://example.test/a.bin');

    expect(json.data?['a'], 1);
    expect(bytes.isSuccess, isTrue);
  });

  test('CacheManager needs no connectivity probe and applies its limits',
      () async {
    final manager = CacheManager(
      config: const CacheConfig(maxCacheEntries: 2, autoCleanup: false),
      remoteDataSource: NetworkRemoteDataSourceImpl(client: client),
    );
    addTearDown(manager.dispose);

    for (var i = 0; i < 3; i++) {
      expect(await manager.getJson('https://example.test/$i'),
          containsPair('a', 1));
    }
    expect(await manager.getAllKeys(), hasLength(2));
  });
}
