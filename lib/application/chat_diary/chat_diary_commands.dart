import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:quill_diary/application/ai/ai_connection_providers.dart';
import 'package:quill_diary/application/chat_diary/chat_diary_generations.dart';
import 'package:quill_diary/application/chat_diary/chat_diary_providers.dart';
import 'package:quill_diary/domain/ai/ai_connection_settings.dart';
import 'package:quill_diary/domain/ai/ai_failure.dart';
import 'package:quill_diary/domain/security/unlocked_vault_session.dart';
import 'package:quill_diary/infrastructure/ai/ai_transport.dart';

Future<bool> hasReadyChatDiaryConnection(
  WidgetRef ref,
  UnlockedVaultSession session,
) async {
  final settingsStore = ref.read(aiSettingsStoreProvider);
  final connection = (await settingsStore.read(session))
      .connection
      .activeConfig;
  if (!connection.isConfigured ||
      (connection.provider.requiresApiKey &&
          (await settingsStore.readApiKey(connection)).isEmpty)) {
    return false;
  }
  try {
    validateAiEndpoint(connection);
  } on AiFailure {
    return false;
  }
  return true;
}

Future<void> deleteChatDiaryData(
  WidgetRef ref,
  String chatId,
  UnlockedVaultSession session, {
  String? entryId,
}) async {
  final store = ref.read(chatDiaryStoreProvider);
  final keyFor = ref.read(aiSettingsStoreProvider).readApiKey;
  await ref
      .read(chatDiaryControllerProvider(entryId ?? chatId))
      .delete(chatId, session, entryId: entryId);
  unawaited(
    store
        .cleanupRemoteFiles(session, keyFor, chatId: chatId)
        .onError((_, _) => false),
  );
}

Future<bool> completeChatDiaryAfterEntrySave(
  WidgetRef ref, {
  required String chatId,
  required String entryId,
  required UnlockedVaultSession session,
  void Function()? onRemoteCleanupIncomplete,
}) async {
  final context = ref.context;
  final store = ref.read(chatDiaryStoreProvider);
  final keyFor = ref.read(aiSettingsStoreProvider).readApiKey;
  try {
    await store.complete(chatId, entryId, session);
  } on Object {
    return false;
  }
  unawaited(
    store.cleanupRemoteFiles(session, keyFor, chatId: chatId).then((
      bool cleaned,
    ) {
      if (!cleaned) onRemoteCleanupIncomplete?.call();
    }, onError: (_, _) => onRemoteCleanupIncomplete?.call()),
  );
  if (context.mounted) {
    ref
        .read(chatDiaryGenerationsProvider.notifier)
        .forget(session.vaultId, chatId);
    ref.invalidate(chatDiaryDraftsProvider);
  }
  return true;
}
