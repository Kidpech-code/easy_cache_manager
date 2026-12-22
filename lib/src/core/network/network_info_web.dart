import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;
import 'network_info.dart';

class NetworkInfoImpl implements NetworkInfo {
  final http.Client httpClient;

  NetworkInfoImpl({http.Client? httpClient})
      : httpClient = httpClient ?? http.Client();

  // A cross-origin probe (e.g. google.com) is blocked by CORS and would always
  // report offline, so use the browser's own connectivity flag.
  @override
  Future<bool> get isConnected async => web.window.navigator.onLine;

  @override
  Future<bool> isHostReachable(String host) async {
    try {
      final uri = Uri.parse(host.startsWith('http') ? host : 'https://$host');
      final response = await httpClient.head(uri).timeout(
            const Duration(seconds: 5),
          );
      return response.statusCode >= 200 && response.statusCode < 500;
    } catch (_) {
      return false;
    }
  }
}
