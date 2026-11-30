import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models.dart';
import 'backend.dart';

/// Photos of bills: kept on the phone, and in the private `receipts` bucket
/// when there is a backend.
///
/// The storage key doubles as the path of the phone's copy, so a bill you
/// attached never needs downloading back, and one somebody else attached is
/// fetched once.
class Receipts {
  static const _bucket = 'receipts';

  static final _uuid = r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}';
  static final _key = RegExp('^$_uuid/$_uuid/$_uuid\\.jpg\$');

  /// Whether [key] has the one shape this app writes. Anything else — from a
  /// modified client, or a server that let it through — is not a bill.
  static bool isKey(String? key) => key != null && _key.hasMatch(key);

  /// The phone's copy of [key]. Refuses any other shape: the key comes off a
  /// row other people can write, and `<group>/../../mull.json` used to be a
  /// path under this phone's storage that removing the bill would delete.
  static Future<File> _local(String key, String? owner) async {
    if (!isKey(key)) throw ArgumentError.value(key, 'key', 'not a bill');
    final dir = await getApplicationSupportDirectory();
    final root = BackendConfig.isConfigured ? '${dir.path}/accounts/${owner ?? 'signed-out'}' : dir.path;
    return File('$root/receipts/$key');
  }

  /// Stores [bytes] as the bill for [expense] and returns its key.
  ///
  /// Uploaded before the key is handed back, so an expense never points
  /// everyone else's phones at a photo that is still only on this one. Throws
  /// [ReceiptException] when that upload fails, and nothing is attached.
  static Future<String> save(Group group, Expense expense, Uint8List bytes) async {
    final owner = Backend.user?.id;
    final key = '${group.id}/${expense.id}/${newId()}.jpg';
    if (Backend.isAvailable && Backend.isSignedIn) {
      try {
        await Backend.client.storage
            .from(_bucket)
            .uploadBinary(key, bytes, fileOptions: const FileOptions(contentType: 'image/jpeg'));
      } on StorageException catch (e) {
        debugPrint('mull: receipt upload failed (${e.statusCode} ${e.message})');
        throw ReceiptException(
          e.statusCode == '404' || e.message.contains('Bucket not found')
              ? "Bills can't be attached yet. The server needs an update."
              : "Couldn't upload the bill. Try again in a moment.",
        );
      } catch (e) {
        debugPrint('mull: receipt upload failed ($e)');
        throw const ReceiptException("Couldn't upload the bill. Check your connection.");
      }
    }
    final file = await _local(key, owner);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
    return key;
  }

  /// The bill on this phone, downloading it first if it is not here yet.
  /// Null when it cannot be had right now.
  static Future<File?> load(String key) async {
    final owner = Backend.user?.id;
    if (!isKey(key)) return null;
    final file = await _local(key, owner);
    if (await file.exists()) return file;
    if (!(Backend.isAvailable && Backend.isSignedIn)) return null;
    try {
      final bytes = await Backend.client.storage.from(_bucket).download(key);
      if (Backend.user?.id != owner) return null;
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      return file;
    } catch (e) {
      debugPrint('mull: receipt download failed ($e)');
      return null;
    }
  }

  /// Takes the photo off the server and the phone. Best effort: the expense
  /// has already stopped pointing at it, which is what anybody sees.
  static Future<void> delete(String key) async {
    final owner = Backend.user?.id;
    if (!isKey(key)) return;
    try {
      final file = await _local(key, owner);
      if (await file.exists()) await file.delete();
      if (Backend.isAvailable && Backend.isSignedIn) {
        await Backend.client.storage.from(_bucket).remove([key]);
      }
    } catch (e) {
      debugPrint('mull: receipt delete failed ($e)');
    }
  }
}

class ReceiptException implements Exception {
  const ReceiptException(this.message);

  final String message;

  @override
  String toString() => message;
}
