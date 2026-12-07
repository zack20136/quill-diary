import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:quill_diary/application/session/session_providers.dart';
import 'package:quill_diary/application/session/session_state.dart';
import 'package:quill_diary/application/vault/vault_providers.dart';
import 'package:quill_diary/domain/ai/ai_connection_settings.dart';
import 'package:quill_diary/domain/ai/ai_failure.dart';
import 'package:quill_diary/domain/security/unlocked_vault_session.dart';
import 'package:quill_diary/infrastructure/ai/ai_client.dart';
import 'package:quill_diary/infrastructure/ai/ai_settings_store.dart';
import 'package:quill_diary/infrastructure/ai/ai_transport.dart';

final aiSettingsStoreProvider = Provider<AiSettingsStore>(
  (Ref ref) => AiSettingsStore(
    pathStrategy: ref.watch(vaultPathStrategyProvider),
    cryptoService: ref.watch(cryptoServiceProvider),
    repository: ref.watch(vaultRepositoryProvider),
  ),
);

/// 解鎖後才讀取該工作階段的加密設定，供需要等待結果的入口使用。
final aiEnabledStatusProvider =
    AsyncNotifierProvider<AiEnabledController, bool>(
      AiEnabledController.new,
      retry: (_, _) => null,
    );

final aiEnabledProvider = Provider<bool>((ref) {
  final status = ref.watch(aiEnabledStatusProvider);
  return !status.isLoading && status.asData?.value == true;
});

class AiEnabledController extends AsyncNotifier<bool> {
  int _sessionRevision = 0;
  int _revision = 0;
  int _savedRevision = 0;
  bool _savedEnabled = false;

  @override
  FutureOr<bool> build() {
    // 讀取 AI 設定不應觸發日記庫的自動解鎖。
    final session = ref.watch(appSessionProvider.select(_unlockedSession));
    final sessionRevision = ++_sessionRevision;
    _savedEnabled = false;
    if (session == null) return false;
    return _load(session, sessionRevision);
  }

  static UnlockedVaultSession? _unlockedSession(AppSessionState sessionState) =>
      sessionState.isUnlocked ? sessionState.session : null;

  bool _isCurrentSession(UnlockedVaultSession session, int sessionRevision) =>
      ref.mounted &&
      sessionRevision == _sessionRevision &&
      identical(_unlockedSession(ref.read(appSessionProvider)), session);

  Future<bool> _load(UnlockedVaultSession session, int sessionRevision) async {
    final settings = await ref.read(aiSettingsStoreProvider).read(session);
    if (_isCurrentSession(session, sessionRevision)) {
      _savedEnabled = settings.aiEnabled;
      _savedRevision = _revision;
    }
    return settings.aiEnabled;
  }

  /// 關閉立即生效，開啟須等加密設定保存成功。
  Future<void> setEnabled(bool enabled) async {
    final session = _unlockedSession(ref.read(appSessionProvider));
    if (session == null) throw StateError('尚未解鎖');
    final current = state;
    if (current.isLoading || !current.hasValue || current.hasError) {
      throw const AiFailure(AiErrorCode.settings);
    }
    final sessionRevision = _sessionRevision;
    final revision = ++_revision;
    if (!enabled) state = const AsyncData(false);
    try {
      await ref.read(aiSettingsStoreProvider).updateAiEnabled(session, enabled);
      if (!_isCurrentSession(session, sessionRevision)) return;
      if (revision >= _savedRevision) {
        _savedRevision = revision;
        _savedEnabled = enabled;
      }
      if (revision == _revision) state = AsyncData(_savedEnabled);
    } on Object {
      if (_isCurrentSession(session, sessionRevision) &&
          revision == _revision) {
        state = AsyncData(_savedEnabled);
      }
      rethrow;
    }
  }
}

/// 設定問題丟 [AiErrorCode.configuration]；端點問題維持 [validateAiEndpoint] 的錯誤。
Future<String> requireAiRequestKey({
  required bool enabled,
  required AiConnectionConfig connection,
  required Future<String> Function() readApiKey,
}) async {
  if (!enabled ||
      !connection.isConfigured ||
      !connection.hasCompleteRequestSnapshot) {
    throw const AiFailure(AiErrorCode.configuration);
  }
  validateAiEndpoint(connection);
  final String key = await readApiKey();
  if (connection.provider.requiresApiKey && key.isEmpty) {
    throw const AiFailure(AiErrorCode.configuration);
  }
  return key;
}

final aiClientFactoryProvider =
    Provider<AiClient Function(AiConnectionConfig, String)>(
      (ref) => (connectionConfig, apiKey) {
        if (!ref.read(aiEnabledProvider)) {
          throw const AiFailure(AiErrorCode.configuration);
        }
        return AiClient(connectionConfig, apiKey);
      },
    );

/// 只檢查本機設定與憑證，不建立客戶端或送出網路請求。
final aiConnectionReadyProvider = FutureProvider.autoDispose
    .family<bool, AiConnectionConfig>((ref, connection) async {
      if (!ref.watch(aiEnabledProvider)) return false;
      final session = await ref.watch(activeVaultSessionProvider.future);
      if (session == null ||
          !connection.isConfigured ||
          !connection.hasCompleteRequestSnapshot) {
        return false;
      }
      try {
        validateAiEndpoint(connection);
      } on AiFailure {
        return false;
      }
      if (!connection.provider.requiresApiKey) return true;
      return (await ref.watch(aiSettingsStoreProvider).readApiKey(connection))
          .trim()
          .isNotEmpty;
    });
