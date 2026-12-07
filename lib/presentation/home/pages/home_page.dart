import 'dart:async' show unawaited;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quill_diary/application/ai/ai_connection_providers.dart';
import 'package:quill_diary/application/errors/user_facing_error.dart';
import 'package:quill_diary/application/home/home_browse_state.dart';
import 'package:quill_diary/application/onboarding/onboarding_intro.dart';
import 'package:quill_diary/application/onboarding/onboarding_providers.dart';
import 'package:quill_diary/application/session/session_providers.dart';
import 'package:quill_diary/application/session/session_state.dart';
import 'package:quill_diary/application/settings/personalization_providers.dart';
import 'package:quill_diary/l10n/l10n.dart';
import 'package:quill_diary/presentation/chat_diary/chat_diary_actions.dart';
import 'package:quill_diary/presentation/home/home_layout.dart';
import 'package:quill_diary/presentation/home/widgets/entry_writing_mode_picker.dart';
import 'package:quill_diary/presentation/home/widgets/home_circle_action_button.dart';
import 'package:quill_diary/presentation/home/widgets/home_shared_widgets.dart';
import 'package:quill_diary/presentation/home/widgets/home_tab_stack.dart';
import 'package:quill_diary/presentation/onboarding/first_launch_home_pane.dart';
import 'package:quill_diary/presentation/onboarding/onboarding_intro_dialog.dart';
import 'package:quill_diary/shared/app_lifecycle.dart';
import 'package:quill_diary/shared/navigation/app_routes.dart';
import 'package:quill_diary/shared/presentation/app_feedback.dart';
import 'package:quill_diary/shared/presentation/widgets/app_loading_state.dart';
import 'package:quill_diary/shared/presentation/widgets/app_state_card.dart';

class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage>
    with WidgetsBindingObserver {
  bool _openingWritingFlow = false;
  bool _waitingForAiSettings = false;
  int _writingFlowVersion = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ref.listenManual(appSessionProvider, (previous, next) {
      if (!next.isUnlocked || !identical(previous?.session, next.session)) {
        _cancelWritingWait();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) _cancelWritingWait();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (appLifecycleIsBackground(state) ||
        state == AppLifecycleState.detached) {
      _cancelWritingWait();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _cancelWritingWait() {
    if (!_waitingForAiSettings) return;
    _writingFlowVersion++;
    _waitingForAiSettings = false;
    _openingWritingFlow = false;
  }

  Future<void> _chooseWritingMode() async {
    if (_openingWritingFlow) return;
    final initialState = ref.read(effectiveAppSessionProvider).value;
    final session = initialState?.session;
    if (initialState?.isUnlocked != true || session == null) return;
    bool canNavigate() {
      if (ModalRoute.of(context)?.isCurrent != true) return false;
      final current = ref.read(effectiveAppSessionProvider);
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      return !current.isLoading &&
          current.value?.isUnlocked == true &&
          identical(current.value?.session, session) &&
          (lifecycle == null || lifecycle == AppLifecycleState.resumed);
    }

    final version = ++_writingFlowVersion;
    _openingWritingFlow = true;
    _waitingForAiSettings = true;
    try {
      try {
        await ref.read(aiEnabledStatusProvider.future);
      } on Object {
        // 讀不到 AI 設定時，仍可直接寫日記。
      }
      if (!mounted || version != _writingFlowVersion || !canNavigate()) return;
      _waitingForAiSettings = false;
      final mode = ref.read(aiEnabledProvider)
          ? await showEntryWritingModePicker(context, session: session)
          : EntryWritingMode.direct;
      if (!mounted || mode == null || !canNavigate()) return;
      switch (ref.read(aiEnabledProvider) ? mode : EntryWritingMode.direct) {
        case EntryWritingMode.direct:
          unawaited(context.push<void>(AppRoutes.editorRoute));
        case EntryWritingMode.chat:
          await startChatDiary(context, ref);
      }
    } finally {
      if (version == _writingFlowVersion) {
        _waitingForAiSettings = false;
        _openingWritingFlow = false;
      }
    }
  }

  bool _introFlowInFlight = false;
  bool _introFlowDone = false;

  Future<void> _maybeStartFirstLaunch(AppSessionState sessionState) async {
    if (_introFlowInFlight || _introFlowDone) {
      return;
    }
    if (!isAwaitingVaultSetup(sessionState)) {
      return;
    }
    _introFlowInFlight = true;

    try {
      await ref
          .read(personalizationPreferencesProvider.notifier)
          .seedDeviceLocaleIfUnset(
            WidgetsBinding.instance.platformDispatcher.locale,
          );
      if (!mounted) {
        return;
      }

      final AppSessionState latest = await ref.read(
        effectiveAppSessionProvider.future,
      );
      if (!mounted) {
        return;
      }
      if (!isAwaitingVaultSetup(latest)) {
        setState(() => _introFlowDone = true);
        return;
      }

      final bool hasSeen = await ref.read(
        hasSeenOnboardingIntroProvider.future,
      );
      if (!mounted) {
        return;
      }
      if (!shouldShowOnboardingIntro(sessionState: latest, hasSeen: hasSeen)) {
        setState(() => _introFlowDone = true);
        return;
      }

      await showOnboardingIntroDialog(context);
      if (mounted) {
        setState(() => _introFlowDone = true);
      }
    } catch (_) {
      // 保留閘門；待後續狀態更新重建時重試。
    } finally {
      _introFlowInFlight = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // 解鎖後先載入，使用者點新增時可以共用同一次讀取。
    ref.watch(aiEnabledStatusProvider);
    final AsyncValue<AppSessionState> sessionAsync = ref.watch(
      effectiveAppSessionProvider,
    );

    return sessionAsync.when(
      data: (AppSessionState sessionState) {
        final bool isFirstLaunch = isAwaitingVaultSetup(sessionState);
        if (isFirstLaunch && !_introFlowInFlight && !_introFlowDone) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            unawaited(_maybeStartFirstLaunch(sessionState));
          });
        }
        final bool canCreate =
            sessionState.isUnlocked && sessionState.session != null;
        final HomeEntrySelectionState selection = ref.watch(
          homeEntrySelectionProvider,
        );
        final HomeTab activeTab = ref.watch(homeTabProvider);
        final bool showFab =
            !isFirstLaunch && activeTab == HomeTab.home && !selection.isActive;
        final bool snackBarLifted =
            ref.watch(appFeedbackVisibilityCountProvider) > 0;
        final double addButtonBottom =
            HomeLayout.bottomActionsInsetFor(snackBarVisible: snackBarLifted) +
            HomeLayout.bodyPadding.bottom;

        return PopScope(
          canPop: !selection.isActive,
          onPopInvokedWithResult: (bool didPop, Object? result) {
            if (!didPop && selection.isActive) {
              ref.read(homeEntrySelectionProvider.notifier).clear();
            }
          },
          child: Scaffold(
            appBar: PreferredSize(
              preferredSize: const Size.fromHeight(76),
              child: HomeHeader(
                showTabs: !isFirstLaunch,
                settingsEnabled: !isFirstLaunch || _introFlowDone,
              ),
            ),
            body: isFirstLaunch
                ? SafeArea(
                    top: false,
                    child: _introFlowDone
                        ? const FirstLaunchHomePane()
                        : const AppLoadingState(
                            layout: AppLoadingStateLayout.page,
                          ),
                  )
                : Stack(
                    children: <Widget>[
                      SafeArea(
                        top: false,
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            HomeLayout.bodyHorizontal,
                            HomeLayout.bodyPadding.top,
                            0,
                            HomeLayout.bodyPadding.bottom,
                          ),
                          child: HomeTabStack(sessionState: sessionState),
                        ),
                      ),
                      if (showFab)
                        AnimatedPositioned(
                          duration: HomeLayout.bottomChromeAnimationDuration,
                          curve: HomeLayout.bottomChromeAnimationCurve,
                          right: HomeLayout.circleActionHorizontalInset,
                          bottom: addButtonBottom,
                          child: SafeArea(
                            top: false,
                            child: HomeCircleActionButton(
                              tooltip: context.l10n.homeTooltipNewEntry,
                              icon: Icons.add_rounded,
                              emphasized: true,
                              onPressed: canCreate
                                  ? () => unawaited(_chooseWritingMode())
                                  : null,
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        );
      },
      loading: () => const Scaffold(
        body: AppLoadingState(layout: AppLoadingStateLayout.page),
      ),
      error: (Object error, StackTrace _) => Scaffold(
        appBar: AppBar(),
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: AppStateCard(
            icon: Icons.error_outline_rounded,
            title: context.l10n.commonReadFailureTitle,
            message: userFacingErrorMessage(error, l10n: context.l10n),
          ),
        ),
      ),
    );
  }
}

class HomeHeader extends ConsumerStatefulWidget {
  const HomeHeader({
    this.showTabs = true,
    this.settingsEnabled = true,
    super.key,
  });

  final bool showTabs;
  final bool settingsEnabled;

  @override
  ConsumerState<HomeHeader> createState() => _HomeHeaderState();
}

class _HomeHeaderState extends ConsumerState<HomeHeader> {
  final Map<HomeTab, GlobalKey> _tabKeys = <HomeTab, GlobalKey>{
    for (final HomeTab tab in HomeTab.values) tab: GlobalKey(),
  };
  HomeTab? _lastActiveTab;

  void _selectTab(WidgetRef ref, HomeTab tab) {
    ref.read(homeEntrySelectionProvider.notifier).clear();
    ref.read(homeTabProvider.notifier).set(tab);
  }

  @override
  Widget build(BuildContext context) {
    final bool showTabs = widget.showTabs;
    final HomeTab activeTab = ref.watch(homeTabProvider);
    if (showTabs && _lastActiveTab != activeTab) {
      _lastActiveTab = activeTab;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final BuildContext? tabContext = _tabKeys[activeTab]?.currentContext;
        if (mounted && tabContext != null) {
          unawaited(
            Scrollable.ensureVisible(
              tabContext,
              alignment: 0.5,
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
            ),
          );
        }
      });
    }

    (String, IconData) tabVisual(HomeTab tab) => switch (tab) {
      HomeTab.home => (context.l10n.homeNavHome, Icons.home_rounded),
      HomeTab.calendar => (
        context.l10n.homeNavCalendar,
        Icons.calendar_month_rounded,
      ),
      HomeTab.tags => (context.l10n.homeNavTags, Icons.sell_rounded),
      HomeTab.people => (context.l10n.homeNavPeople, Icons.people_alt_rounded),
      HomeTab.overview => (
        context.l10n.homeNavOverview,
        Icons.insights_rounded,
      ),
    };

    const double settingsGap = 12;

    return AppBar(
      automaticallyImplyLeading: false,
      elevation: 0,
      scrolledUnderElevation: 0,
      toolbarHeight: 76,
      titleSpacing: 0,
      title: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            HomeLayout.bodyHorizontal,
            10,
            HomeLayout.bodyHorizontal,
            6,
          ),
          child: Row(
            children: <Widget>[
              if (showTabs)
                Expanded(
                  child: SizedBox(
                    height: HomeLayout.searchRowControlHeight,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final tabs = HomeTab.values;
                        final showTabLabels =
                            constraints.maxWidth >=
                            HomeLayout.tabWideBreakpoint -
                                2 * HomeLayout.bodyHorizontal -
                                settingsGap -
                                HomeLayout.searchRowControlHeight;
                        final gap = showTabLabels
                            ? 5.0
                            : ((constraints.maxWidth -
                                          tabs.length *
                                              HomeLayout.circleActionSize) /
                                      (tabs.length - 1))
                                  .clamp(0.0, 5.0);
                        final width =
                            ((constraints.maxWidth - (tabs.length - 1) * gap) /
                                    tabs.length)
                                .clamp(HomeLayout.circleActionSize, 52.0);
                        return SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            spacing: gap,
                            children: tabs.map((tab) {
                              final (label, icon) = tabVisual(tab);
                              return SizedBox(
                                key: _tabKeys[tab],
                                width: showTabLabels ? null : width,
                                child: HomeHeaderTabButton(
                                  label: label,
                                  icon: icon,
                                  active: activeTab == tab,
                                  showLabel: showTabLabels,
                                  onTap: () => _selectTab(ref, tab),
                                ),
                              );
                            }).toList(),
                          ),
                        );
                      },
                    ),
                  ),
                )
              else
                const Spacer(),
              const SizedBox(width: settingsGap),
              HomeHeaderIconButton(
                tooltip: context.l10n.homeTooltipSettings,
                icon: Icons.tune_rounded,
                onPressed: widget.settingsEnabled
                    ? () => unawaited(context.push(AppRoutes.settingsRoute))
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
