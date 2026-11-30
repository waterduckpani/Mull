import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/store.dart';

void main() {
  test('session changes keep pending ledgers and invites with their account', () async {
    final dir = await Directory.systemTemp.createTemp('mull-accounts');
    addTearDown(() => dir.delete(recursive: true));
    final alice = await MullStore.loadFrom(dir, owner: 'alice', scoped: true);
    alice.completeOnboarding(name: 'Alice');
    alice.addGroup('Unsynced dinner', ['Guest']);
    await alice.rememberInvite('abcdefghjk');

    final guest = await MullStore.loadFrom(dir, scoped: true);
    final bob = await MullStore.loadFrom(dir, owner: 'bob', scoped: true);
    for (final store in [guest, bob]) {
      expect(store.groups, isEmpty);
      expect(store.profile.name, isEmpty);
      expect(store.pendingInvite, isNull);
    }
    await bob.forgetAccount();
    final again = await MullStore.loadFrom(dir, owner: 'alice', scoped: true);
    expect(again.groups.single.name, 'Unsynced dinner');
    expect(again.pendingInvite, 'abcdefghjk');
    again.clock = () => DateTime.now().add(const Duration(days: 8));
    expect(again.pendingInvite, isNull);
  });

  test('only the linked owner can import an older ledger', () async {
    final dir = await Directory.systemTemp.createTemp('mull-upgrade');
    addTearDown(() => dir.delete(recursive: true));
    final old = await MullStore.loadFrom(dir);
    old.completeOnboarding(name: 'Alice');
    old.addGroup('Trip', ['Bob']).you!.userId = 'alice';
    await old.flush();
    final bob = await MullStore.loadFrom(dir, owner: 'bob', scoped: true);
    expect(bob.groups, isEmpty);
    final alice = await MullStore.loadFrom(dir, owner: 'alice', scoped: true);
    expect(alice.groups.single.name, 'Trip');
    expect(alice.profile.name, 'Alice');
  });
  test('an older ledger that was never pulled goes to whoever signs in first', () async {
    final dir = await Directory.systemTemp.createTemp('mull-upgrade-offline');
    addTearDown(() => dir.delete(recursive: true));
    final old = await MullStore.loadFrom(dir);
    old.completeOnboarding(name: 'Alice');
    old.addGroup('Trip', ['Bob']);
    await old.flush();
    final alice = await MullStore.loadFrom(dir, owner: 'alice', scoped: true);
    expect(alice.groups.single.name, 'Trip');
    expect(alice.profile.name, 'Alice');
  });
  test('the receipts cache from before per-account folders is cleared on upgrade', () async {
    final dir = await Directory.systemTemp.createTemp('mull-receipts');
    addTearDown(() => dir.delete(recursive: true));
    final stale = Directory('${dir.path}/receipts')..createSync();
    File('${stale.path}/old.jpg').writeAsStringSync('x');
    await MullStore.loadFrom(dir, owner: 'alice', scoped: true);
    expect(stale.existsSync(), isFalse);
  });
}
