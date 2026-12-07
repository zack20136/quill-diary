import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quill_diary/domain/diary/diary_entry.dart';
import 'package:quill_diary/domain/diary/diary_entry_summary.dart';
import 'package:quill_diary/domain/diary/editor_draft.dart';
import 'package:quill_diary/domain/recovery/recovery_metadata.dart';
import 'package:quill_diary/domain/security/unlocked_vault_session.dart';
import 'package:quill_diary/domain/shared/value_objects.dart';
import 'package:quill_diary/infrastructure/crypto/crypto_service.dart';
import 'package:quill_diary/infrastructure/database/index_database.dart';
import 'package:quill_diary/infrastructure/database/index_database_manager.dart';
import 'package:quill_diary/infrastructure/storage/editor_draft_store.dart';
import 'package:quill_diary/infrastructure/storage/portable/backup_archive_inspection.dart';
import 'package:quill_diary/infrastructure/storage/portable/portable_export_io.dart';
import 'package:quill_diary/infrastructure/storage/portable/portable_import_io.dart';
import 'package:quill_diary/infrastructure/storage/portable/vault_backup_io.dart';
import 'package:quill_diary/infrastructure/storage/restore_precheck.dart';

import '../../helpers/vault/vault_test_harness.dart';

void main() {
  late VaultTestHarness harness;
  late ({
    VaultBackupIo backup,
    PortableExportIo exporter,
    PortableImportIo importer,
  })
  archiveIo;

  setUp(() async {
    harness = await VaultTestHarness.create(
      createIndexManager: _RestoreIndexManager.new,
    );
    archiveIo = harness.createTransferIo();
  });

  tearDown(() async {
    await harness.dispose();
  });

  group('prepareRestorePreview', () {
    test('可讀取備份內的 recovery.json', () async {
      final setup = await harness.repository.setupRecoveryKey();
      await harness.saveSimpleEntry(
        setup,
        title: 'Backup Entry',
        date: '2026-05-24',
        markdownBody: 'backup body',
      );

      final File backupFile = File(p.join(harness.tempDir.path, 'test.zip'));
      await archiveIo.backup.writeBackupZip(backupFile);

      final BackupRecoveryPreview preview = await archiveIo.backup
          .prepareRestorePreview(backupFile);
      expect(preview.metadata.vaultId, setup.session.vaultId);
      expect(preview.metadata.recoveryKeyHint, isNotEmpty);
    });
  });

  test('v1 備份可還原日記並重建索引', () async {
    final setup = await harness.repository.setupRecoveryKey();
    final id = await harness.saveSimpleEntry(
      setup,
      title: '舊備份',
      date: '2026-05-24',
      markdownBody: '備份本文',
    );
    final root = await harness.pathStrategy.vaultRootDirectory();
    final archive = Archive();
    for (final name in [
      'recovery.json',
      'manifest.json.enc',
      'entries/2026/05/$id.md.enc',
    ]) {
      final clear = await File(p.joinAll([root.path, ...p.posix.split(name)]))
          .readAsBytes();
      archive.addFile(ArchiveFile(name, clear.length, clear));
    }
    final backup = File(p.join(harness.tempDir.path, 'legacy.zip'));
    await backup.writeAsBytes(ZipEncoder().encode(archive));
    final preview = await archiveIo.backup.prepareRestorePreview(backup);
    expect(preview.backupId, isNull);
    await harness.repository.deleteEntry(setup.session, id);
    final restored = await archiveIo.backup.restoreBackupZip(
      backup,
      expectedPreview: preview,
    );
    expect(
      (await harness.repository.loadEntry(restored, id))?.markdownBody,
      '備份本文',
    );
  });

  test('還原切換時初始化與索引查詢等待提交，新庫可直接讀取', () async {
    final setup = await harness.repository.setupRecoveryKey();
    final id = await harness.saveSimpleEntry(
      setup,
      title: '待還原的日記',
      date: '2026-05-24',
      markdownBody: '備份本文',
    );
    final backup = File(p.join(harness.tempDir.path, 'restore.zip'));
    await archiveIo.backup.writeBackupZip(backup);
    await harness.repository.deleteEntry(setup.session, id);
    final opening = Completer<void>();
    final finishOpening = Completer<void>();
    final manager = harness.indexDatabaseManager as _RestoreIndexManager;
    manager.afterRestoreOpen = () {
      opening.complete();
      return finishOpening.future;
    };
    final restore = archiveIo.backup.restoreBackupZip(backup);
    await Future.any([opening.future, restore]);
    var initialized = false;
    final initialize = harness.repository.initialize().then(
      (_) => initialized = true,
    );
    var queried = false;
    final summaries = harness.repository.listEntries().then((entries) {
      queried = true;
      return entries;
    });
    try {
      await Future<void>.delayed(Duration.zero);
      expect(initialized, isFalse);
      expect(queried, isFalse);
    } finally {
      finishOpening.complete();
    }
    final session = await restore;
    await initialize;
    expect((await summaries).map((entry) => entry.id), [id]);
    expect(
      (await harness.repository.loadEntry(session, id))?.markdownBody,
      '備份本文',
    );
  });

  test('新庫啟用失敗時並行查詢等待回復後讀回原日記', () async {
    final setup = await harness.repository.setupRecoveryKey();
    final backup = File(p.join(harness.tempDir.path, 'restore.zip'));
    await archiveIo.backup.writeBackupZip(backup);
    final id = await harness.saveSimpleEntry(
      setup,
      title: '備份後新增',
      date: '2026-05-24',
      markdownBody: '保留本文',
    );
    final manager = harness.indexDatabaseManager as _RestoreIndexManager;
    final opening = Completer<void>();
    final failOpening = Completer<void>();
    manager.afterRestoreOpen = () async {
      opening.complete();
      await failOpening.future;
      throw StateError('新工作階段無法開啟');
    };

    final failedRestore = expectLater(
      archiveIo.backup.restoreBackupZip(backup),
      throwsStateError,
    );
    await Future.any([opening.future, failedRestore]);
    final summaries = harness.repository.listEntries();
    final entry = harness.repository.loadEntry(setup.session, id);
    failOpening.complete();
    await failedRestore;

    expect((await summaries).map((entry) => entry.id), [id]);
    expect((await entry)?.markdownBody, '保留本文');
  });

  test('還原舊金鑰的備份時，上一個工作階段的人物分析不能重開索引', () async {
    final setup = await harness.repository.setupRecoveryKey();
    final id = await harness.saveSimpleEntry(setup, markdownBody: '備份本文');
    final backup = File(p.join(harness.tempDir.path, 'restore.zip'));
    await archiveIo.backup.writeBackupZip(backup);
    final verifiedKey = await archiveIo.backup.verifyBackupRecoveryKey(
      backup,
      setup.recoveryKey,
    );
    final rotated = await harness.rotateRecoveryKey(setup.session);

    final opening = Completer<void>();
    final finishOpening = Completer<void>();
    final manager = harness.indexDatabaseManager as _RestoreIndexManager;
    manager.afterRestoreOpen = () {
      opening.complete();
      return finishOpening.future;
    };
    final restore = archiveIo.backup.restoreBackupZip(
      backup,
      verifiedKey: verifiedKey,
    );
    await Future.any([opening.future, restore]);
    final staleAnalysis = expectLater(
      harness.repository.ensurePeopleAnalyticsReady(rotated.session),
      throwsStateError,
    );
    finishOpening.complete();
    final restored = await restore;
    await staleAnalysis;

    expect(
      (await harness.repository.loadEntry(restored, id))?.markdownBody,
      '備份本文',
    );
  });

  group('inspectBackup', () {
    test('可接受可讀取的 vault 備份', () async {
      final setup = await harness.repository.setupRecoveryKey();
      await harness.saveSimpleEntry(
        setup,
        title: 'Healthy Backup',
        date: '2026-05-30',
        markdownBody: 'healthy backup body',
      );

      final File backupFile = File(p.join(harness.tempDir.path, 'healthy.zip'));
      await archiveIo.backup.writeBackupZip(backupFile);

      final BackupInspectResult report = await archiveIo.backup.inspectBackup(
        backupFile,
      );

      expect(report.ok, isTrue);
      expect(report.layout.hasRecovery, isTrue);
    });

    test('已標記的 v2 備份缺少清單時會停止還原', () async {
      final setup = await harness.repository.setupRecoveryKey();
      final entry = await harness.saveSimpleEntry(
        setup,
        title: '原日記',
        date: '2026-05-30',
        markdownBody: '保留內容',
      );
      final backup = File(p.join(harness.tempDir.path, 'complete.zip'));
      await archiveIo.backup.writeBackupZip(backup);
      final input = ZipDecoder().decodeBytes(await backup.readAsBytes());
      final complete = await archiveIo.backup.prepareRestorePreview(backup);
      expect(complete.backupId, isNotNull);
      final incomplete = Archive();
      for (final member in input.files) {
        if (member.name != 'backup_integrity.json.enc') {
          incomplete.addFile(member);
        }
      }
      final missing = File(p.join(harness.tempDir.path, 'incomplete.zip'));
      await missing.writeAsBytes(ZipEncoder().encode(incomplete));
      final report = await archiveIo.backup.inspectBackup(missing);
      expect(report.issue, VaultBackupIssue.invalidBackupIntegrity);
      expect(
        await harness.repository.loadEntry(setup.session, entry),
        isNotNull,
      );
    });

    test('會拒絕無效的 zip', () async {
      final File backupFile = File(p.join(harness.tempDir.path, 'invalid.zip'))
        ..writeAsBytesSync(const <int>[1, 2, 3, 4]);

      final BackupInspectResult report = await archiveIo.backup.inspectBackup(
        backupFile,
      );

      expect(report.ok, isFalse);
      expect(report.issue, VaultBackupIssue.invalidZip);
    });

    test('會拒絕可攜式 markdown 匯出 zip', () async {
      final setup = await harness.repository.setupRecoveryKey();
      await harness.saveSimpleEntry(
        setup,
        title: 'Export Entry',
        date: '2026-06-01',
        markdownBody: 'export body',
      );

      final File exportZip = File(
        p.join(harness.tempDir.path, 'markdown_2026-05-26_14-03-07.zip'),
      );
      await archiveIo.exporter.writeMarkdownZip(
        session: setup.session,
        target: exportZip,
      );

      final BackupInspectResult report = await archiveIo.backup.inspectBackup(
        exportZip,
      );

      expect(report.ok, isFalse);
      expect(report.issue, VaultBackupIssue.markdownExportNotBackup);
    });

    test('會拒絕損壞的 recovery.json', () async {
      final File backupFile = File(
        p.join(harness.tempDir.path, 'bad_recovery.zip'),
      );
      final Archive archive = Archive()
        ..addFile(ArchiveFile.string('recovery.json', 'not-json'))
        ..addFile(ArchiveFile.string('manifest.json.enc', 'enc'))
        ..addFile(ArchiveFile.string('entries/a.md.enc', 'body'));
      await backupFile.writeAsBytes(ZipEncoder().encode(archive));

      final BackupInspectResult report = await archiveIo.backup.inspectBackup(
        backupFile,
      );

      expect(report.ok, isFalse);
      expect(report.issue, VaultBackupIssue.invalidRecoveryJson);
    });

    test('會拒絕缺少 recovery.json 的 zip', () async {
      final File backupFile = File(
        p.join(harness.tempDir.path, 'no_recovery.zip'),
      );
      final Archive archive = Archive()
        ..addFile(ArchiveFile.string('manifest.json.enc', 'enc'))
        ..addFile(ArchiveFile.string('entries/a.md.enc', 'body'));
      await backupFile.writeAsBytes(ZipEncoder().encode(archive));

      final BackupInspectResult report = await archiveIo.backup.inspectBackup(
        backupFile,
      );

      expect(report.ok, isFalse);
      expect(report.layout.hasRecovery, isFalse);
      expect(report.issue, VaultBackupIssue.missingRecovery);
    });
  });

  group('restoreBackupZip', () {
    test('預檢與還原都拒絕無效的根目錄復原資料，並保留目前日記庫', () async {
      final setup = await harness.repository.setupRecoveryKey();
      final entryId = await harness.saveSimpleEntry(setup, title: '現有日記');
      final metadata = (await harness.repository.readRecoveryMetadata())!;
      final backupFile = File(p.join(harness.tempDir.path, 'bad_root.zip'));
      final archive = Archive()
        ..addFile(
          ArchiveFile.string(
            'entries/recovery.json',
            jsonEncode(metadata.toJson()),
          ),
        )
        ..addFile(ArchiveFile.string('recovery.json', '損壞的復原資訊'))
        ..addFile(ArchiveFile.string('manifest.json.enc', '測試項目'));
      await backupFile.writeAsBytes(ZipEncoder().encode(archive));

      final invalidMetadata = isA<VaultBackupException>().having(
        (error) => error.issue,
        'issue',
        VaultBackupIssue.invalidRecoveryJson,
      );
      final originalFiles = harness.tempDir
          .listSync()
          .map((entry) => entry.path)
          .toSet();
      await expectLater(
        archiveIo.backup.prepareRestorePreview(backupFile),
        throwsA(invalidMetadata),
      );
      await expectLater(
        archiveIo.backup.restoreBackupZip(backupFile),
        throwsA(invalidMetadata),
      );

      expect(
        harness.tempDir.listSync().map((entry) => entry.path).toSet(),
        originalFiles,
      );
      expect(
        (await harness.repository.listEntries()).map((entry) => entry.id),
        [entryId],
      );
    });

    test('預檢後日記庫金鑰世代改變時不沿用舊裝置信任換入備份', () async {
      final setup = await harness.repository.setupRecoveryKey();
      await harness.saveSimpleEntry(setup, title: '備份內容');
      final backupFile = File(
        p.join(harness.tempDir.path, 'before_rotation.zip'),
      );
      await archiveIo.backup.writeBackupZip(backupFile);
      final rotated = await harness.rotateRecoveryKey(setup.session);
      final entryId = await harness.saveSimpleEntry(rotated, title: '輪替後新增');

      await expectLater(
        archiveIo.backup.restoreBackupZip(
          backupFile,
          preserveTrustedDeviceAccess: true,
        ),
        throwsA(
          isA<VaultBackupException>().having(
            (error) => error.issue,
            'issue',
            VaultBackupIssue.recoveryKeyMismatch,
          ),
        ),
      );

      expect(
        (await harness.repository.listEntries()).map((entry) => entry.id),
        contains(entryId),
      );
    });

    test('覆寫前會拒絕缺少加密資料的備份', () async {
      final setup = await harness.repository.setupRecoveryKey();
      final RecoveryMetadata metadata =
          await harness.repository.readRecoveryMetadata() ??
          (throw StateError('測試前置失敗：缺少 recovery metadata。'));
      await harness.saveSimpleEntry(
        setup,
        title: 'Keep Me',
        date: '2026-05-31',
        markdownBody: 'keep',
      );

      final File incompleteBackup = File(
        p.join(harness.tempDir.path, 'incomplete.zip'),
      );
      final Archive archive = Archive()
        ..addFile(
          ArchiveFile.string('recovery.json', jsonEncode(metadata.toJson())),
        );
      await incompleteBackup.writeAsBytes(ZipEncoder().encode(archive));

      expect(
        () => archiveIo.backup.restoreBackupZip(incompleteBackup),
        throwsA(
          isA<VaultBackupException>().having(
            (VaultBackupException error) => error.issue,
            'issue',
            VaultBackupIssue.missingEncryptedData,
          ),
        ),
      );

      final List<DiaryEntrySummary> entries = await harness.repository
          .listEntries();
      expect(entries, hasLength(1));
    });

    test('可還原日記並保留 recovery metadata', () async {
      final setup = await harness.repository.setupRecoveryKey();
      final String entryId = await harness.saveSimpleEntry(
        setup,
        title: 'Restore Me',
        date: '2026-05-25',
        markdownBody: 'restore body',
        createdAt: DateTime.parse('2026-05-25T11:00:00Z'),
        updatedAt: DateTime.parse('2026-05-25T11:00:00Z'),
      );

      final File backupFile = File(p.join(harness.tempDir.path, 'restore.zip'));
      await archiveIo.backup.writeBackupZip(backupFile);

      await harness.repository.saveEntry(
        setup.session,
        DiaryEntry(
          id: generateEntryId(),
          vaultId: setup.session.vaultId,
          title: 'After Backup Noise',
          date: const DateOnly('2026-05-26'),
          createdAt: DateTime.parse('2026-05-26T12:00:00Z'),
          updatedAt: DateTime.parse('2026-05-26T12:00:00Z'),
          markdownBody: 'noise',
        ),
      );

      await harness.repository.closeUnlockedResources();
      await archiveIo.backup.restoreBackupZip(backupFile);

      final RecoveryMetadata? metadataAfterRestore = await harness.repository
          .readRecoveryMetadata();
      expect(metadataAfterRestore?.vaultId, setup.session.vaultId);

      final UnlockedVaultSession session = await harness.repository
          .unlockWithRecoveryKey(setup.recoveryKey);
      final List<DiaryEntrySummary> entries = await harness.repository
          .listEntries();
      expect(entries, hasLength(1));
      final DiaryEntry? restored = await harness.repository.loadEntry(
        session,
        entryId,
      );
      expect(restored?.title, 'Restore Me');
    });

    test('還原後會清除所有本地草稿', () async {
      final setup = await harness.repository.setupRecoveryKey();
      await harness.saveSimpleEntry(
        setup,
        title: 'Restore Me',
        date: '2026-05-25',
        markdownBody: 'restore body',
      );

      final EditorDraftStore draftStore = EditorDraftStore(
        pathStrategy: harness.pathStrategy,
        cryptoService: LocalCryptoService(),
      );
      await draftStore.write(
        '__new__',
        EditorDraftRecord(
          title: '未儲存草稿',
          dateValue: '2026-05-25',
          entryHour: 10,
          entryMinute: 0,
          tags: const <String>['草稿標籤'],
          markdownBody: 'draft body',
          attachmentIds: const <String>[],
          pendingAttachments: const <EditorDraftPendingAttachment>[],
          provisionalEntryId: generateEntryId(),
          createdAt: DateTime.parse('2026-05-25T10:00:00Z'),
          updatedAt: DateTime.parse('2026-05-25T10:00:00Z'),
        ),
        setup.session,
      );
      expect(await draftStore.listDraftKeys(), isNotEmpty);

      final File backupFile = File(
        p.join(harness.tempDir.path, 'draft_clear.zip'),
      );
      await archiveIo.backup.writeBackupZip(backupFile);

      await harness.repository.closeUnlockedResources();
      await archiveIo.backup.restoreBackupZip(backupFile);

      expect(await draftStore.listDraftKeys(), isEmpty);
    });

    test('損壞的備份 zip 不應清空現有 vault', () async {
      final setup = await harness.repository.setupRecoveryKey();
      await harness.saveSimpleEntry(
        setup,
        title: 'Keep Me',
        date: '2026-05-27',
        markdownBody: 'keep',
      );

      final File badBackup = File(p.join(harness.tempDir.path, 'bad.zip'))
        ..writeAsBytesSync(const <int>[1, 2, 3, 4]);

      expect(
        () => archiveIo.backup.restoreBackupZip(badBackup),
        throwsA(isA<VaultBackupException>()),
      );

      final List<DiaryEntrySummary> entries = await harness.repository
          .listEntries();
      expect(entries, hasLength(1));
    });
  });
}

class _RestoreIndexManager extends IndexDatabaseManager {
  _RestoreIndexManager(super.pathStrategy);

  Future<void> Function()? afterRestoreOpen;

  @override
  Future<IndexDatabase> openForSession(
    UnlockedVaultSession session, {
    List<int>? interruptedRotationWrapKey,
    bool allowRebuild = true,
  }) async {
    final index = await super.openForSession(
      session,
      interruptedRotationWrapKey: interruptedRotationWrapKey,
      allowRebuild: allowRebuild,
    );
    if (afterRestoreOpen case final callback? when !allowRebuild) {
      afterRestoreOpen = null;
      await callback();
    }
    return index;
  }
}
