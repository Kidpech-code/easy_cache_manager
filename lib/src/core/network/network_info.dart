import 'package:http/http.dart' as http;
// Browsers cannot probe connectivity (CORS), so the web stub assumes online.
import 'network_info_web_stub.dart'
    if (dart.library.io) 'network_info_native_impl.dart';

/// Network connectivity checker
abstract class NetworkInfo {
  Future<bool> get isConnected;
  Future<bool> isHostReachable(String host);

  /// Factory constructor that returns platform-specific implementation
  factory NetworkInfo({http.Client? httpClient}) = NetworkInfoImpl;
}
