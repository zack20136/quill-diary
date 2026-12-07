import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quill_diary/application/ai/ai_connection_providers.dart';
import 'package:quill_diary/application/diary_organization/diary_organization_controller.dart';
import 'package:quill_diary/application/errors/ai_error_text.dart';
import 'package:quill_diary/application/session/session_providers.dart';
import 'package:quill_diary/domain/ai/ai_connection_settings.dart';
import 'package:quill_diary/domain/ai/ai_failure.dart';
import 'package:quill_diary/domain/ai/restored_private_ranges.dart';
import 'package:quill_diary/domain/diary_organization/diary_organization.dart';
import 'package:quill_diary/domain/security/unlocked_vault_session.dart';
import 'package:quill_diary/l10n/l10n.dart';
import 'package:quill_diary/presentation/ai/ai_chat_input_panel.dart';
import 'package:quill_diary/presentation/ai/ai_chat_model_picker.dart';
import 'package:quill_diary/presentation/ai/ai_chat_scaffold.dart';
import 'package:quill_diary/presentation/ai/ai_composer_actions.dart';
import 'package:quill_diary/presentation/ai/ai_connection_settings_dialog.dart';
import 'package:quill_diary/presentation/ai/ai_connection_setup_notice.dart';
import 'package:quill_diary/presentation/ai/ai_feature_error_panel.dart';
import 'package:quill_diary/presentation/ai/ai_generation_card.dart';
import 'package:quill_diary/presentation/ai/ai_message_bubble.dart';
import 'package:quill_diary/presentation/ai/ai_message_version_switcher.dart';
import 'package:quill_diary/presentation/ai/ai_request_preview_dialog.dart';
import 'package:quill_diary/presentation/diary_organization/organization_draft_editor.dart';
import 'package:quill_diary/presentation/diary_organization/organization_quick_actions.dart';
import 'package:quill_diary/presentation/diary_organization/organization_review.dart';
import 'package:quill_diary/presentation/session/widgets/session_locked_pane.dart';
import 'package:quill_diary/shared/app_lifecycle.dart';
import 'package:quill_diary/shared/presentation/app_feedback.dart';
import 'package:quill_diary/shared/presentation/app_scrollbar.dart';
import 'package:quill_diary/shared/presentation/page_style.dart';
import 'package:quill_diary/shared/presentation/private_text_controller.dart';
import 'package:quill_diary/shared/presentation/widgets/app_dialog_section.dart';
import 'package:quill_diary/shared/presentation/widgets/app_dialog_shell.dart';
import 'package:quill_diary/shared/presentation/widgets/app_loading_state.dart';
import 'package:quill_diary/shared/presentation/widgets/private_text_field.dart';

class DiaryOrganizationPage extends ConsumerStatefulWidget {
  const DiaryOrganizationPage({super.key, required this.entryId});
  final String entryId;
  @override
  ConsumerState<DiaryOrganizationPage> createState() =>
      _DiaryOrganizationPageState();
}

class _DiaryOrganizationPageState extends ConsumerState<DiaryOrganizationPage>
    with WidgetsBindingObserver {
  late final _privacy = PrivateTextController(
    detectRanges: privacyRangeDetector(() => _controller.personMatcher),
  );
  final _privacyScroll = ScrollController();
  late final _composer = PrivateTextController(
    detectRanges: privacyRangeDetector(() => _controller.personMatcher),
  );
  bool? _namesHighlighted;
  final _composerFocus = FocusNode();
  final _scroll = ScrollController();
  bool _followTail = true;
  UnlockedVaultSession? _loaded;
  bool _syncing = false;
  bool _backgrounded = false;
  final _dialogs = <Route<dynamic>>[];
  DiaryOrganizationController get _controller =>
      ref.read(diaryOrganizationControllerProvider(widget.entryId));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(() {
      _followTail = _scroll.position.maxScrollExtent - _scroll.offset < 80;
    });
    _privacy.addListener(() {
      if (!_syncing) {
        _controller.updatePrivacy(
          _privacy.privateRanges,
          _privacy.revealedRanges,
        );
        setState(() {});
      }
    });
    _composer.addListener(() {
      if (!_syncing) {
        _controller.updateComposer(
          _composer.text,
          _composer.privateRanges,
          _composer.revealedRanges,
        );
        setState(() {});
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (appLifecycleIsBackground(state)) {
      _dismissDialogs();
      if (mounted) setState(() => _backgrounded = true);
    } else if (state == AppLifecycleState.resumed) {
      if (mounted) setState(() => _backgrounded = false);
    }
  }

  void _dismissDialogs() {
    for (final route in List.of(_dialogs)) {
      if (route.isActive) route.navigator?.removeRoute(route);
    }
  }

  Future<T?> _dialog<T>(Widget child) async {
    final route = appDialogRoute<T>(context: context, builder: (_) => child);
    _dialogs.add(route);
    try {
      return await Navigator.of(context).push(route);
    } finally {
      _dialogs.remove(route);
    }
  }

  Future<void> _settings() async {
    final controller = _controller;
    final current = controller.draft;
    final openingSession = controller.vault;
    if (openingSession == null) return;
    final result = await _dialog<AiConnectionSettingsResult>(
      AiConnectionSettingsDialog(initialConnection: current?.connection),
    );
    if (!mounted ||
        result == null ||
        current != controller.draft ||
        controller.vault != openingSession) {
      return;
    }
    final stored = await ref
        .read(aiSettingsStoreProvider)
        .read(controller.vault!);
    if (!mounted ||
        current != controller.draft ||
        controller.vault != openingSession) {
      return;
    }
    if (current == null) {
      await _load(controller.vault!);
      return;
    }
    await controller.changeConnection(
      result.chatConnection ?? stored.connection.activeConfig,
    );
    if (!mounted ||
        current != controller.draft ||
        controller.vault != openingSession) {
      return;
    }
    await controller.refreshPrivacyPreset();
  }

  Future<void> _load(UnlockedVaultSession vault) => _run(() async {
    final controller = _controller;
    await controller.load(vault);
    if (!mounted || _loaded != vault || controller.draft == null) return;
    try {
      await ref.read(aiEnabledStatusProvider.future);
    } on Object {
      return;
    }
    final current = controller.draft;
    if (!mounted ||
        _loaded != vault ||
        current == null ||
        !ref.read(aiEnabledProvider)) {
      return;
    }
    final connection = current.connection;
    final needsSettings =
        !connection.isConfigured ||
        connection.provider.requiresApiKey &&
            (await ref.read(aiSettingsStoreProvider).readApiKey(connection))
                .isEmpty;
    if (!mounted ||
        _loaded != vault ||
        controller.draft != current ||
        !ref.read(aiEnabledProvider) ||
        (WidgetsBinding.instance.lifecycleState != null &&
            WidgetsBinding.instance.lifecycleState !=
                AppLifecycleState.resumed)) {
      return;
    }
    if (needsSettings) await _settings();
  });

  Future<void> _send({String? message, int? turn}) async {
    _followTail = true;
    await _controller.sendMessage(message: message, retryTurn: turn);
    if (mounted &&
        ref.read(aiEnabledProvider) &&
        _controller.error == AiErrorCode.configuration) {
      await _run(_settings);
    }
  }

  Future<void> _generate() async {
    _followTail = false;
    await _controller.generateDraft();
    if (mounted &&
        ref.read(aiEnabledProvider) &&
        _controller.error == AiErrorCode.configuration) {
      await _run(_settings);
    }
  }

  Future<void> _preview() async {
    final session = _controller.vault;
    final preview = await _controller.previewRequest();
    if (!mounted || preview == null || _controller.vault != session) return;
    final generationPreview = await _controller.previewRequest(generate: true);
    if (!mounted || generationPreview == null || _controller.vault != session) {
      return;
    }
    await _dialog<void>(
      AiRequestPreviewDialog(
        preview: preview,
        generationPreview: generationPreview,
        generationLabel: context.l10n.organizationGenerate,
      ),
    );
  }

  Future<void> _run(Future<void> Function() action) async {
    final session = _controller.vault;
    try {
      await action();
    } on Object catch (error) {
      if (mounted && _controller.vault == session) {
        reportAiError(context, error);
      }
    }
  }

  Future<void> _discard(bool restart) async {
    final l10n = context.l10n;
    final openingSession = _controller.vault;
    if (openingSession == null) return;
    // 共用確認框，並留在頁面追蹤的 route，鎖定時才能關掉。
    final confirmed = await _dialog<bool>(
      AppConfirmDialog(
        title: restart ? l10n.organizationRestart : l10n.organizationDelete,
        content: Text(l10n.organizationDiscardBody),
        cancelLabel: l10n.commonActionCancel,
        confirmLabel: restart
            ? l10n.commonActionConfirm
            : l10n.commonActionDelete,
        confirmStyle: AppConfirmStyle.destructive,
      ),
    );
    if (confirmed != true ||
        !mounted ||
        _controller.vault != openingSession ||
        _controller.busy &&
            _controller.draft?.stage == OrganizationStage.applying) {
      return;
    }
    await _controller.discard(restart: restart);
    if (mounted && !restart) context.pop();
  }

  Future<void> _edit() async {
    final draft = _controller.draft!;
    if (draft.hasUnsafeCandidate) return;
    final edited = await _dialog<String>(
      OrganizationDraftEditor(
        body: draft.currentBody,
        originals: draft.originalsForTurns(draft.activeTurnIndices),
        surfaces: draft.tokenSurfaces,
      ),
    );
    if (edited != null && mounted && draft == _controller.draft) {
      await _controller.editBody(edited);
    }
  }

  Widget _hideButton(PrivateTextController controller, {bool enabled = true}) =>
      IconButton(
        tooltip: controller.selectionIsHidden
            ? context.l10n.aiUnhideSelection
            : context.l10n.aiHideSelection,
        onPressed:
            !enabled ||
                !controller.selection.isValid ||
                controller.selection.isCollapsed
            ? null
            : () {
                if (controller.selectionIsHidden) {
                  controller.unhideSelection();
                } else {
                  controller.hideSelection();
                }
              },
        icon: Icon(
          controller.selectionIsHidden
              ? Icons.visibility_outlined
              : Icons.visibility_off_outlined,
        ),
      );

  Widget _notices(
    DiaryOrganizationController controller, {
    bool includeError = true,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (includeError && controller.error != null)
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(aiErrorText(context.l10n, controller.error!)),
        ),
      if (controller.editorDraftExists)
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(context.l10n.organizationEditorDraft),
        ),
      if (controller.conflict) _conflictNotice(controller),
    ],
  );

  Widget _conflictNotice(DiaryOrganizationController controller) {
    final theme = Theme.of(context);
    final colors = resolveAppFeedbackColors(context, AppFeedbackTone.error);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Semantics(
        liveRegion: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(PageStyle.radiusCard),
            border: Border.all(color: theme.colorScheme.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  context.l10n.organizationConflict,
                  style: theme.textTheme.bodyMedium,
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: controller.busy
                        ? null
                        : () => _run(() => _discard(true)),
                    style: TextButton.styleFrom(
                      foregroundColor: colors.foreground,
                      backgroundColor: colors.background,
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      shape: const StadiumBorder(),
                    ),
                    child: Text(context.l10n.organizationRestart),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _privacyPage(DiaryOrganizationController controller) {
    final l10n = context.l10n;
    final content = Scaffold(
      appBar: AppBar(
        title: Text(l10n.organizationPrivacyTitle),
        leading: CloseButton(onPressed: _close),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(l10n.organizationPrivacyHint),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _notices(controller),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(left: 16),
                child: AppScrollbar(
                  controller: _privacyScroll,
                  track: AppScrollbarTrack.frame,
                  placement: AppScrollbarPlacement.gutter,
                  child: PrivateTextField(
                    fieldKey: const ValueKey('organization-privacy-text'),
                    controller: _privacy,
                    scrollController: _privacyScroll,
                    readOnly: true,
                    expands: true,
                    maxLines: null,
                    textAlignVertical: TextAlignVertical.top,
                    keyboardType: TextInputType.multiline,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      contentPadding: EdgeInsets.all(12),
                    ),
                  ),
                ),
              ),
            ),
            if (!controller.canStart &&
                !controller.busy &&
                !controller.conflict &&
                !controller.editorDraftExists)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(l10n.organizationNeedsText),
              ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  _hideButton(_privacy, enabled: !controller.busy),
                  const Spacer(),
                  FilledButton(
                    key: const ValueKey('organization-start'),
                    onPressed:
                        controller.canStart && ref.watch(aiEnabledProvider)
                        ? () => _run(controller.startChat)
                        : null,
                    child: Text(l10n.organizationStart),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (MediaQuery.sizeOf(context).width < 600) {
      return Dialog.fullscreen(child: content);
    }
    return Scaffold(
      body: AppDialogWidth(
        child: Dialog(
          insetPadding: EdgeInsets.zero,
          constraints: appDialogConstraints(context),
          child: content,
        ),
      ),
    );
  }

  Widget _versions(int index) {
    final controller = _controller;
    final draft = controller.draft!;
    final versions = draft.versionsOf(index);
    if (versions.length < 2) return const SizedBox.shrink();
    final selected = versions.indexOf(index);
    return AiMessageVersionSwitcher(
      index: selected,
      count: versions.length,
      enabled: !controller.busy && draft.editingTurn == null,
      onPrevious: () => controller.selectTurn(versions[selected - 1]),
      onNext: () => controller.selectTurn(versions[selected + 1]),
    );
  }

  Widget _message(String text, {required bool user, required int turn}) {
    final controller = _controller;
    final draft = controller.draft!;
    final current = draft.turns[turn];
    final visible = draft.visibleText(
      text,
      turn: turn,
      surfaces: user ? current.surfaces : const {},
    );
    final pending =
        !user &&
        controller.busy &&
        !controller.generating &&
        current.interrupted &&
        turn == draft.activeTurnIndices.lastOrNull;
    final failed =
        !user &&
        !pending &&
        (current.interrupted || !draft.replyIsInScope(turn));
    final canAct = !controller.busy && draft.editingTurn == null;
    return AiMessageBubble(
      id: 'organization-${user ? 'user' : 'assistant'}-$turn',
      text: visible.text,
      isUser: user,
      privateRanges: privacyDisplayRanges(
        text: visible.text,
        manual: visible.ranges,
      ),
      pending: pending,
      canAct: canAct,
      failureText: failed ? context.l10n.chatDiaryInterrupted : null,
      leadingActions: _versions(turn),
      onEdit: user
          ? () async {
              await controller.beginEditing(turn);
              if (mounted) _composerFocus.requestFocus();
            }
          : null,
      onRetry:
          !user &&
              ref.watch(aiConnectionReadyProvider(draft.connection)).value ==
                  true
          ? () => _send(turn: turn)
          : null,
      retryFailed: failed,
    );
  }

  Widget _chat(DiaryOrganizationController controller) {
    final draft = controller.draft!;
    final connectionReady =
        ref.watch(aiConnectionReadyProvider(draft.connection)).value == true;
    final l10n = context.l10n;
    final canInteract =
        !controller.busy &&
        !controller.conflict &&
        !controller.editorDraftExists;
    final hasMessages = draft.activeTurnIndices.any(
      (i) => draft.turns[i].user.isNotEmpty,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final style = Theme.of(context).textTheme.bodyLarge!;
        final lineHeight =
            MediaQuery.textScalerOf(context).scale(style.fontSize!) *
            (style.height ?? 1);
        final maxLines = ((constraints.maxHeight / 3 - 80) / lineHeight)
            .floor()
            .clamp(1, 5);
        return Column(
          children: [
            Expanded(
              child: AppScrollbar(
                controller: _scroll,
                child: ListView(
                  key: const ValueKey('organization-conversation'),
                  controller: _scroll,
                  physics: appBouncingScrollPhysics,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 12,
                  ),
                  children: [
                    _notices(controller, includeError: false),
                    if (!hasMessages)
                      OrganizationQuickActions(
                        enabled:
                            connectionReady &&
                            canInteract &&
                            draft.editingTurn == null,
                        onSelected: (message) => _send(message: message),
                      ),
                    if (draft.generationInterrupted && !controller.generating)
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(l10n.organizationInterrupted),
                      ),
                    for (final index in draft.activeTurnIndices) ...[
                      if (draft.turns[index].user.isNotEmpty)
                        _message(
                          draft.turns[index].user,
                          user: true,
                          turn: index,
                        ),
                      _message(
                        draft.turns[index].reply,
                        user: false,
                        turn: index,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (controller.generating)
              AiGenerationCard(
                cardKey: const ValueKey('organization-generation-card'),
                title: l10n.organizationGenerating,
                status: switch (controller.generationPhase) {
                  OrganizationGenerationPhase.preparing =>
                    l10n.chatDiaryGenerationPreparing,
                  OrganizationGenerationPhase.receiving =>
                    l10n.organizationGenerationReceiving,
                  OrganizationGenerationPhase.validating =>
                    l10n.organizationGenerationValidating,
                  OrganizationGenerationPhase.saving =>
                    l10n.chatDiaryGenerationSaving,
                  OrganizationGenerationPhase.idle => '',
                },
                hint: l10n.chatDiaryGenerationHint,
                onStop: controller.stop,
              )
            else
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * 0.75,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (controller.error != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                          child: Text(
                            aiErrorText(context.l10n, controller.error!),
                            key: const ValueKey(
                              'organization-generation-error',
                            ),
                          ),
                        ),
                      AiConnectionSetupNotice(
                        connection: draft.connection,
                        onOpenSettings: controller.busy
                            ? null
                            : () => _run(_settings),
                        padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                      ),
                      if (hasMessages)
                        OrganizationQuickActions(
                          compact: true,
                          enabled:
                              connectionReady &&
                              canInteract &&
                              draft.editingTurn == null,
                          onSelected: (message) => _send(message: message),
                        ),
                      AiComposerActions(
                        actionLabel: l10n.organizationGenerate,
                        actionTooltip: controller.canGenerate
                            ? l10n.organizationGenerate
                            : draft.composer.trim().isNotEmpty
                            ? l10n.organizationGenerateNeedsSend
                            : l10n.organizationGenerateNeedsReply,
                        actionKey: const ValueKey('organization-generate'),
                        model: AiChatModelPicker(
                          current: draft.connection,
                          enabled: canInteract && ref.watch(aiEnabledProvider),
                          onSelected: controller.selectModel,
                        ),
                        onAction: connectionReady && controller.canGenerate
                            ? _generate
                            : null,
                      ),
                      AiChatInputPanel(
                        key: ObjectKey(draft),
                        editing: draft.editingTurn != null,
                        onCancelEditing: controller.cancelEditing,
                        isBusy: controller.busy,
                        canSend:
                            connectionReady &&
                            canInteract &&
                            _composer.text.trim().isNotEmpty,
                        composerController: _composer,
                        composerFocusNode: _composerFocus,
                        composerKey: const ValueKey('organization-composer'),
                        hintText: l10n.organizationMessageHint,
                        onOpenSettings: () => _run(_settings),
                        onSend: () => _send(),
                        onStop: controller.stop,
                        maxLines: maxLines,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _review(DiaryOrganizationController controller) => OrganizationReview(
    controller: controller,
    notices: _notices(controller),
    onShowReply: () => _run(
      () => _dialog<void>(
        AppDialogShell(
          title: context.l10n.organizationReplyTitle,
          content: AppScrollView(
            child: AppDialogSection(
              padding: const EdgeInsets.all(12),
              child: SelectionArea(
                child: Text(controller.draft?.visibleGenerationReply ?? ''),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context, rootNavigator: true).pop(),
              child: Text(context.l10n.commonActionClose),
            ),
          ],
        ),
      ),
    ),
    onBack: () {
      _followTail = true;
      unawaited(_run(controller.returnToChat));
    },
    onEdit: () => _run(_edit),
    onApply: () async {
      final saved = await controller.apply();
      if (mounted && saved != null) context.pop(saved);
    },
  );

  Future<void> _close() => _run(() async {
    if (_controller.busy &&
        _controller.draft?.stage == OrganizationStage.applying) {
      return;
    }
    if (_controller.draft?.hasUnsafeCandidate != true) {
      await _controller.persist(rethrowError: true);
    }
    if (mounted) context.pop();
  });

  @override
  Widget build(BuildContext context) {
    ref.listen(effectiveAppSessionProvider, (_, next) {
      if (next.hasError ||
          next.value?.isUnlocked != true ||
          next.value?.session != _loaded) {
        _dismissDialogs();
        _loaded = null;
      }
    });
    final session = ref.watch(effectiveAppSessionProvider).value;
    final controller = ref.watch(
      diaryOrganizationControllerProvider(widget.entryId),
    );
    if (_backgrounded) {
      return Scaffold(
        body: Center(
          child: Semantics(
            label: context.l10n.aiContentHidden,
            child: const Icon(Icons.lock_outline),
          ),
        ),
      );
    }
    if (session == null || !session.isUnlocked || session.session == null) {
      return Scaffold(
        body: session == null
            ? const AppLoadingState(layout: AppLoadingStateLayout.page)
            : SessionBlockedPane(sessionState: session),
      );
    }
    if (_loaded != session.session) {
      final vault = session.session!;
      _loaded = vault;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _loaded == vault) unawaited(_load(vault));
      });
    }
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final draft = controller.draft;
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        if (lifecycle != null && appLifecycleIsBackground(lifecycle)) {
          return const Scaffold();
        }
        if (draft == null) {
          return Scaffold(
            appBar: AppBar(title: Text(context.l10n.organizationTitle)),
            body: controller.loading || controller.error == null
                ? const AppLoadingState(layout: AppLoadingStateLayout.page)
                : Center(
                    child: AiFeatureErrorPanel(
                      message: aiErrorText(context.l10n, controller.error!),
                      onRetry: () => controller.load(session.session!),
                      retryLabel: context.l10n.commonActionRetry,
                      onOpenSettings: controller.error == AiErrorCode.settings
                          ? () => _run(_settings)
                          : null,
                      openSettingsLabel: context.l10n.aiOpenSettings,
                      onDelete: controller.error == AiErrorCode.unreadable
                          ? () => _run(() => _discard(false))
                          : null,
                      deleteLabel: context.l10n.organizationDelete,
                    ),
                  ),
          );
        }
        final hideNames = controller.personMatcher != null;
        if (_namesHighlighted != hideNames) {
          _namesHighlighted = hideNames;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _syncing = true;
            _privacy.refreshHighlights();
            _composer.refreshHighlights();
            _syncing = false;
          });
        }
        _syncing = true;
        _privacy.syncDocument(
          draft.source.markdownBody,
          draft.hiddenRanges,
          draft.revealedRanges,
        );
        _composer.syncDocument(
          draft.composer,
          draft.composerRanges,
          draft.composerRevealed,
        );
        _syncing = false;
        if (draft.stage == OrganizationStage.chat &&
            draft.activeTurnIndices.isNotEmpty &&
            _followTail) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _scroll.hasClients && _followTail) {
              _scroll.jumpTo(_scroll.position.maxScrollExtent);
            }
          });
        }
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) unawaited(_close());
          },
          child: draft.stage == OrganizationStage.privacy
              ? _privacyPage(controller)
              : draft.stage == OrganizationStage.review ||
                    draft.stage == OrganizationStage.applying
              ? Scaffold(
                  appBar: AppBar(
                    title: Text(context.l10n.organizationReview),
                    leading: CloseButton(onPressed: _close),
                  ),
                  body: _review(controller),
                )
              : AiChatScaffold(
                  title: context.l10n.organizationTitle,
                  leading: CloseButton(onPressed: _close),
                  onPreview: ref.watch(aiEnabledProvider)
                      ? () => _run(_preview)
                      : null,
                  onDelete: controller.busy
                      ? null
                      : () => _run(() => _discard(false)),
                  deleteTooltip: context.l10n.organizationDelete,
                  body: _chat(controller),
                ),
        );
      },
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _privacy.dispose();
    _privacyScroll.dispose();
    _composer.dispose();
    _composerFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }
}
