import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'package:quill_diary/app/router.dart';
import 'package:quill_diary/application/ai/ai_connection_providers.dart';
import 'package:quill_diary/application/chat_diary/chat_diary_providers.dart';
import 'package:quill_diary/application/diary/diary_entry_providers.dart';
import 'package:quill_diary/application/home/home_entry_query_providers.dart';
import 'package:quill_diary/application/session/session_providers.dart';
import 'package:quill_diary/application/session/session_state.dart';
import 'package:quill_diary/application/settings/personalization_providers.dart';
import 'package:quill_diary/application/vault/vault_providers.dart';
import 'package:quill_diary/domain/ai/ai_catalog.dart';
import 'package:quill_diary/domain/ai/ai_connection_settings.dart';
import 'package:quill_diary/domain/chat_diary/chat_diary_session.dart';
import 'package:quill_diary/domain/diary/diary_entry_summary.dart';
import 'package:quill_diary/domain/security/unlocked_vault_session.dart';
import 'package:quill_diary/infrastructure/chat_diary/chat_diary_store.dart';
import 'package:quill_diary/infrastructure/crypto/crypto_service.dart';
import 'package:quill_diary/infrastructure/preferences/user_preferences.dart';
import 'package:quill_diary/infrastructure/storage/editor_draft_store.dart';
import 'package:quill_diary/l10n/l10n.dart';
import 'package:quill_diary/presentation/ai/ai_connection_settings_dialog.dart';
import 'package:quill_diary/presentation/chat_diary/chat_diary_page.dart';
import 'package:quill_diary/presentation/editor/pages/editor_page.dart';
import 'package:quill_diary/presentation/home/pages/home_page.dart';
import 'package:quill_diary/presentation/home/widgets/home_chat_diary_draft_card.dart';
import 'package:quill_diary/shared/navigation/app_routes.dart';

import '../../helpers/ai/ai_test_helpers.dart';
import '../../helpers/app_test_theme.dart';
import '../../helpers/presentation/chat_diary/chat_diary_navigation_scope.dart';
import '../../helpers/shared/test_l10n.dart';
import '../../helpers/vault/manifest_write_test_crypto_service.dart';
import '../../helpers/vault/vault_test_harness.dart';

enum _WritingFlowScenario { direct, chat, leaveDuringSave }

enum _PendingWritingCancellation { lock, replaceVault, background, leaveHome }

void main() {
  for (final (settingsState, enabled, failReads, showPicker) in [
    ('關閉', false, false, false),
    ('開啟', true, false, true),
    ('讀取失敗', true, true, false),
  ]) {
    testWidgets('冷啟動 AI 設定為$settingsState，載入期間只點一次也會進入正確入口', (tester) async {
      final reading = Completer<void>();
      final settings = OverviewAiSettingsStore()
        ..aiEnabled = enabled
        ..failReads = failReads
        ..readGate = reading.future;
      final store = OverviewChatDiaryStore();
      final router = _newEntryRouter();
      addTearDown(router.dispose);
      await tester.pumpWidget(
        chatDiaryNavigationApp(
          router: router,
          store: store,
          connections: settings,
        ),
      );
      await tester.pumpAndSettle();

      final newEntry = find.byTooltip(testL10n.homeTooltipNewEntry);
      final picker = find.byKey(const ValueKey('entry-writing-mode-picker'));
      await tester.tap(newEntry);
      await tester.pumpAndSettle();
      expect(picker, findsNothing);
      expect(router.state.uri.path, '/');
      reading.complete();
      await tester.pumpAndSettle();

      expect(picker, showPicker ? findsOneWidget : findsNothing);
      expect(router.state.uri.path, showPicker ? '/' : AppRoutes.editorRoute);
      expect(store.storedChats, isEmpty);
    });
  }

  testWidgets('等待 AI 設定時連點新增日記，讀取完成後只進入一次編輯器', (tester) async {
    final reading = Completer<void>();
    final router = _newEntryRouter();
    addTearDown(router.dispose);
    await tester.pumpWidget(
      chatDiaryNavigationApp(
        router: router,
        store: OverviewChatDiaryStore(),
        connections: OverviewAiSettingsStore()
          ..aiEnabled = false
          ..readGate = reading.future,
      ),
    );
    await tester.pumpAndSettle();

    final newEntry = find.byTooltip(testL10n.homeTooltipNewEntry);
    await tester.tap(newEntry);
    await tester.tap(newEntry);
    reading.complete();
    await tester.pumpAndSettle();

    expect(router.state.uri.path, AppRoutes.editorRoute);
    router.pop();
    await tester.pumpAndSettle();
    expect(router.state.uri.path, AppRoutes.homeRoute);
    expect(router.canPop(), isFalse);
  });

  for (final (scenario, label) in [
    (_PendingWritingCancellation.lock, '鎖定'),
    (_PendingWritingCancellation.replaceVault, '切換日記庫'),
    (_PendingWritingCancellation.background, '進入背景'),
    (_PendingWritingCancellation.leaveHome, '離開首頁'),
  ]) {
    testWidgets('等待 AI 設定時$label，讀取完成後取消先前的新增', (tester) async {
      final reading = Completer<void>();
      final router = _newEntryRouter();
      addTearDown(router.dispose);
      await tester.pumpWidget(
        chatDiaryNavigationApp(
          router: router,
          store: OverviewChatDiaryStore(),
          connections: OverviewAiSettingsStore()..readGate = reading.future,
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomePage)),
      );
      final controller = container.read(appSessionProvider.notifier);
      await tester.tap(find.byTooltip(testL10n.homeTooltipNewEntry));
      await tester.pump();

      switch (scenario) {
        case _PendingWritingCancellation.lock:
          controller.adoptBootstrapState(
            const AppSessionState(status: AppLockStatus.locked),
          );
        case _PendingWritingCancellation.replaceVault:
          controller.activateSession(
            const UnlockedVaultSession(vaultId: 'other', trustedDevice: true),
          );
        case _PendingWritingCancellation.background:
          for (final state in [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
        case _PendingWritingCancellation.leaveHome:
          unawaited(router.push<void>('/other'));
          await tester.pumpAndSettle();
          router.pop();
      }
      reading.complete();
      await tester.pumpAndSettle();

      expect(router.state.uri.path, '/');
      expect(
        find.byKey(const ValueKey('entry-writing-mode-picker')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('在同一次執行期間重新開啟 AI 後恢復寫作方式選擇', (tester) async {
    final store = OverviewChatDiaryStore();
    final settings = OverviewAiSettingsStore()..aiEnabled = false;
    final router = _newEntryRouter();
    addTearDown(router.dispose);
    await tester.pumpWidget(
      chatDiaryNavigationApp(
        router: router,
        store: store,
        connections: settings,
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HomePage)),
    );
    await container.read(aiEnabledStatusProvider.notifier).setEnabled(true);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(testL10n.homeTooltipNewEntry));
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/');
    expect(find.text(testL10n.chatDiaryTitle), findsOneWidget);
    expect(store.storedChats, isEmpty);
  });

  testWidgets('空白聊天離開不留草稿，有輸入可續聊且再次新增不沿用舊內容', (tester) async {
    const connectionConfig = AiConnectionConfig(
      provider: AiProvider.custom,
      model: 'local-model',
      baseUrl: 'https://custom.example/v1',
    );
    final store = OverviewChatDiaryStore();
    final connections = OverviewAiSettingsStore()
      ..settings = AiConnectionSettings(
        activeConnectionId: 'custom',
        connections: {'custom': connectionConfig},
      );
    var networkCalls = 0;
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (context, _) => const HomePage()),
        GoRoute(
          path: '${AppRoutes.chatDiaryRoutePrefix}/new/:id',
          builder: (_, state) => ChatDiaryPage(
            chatId: state.pathParameters['id']!,
            isNewChat: true,
          ),
        ),
        GoRoute(
          path: '${AppRoutes.chatDiaryRoutePrefix}/:id',
          builder: (_, state) =>
              ChatDiaryPage(chatId: state.pathParameters['id']!),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      chatDiaryNavigationApp(
        router: router,
        store: store,
        connections: connections,
        clientFactory: (connectionConfig, _) {
          networkCalls++;
          return FakeAiClient(connectionConfig);
        },
      ),
    );
    await tester.pumpAndSettle();
    final readySettings = connections.settings;
    await tester.tap(find.byTooltip('新增日記'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('關閉'));
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/');
    expect(store.storedChats, isEmpty);
    expect(networkCalls, 0);
    connections.settings = const AiConnectionSettings();
    await tester.tap(find.byTooltip('新增日記'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('聊天日記'));
    await tester.pumpAndSettle();
    expect(find.byType(AiConnectionSettingsDialog), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(ChatDiaryPage), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('chat-diary-composer')),
      '離線準備的內容',
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward_rounded),
          )
          .onPressed,
      isNull,
    );
    expect(networkCalls, 0);
    await tester.tap(find.byTooltip(testL10n.aiSettings));
    await tester.pumpAndSettle();
    final keyField = find.byKey(const ValueKey('ai-api-key-openai'));
    await tester.ensureVisible(keyField);
    await tester.enterText(keyField, 'synthetic-key');
    await tester.pump();
    await tester.tap(
      find.widgetWithText(FilledButton, testL10n.aiSaveSettings),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AiConnectionSettingsDialog), findsNothing);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('chat-diary-composer')))
          .controller!
          .text,
      '離線準備的內容',
    );
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward_rounded),
          )
          .onPressed,
      isNotNull,
    );
    expect(networkCalls, 0);
    await tester.enterText(
      find.byKey(const ValueKey('chat-diary-composer')),
      '',
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/');
    expect(find.byType(HomePage), findsOneWidget);
    expect(store.storedChats, isEmpty);
    connections.settings = const AiConnectionSettings();
    connections.keys.clear();
    await tester.tap(find.byTooltip('新增日記'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('聊天日記'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-add-field-openai')),
      'manual-model',
    );
    await tester.pump();
    final Finder addModel = find.byKey(const ValueKey('ai-model-add-openai'));
    await tester.ensureVisible(addModel);
    await tester.tap(addModel);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '儲存'));
    await tester.pumpAndSettle();
    expect(store.storedChats, isEmpty);
    expect(find.byType(AiConnectionSettingsDialog), findsOneWidget);
    expect(find.text(testL10n.aiSettingsNeedConnection), findsOneWidget);
    expect(networkCalls, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(ChatDiaryPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, '/');
    connections.settings = readySettings;
    await tester.tap(find.byTooltip('新增日記'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('聊天日記'));
    await tester.pumpAndSettle();
    expect(store.storedChats, isEmpty);
    expect(find.byType(ChatDiaryPage), findsOneWidget);
    expect(networkCalls, 0);
    final chatPage = tester.widget<ChatDiaryPage>(find.byType(ChatDiaryPage));
    expect(
      ProviderScope.containerOf(tester.element(find.byType(ChatDiaryPage)))
          .read(chatDiaryControllerProvider(chatPage.chatId!))
          .chat!
          .openingMessage,
      isNotEmpty,
    );
    expect(
      await store.listDrafts(
        const UnlockedVaultSession(vaultId: 'vault', trustedDevice: true),
      ),
      isEmpty,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(store.storedChats, isEmpty);
    expect(find.byType(HomeChatDiaryDraftCard), findsNothing);
    await tester.tap(find.byTooltip('新增日記'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('聊天日記'));
    await tester.pumpAndSettle();
    final firstId = tester
        .widget<ChatDiaryPage>(find.byType(ChatDiaryPage))
        .chatId!;
    await tester.enterText(find.byType(TextField), '第一份輸入');
    expect(router.canPop(), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(HomeChatDiaryDraftCard), findsOneWidget);
    expect(find.text('第一份輸入'), findsOneWidget);
    await tester.tap(find.text('第一份輸入'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<ChatDiaryPage>(find.byType(ChatDiaryPage)).chatId,
      firstId,
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '第一份輸入',
    );
    expect(router.canPop(), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('新增日記'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('聊天日記'));
    await tester.pumpAndSettle();
    expect(store.storedChats.keys, [firstId]);
    expect(
      tester.widget<ChatDiaryPage>(find.byType(ChatDiaryPage)).chatId,
      isNot(firstId),
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    expect(router.canPop(), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(HomeChatDiaryDraftCard), findsOneWidget);
    expect(store.storedChats.keys, [firstId]);
    await store.delete(firstId);
    await tester.tap(find.text('第一份輸入'));
    await tester.pumpAndSettle();
    expect(find.byType(HomePage), findsOneWidget);
    expect(find.byType(HomeChatDiaryDraftCard), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  for (final scenario in _WritingFlowScenario.values) {
    final chatMode = scenario == _WritingFlowScenario.chat;
    final leaveDuringSave = scenario == _WritingFlowScenario.leaveDuringSave;
    testWidgets(
      leaveDuringSave
          ? '實際儲存途中離開編輯器，完成後不導頁或更新已離開的畫面'
          : '${chatMode ? '聊天生成' : '直接寫作'}經過實際編輯器儲存後，返回首頁可再新增日記',
      (tester) async {
        await tester.runAsync(() async {
          final crypto = ManifestWriteTestCryptoService();
          final harness = await VaultTestHarness.create(cryptoService: crypto);
          final setup = await harness.repository.setupRecoveryKey();
          final session = setup.session;
          final store = ChatDiaryStore(
            paths: harness.pathStrategy,
            crypto: LocalCryptoService(),
            repository: harness.repository,
            editorDraftStore: EditorDraftStore(
              pathStrategy: harness.pathStrategy,
              cryptoService: LocalCryptoService(),
            ),
          );
          final router = AppRouter.createRouter();
          const connectionConfig = AiConnectionConfig(
            provider: AiProvider.custom,
            model: 'synthetic-model',
            baseUrl: 'https://synthetic.example/v1',
          );
          final connections = OverviewAiSettingsStore()
            ..settings = const AiConnectionSettings(
              activeConnectionId: 'custom',
              connections: {'custom': connectionConfig},
            )
            ..hidePersonNames = false;
          Future<void> waitUntil(
            bool Function() ready, {
            bool waitForIdle = true,
          }) async {
            final waiting = Stopwatch()..start();
            while (waiting.elapsed < const Duration(seconds: 10)) {
              await tester.pump(const Duration(milliseconds: 30));
              await Future<void>.delayed(const Duration(milliseconds: 10));
              if (ready() &&
                  (!waitForIdle || !tester.binding.hasScheduledFrame)) {
                return;
              }
            }
            fail('實際儲存流程未在預期時間內完成');
          }

          final saveGate = Completer<void>();
          try {
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  effectiveAppSessionProvider.overrideWith(
                    (_) async => AppSessionState(
                      status: AppLockStatus.unlocked,
                      session: session,
                    ),
                  ),
                  appSessionProvider.overrideWith(
                    () => ChatDiaryNavigationSession(session: session),
                  ),
                  vaultPathStrategyProvider.overrideWithValue(
                    harness.pathStrategy,
                  ),
                  vaultRepositoryProvider.overrideWithValue(harness.repository),
                  chatDiaryStoreProvider.overrideWithValue(store),
                  aiSettingsStoreProvider.overrideWithValue(connections),
                  userPreferencesProvider.overrideWithValue(
                    UserPreferences(
                      storageFile: File(
                        '${harness.tempDir.path}/preferences.json',
                      ),
                    ),
                  ),
                  aiClientFactoryProvider.overrideWithValue(
                    (connectionConfig, _) =>
                        FakeAiClient(connectionConfig)
                          ..output = '# 合成日記\n\n今天留下的一段合成內容。',
                  ),
                  homeEntriesProvider.overrideWith(
                    (_) => const AsyncData<List<DiaryEntrySummary>>([]),
                  ),
                  homeEntryIndexListProvider.overrideWith(
                    (_) async =>
                        const HomeEntryQueryResult(query: '', entries: []),
                  ),
                  homePinnedEntryIdsProvider.overrideWith((_) async => {}),
                ],
                child: MaterialApp.router(
                  routerConfig: router,
                  theme: appTestTheme(),
                  locale: appZhLocale,
                  supportedLocales: appSupportedLocales,
                  localizationsDelegates: appLocalizationsDelegates,
                ),
              ),
            );
            await waitUntil(() => find.byTooltip('新增日記').evaluate().isNotEmpty);
            await tester.tap(find.byTooltip('新增日記'));
            await tester.pumpAndSettle();
            final mode = chatMode ? '聊天日記' : '直接寫日記';
            await tester.tap(find.text(mode));
            if (chatMode) {
              await waitUntil(
                () => find
                    .byKey(const ValueKey('chat-diary-composer'))
                    .evaluate()
                    .isNotEmpty,
              );
              final chatId = tester
                  .widget<ChatDiaryPage>(find.byType(ChatDiaryPage))
                  .chatId!;
              expect(
                (await store.draftDirectory(chatId)).existsSync(),
                isFalse,
              );
              await tester.enterText(
                find.byKey(const ValueKey('chat-diary-composer')),
                '今天留下的一段合成內容。',
              );
              await tester.pump();
              await tester.tap(find.byTooltip('送出'));
              final controller = ProviderScope.containerOf(
                tester.element(find.byType(ChatDiaryPage)),
              ).read(chatDiaryControllerProvider(chatId));
              await waitUntil(() => controller.canGenerate);
              await tester.tap(find.text('生成日記'));
            }
            final bodyField = find.byWidgetPredicate(
              (widget) =>
                  widget is TextField &&
                  widget.decoration?.hintText == testL10n.editorBodyHint,
            );
            await waitUntil(() => bodyField.evaluate().isNotEmpty);
            expect(find.byType(EditorPage), findsOneWidget);
            if (!chatMode) await tester.enterText(bodyField, '今天留下的一段合成內容。');
            await tester.pump();
            if (leaveDuringSave) {
              crypto.manifestWriteStarted = Completer<void>();
              crypto.manifestWriteGate = saveGate.future;
            }
            final scope = ProviderScope.containerOf(
              tester.element(find.byType(EditorPage)),
            );
            final initialRevision = scope.read(diaryRevisionProvider);
            await tester.tap(find.byTooltip('儲存'));
            if (leaveDuringSave) {
              await waitUntil(
                () => crypto.manifestWriteStarted!.isCompleted,
                waitForIdle: false,
              );
              router.go(AppRoutes.homeRoute);
              await waitUntil(() => find.byType(EditorPage).evaluate().isEmpty);
              saveGate.complete();
              await waitUntil(
                () => scope.read(diaryRevisionProvider) > initialRevision,
              );
              final savedEntries = await harness.repository.listEntries();
              expect(savedEntries, hasLength(1));
              expect(
                (await harness.repository.loadEntry(
                  session,
                  savedEntries.single.id,
                ))!.markdownBody,
                contains('今天留下的一段合成內容。'),
              );
              expect(
                router.routeInformationProvider.value.uri.path,
                AppRoutes.homeRoute,
              );
              expect(tester.takeException(), isNull);
              return;
            }
            await waitUntil(
              () =>
                  tester
                      .widgetList<EditorPage>(find.byType(EditorPage))
                      .any((page) => page.entryId != null) &&
                  scope.read(diaryRevisionProvider) > initialRevision,
            );
            final savedId = tester
                .widgetList<EditorPage>(find.byType(EditorPage))
                .singleWhere((page) => page.entryId != null)
                .entryId!;
            final saved = await harness.repository.loadEntry(session, savedId);
            expect(saved!.markdownBody, contains('今天留下的一段合成內容。'));
            if (chatMode) {
              expect(await store.loadForEntry(savedId, session), isNotNull);
            }
            await tester.binding.handlePopRoute();
            await waitUntil(() => find.byType(HomePage).evaluate().isNotEmpty);
            await tester.tap(find.byTooltip('新增日記'));
            await tester.pumpAndSettle();
            await tester.tap(find.text(mode));
            await waitUntil(
              () => chatMode
                  ? find
                        .byKey(const ValueKey('chat-diary-composer'))
                        .evaluate()
                        .isNotEmpty
                  : bodyField.evaluate().isNotEmpty,
            );
            if (chatMode) {
              expect(
                tester
                    .widget<TextField>(
                      find.byKey(const ValueKey('chat-diary-composer')),
                    )
                    .controller!
                    .text,
                isEmpty,
              );
            } else {
              expect(
                tester.widget<TextField>(bodyField).controller!.text,
                isEmpty,
              );
            }
            expect(tester.takeException(), isNull);
          } finally {
            if (!saveGate.isCompleted) saveGate.complete();
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await store.flush();
            router.dispose();
            await harness.dispose();
          }
        });
      },
    );
  }

  testWidgets('AI 關閉時完成聊天仍可查看舊圖片，刪除後才執行遠端清理', (tester) async {
    final chat = testChatDiarySession()
      ..finished = true
      ..generatedEntryId = 'entry';
    chat.appendMessage(
      ChatDiaryMessage(
        id: 'message',
        isUser: true,
        text: '合成圖片',
        outboundText: '合成圖片',
        imageIds: ['kept', 'missing', 'broken', 'invalid'],
      ),
    );
    final store = OverviewChatDiaryStore(chat)
      ..images['kept'] = testAiPng
      ..images['invalid'] = Uint8List.fromList([0, 1, 2])
      ..failedImages.add('broken');
    final router = GoRouter(
      initialLocation: '${AppRoutes.editorRoute}/entry',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('測試首頁')),
        ),
        GoRoute(
          path: '/chat',
          builder: (_, _) => ChatDiaryPage(entryId: 'entry'),
        ),
        GoRoute(
          path: '${AppRoutes.editorRoute}/:id',
          builder: (context, _) => Scaffold(
            body: Column(
              children: [
                const Text('日記畫面'),
                TextButton(
                  onPressed: () => context.push('/chat'),
                  child: const Text('查看聊天'),
                ),
                TextButton(
                  onPressed: () {
                    store.images.remove('kept');
                  },
                  child: const Text('移除附件'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appSessionProvider.overrideWith(ChatDiaryNavigationSession.new),
          chatDiaryStoreProvider.overrideWithValue(store),
          aiSettingsStoreProvider.overrideWithValue(
            OverviewAiSettingsStore()..aiEnabled = false,
          ),
        ],
        child: MaterialApp.router(
          routerConfig: router,
          theme: appTestTheme(brightness: Brightness.light),
          locale: appZhLocale,
          supportedLocales: appSupportedLocales,
          localizationsDelegates: appLocalizationsDelegates,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看聊天'));
    await tester.pumpAndSettle();
    expect(find.text('開啟日記'), findsNothing);
    expect(find.text('生成日記'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(Image), findsNWidgets(2));
    expect(find.text('圖片已刪除'), findsOneWidget);
    expect(
      find.ancestor(of: find.text('圖片已刪除'), matching: find.byType(InkWell)),
      findsNothing,
    );
    expect(find.byIcon(Icons.broken_image_outlined), findsNWidgets(2));
    expect(store.imageReads, 4);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移除附件'));
    await tester.tap(find.text('查看聊天'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('圖片已刪除'), findsNWidgets(2));
    expect(store.imageReads, 8);
    expect(store.cleanupChatIds, isEmpty);
    await tester.tap(find.byTooltip(testL10n.chatDiaryDeleteChat));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(FilledButton, testL10n.commonActionDelete),
    );
    await tester.pumpAndSettle();
    expect(store.cleanupChatIds, [chat.id]);
    expect(find.text('日記畫面'), findsOneWidget);
    expect(find.byType(ChatDiaryPage), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

GoRouter _newEntryRouter() => GoRouter(
  routes: [
    GoRoute(path: '/', builder: (_, _) => const HomePage()),
    GoRoute(path: AppRoutes.editorRoute, builder: (_, _) => const Scaffold()),
    GoRoute(path: '/other', builder: (_, _) => const Scaffold()),
  ],
);
