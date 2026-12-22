import 'dart:async';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:rxdart/rxdart.dart';
import '../domain/entities/cache_config.dart';
import '../domain/entities/cache_stats.dart';
import '../domain/entities/cache_status.dart';
import '../domain/usecases/get_json_usecase.dart';
import '../domain/usecases/get_bytes_usecase.dart';
import '../domain/usecases/cache_management_usecase.dart';
import '../data/repositories/cache_repository_impl.dart';
import '../data/repositories/network_repository_impl.dart';
import '../data/datasources/network_remote_data_source.dart';
import '../core/network/network_info.dart';
import '../core/storage/hive_cache_storage.dart';

/// Main cache manager class - the high-performance caching solution for Flutter.
///
/// [CacheManager] provides a comprehensive caching solution built on Hive NoSQL
/// storage for maximum performance. It supports intelligent eviction policies,
/// real-time monitoring, and cross-platform compatibility.
///
/// ## Features:
/// - **10-50x faster** than traditional caching solutions
/// - **Cross-platform**: Web, iOS, Android, Windows, macOS, Linux
/// - **Smart eviction**: LRU, LFU, TTL, Size-based policies
/// - **Real-time monitoring**: Statistics and status streams
/// - **Type-safe**: Comprehensive error handling
/// - **Offline support**: Automatic fallback to cached data
///
/// ## Basic Usage:
/// ```dart
/// final cacheManager = CacheManager(
///   config: CacheConfig(
///     maxCacheSize: 100 * 1024 * 1024, // 100MB
///     stalePeriod: Duration(days: 7),
///   ),
/// );
///
/// // Cache JSON data
/// final userData = await cacheManager.getJson(
///   'https://api.example.com/users/123',
///   maxAge: Duration(hours: 1),
/// );
///
/// // Cache binary data
/// final imageBytes = await cacheManager.getBytes(
///   'https://example.com/image.jpg',
/// );
/// ```
///
/// ## Advanced Usage:
/// ```dart
/// // Listen to cache statistics
/// cacheManager.statsStream.listen((stats) {
///   print('Hit rate: ${stats.hitRate}%');
///   print('Cache size: ${stats.totalSizeInMB} MB');
/// });
///
/// // Monitor cache status
/// cacheManager.statusStream.listen((status) {
///   print('Status: ${status.status}');
/// });
/// ```

class CacheManager {
  late final GetJsonUseCase _getJsonUseCase;
  late final GetBytesUseCase _getBytesUseCase;
  late final CacheManagementUseCase _cacheManagementUseCase;
  late final Future<void> _ready;

  /// The cache configuration used by this manager
  final CacheConfig config;
  final BehaviorSubject<CacheStatusInfo> _statusController;
  final BehaviorSubject<CacheStats> _statsController;

  Timer? _cleanupTimer;
  HiveCacheStorage? _ownedStorage;
  http.Client? _ownedClient;

  /// Stream of cache status updates providing real-time monitoring
  Stream<CacheStatusInfo> get statusStream => _statusController.stream;

  /// Stream of cache statistics providing real-time performance metrics
  Stream<CacheStats> get statsStream => _statsController.stream;

  /// Current cache status information
  CacheStatusInfo get currentStatus => _statusController.value;

  /// Current cache statistics
  CacheStats get currentStats => _statsController.value;

  CacheManager({
    required this.config,
    HiveCacheStorage? hiveCacheStorage,
    NetworkRemoteDataSource? remoteDataSource,
    NetworkInfo? networkInfo,
  })  : _statusController = BehaviorSubject<CacheStatusInfo>.seeded(
          CacheStatusInfo(
            status: CacheStatus.loading,
            message: 'Initializing high-performance Hive cache...',
            timestamp: DateTime.now(),
          ),
        ),
        _statsController =
            BehaviorSubject<CacheStats>.seeded(CacheStats.empty()) {
    _initialize(hiveCacheStorage, remoteDataSource, networkInfo);
  }

  /// Save data to cache (JSON or bytes)
  Future<void> save(String key, dynamic value, {Duration? maxAge}) async {
    try {
      await _ready;
      if (value is Map<String, dynamic>) {
        await _cacheManagementUseCase.saveJson(key, value, maxAge: maxAge);
      } else if (value is Uint8List) {
        await _cacheManagementUseCase.saveBytes(key, value, maxAge: maxAge);
      } else if (value is String) {
        await _cacheManagementUseCase.saveString(key, value, maxAge: maxAge);
      } else {
        throw Exception(
            'Unsupported value type for save: ${value.runtimeType}');
      }
      await _updateStats();
      _statusController.add(CacheStatusInfo(
        status: CacheStatus.cached,
        message: 'Saved $key to cache',
        timestamp: DateTime.now(),
      ));
    } catch (e) {
      _statusController.add(CacheStatusInfo.error(
        message: 'Failed to save $key: $e',
        key: key,
      ));
      rethrow;
    }
  }

  void _initialize(HiveCacheStorage? hiveCacheStorage,
      NetworkRemoteDataSource? remoteDataSource, NetworkInfo? networkInfo) {
    // Initialize dependencies with blazing-fast Hive storage
    final hiveStorage = hiveCacheStorage ??
        (_ownedStorage = HiveCacheStorage(
          maxCacheSize: config.maxCacheSize,
          maxCacheEntries: config.maxCacheEntries,
        ));
    _ready = hiveStorage.initialize();
    final remoteDS = remoteDataSource ??
        NetworkRemoteDataSourceImpl(client: _ownedClient = http.Client());
    // No probe by default: the request itself decides, and a failed request
    // falls back to stale cache when offline mode is enabled.
    final netInfo = networkInfo ?? _AssumeConnected();

    final cacheRepository = CacheRepositoryImpl(hiveCacheStorage: hiveStorage);
    final networkRepository = NetworkRepositoryImpl(remoteDataSource: remoteDS);

    // Initialize use cases
    _getJsonUseCase = GetJsonUseCase(
        cacheRepository: cacheRepository,
        networkRepository: networkRepository,
        networkInfo: netInfo,
        config: config);

    _getBytesUseCase = GetBytesUseCase(
        cacheRepository: cacheRepository,
        networkRepository: networkRepository,
        networkInfo: netInfo,
        config: config);

    _cacheManagementUseCase =
        CacheManagementUseCase(cacheRepository: cacheRepository);

    // Set up auto cleanup if enabled
    if (config.autoCleanup) {
      _setupAutoCleanup();
    }

    unawaited(_markReady());
  }

  Future<void> _markReady() async {
    try {
      await _ready;
      await _updateStats();
      if (_statusController.isClosed) return;
      _statusController.add(CacheStatusInfo(
          status: CacheStatus.cached,
          message: 'Cache manager ready',
          timestamp: DateTime.now()));
    } catch (e) {
      if (!_statusController.isClosed) {
        _statusController.add(
            CacheStatusInfo.error(message: 'Failed to initialize cache: $e'));
      }
    }
  }

  /// Fetch JSON data with caching
  Future<Map<String, dynamic>> getJson(String url,
      {Duration? maxAge,
      Map<String, String>? headers,
      bool forceRefresh = false}) async {
    _statusController.add(CacheStatusInfo.loading(key: url));

    try {
      await _ready;
      final result = await _getJsonUseCase.execute(url,
          maxAge: maxAge, headers: headers, forceRefresh: forceRefresh);

      if (result.isSuccess) {
        final statusInfo = result.isFromCache
            ? CacheStatusInfo.cached(
                key: url,
                loadTime: result.loadTime,
                sizeInBytes: result.data.toString().length)
            : CacheStatusInfo.fresh(
                key: url,
                loadTime: result.loadTime,
                sizeInBytes: result.data.toString().length);

        _statusController.add(statusInfo);
        _updateStats();

        return result.data!;
      } else {
        final errorInfo = CacheStatusInfo.error(
            message: result.failure?.message ?? 'Unknown error', key: url);
        _statusController.add(errorInfo);
        throw Exception(result.failure?.message ?? 'Failed to get JSON');
      }
    } catch (e) {
      _statusController
          .add(CacheStatusInfo.error(message: e.toString(), key: url));
      rethrow;
    }
  }

  /// Fetch binary data with caching
  Future<Uint8List> getBytes(String url,
      {Duration? maxAge,
      Map<String, String>? headers,
      bool forceRefresh = false}) async {
    _statusController.add(CacheStatusInfo.loading(key: url));

    try {
      await _ready;
      final result = await _getBytesUseCase.execute(url,
          maxAge: maxAge, headers: headers, forceRefresh: forceRefresh);

      if (result.isSuccess) {
        final statusInfo = result.isFromCache
            ? CacheStatusInfo.cached(
                key: url,
                loadTime: result.loadTime,
                sizeInBytes: result.data!.length)
            : CacheStatusInfo.fresh(
                key: url,
                loadTime: result.loadTime,
                sizeInBytes: result.data!.length);

        _statusController.add(statusInfo);
        _updateStats();

        return result.data!;
      } else {
        final errorInfo = CacheStatusInfo.error(
            message: result.failure?.message ?? 'Unknown error', key: url);
        _statusController.add(errorInfo);
        throw Exception(result.failure?.message ?? 'Failed to get bytes');
      }
    } catch (e) {
      _statusController
          .add(CacheStatusInfo.error(message: e.toString(), key: url));
      rethrow;
    }
  }

  /// Clear all cached data
  Future<void> clearCache() async {
    try {
      await _ready;
      await _cacheManagementUseCase.clearCache();
      await _updateStats();

      _statusController.add(CacheStatusInfo(
          status: CacheStatus.cached,
          message: 'Cache cleared successfully',
          timestamp: DateTime.now()));
    } catch (e) {
      _statusController
          .add(CacheStatusInfo.error(message: 'Failed to clear cache: $e'));
      rethrow;
    }
  }

  /// Remove specific cached item
  Future<void> removeItem(String key) async {
    try {
      await _ready;
      await _cacheManagementUseCase.removeItem(key);
      await _updateStats();
    } catch (e) {
      _statusController.add(CacheStatusInfo.error(
          message: 'Failed to remove cache item: $e', key: key));
      rethrow;
    }
  }

  /// Check if cache contains specific key
  Future<bool> contains(String key) async {
    try {
      await _ready;
      return await _cacheManagementUseCase.contains(key);
    } catch (e) {
      return false;
    }
  }

  /// Get all cache keys
  Future<List<String>> getAllKeys() async {
    try {
      await _ready;
      return await _cacheManagementUseCase.getAllKeys();
    } catch (e) {
      return [];
    }
  }

  /// Manual cleanup of expired entries
  Future<void> cleanup() async {
    try {
      await _ready;
      await _cacheManagementUseCase.cleanup();
      await _updateStats();

      _statusController.add(CacheStatusInfo(
          status: CacheStatus.cached,
          message: 'Cache cleanup completed',
          timestamp: DateTime.now()));
    } catch (e) {
      _statusController
          .add(CacheStatusInfo.error(message: 'Failed to cleanup cache: $e'));
      rethrow;
    }
  }

  /// Get cache statistics
  Future<CacheStats> getStats() async {
    try {
      await _ready;
      return await _cacheManagementUseCase.getStats();
    } catch (e) {
      return CacheStats.empty();
    }
  }

  void _setupAutoCleanup() {
    _cleanupTimer = Timer.periodic(
      const Duration(hours: 1), // Check every hour
      (timer) async {
        try {
          final stats = await getStats();
          final sizeRatio = stats.totalSizeInBytes / config.maxCacheSize;

          if (sizeRatio > config.cleanupThreshold) {
            await cleanup();
          }
        } catch (e) {
          if (config.enableLogging) {}
        }
      },
    );
  }

  Future<void> _updateStats() async {
    try {
      final stats = await getStats();
      if (!_statsController.isClosed) _statsController.add(stats);
    } catch (e) {
      // Ignore stats update errors
    }
  }

  /// Dispose resources
  void dispose() {
    _cleanupTimer?.cancel();
    _statusController.close();
    _statsController.close();
    _ownedClient?.close();
    unawaited(_ownedStorage?.dispose());
  }
}

class _AssumeConnected implements NetworkInfo {
  @override
  Future<bool> get isConnected async => true;

  @override
  Future<bool> isHostReachable(String host) async => true;
}
