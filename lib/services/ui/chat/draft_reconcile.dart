typedef DraftContent = ({String text, String? runs});
typedef LocalDraft = ({DraftContent content, bool pending, int? syncedAt});
typedef DraftUpdate = ({DraftContent content, int? syncedAt});

class RemoteChatDraft {
  const RemoteChatDraft({required this.chatGuid, required this.content, required this.updatedAt, this.origin});

  factory RemoteChatDraft.fromMap(Map<String, dynamic> data) {
    final text = data['text'] as String;
    return RemoteChatDraft(
      chatGuid: data['chatGuid'] as String,
      content: (text: text, runs: text.isEmpty ? null : data['runs'] as String?),
      updatedAt: (data['updatedAt'] as num).toInt(),
      origin: data['origin'] as String?,
    );
  }

  final String chatGuid;
  final DraftContent content;
  final int updatedAt;
  final String? origin;

  bool isNewerThan(int? syncedAt) => syncedAt == null || updatedAt > syncedAt;
}

const emptyDraft = (text: '', runs: null as String?);

({List<String> pushes, Map<String, DraftUpdate> updates}) reconcileDrafts(
  Map<String, LocalDraft> local,
  Iterable<RemoteChatDraft> remote, {
  bool sameServer = true,
}) {
  final remoteByGuid = {for (final draft in remote) draft.chatGuid: draft};
  final pushes = <String>[];
  final updates = <String, DraftUpdate>{};
  for (final MapEntry(key: guid, value: draft) in local.entries) {
    if (draft.pending) {
      pushes.add(guid);
      continue;
    }
    final syncedAt = sameServer ? draft.syncedAt : null;
    final serverDraft = remoteByGuid[guid];
    if (serverDraft != null) {
      if (draft.content != serverDraft.content || syncedAt != serverDraft.updatedAt) {
        updates[guid] = (content: serverDraft.content, syncedAt: serverDraft.updatedAt);
      }
    } else if (draft.content.text.isNotEmpty) {
      if (syncedAt == null) {
        pushes.add(guid);
      } else {
        updates[guid] = (content: emptyDraft, syncedAt: syncedAt);
      }
    }
  }
  return (pushes: pushes, updates: updates);
}
