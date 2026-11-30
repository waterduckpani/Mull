/// Where the login session lives on the phone: the Keychain on iOS and the
/// encrypted store on Android, instead of plain preferences.
///
/// Supabase keeps the session in SharedPreferences by default, which on iOS
/// is a plist in the app's sandbox and in every unencrypted backup. Moving
/// it has one hard rule: nobody gets signed out by an update. A session
/// found the old way is carried across once and the plain copy removed; a
/// secure store that cannot be read (a locked Keychain on a cold boot) falls
/// back to the plain one rather than losing the session.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// A place to keep one string by key. The Keychain and SharedPreferences
/// both are, minus the platform, which is what makes the migration testable.
abstract class KeyValue {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SecureKeyValue implements KeyValue {
  const SecureKeyValue();

  // Available after the first unlock, and never carried to another device:
  // a session restored onto somebody else's phone from a backup is theirs
  // to use.
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
    aOptions: AndroidOptions(),
  );

  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) => _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

class PrefsKeyValue implements KeyValue {
  const PrefsKeyValue();

  @override
  Future<String?> read(String key) async => (await SharedPreferences.getInstance()).getString(key);
  @override
  Future<void> write(String key, String value) async => (await SharedPreferences.getInstance()).setString(key, value);
  @override
  Future<void> delete(String key) async => (await SharedPreferences.getInstance()).remove(key);
}

/// Supabase's session storage, backed by [secure] and migrating from [legacy].
class MigratingSessionStorage extends LocalStorage {
  MigratingSessionStorage({required this.secure, required this.legacy, required this.key});

  final KeyValue secure;
  final KeyValue legacy;
  final String key;

  /// False once the secure store has thrown: the plain one carries on, as it
  /// always did, and the next launch tries again.
  bool _secureWorks = true;

  @override
  Future<void> initialize() async {
    try {
      final held = await secure.read(key);
      if (held == null) {
        final old = await legacy.read(key);
        if (old != null) {
          await secure.write(key, old);
          debugPrint('mull: session moved into the secure store');
        }
      }
      // Either way no plain copy stays behind.
      await legacy.delete(key);
    } catch (e) {
      debugPrint('mull: secure session store unavailable, staying with preferences ($e)');
      _secureWorks = false;
    }
  }

  @override
  Future<String?> accessToken() async {
    if (_secureWorks) {
      try {
        return await secure.read(key) ?? await legacy.read(key);
      } catch (e) {
        debugPrint('mull: secure session read failed ($e)');
        _secureWorks = false;
      }
    }
    return legacy.read(key);
  }

  @override
  Future<bool> hasAccessToken() async => await accessToken() != null;

  @override
  Future<void> persistSession(String persistSessionString) async {
    if (_secureWorks) {
      try {
        await secure.write(key, persistSessionString);
        await legacy.delete(key);
        return;
      } catch (e) {
        debugPrint('mull: secure session write failed ($e)');
        _secureWorks = false;
      }
    }
    await legacy.write(key, persistSessionString);
  }

  @override
  Future<void> removePersistedSession() async {
    try {
      await secure.delete(key);
    } catch (_) {
      // Nothing to keep either way.
    }
    await legacy.delete(key);
  }
}
