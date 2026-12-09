import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../theme/breakpoints.dart';
import '../theme/redesign_tokens.dart';
import '../widgets/redesign/ad_playing_banner.dart';
import '../widgets/redesign/back_dismiss.dart';
import '../widgets/redesign/bottom_nav_bar.dart';
// import '../widgets/redesign/cache_limit_prompt_dialog.dart'; // закомментировано вместе с _maybeShowCacheLimitPrompt ниже
import '../widgets/redesign/clock_skew_banner.dart';
import '../widgets/redesign/glow_background.dart';
import '../widgets/redesign/nav_sidebar.dart';
import '../widgets/redesign/playlists_panel.dart';
import '../widgets/redesign/settings_panel.dart';
import '../widgets/redesign/update_banner.dart';
import 'player_screen.dart';

/// Корневой каркас приложения после авторизации. Раскладка выбирается по
/// ширине окна (не по платформе):
///  * compact (телефон) — контент раздела + нижняя навигация RBottomNav;
///  * medium/expanded (десктоп, планшет, ТВ) — сайдбар NavSidebar + контент.
/// Разделы и их содержимое (PlayerScreen/PlaylistsPanel/SettingsPanel)
/// одни и те же.
class NavigationPanel extends StatefulWidget {
  const NavigationPanel({super.key});

  @override
  State<NavigationPanel> createState() => _NavigationPanelState();
}

class _NavigationPanelState extends State<NavigationPanel> {
  // "Плейлисты" — панель контента рядом с навигацией (см. Figma node
  // 1:347), а не отдельный полноэкранный push — навигация остаётся на месте.
  NavSection _currentSection = NavSection.nowPlaying;

  // Диалог первого запуска (выбор лимита кэша) — закомментировано, пока не
  // нужен. По умолчанию лимит и так стоит 20 ГБ (AppProvider.defaultCacheLimitGb),
  // так что диалог не обязателен для корректной работы гейта.
  // bool _cacheLimitPromptRequested = false;
  //
  // void _maybeShowCacheLimitPrompt(AppProvider provider) {
  //   if (_cacheLimitPromptRequested || !provider.shouldShowCacheLimitPrompt) {
  //     return;
  //   }
  //   _cacheLimitPromptRequested = true;
  //   WidgetsBinding.instance.addPostFrameCallback((_) {
  //     if (!mounted) return;
  //     showCacheLimitPromptDialog(
  //       context,
  //       onSelected: (gb) {
  //         provider.setCacheLimitGb(gb);
  //         provider.dismissCacheLimitPrompt();
  //       },
  //     );
  //   });
  // }

  void _handleSectionSelected(NavSection section) {
    setState(() => _currentSection = section);
  }

  /// Системная «Назад» (телефон, пульт ТВ): сначала закрывает временный UI
  /// (слайдер громкости и т.п.), потом возвращает на «Сейчас в эфире», и
  /// только оттуда закрывает приложение.
  void _handleBack() {
    if (RBackDismiss.dismissTop()) return;
    if (_currentSection != NavSection.nowPlaying) {
      setState(() => _currentSection = NavSection.nowPlaying);
      return;
    }
    debugPrint(
      '[NavigationPanel] back on root section — closing via SystemNavigator.pop()',
    );
    SystemNavigator.pop();
  }

  // Автозапуск на Windows прописывает установщик в HKLM\Run (см. installer.iss).
  // UI-диалог "включить автозапуск?" больше не показываем — оператору не нужно
  // решать это, установка делает всё сама.

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _handleBack();
      },
      child: Consumer<AppProvider>(
        builder: (context, provider, child) {
          // Офлайн/«нет активных плейлистов» в новом дизайне рисуются без
          // навигации (см. Figma) — PlayerScreen сам разберётся, какое из
          // этих состояний показать. isLoadingFirstTracks — с навигацией
          // (Figma node 1:1040, "Подготовка плейлиста").
          final hasCurrentTrack =
              provider.scheduleService.audioService.currentTrack != null;
          // Логика совпадает с PlayerScreen.shouldShowNoActivePlaylistsWidget
          // (hasNoActivePlaylists — шумный флаг, мигающий true на каждую
          // фоновую пересборку расписания даже когда трек уже играет).
          // Плейлисты/настройки — самостоятельные разделы, не завязанные на
          // воспроизведение, поэтому полноэкранное офлайн/пусто-состояние
          // подменяет собой только раздел "Сейчас в эфире".
          // «В плейлисте нет треков» (hasEmptyActivePlaylists) — НЕ
          // полноэкранный: на нём нет кнопок, и без навигации оператор не
          // мог ни выйти, ни открыть настройки. Рисуется внутри навигации
          // через PlayerScreen (EmptyPlaylistsWidget.emptyTracks).
          final showFullScreenState =
              _currentSection == NavSection.nowPlaying &&
              (provider.isOfflineNoTracks ||
                  (provider.hasNoActivePlaylists &&
                      !provider.hasEmptyActivePlaylists &&
                      !hasCurrentTrack));

          if (showFullScreenState) {
            return const PlayerScreen();
          }

          final windowSize = context.windowSize;
          return GlowBackground(
            child: windowSize == RWindowSize.compact
                ? _buildCompactLayout(provider)
                : _buildWideLayout(provider, windowSize),
          );
        },
      ),
    );
  }

  // ── WIDE (десктоп / планшет / ТВ): sidebar + content ──────────────────────

  Widget _buildWideLayout(AppProvider provider, RWindowSize windowSize) {
    // Макетные 36px полей на ТВ 960x540 и ландшафтном телефоне съедают
    // слишком много высоты — там поля поменьше.
    final pagePadding = windowSize == RWindowSize.expanded ? 36.0 : 16.0;
    return Stack(
      fit: StackFit.expand,
      children: [
        Scaffold(
          backgroundColor: Colors.transparent,
          body: SafeArea(
            child: Padding(
              padding: EdgeInsets.all(pagePadding),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  NavSidebar(
                    selected: _currentSection,
                    onSelected: _handleSectionSelected,
                    venueName: provider.pointName,
                    address: provider.orgAddress,
                    // ТВ: без стартового фокуса пульт «не знает», откуда
                    // начинать. На устройствах с мышью фокус не нужен.
                    autofocusSelected: !RBreakpoints.hasHover,
                  ),
                  const SizedBox(width: 4),
                  Expanded(child: _buildContent()),
                ],
              ),
            ),
          ),
        ),
        // Стек уведомлений сверху справа — единое место и стиль для всех
        // тостов (реклама, предупреждение о часах).
        if (_hasNotifications(provider))
          Positioned(top: 28, right: 17, child: _buildNotifications(provider)),
        // Плашка "Доступно обновление" — снизу справа.
        if (provider.hasUpdate)
          const Positioned(
            bottom: 28,
            right: 17,
            child: RedesignUpdateBanner(),
          ),
      ],
    );
  }

  // ── COMPACT (телефон): content + bottom navigation ────────────────────────

  Widget _buildCompactLayout(AppProvider provider) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        bottom: false,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                RSpacing.lg,
                RSpacing.sm,
                RSpacing.lg,
                RSpacing.sm,
              ),
              child: _buildContent(),
            ),
            if (_hasNotifications(provider))
              Positioned(
                top: RSpacing.sm,
                left: RSpacing.lg,
                right: RSpacing.lg,
                child: Align(
                  alignment: Alignment.topRight,
                  child: _buildNotifications(provider),
                ),
              ),
            // Над нижней навигацией (body Scaffold-а заканчивается у её
            // верхнего края — отдельный отступ под неё не нужен).
            if (provider.hasUpdate)
              const Positioned(
                bottom: RSpacing.sm,
                left: RSpacing.lg,
                right: RSpacing.lg,
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: RedesignUpdateBanner(),
                ),
              ),
          ],
        ),
      ),
      bottomNavigationBar: RBottomNav(
        selected: _currentSection,
        onSelected: _handleSectionSelected,
      ),
    );
  }

  // ── Общие части ───────────────────────────────────────────────────────────

  bool _hasNotifications(AppProvider provider) =>
      provider.scheduleService.audioService.isPlayingCommercial ||
      provider.scheduleService.clockSkewDetected;

  Widget _buildNotifications(AppProvider provider) {
    final isAd = provider.scheduleService.audioService.isPlayingCommercial;
    final clockSkew = provider.scheduleService.clockSkewDetected;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (isAd) const AdPlayingBanner(),
        if (isAd && clockSkew) const SizedBox(height: 8),
        if (clockSkew) const ClockSkewBanner(),
      ],
    );
  }

  Widget _buildContent() {
    switch (_currentSection) {
      case NavSection.playlists:
        return const PlaylistsPanel();
      case NavSection.settings:
        return const SettingsPanel();
      case NavSection.nowPlaying:
        return const PlayerScreen();
    }
  }
}
