import 'package:bluebubbles/services/ui/chat/draft_reconcile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const localContent = (text: 'local draft', runs: null as String?);
  const remoteContent = (text: 'remote draft', runs: '[{"range":[0,6]}]');
  const neverSynced = <String, LocalDraft>{'chat': (content: localContent, pending: false, syncedAt: null)};
  const synced = <String, LocalDraft>{'chat': (content: localContent, pending: false, syncedAt: 99)};
  const pending = <String, LocalDraft>{'chat': (content: localContent, pending: true, syncedAt: 99)};
  const remote = RemoteChatDraft(chatGuid: 'chat', content: remoteContent, updatedAt: 100, origin: 'other');

  test('pending local draft wins over remote', () {
    final plan = reconcileDrafts(pending, [remote]);
    expect(plan.pushes, ['chat']);
    expect(plan.updates, isEmpty);
  });

  test('server draft wins over a pre-upgrade local draft', () {
    final plan = reconcileDrafts(neverSynced, [remote]);
    expect(plan.updates, {'chat': (content: remoteContent, syncedAt: 100)});
    expect(plan.pushes, isEmpty);
  });

  test('absent server draft uploads a pre-upgrade local draft', () {
    final plan = reconcileDrafts(neverSynced, []);
    expect(plan.pushes, ['chat']);
    expect(plan.updates, isEmpty);
  });

  test('switching to an empty server uploads rather than clears a previously synced draft', () {
    final plan = reconcileDrafts(synced, [], sameServer: false);
    expect(plan.pushes, ['chat']);
    expect(plan.updates, isEmpty);
  });

  test('missing remote draft clears a synced, non-pending draft', () {
    final plan = reconcileDrafts(synced, []);
    expect(plan.updates, {'chat': (content: emptyDraft, syncedAt: 99)});
    expect(plan.pushes, isEmpty);
  });

  test('missing remote draft sends a pending draft without clearing it', () {
    final plan = reconcileDrafts(pending, []);
    expect(plan.pushes, ['chat']);
    expect(plan.updates, isEmpty);
  });

  test('remote draft for an unknown chat is ignored', () {
    final plan = reconcileDrafts({}, [remote]);
    expect(plan.updates, isEmpty);
    expect(plan.pushes, isEmpty);
  });

  test('identical text, runs, and baseline require no update', () {
    final plan = reconcileDrafts({'chat': (content: remoteContent, pending: false, syncedAt: 100)}, [remote]);
    expect(plan.updates, isEmpty);
    expect(plan.pushes, isEmpty);
  });

  test('matching drafts still establish a baseline so a later clear is not uploaded', () {
    final plan = reconcileDrafts({'chat': (content: remoteContent, pending: false, syncedAt: null)}, [remote]);
    expect(plan.updates, {'chat': (content: remoteContent, syncedAt: 100)});
    expect(plan.pushes, isEmpty);
  });

  test('formatting-only change updates the draft', () {
    final plan = reconcileDrafts({
      'chat': (content: (text: remoteContent.text, runs: null), pending: false, syncedAt: 99),
    }, [remote]);
    expect(plan.updates, {'chat': (content: remoteContent, syncedAt: 100)});
  });

  test('empty-text event clears the draft', () {
    final clear = RemoteChatDraft.fromMap({
      'chatGuid': 'chat',
      'text': '',
      'runs': null,
      'updatedAt': 101,
      'origin': 'other',
    });
    expect(reconcileDrafts(synced, [clear]).updates, {'chat': (content: emptyDraft, syncedAt: 101)});
  });

  test('an older or identical event cannot replace a persisted clear', () {
    expect(remote.isNewerThan(101), isFalse);
    expect(remote.isNewerThan(100), isFalse);
    expect(remote.isNewerThan(99), isTrue);
    expect(remote.isNewerThan(null), isTrue);
  });

  test('pending clear wins over a stored remote draft', () {
    final plan = reconcileDrafts({'chat': (content: emptyDraft, pending: true, syncedAt: 99)}, [remote]);
    expect(plan.pushes, ['chat']);
    expect(plan.updates, isEmpty);
  });
}
