import 'package:http/http.dart' as http;
import 'network_info.dart';

/// Web/WASM NetworkInfo: a cross-origin probe would be blocked by CORS, so
/// this assumes online and lets the real request decide.
class NetworkInfoImpl implements NetworkInfo {
  NetworkInfoImpl({http.Client? httpClient});

  @override
  Future<bool> get isConnected async => true;

  @override
  Future<bool> isHostReachable(String host) async => true;
}
