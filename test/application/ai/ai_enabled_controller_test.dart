import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quill_diary/application/ai/ai_connection_providers.dart';
import 'package:quill_diary/application/session/session_providers.dart';
import 'package:quill_diary/application/settings/personalization_providers.dart';
import 'package:quill_diary/application/vault/vault_providers.dart';
import 'package:quill_diary/domain/ai/ai_failure.dart';
import 'package:quill_diary/infrastructure/ai/ai_settings_store.dart';
import 'package:quill_diary/infrastructure/crypto/crypto_service.dart';
import 'package:quill_diary/infrastructure/preferences/user_preferences.dart';
import 'package:quill_diary/infrastructure/storage/vault_repository.dart';

import '../../helpers/ai/ai_test_helpers.dart';
import '../../helpers/vault/vault_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late VaultTestHarness harness;
  late RecoverySetupResult setup;
  late OverviewAiSettingsStore settings;
  late ProviderContainer container;

  ProviderContainer createContainer(AiSettingsStore store) => ProviderContainer(
    overrides: [
      vaultPathStrategyProvider.overrideWithValue(harness.pathStrategy),
      vaultRepositoryProvider.overrideWithValue(harness.repository),
      aiSettingsStoreProvider.overrideWithValue(store),
      editorDraftStoreProvider.overrideWithValue(EmptyEditorDraftStore()),
      userPreferencesProvider.overrideWithValue(
        UserPreferences(
          storageFile: File('${harness.tempDir.path}/preferences.json'),
        ),
      ),
    ],
  );

  setUp(() async {
    harness = await VaultTestHarness.create();
    setup = await harness.repository.setupRecoveryKey();
    settings = OverviewAiSettingsStore();
    container = createContainer(settings);
  });

  tearDown(() async {
    container.dispose();
    await harness.dispose();
  });

  Future<void> unlock() async {
    container.read(appSessionProvider.notifier).activateSession(setup.session);
    await container.read(aiEnabledStatusProvider.future);
  }

  test('解鎖後先維持停用，等加密設定讀完才套用開關', () async {
    final release = Completer<void>();
    settings.readGate = release.future;
    expect(container.read(aiEnabledProvider), isFalse);
    expect(settings.reads, 0);
    final unlocking = unlock();
    expect(container.read(aiEnabledStatusProvider).isLoading, isTrue);
    expect(container.read(aiEnabledProvider), isFalse);
    release.complete();
    await unlocking;
    expect(container.read(aiEnabledProvider), isTrue);
  });

  test('讀取失敗時停用 AI，重建當前設定後重新載入', () async {
    settings.aiEnabled = false;
    settings.failReads = true;
    await expectLater(unlock(), throwsA(isA<AiFailure>()));
    expect(container.read(aiEnabledProvider), isFalse);

    await settings.replaceUnreadableWithDefaults(
      setup.session,
      expected: await settings.inspect(setup.session),
    );
    container.invalidate(aiEnabledStatusProvider);
    await container.read(aiEnabledStatusProvider.future);
    expect(container.read(aiEnabledProvider), isTrue);
  });

  test('關閉寫入加密設定，重新啟動後仍維持關閉', () async {
    container.dispose();
    final store = AiSettingsStore(
      pathStrategy: harness.pathStrategy,
      cryptoService: LocalCryptoService(),
      repository: harness.repository,
    );
    container = createContainer(store);
    await unlock();

    await container.read(aiEnabledStatusProvider.notifier).setEnabled(false);
    container.dispose();
    container = createContainer(store);

    await unlock();
    expect(container.read(aiEnabledProvider), isFalse);
  });

  test('未解鎖時不能切換開關', () async {
    await expectLater(
      container.read(aiEnabledStatusProvider.notifier).setEnabled(false),
      throwsStateError,
    );
    expect(container.read(aiEnabledProvider), isFalse);
    expect(settings.aiEnabled, isTrue);
  });

  test('關閉立即生效，重新開啟要等寫入成功', () async {
    await unlock();
    final notifier = container.read(aiEnabledStatusProvider.notifier);
    final closing = Completer<void>();
    settings.enabledWriteGate = closing.future;
    expect(container.read(aiEnabledProvider), isTrue);
    final disabling = notifier.setEnabled(false);
    expect(container.read(aiEnabledProvider), isFalse);
    closing.complete();
    await disabling;
    final opening = Completer<void>();
    settings.enabledWriteGate = opening.future;
    final enabling = notifier.setEnabled(true);
    expect(container.read(aiEnabledProvider), isFalse);
    opening.complete();
    await enabling;
    expect(container.read(aiEnabledProvider), isTrue);
  });

  test('連續切換都寫入失敗時回到已保存的值，不採用前一次樂觀狀態', () async {
    await unlock();
    final notifier = container.read(aiEnabledStatusProvider.notifier);
    final release = Completer<void>();
    settings.enabledWriteGate = release.future;
    settings.failEnabledWrites = true;
    final first = expectLater(notifier.setEnabled(false), throwsStateError);
    final second = expectLater(notifier.setEnabled(true), throwsStateError);
    release.complete();
    await Future.wait([first, second]);
    expect(container.read(aiEnabledProvider), settings.aiEnabled);
    expect(container.read(aiEnabledProvider), isTrue);
  });

  test('載入期間不能啟用或覆寫已保存的關閉狀態', () async {
    settings.aiEnabled = false;
    final reading = Completer<void>();
    settings.readGate = reading.future;
    final unlocking = unlock();
    await expectLater(
      container.read(aiEnabledStatusProvider.notifier).setEnabled(true),
      throwsA(isA<AiFailure>()),
    );
    reading.complete();
    await unlocking;
    expect(settings.aiEnabled, isFalse);
    expect(container.read(aiEnabledProvider), isFalse);
  });

  test('鎖定期間停用 AI，重新解鎖後讀回保存值', () async {
    await unlock();
    final release = Completer<void>();
    settings.enabledWriteGate = release.future;
    settings.failEnabledWrites = true;
    final saving = expectLater(
      container.read(aiEnabledStatusProvider.notifier).setEnabled(false),
      throwsStateError,
    );
    expect(container.read(aiEnabledProvider), isFalse);

    await container.read(appSessionProvider.notifier).lock();
    release.complete();
    await saving;
    expect(settings.aiEnabled, isTrue);
    expect(container.read(aiEnabledProvider), isFalse);

    await unlock();
    expect(container.read(aiEnabledProvider), settings.aiEnabled);
    expect(container.read(aiEnabledProvider), isTrue);
  });

  test('前一次切換保存成功但最後一次失敗，還原最後已提交的值', () async {
    await unlock();
    final notifier = container.read(aiEnabledStatusProvider.notifier);
    final release = Completer<void>();
    settings.enabledWriteGate = release.future;
    final first = notifier.setEnabled(false);
    settings.failEnabledWrites = true;
    final second = expectLater(notifier.setEnabled(true), throwsStateError);
    release.complete();
    await Future.wait([first, second]);
    expect(container.read(aiEnabledProvider), settings.aiEnabled);
    expect(container.read(aiEnabledProvider), isFalse);
  });

  test('舊工作階段的寫入失敗不能改變重新解鎖後的開關', () async {
    await unlock();
    final notifier = container.read(aiEnabledStatusProvider.notifier);
    final release = Completer<void>();
    settings.enabledWriteGate = release.future;
    settings.failEnabledWrites = true;
    final saving = expectLater(notifier.setEnabled(false), throwsStateError);
    await container.read(appSessionProvider.notifier).lock();
    settings.aiEnabled = false;
    container
        .read(appSessionProvider.notifier)
        .activateSession(setup.session.copyWith());
    await container.read(aiEnabledStatusProvider.future);
    expect(container.read(aiEnabledProvider), isFalse);
    release.complete();
    await saving;
    expect(container.read(aiEnabledProvider), isFalse);
  });

  test('還原後只採用新工作階段的開關，晚到的舊讀取不會重新啟用', () async {
    final release = Completer<void>();
    settings.readGate = release.future;
    final oldRead = unlock();
    expect(container.read(aiEnabledProvider), isFalse);

    final sessionController = container.read(appSessionProvider.notifier);
    sessionController.beginPostRestoreStartup();
    settings.readGate = null;
    settings.aiEnabled = false;
    sessionController.activateSession(setup.session.copyWith());
    await container.read(aiEnabledStatusProvider.future);
    expect(container.read(aiEnabledProvider), isFalse);

    settings.aiEnabled = true;
    release.complete();
    await oldRead;
    await Future<void>.delayed(Duration.zero);
    expect(container.read(aiEnabledProvider), isFalse);
  });

  test('切換日記庫讀取新設定期間，先前開啟的狀態立即失效', () async {
    await unlock();
    expect(container.read(aiEnabledProvider), isTrue);

    final reading = Completer<void>();
    settings
      ..aiEnabled = false
      ..readGate = reading.future;
    container
        .read(appSessionProvider.notifier)
        .activateSession(setup.session.copyWith(vaultId: 'other'));
    expect(container.read(aiEnabledStatusProvider).isLoading, isTrue);
    expect(container.read(aiEnabledProvider), isFalse);

    reading.complete();
    expect(await container.read(aiEnabledStatusProvider.future), isFalse);
  });
}
