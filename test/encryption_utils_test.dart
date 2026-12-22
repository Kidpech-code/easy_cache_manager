// ignore_for_file: deprecated_member_use_from_same_package
import 'dart:convert';
import 'dart:typed_data';

import 'package:easy_cache_manager/easy_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('aes256 refuses to run instead of returning plaintext', () async {
    final data = Uint8List.fromList(utf8.encode('secret'));
    final key = CacheEncryptionUtils.generateKey();
    for (final call in [
      CacheEncryptionUtils.encrypt,
      CacheEncryptionUtils.decrypt,
    ]) {
      await expectLater(
        call(data, EncryptionType.aes256, key),
        throwsUnsupportedError,
      );
    }
  });

  test('generateKey uses random bytes', () {
    final bytes = base64Decode(CacheEncryptionUtils.generateKey());
    expect(bytes, hasLength(32));
    expect(bytes.toSet().length, greaterThan(1));
    expect(CacheEncryptionUtils.generateKey(),
        isNot(CacheEncryptionUtils.generateKey()));
  });
}
