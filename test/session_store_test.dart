
import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/remote/session_store.dart';

/// A fake key-value store: what the Keychain and SharedPreferences both are
/// to the session, minus the platform.
class _Mem implements KeyValue {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

void main() {
  test('a session kept the old way moves into the secure store once, and is not left behind', () async {
    final secure = _Mem();
    final legacy = _Mem()..data['supabase.auth.token'] = '{"old":"session"}';
    final store = MigratingSessionStorage(secure: secure, legacy: legacy, key: 'supabase.auth.token');
    await store.initialize();
    expect(await store.hasAccessToken(), isTrue);
    expect(await store.accessToken(), '{"old":"session"}');
    expect(secure.data['supabase.auth.token'], '{"old":"session"}');
    expect(legacy.data, isEmpty, reason: 'the copy in plain preferences is gone');
  });

  test('the secure copy wins, writes go there, and removing clears both', () async {
    final secure = _Mem()..data['k'] = 'new';
    final legacy = _Mem()..data['k'] = 'old';
    final store = MigratingSessionStorage(secure: secure, legacy: legacy, key: 'k');
    await store.initialize();
    expect(await store.accessToken(), 'new');
    await store.persistSession('newer');
    expect(secure.data['k'], 'newer');
    expect(legacy.data, isEmpty);
    await store.removePersistedSession();
    expect(await store.hasAccessToken(), isFalse);
  });

  test('a secure store that cannot be read falls back to plain preferences rather than signing out', () async {
    final secure = _Broken();
    final legacy = _Mem()..data['k'] = 'old';
    final store = MigratingSessionStorage(secure: secure, legacy: legacy, key: 'k');
    await store.initialize();
    expect(await store.accessToken(), 'old');
    await store.persistSession('kept');
    expect(legacy.data['k'], 'kept');
  });
}

class _Broken implements KeyValue {
  @override
  Future<String?> read(String key) async => throw StateError('keychain locked');
  @override
  Future<void> write(String key, String value) async => throw StateError('keychain locked');
  @override
  Future<void> delete(String key) async => throw StateError('keychain locked');
}
