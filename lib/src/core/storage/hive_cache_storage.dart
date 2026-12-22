import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
// import 'package:hive_ce/hive.dart' as hive_core; // Removed unused import
// Removed universal_io/io.dart for WASM/Web compatibility
import '../../domain/entities/cache_entry.dart';
import '../../domain/entities/cache_stats.dart';
import '../../data/models/hive_cache_entry.dart';
import '../../data/models/hive_cache_stats.dart';
import '../policies/eviction_policy.dart';
import '../analytics/cache_analytics.dart';
import 'platform_cache_storage.dart';
import 'native_storage_adapter.dart';

/// High-performance Hive-based cache storage
///
/// Notes:
/// - In many scenarios Hive offers faster read/write than SQL-based approaches
/// - Smaller footprint (no embedded SQL engine)
/// - Type-safe operations
/// - Good memory efficiency
/// - Cross-platform support (Web, Mobile, Desktop)
class HiveCacheStorage implements PlatformCacheStorage {
  static Future<void>? _sharedInitialization;
  static Future<void>? _sharedClosing;
  static int _attachedInstances = 0;

  final EvictionPolicy? evictionPolicy;
  final CacheAnalytics? analytics;

  /// key access map for LRU/analytics
  final Map<String, DateTime> _keyAccessMap = {};

  /// Oldest entries are evicted after a write that exceeds either limit.
  final int maxCacheSize;
  final int maxCacheEntries;

  HiveCacheStorage({
    this.evictionPolicy,
    this.analytics,
    this.maxCacheSize = 100 * 1024 * 1024,
    this.maxCacheEntries = 10000,
  });

  /// Enable verbose logging for troubleshooting (disabled by default)
  static bool loggingEnabled = false;
  static const String _cacheBoxName = 'easy_cache_entries';
  static const String _statsBoxName = 'easy_cache_stats';
  static const String _binaryBoxName = 'easy_cache_binary';

  Box<HiveCacheEntry>? _cacheBox;
  Box<HiveCacheStats>? _statsBox;
  Box<Uint8List>? _binaryBox;
  String? _cacheDirectory;

  HiveCacheStats? _stats;
  Future<void>? _initialization;

  @override
  bool get isSupported => true; // Hive supports all platforms

  @override
  String get storageType => 'Hive NoSQL (High-Performance)';

  @override
  Future<void> initialize() => _initialization ??= _attach();

  Future<void> _attach() async {
    _attachedInstances++;
    try {
      if (_sharedClosing != null) await _sharedClosing;
      if (_sharedInitialization != null) await _sharedInitialization;
      if (!Hive.isBoxOpen(_cacheBoxName) ||
          !Hive.isBoxOpen(_statsBoxName) ||
          !Hive.isBoxOpen(_binaryBoxName)) {
        _sharedInitialization = _openSharedBoxes();
        await _sharedInitialization;
      }
      _cacheBox = Hive.box<HiveCacheEntry>(_cacheBoxName);
      _statsBox = Hive.box<HiveCacheStats>(_statsBoxName);
      _binaryBox = Hive.box<Uint8List>(_binaryBoxName);
      _stats = _statsBox!.get('main');
      await _initializeCacheDirectory();
    } catch (e) {
      _attachedInstances--;
      _initialization = null;
      if (_attachedInstances == 0) _sharedInitialization = null;
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to initialize: $e');
      }
      rethrow;
    }
  }

  Future<void> _openSharedBoxes() async {
    _registerAdapters();
    final path = await _boxDirectory();
    await _openBox<HiveCacheEntry>(_cacheBoxName, path);
    await _openBox<HiveCacheStats>(_statsBoxName, path);
    await _openBox<Uint8List>(_binaryBoxName, path);
    final statsBox = Hive.box<HiveCacheStats>(_statsBoxName);
    if (statsBox.get('main') == null) {
      await statsBox.put('main', HiveCacheStats());
    }
  }

  static bool _adaptersRegistered = false;

  static void _registerAdapters() {
    if (_adaptersRegistered) return;
    if (Hive.isAdapterRegistered(0) || Hive.isAdapterRegistered(1)) {
      throw StateError('easy_cache_manager reserves Hive typeId 0 and 1, but '
          'another adapter is already registered with one of them.');
    }
    Hive.registerAdapter(HiveCacheEntryAdapter());
    Hive.registerAdapter(HiveCacheStatsAdapter());
    _adaptersRegistered = true;
  }

  /// Boxes are opened with an explicit path so the app's Hive home is left
  /// alone. Returns null on web, where Hive uses IndexedDB.
  static Future<String?> _boxDirectory() async {
    if (kIsWeb) return null;
    String base;
    try {
      base = await NativeStorageAdapter.getCacheDirectory();
    } catch (_) {
      // No path_provider (plain Dart tests): fall back to the temp directory.
      return '${NativeStorageAdapter.systemTempPath}/easy_cache_manager';
    }
    await _deleteLegacyBoxes();
    return '$base/easy_cache_manager';
  }

  /// Versions before 0.3.0 kept the boxes in Documents (backed up to iCloud
  /// and never purged). The data is only a cache, so it is dropped once.
  static Future<void> _deleteLegacyBoxes() async {
    try {
      final documents = await NativeStorageAdapter.getDocumentsDirectory();
      for (final name in [_cacheBoxName, _statsBoxName, _binaryBoxName]) {
        // deleteBoxFromDisk would delete an open box of the same name.
        if (!Hive.isBoxOpen(name) &&
            await Hive.boxExists(name, path: documents)) {
          await Hive.deleteBoxFromDisk(name, path: documents);
        }
      }
    } catch (_) {
      // Best effort: leftovers only waste space.
    }
  }

  static Future<void> _openBox<E>(String name, String? path) async {
    if (Hive.isBoxOpen(name)) return;
    try {
      await Hive.openBox<E>(name, path: path);
    } catch (_) {
      // An unreadable box would break every later call; it is only a cache.
      await Hive.deleteBoxFromDisk(name, path: path);
      await Hive.openBox<E>(name, path: path);
    }
  }

  Future<void> _initializeCacheDirectory() async {
    if (kIsWeb) return; // No file system on web/wasm
    try {
      final tempDirectoryPath = await NativeStorageAdapter.getCacheDirectory();
      _cacheDirectory = '$tempDirectoryPath/easy_cache_hive';
      // Only create directory if not on Web/WASM
    } catch (e) {
      // Fallback: skip directory creation on Web/WASM
      _cacheDirectory = null;
    }
  }

  @override
  Future<void> store(
      String key, dynamic data, Map<String, dynamic> metadata) async {
    _requireOpenBoxes();
    try {
      final now = DateTime.now();
      final entryCount = _cacheBox?.length ?? 0;
      final currentSize = _stats?.totalSizeInBytes ?? 0;

      // Eviction policy check
      if (evictionPolicy != null &&
          evictionPolicy!.shouldEvict(
              key, currentSize, maxCacheSize, entryCount, maxCacheEntries)) {
        final toEvict = evictionPolicy!.selectKeysToEvict(_keyAccessMap, 1);
        for (final k in toEvict) {
          await remove(k);
          analytics?.recordEvent(CacheAnalyticsEvent(type: 'evict', key: k));
        }
      }

      final entry = HiveCacheEntry(
        key: key,
        data: data,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
            metadata['created_at'] ?? now.millisecondsSinceEpoch),
        expiresAt: metadata['expires_at'] != null
            ? DateTime.fromMillisecondsSinceEpoch(metadata['expires_at'])
            : metadata['maxAge'] != null
                ? now.add(Duration(milliseconds: metadata['maxAge'] as int))
                : null,
        headers: metadata['headers'] != null
            ? Map<String, String>.from(metadata['headers'])
            : null,
        etag: metadata['etag'],
        statusCode: metadata['status_code'],
        contentType: metadata['content_type'] ?? 'application/json',
        sizeInBytes: metadata['size_in_bytes'] ?? _calculateSize(data),
        isBinary: false,
      );

      final sw = Stopwatch()..start();
      await _cacheBox!.put(_boxKey(key), entry);
      sw.stop();
      _keyAccessMap[key] = now;
      analytics?.recordEvent(CacheAnalyticsEvent(
          type: 'store',
          key: key,
          sizeBytes: entry.sizeInBytes,
          latency: sw.elapsed));

      // Update stats
      _stats!.totalEntries = _cacheBox!.length;
      _stats!.totalSizeInBytes += entry.sizeInBytes;
      await _statsBox!.put('main', _stats!);
      await _evictOverLimits();
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to store $key: $e');
      }
      rethrow;
    }
  }

  @override
  Future<void> storeBytes(
      String key, Uint8List bytes, Map<String, dynamic> metadata) async {
    _requireOpenBoxes();
    try {
      final now = DateTime.now();
      String? filePath;

      // For large files, store in file system; small ones in Hive
      const maxInMemorySize = 1024 * 1024; // 1MB threshold

      if (bytes.length > maxInMemorySize &&
          !kIsWeb &&
          _cacheDirectory != null) {
        // Store large binary in file system (native only)
        // On Web/WASM, skip file system, store in Hive only
        // File operations removed for WASM/Web compatibility
        await _binaryBox!.put(_boxKey(key), bytes);
        filePath = null;
      } else {
        // Store in Hive for fast access
        await _binaryBox!.put(_boxKey(key), bytes);
      }

      final entry = HiveCacheEntry(
        key: key,
        data: filePath ?? 'hive_binary_$key',
        createdAt: DateTime.fromMillisecondsSinceEpoch(
            metadata['created_at'] ?? now.millisecondsSinceEpoch),
        expiresAt: metadata['expires_at'] != null
            ? DateTime.fromMillisecondsSinceEpoch(metadata['expires_at'])
            : metadata['maxAge'] != null
                ? now.add(Duration(milliseconds: metadata['maxAge'] as int))
                : null,
        headers: metadata['headers'] != null
            ? Map<String, String>.from(metadata['headers'])
            : null,
        etag: metadata['etag'],
        statusCode: metadata['status_code'],
        contentType: metadata['content_type'] ?? 'application/octet-stream',
        sizeInBytes: bytes.length,
        isBinary: true,
        filePath: filePath,
      );

      await _cacheBox!.put(_boxKey(key), entry);

      // Update stats
      _stats!.totalEntries = _cacheBox!.length;
      _stats!.totalSizeInBytes += entry.sizeInBytes;
      await _statsBox!.put('main', _stats!);
      await _evictOverLimits();
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to store bytes $key: $e');
      }
      rethrow;
    }
  }

  void _requireOpenBoxes() {
    if (_cacheBox?.isOpen != true ||
        _statsBox?.isOpen != true ||
        _binaryBox?.isOpen != true) {
      throw StateError('HiveCacheStorage is not initialized or is closed.');
    }
  }

  @override
  Future<CacheEntry?> retrieve(String key) async {
    try {
      final sw = Stopwatch()..start();
      final entry = _cacheBox!.get(_boxKey(key));
      sw.stop();
      _keyAccessMap[key] = DateTime.now();
      if (entry == null) {
        _stats!.incrementMiss();
        await _statsBox!.put('main', _stats!);
        analytics?.recordEvent(
            CacheAnalyticsEvent(type: 'miss', key: key, latency: sw.elapsed));
        return null;
      }

      // Check expiration
      if (entry.isExpired) {
        await remove(key);
        _stats!.incrementMiss();
        await _statsBox!.put('main', _stats!);
        analytics?.recordEvent(
            CacheAnalyticsEvent(type: 'miss', key: key, latency: sw.elapsed));
        return null;
      }

      _stats!.incrementHit();
      await _statsBox!.put('main', _stats!);
      analytics?.recordEvent(
          CacheAnalyticsEvent(type: 'hit', key: key, latency: sw.elapsed));

      return entry.toEntity();
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to retrieve $key: $e');
      }
      return null;
    }
  }

  @override
  Future<Uint8List?> retrieveBytes(String key) async {
    try {
      final entry = _cacheBox!.get(_boxKey(key));
      if (entry == null || !entry.isBinary) {
        _stats!.incrementMiss();
        await _statsBox!.put('main', _stats!);
        return null;
      }

      // Check expiration
      if (entry.isExpired) {
        await remove(key);
        _stats!.incrementMiss();
        await _statsBox!.put('main', _stats!);
        return null;
      }

      // On Web/WASM, always load from Hive
      Uint8List? bytes = _binaryBox!.get(_boxKey(key));

      if (bytes != null) {
        _stats!.incrementHit();
      } else {
        _stats!.incrementMiss();
      }
      await _statsBox!.put('main', _stats!);

      return bytes;
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to retrieve bytes $key: $e');
      }
      return null;
    }
  }

  @override
  Future<bool> exists(String key) async {
    try {
      final entry = _cacheBox!.get(_boxKey(key));
      if (entry == null) return false;

      // Check expiration
      if (entry.isExpired) {
        await remove(key);
        return false;
      }

      return true;
    } catch (e) {
      return false;
    }
  }

  @override
  Future<void> remove(String key) async {
    try {
      final entry = _cacheBox!.get(_boxKey(key));
      if (entry != null) {
        // Remove binary data if exists
        if (entry.isBinary) {
          // On Web/WASM, always use Hive for binary storage
          await _binaryBox!.delete(_boxKey(key));
        }

        // Update stats
        _stats!.totalSizeInBytes -= entry.sizeInBytes;
        _stats!.totalEntries = _cacheBox!.length - 1;

        // Remove from cache
        await _cacheBox!.delete(_boxKey(key));
        await _statsBox!.put('main', _stats!);
        _keyAccessMap.remove(key);
        analytics?.recordEvent(CacheAnalyticsEvent(type: 'evict', key: key));
      }
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to remove $key: $e');
      }
    }
  }

  @override
  Future<void> clear() async {
    try {
      // Clear all boxes
      await _cacheBox!.clear();
      await _binaryBox!.clear();

      // On Web/WASM, skip file system directory clearing

      // Reset stats
      _stats!.reset();
      await _statsBox!.put('main', _stats!);
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to clear: $e');
      }
    }
  }

  @override
  Future<List<String>> getAllKeys() async {
    try {
      // Ensure initialization is complete
      if (_cacheBox == null) {
        await initialize();
      }
      return _cacheBox?.values.map((entry) => entry.key).toList() ?? [];
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to get all keys: $e');
      }
      return [];
    }
  }

  @override
  Future<CacheStats> getStats() async {
    try {
      // Ensure initialization is complete
      if (_cacheBox == null || _statsBox == null || _stats == null) {
        await initialize();
        _stats ??= HiveCacheStats();
      }

      // Update real-time stats safely
      _stats!.totalEntries = _cacheBox?.length ?? 0;

      // Calculate total size from all entries
      int totalSize = 0;
      if (_cacheBox != null) {
        for (final entry in _cacheBox!.values) {
          totalSize += entry.sizeInBytes;
        }
      }
      _stats!.totalSizeInBytes = totalSize;

      // Save stats if possible
      if (_statsBox != null) {
        await _statsBox!.put('main', _stats!);
      }

      return _stats!.toEntity();
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to get stats: $e');
      }
      // Return safe default stats
      return CacheStats(
        totalEntries: 0,
        totalSizeInBytes: 0,
        hitCount: 0,
        missCount: 0,
        evictionCount: 0,
        hitRate: 0.0,
        lastCleanup: DateTime.now(),
        averageLoadTime: Duration.zero,
      );
    }
  }

  @override
  Future<void> cleanup() async {
    try {
      final now = DateTime.now();
      final expiredKeys = <String>[];

      // Find expired entries (super fast iteration)
      for (final entry in _cacheBox!.values) {
        if (entry.isExpired) {
          expiredKeys.add(entry.key);
        }
      }

      // Remove expired entries
      for (final key in expiredKeys) {
        await remove(key);
      }

      // Policy-based cleanup (e.g. max entries)
      if (evictionPolicy != null) {
        final entryCount = _cacheBox?.length ?? 0;
        if (evictionPolicy!
            .shouldEvict('', 0, 0, entryCount, maxCacheEntries)) {
          final toEvict = evictionPolicy!
              .selectKeysToEvict(_keyAccessMap, entryCount - maxCacheEntries);
          for (final k in toEvict) {
            await remove(k);
          }
        }
      }

      // Update cleanup stats
      _stats!.incrementEviction(expiredKeys.length);
      _stats!.lastCleanup = now;
      await _statsBox!.put('main', _stats!);
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to cleanup: $e');
      }
    }
  }

  @override
  Future<int> getTotalSize() async {
    final stats = await getStats();
    return stats.totalSizeInBytes;
  }

  @override
  Future<int> getEntryCount() async {
    return _cacheBox?.length ?? 0;
  }

  @override
  Future<void> dispose() async {
    try {
      if (_initialization != null) await _initialization;
      if (_cacheBox == null) return;
      _attachedInstances--;
      if (_attachedInstances == 0) {
        final closing = Future.wait([
          if (_cacheBox!.isOpen) _cacheBox!.close(),
          if (_statsBox!.isOpen) _statsBox!.close(),
          if (_binaryBox!.isOpen) _binaryBox!.close(),
        ]);
        _sharedClosing = closing;
        try {
          await closing;
        } finally {
          _sharedInitialization = null;
          _sharedClosing = null;
        }
      }
      _cacheBox = null;
      _statsBox = null;
      _binaryBox = null;
      _stats = null;
      _initialization = null;
    } catch (e) {
      if (loggingEnabled && kDebugMode) {
        debugPrint('HiveCacheStorage: Failed to dispose: $e');
      }
    }
  }

  // Private helper methods

  // Hive writes a key's UTF-8 length in one byte; shorter keys keep their form.
  static String _boxKey(String key) {
    final bytes = utf8.encode(key);
    return bytes.length <= 255 ? key : 'sha256_${sha256.convert(bytes)}';
  }

  /// Removes the oldest entries (by createdAt) until both limits hold.
  Future<void> _evictOverLimits() async {
    var size = 0;
    for (final entry in _cacheBox!.values) {
      size += entry.sizeInBytes;
    }
    var count = _cacheBox!.length;
    if (count <= maxCacheEntries && size <= maxCacheSize) return;

    final oldestFirst = _cacheBox!.values.toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    var evicted = 0;
    for (final entry in oldestFirst) {
      if (count <= maxCacheEntries && size <= maxCacheSize) break;
      await remove(entry.key);
      count--;
      size -= entry.sizeInBytes;
      evicted++;
    }
    _stats!
      ..totalSizeInBytes = size
      ..incrementEviction(evicted);
    await _statsBox!.put('main', _stats!);
  }

  int _calculateSize(dynamic data) {
    if (data is String) {
      return utf8.encode(data).length;
    } else if (data is Map || data is List) {
      try {
        return utf8.encode(jsonEncode(data)).length;
      } catch (e) {
        return data.toString().length;
      }
    }
    return data.toString().length;
  }

  /// Get detailed performance metrics
  Map<String, dynamic> getPerformanceMetrics() {
    return {
      'storage_type': storageType,
      'total_entries': _cacheBox?.length ?? 0,
      'binary_entries': _binaryBox?.length ?? 0,
      'hit_rate': _stats?.hitRate ?? 0.0,
      'average_load_time_ms': _stats != null
          ? _stats!.toEntity().averageLoadTime.inMilliseconds
          : 0,
      'last_cleanup': _stats?.lastCleanup.toIso8601String(),
      'platform_optimized': !kIsWeb, // File system optimization available
    };
  }
}
