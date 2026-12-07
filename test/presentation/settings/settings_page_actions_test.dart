import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quill_diary/application/ai/ai_connection_providers.dart';
import 'package:quill_diary/application/session/session_providers.dart';
import 'package:quill_diary/application/session/session_state.dart';
import 'package:quill_diary/domain/recovery/kdf_descriptor.dart';
import 'package:quill_diary/domain/recovery/recovery_metadata.dart';
import 'package:quill_diary/domain/security/unlocked_vault_session.dart';
import 'package:quill_diary/infrastructure/drive/drive_backup_service.dart';
import 'package:quill_diary/infrastructure/storage/vault_transfer_models.dart';
import 'package:quill_diary/presentation/settings/pages/settings_page.dart';
import 'package:quill_diary/shared/app_identifiers.dart';
import 'package:quill_diary/shared/presentation/widgets/recovery_key_text_field.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../../helpers/ai/ai_test_helpers.dart';
import '../../helpers/presentation/settings/settings_test_scope.dart';
import '../../helpers/session/fixed_app_session.dart';
import '../../helpers/shared/test_l10n.dart';
import '../../helpers/storage/fake_vault_transfer_services.dart';

class _FakeUrlLauncher extends UrlLauncherPlatform {
  bool launchResult = false;
  final List<String> launchedUrls = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launchedUrls.add(url);
    return launchResult;
  }
}

void main() {
  late _FakeUrlLauncher urlLauncher;
  late UrlLauncherPlatform originalLauncher;

  final RecoveryMetadata recoveryMetadata = RecoveryMetadata(
    vaultId: 'vlt_settings_actions',
    recoveryEnabled: true,
    recoveryKeyVersion: 1,
    recoveryKeyHint: 'WXYZ',
    createdAt: DateTime.parse('2026-05-19T00:00:00Z'),
    kdf: KdfDescriptor.argon2idRecovery(saltBytes: List<int>.filled(16, 1)),
  );

  final UnlockedVaultSession unlockedSession = UnlockedVaultSession(
    vaultId: 'vlt_settings_actions',
    trustedDevice: true,
    recoveryWrapKey: const <int>[1, 2, 3],
  );

  const DriveConnectionState connectedState = DriveConnectionState(
    isConnected: true,
    email: 'writer@example.com',
    displayName: 'Writer',
  );

  setUp(() {
    originalLauncher = UrlLauncherPlatform.instance;
    urlLauncher = _FakeUrlLauncher();
    UrlLauncherPlatform.instance = urlLauncher;
  });

  tearDown(() {
    UrlLauncherPlatform.instance = originalLauncher;
  });

  Future<void> pumpSettingsActionsPage(
    WidgetTester tester, {
    required FakeVaultBackupService backupService,
    FakeVaultRestoreService? restoreService,
    AppSessionState? sessionState,
    Object? backupStatusError,
  }) async {
    await tester.pumpWidget(
      settingsTestScope(
        backupService: backupService,
        restoreService: restoreService,
        backupStatusError: backupStatusError,
        driveConnectionState: connectedState,
        recoveryMetadata: recoveryMetadata,
        sessionState:
            sessionState ??
            AppSessionState(
              status: AppLockStatus.unlocked,
              session: unlockedSession,
            ),
        child: const SettingsPage(),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final (label, sessionState, metadata, canEdit) in [
    (
      '尚未建立日記庫時停用 AI 設定和開關',
      const AppSessionState(status: AppLockStatus.unlocked),
      null,
      false,
    ),
    (
      '日記庫鎖定時停用 AI 設定和開關',
      const AppSessionState(status: AppLockStatus.locked),
      recoveryMetadata,
      false,
    ),
    (
      '日記庫已解鎖時可開啟 AI 設定和操作開關',
      AppSessionState(status: AppLockStatus.unlocked, session: unlockedSession),
      recoveryMetadata,
      true,
    ),
  ]) {
    testWidgets(label, (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appSessionProvider.overrideWith(
              () => FixedAppSession(sessionState),
            ),
            aiSettingsStoreProvider.overrideWithValue(
              OverviewAiSettingsStore(),
            ),
          ],
          child: settingsTestScope(
            sessionState: sessionState,
            recoveryMetadata: metadata,
            driveConnectionState: connectedState,
            child: const SettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await scrollSettingsPageUntilVisible(
        tester,
        appActionButton(testL10n.aiOpenSettings),
      );

      final aiSwitch = tester.widget<SwitchListTile>(
        find.byKey(const ValueKey('ai-enabled-switch')),
      );
      final enabled = canEdit ? isNotNull : isNull;
      expect(
        readAppActionButton(tester, testL10n.aiOpenSettings).onPressed,
        enabled,
      );
      expect(aiSwitch.onChanged, enabled);
    });
  }

  testWidgets('法務連結失敗時顯示備援訊息', (WidgetTester tester) async {
    urlLauncher.launchResult = false;

    await pumpSettingsActionsPage(
      tester,
      backupService: FakeVaultBackupService(connectionState: connectedState),
    );

    await scrollSettingsPageUntilVisible(
      tester,
      find.text(testL10n.settingsLegalSourceCodeTitle),
    );
    expect(find.text(testL10n.settingsLegalSectionTitle), findsOneWidget);
    expect(find.text(testL10n.settingsLegalSourceCodeTitle), findsOneWidget);
    await tester.tap(find.text(testL10n.settingsLegalSourceCodeTitle));
    await tester.pumpAndSettle();

    expect(
      find.text(testL10n.legalExternalLinkUnavailableMessage),
      findsOneWidget,
    );
  });

  testWidgets('點擊 Google Play 評價會開啟商店頁面', (WidgetTester tester) async {
    urlLauncher.launchResult = true;

    await pumpSettingsActionsPage(
      tester,
      backupService: FakeVaultBackupService(connectionState: connectedState),
    );

    await scrollSettingsPageUntilVisible(
      tester,
      find.text(testL10n.settingsLegalRateOnGooglePlayTitle),
    );
    expect(
      find.text(testL10n.settingsLegalRateOnGooglePlayTitle),
      findsOneWidget,
    );

    await tester.tap(find.text(testL10n.settingsLegalRateOnGooglePlayTitle));
    await tester.pumpAndSettle();

    expect(urlLauncher.launchedUrls, <String>[
      AppIdentifiers.googlePlayStoreUrl,
    ]);
  });

  testWidgets('取消中斷連線時不會呼叫服務', (WidgetTester tester) async {
    final FakeVaultBackupService transferService = FakeVaultBackupService(
      connectionState: connectedState,
    );

    await pumpSettingsActionsPage(tester, backupService: transferService);

    await scrollSettingsPageUntilVisible(
      tester,
      appActionButton(testL10n.settingsDriveBackupDisconnectButton),
    );
    await tester.tap(
      appActionButton(testL10n.settingsDriveBackupDisconnectButton),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(testL10n.settingsDriveBackupDisconnectConfirmTitle),
      findsOneWidget,
    );
    await tester.tap(find.text(testL10n.commonActionCancel));
    await tester.pumpAndSettle();

    expect(transferService.disconnectCalls, 0);
    expect(
      find.text(testL10n.settingsDriveBackupDisconnectSuccess),
      findsNothing,
    );
  });

  testWidgets('確認中斷連線會呼叫服務並顯示成功訊息', (WidgetTester tester) async {
    final FakeVaultBackupService transferService = FakeVaultBackupService(
      connectionState: connectedState,
    );

    await pumpSettingsActionsPage(tester, backupService: transferService);

    await scrollSettingsPageUntilVisible(
      tester,
      appActionButton(testL10n.settingsDriveBackupDisconnectButton),
    );
    await tester.tap(
      appActionButton(testL10n.settingsDriveBackupDisconnectButton),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.text(testL10n.settingsDriveBackupDisconnectButton).last,
    );
    await tester.pumpAndSettle();

    expect(transferService.disconnectCalls, 1);
    expect(
      find.text(testL10n.settingsDriveBackupDisconnectSuccess),
      findsOneWidget,
    );
  });

  testWidgets('取消外部備份還原會清理暫存並保留選取來源', (tester) async {
    final dir = Directory.systemTemp.createTempSync('settings_cancel_restore_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final source = File('${dir.path}/source.zip')..writeAsStringSync('backup');
    final temp = source.copySync('${dir.path}/copied.zip');
    final restore = FakeVaultRestoreService(
      pickedBackupFile: PickedBackupFile(
        file: temp,
        shouldDeleteAfterUse: true,
      ),
    );
    await pumpSettingsActionsPage(
      tester,
      backupService: FakeVaultBackupService(connectionState: connectedState),
      restoreService: restore,
    );

    final button = appActionButton(
      testL10n.settingsLocalBackupImportFromExternalButton,
    );
    await scrollSettingsPageUntilVisible(tester, button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(restore.precheckRestoreCalls, 1);
    expect(temp.existsSync(), isTrue);
    await tester.tap(find.text(testL10n.commonActionCancel).last);
    await tester.runAsync(() async {
      for (var attempt = 0; attempt < 40 && temp.existsSync(); attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(temp.existsSync(), isFalse);
    expect(source.readAsStringSync(), 'backup');
  });

  testWidgets('需要解鎖時，備份狀態讀取失敗仍可輸入復原金鑰', (tester) async {
    await pumpSettingsActionsPage(
      tester,
      backupService: FakeVaultBackupService(connectionState: connectedState),
      sessionState: const AppSessionState(
        status: AppLockStatus.recoveryRequired,
      ),
      backupStatusError: const FileSystemException('備份狀態無法讀取'),
    );
    expect(find.byType(RecoveryKeyTextField).hitTestable(), findsOneWidget);
  });

  testWidgets('雲端還原失敗時會刪除暫存備份檔', (WidgetTester tester) async {
    final Directory tempDir = Directory.systemTemp.createTempSync(
      'settings_restore_test',
    );
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });
    File? downloadedFile;

    final FakeVaultBackupService transferService = FakeVaultBackupService(
      connectionState: connectedState,
      driveBackups: const <DriveBackupFile>[
        DriveBackupFile(
          id: 'drive_backup_1',
          name: 'quill-backup.zip',
          createdAt: null,
        ),
      ],
    );

    final restoreService = FakeVaultRestoreService(
      downloadToTemp: (DriveBackupFile backup) {
        downloadedFile = File('${tempDir.path}/${backup.name}');
        downloadedFile!.writeAsStringSync('backup bytes');
        return downloadedFile!;
      },
      precheckRestoreError: StateError('restore precheck failed'),
    );
    await pumpSettingsActionsPage(
      tester,
      backupService: transferService,
      restoreService: restoreService,
    );

    await scrollSettingsPageUntilVisible(
      tester,
      appActionButton(testL10n.settingsDriveBackupRestoreButton),
    );
    await tester.tap(
      appActionButton(testL10n.settingsDriveBackupRestoreButton),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('quill-backup.zip'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(downloadedFile, isNotNull);
    expect(downloadedFile!.existsSync(), isFalse);
    expect(restoreService.downloadDriveBackupToTempFileCalls, 1);
    expect(restoreService.precheckRestoreCalls, 1);
  });
}
