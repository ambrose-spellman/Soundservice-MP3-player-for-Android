import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import '../widgets/redesign/ad_playing_banner.dart';
// import '../widgets/redesign/cache_limit_prompt_dialog.dart'; // закомментировано вместе с _maybeShowCacheLimitPrompt ниже
import '../widgets/redesign/clock_skew_banner.dart';
import '../widgets/redesign/glow_background.dart';
import '../widgets/redesign/nav_sidebar.dart';
import '../widgets/redesign/playlists_panel.dart';
import '../widgets/redesign/settings_panel.dart';
import '../widgets/redesign/update_banner.dart';
import 'player_screen.dart';
import 'profile_screen.dart';

class NavigationPanel extends StatefulWidget {
  const NavigationPanel({super.key});

  @override
  State<NavigationPanel> createState() => _NavigationPanelState();
}

class _NavigationPanelState extends State<NavigationPanel> {
  // "Плейлисты" теперь панель контента внутри Expanded (см. Figma node
  // 1:347), а не отдельный полноэкранный push — сайдбар остаётся на месте.
  NavSection _currentSection = NavSection.nowPlaying;
  bool get _showSettings => _currentSection == NavSection.settings;
  final GlobalKey<ScaffoldState> _mobileScaffoldKey =
      GlobalKey<ScaffoldState>();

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
    if (section == NavSection.history) {
      // Пункт "История" пока не подключён к экрану — сейчас это отдельный
      // bottom sheet внутри PlayerScreen (_showHistorySheet). Свяжем при
      // редизайне самого плеера.
      return;
    }
    setState(() => _currentSection = section);
  }

  // Автозапуск на Windows прописывает установщик в HKLM\Run (см. installer.iss).
  // UI-диалог "включить автозапуск?" больше не показываем — оператору не нужно
  // решать это, установка делает всё сама.

  @override
  Widget build(BuildContext context) {
    if (Platform.isWindows) {
      return _buildDesktopLayout();
    }
    return _buildMobileLayout();
  }

  // ── DESKTOP: sidebar + main content ──────────────────────────────────────

  Widget _buildDesktopLayout() {
    return WillPopScope(
      onWillPop: () async {
        debugPrint(
          '[NavigationPanel] onWillPop (desktop) fired — closing via SystemNavigator.pop()',
        );
        SystemNavigator.pop();
        return false;
      },
      child: Consumer<AppProvider>(
        builder: (context, provider, child) {
          // Офлайн/«нет активных плейлистов» в новом дизайне рисуются без
          // сайдбара (см. Figma) — PlayerScreen сам разберётся, какое из
          // этих состояний показать, просто не оборачиваем его в Row с
          // сайдбаром в этом случае. isLoadingFirstTracks — с сайдбаром
          // (Figma node 1:1040, "Подготовка плейлиста"), рисуется как
          // обычная панель контента внутри Expanded.
          final hasCurrentTrack =
              provider.scheduleService.audioService.currentTrack != null;
          // Логика совпадает с PlayerScreen.shouldShowNoActivePlaylistsWidget
          // (hasNoActivePlaylists — шумный флаг, мигающий true на каждую
          // фоновую пересборку расписания даже когда трек уже играет).
          // Плейлисты/настройки — самостоятельные разделы, не завязанные на
          // воспроизведение, поэтому полноэкранное офлайн/пусто-состояние
          // подменяет собой только раздел "Сейчас в эфире".
          final showFullScreenState =
              _currentSection == NavSection.nowPlaying &&
              (provider.isOfflineNoTracks ||
                  (provider.hasNoActivePlaylists && !hasCurrentTrack));

          if (showFullScreenState) {
            return const PlayerScreen();
          }

          return GlowBackground(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Scaffold(
                  backgroundColor: Colors.transparent,
                  body: Padding(
                    padding: const EdgeInsets.all(36),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildSidebar(),
                        const SizedBox(width: 4),
                        Expanded(child: _buildContent()),
                      ],
                    ),
                  ),
                ),
                // Стек уведомлений сверху справа — единое место и стиль для
                // всех тостов (реклама, предупреждение о часах), а не
                // раскиданные по разным углам. Column сам разводит их по
                // вертикали, когда несколько показаны одновременно.
                if (provider.scheduleService.audioService.isPlayingCommercial ||
                    provider.scheduleService.clockSkewDetected)
                  Positioned(
                    top: 28,
                    right: 17,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (provider.scheduleService.audioService.isPlayingCommercial)
                          const AdPlayingBanner(),
                        if (provider.scheduleService.audioService.isPlayingCommercial &&
                            provider.scheduleService.clockSkewDetected)
                          const SizedBox(height: 8),
                        if (provider.scheduleService.clockSkewDetected)
                          const ClockSkewBanner(),
                      ],
                    ),
                  ),
                // Плашка "Доступно обновление" — тот же плавающий тост-слот,
                // что и уведомления выше, но снизу справа, чтобы не конфликтовать.
                if (provider.hasUpdate)
                  const Positioned(
                    bottom: 28,
                    right: 17,
                    child: RedesignUpdateBanner(),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildSidebar() {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return NavSidebar(
          selected: _currentSection,
          onSelected: _handleSectionSelected,
          venueName: provider.pointName,
          address: provider.orgAddress,
        );
      },
    );
  }

  Widget _buildContent() {
    switch (_currentSection) {
      case NavSection.playlists:
        return const PlaylistsPanel();
      case NavSection.settings:
        return const SettingsPanel();
      case NavSection.nowPlaying:
      case NavSection.history:
        return const PlayerScreen();
    }
  }

  // ── MOBILE: drawer + no bottom navigation ────────────────────────────────

  Widget _buildMobileLayout() {
    return WillPopScope(
      onWillPop: () async {
        if (_showSettings) {
          setState(() => _currentSection = NavSection.nowPlaying);
          return false;
        }
        debugPrint(
          '[NavigationPanel] onWillPop (mobile) fired — closing via SystemNavigator.pop()',
        );
        SystemNavigator.pop();
        return false;
      },
      child: Scaffold(
        key: _mobileScaffoldKey,
        drawer: _buildMobileDrawer(),
        body: _showSettings
            ? ProfileScreen(
                onBack: () =>
                    setState(() => _currentSection = NavSection.nowPlaying),
              )
            : PlayerScreen(
                onOpenMenu: () => _mobileScaffoldKey.currentState?.openDrawer(),
              ),
      ),
    );
  }

  Widget _buildMobileDrawer() {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return Drawer(
          backgroundColor: AppColors.surface,
          child: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Лого + название
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
                  child: Row(
                    children: [
                      Image.asset(
                        'assets/icon/app_icon.png',
                        width: 32,
                        height: 32,
                      ),
                      const SizedBox(width: 12),
                      const Text(
                        'Music Player',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                        ),
                      ),
                    ],
                  ),
                ),

                const Divider(height: 1, color: AppColors.divider),

                // Информация о точке
                if (provider.pointName != null || provider.orgAddress != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (provider.pointName != null)
                          Text(
                            provider.pointName!,
                            style: const TextStyle(
                              color: AppColors.textPrimary,
                              fontWeight: FontWeight.w600,
                              fontSize: 15,
                            ),
                          ),
                        if (provider.orgAddress != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            provider.orgAddress!,
                            style: const TextStyle(
                              color: AppColors.textSecondary,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                const Spacer(),

                const Divider(height: 1, color: AppColors.divider),

                // Настройки
                ListTile(
                  leading: const Icon(
                    Icons.settings_outlined,
                    color: AppColors.textSecondary,
                  ),
                  title: const Text(
                    'Настройки',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 15,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(context); // закрыть drawer
                    setState(() => _currentSection = NavSection.settings);
                  },
                ),

                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }
}
