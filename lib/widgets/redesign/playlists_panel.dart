import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/playlist.dart';
import '../../providers/app_provider.dart';
import '../../theme/redesign_tokens.dart';
import 'playlist/playlist_details_popup.dart';

/// Панель "Плейлисты" (Figma node 1:347) — раздел навигации (сайдбар на
/// широком экране, вкладка нижней панели на телефоне), не отдельный
/// полноэкранный push. Бизнес-логика (активность по расписанию, статус
/// кеша, открытие треков) перенесена из удалённого старого `PlaylistsScreen`.
class PlaylistsPanel extends StatefulWidget {
  const PlaylistsPanel({super.key});

  @override
  State<PlaylistsPanel> createState() => _PlaylistsPanelState();
}

class _PlaylistsPanelState extends State<PlaylistsPanel> {
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Provider.of<AppProvider>(
        context,
        listen: false,
      ).scheduleService.refreshAllPlaylistsCacheStatus();
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _openPlaylistTracks(Playlist playlist) {
    showPlaylistDetailsPopup(context, playlist: playlist);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final playlists = provider.playlists;

        // Figma node 1:493 "playlists" — общий тёмный фон (navBackground)
        // вокруг заголовка и списка карточек, скруглённый как весь блок.
        return DecoratedBox(
          decoration: BoxDecoration(
            color: RColors.navBackground,
            borderRadius: RRadius.lgBr,
          ),
          child: Padding(
            padding: const EdgeInsets.all(RSpacing.lg),
            child: Column(
              children: [
                const SizedBox(
                  height: 48,
                  child: Center(
                    child: Text('Плейлисты', style: RText.sectionLabel),
                  ),
                ),
                const SizedBox(height: RSpacing.xl),
                Expanded(
                  child: playlists.isEmpty
                      ? const Center(
                          child: Text('Нет плейлистов', style: RText.body),
                        )
                      // RawScrollbar рисует только сам бегунок (тонкий).
                      // На десктопе Flutter САМ добавляет поверх любого
                      // Scrollable свой Material-скроллбар (толстый, со
                      // своим треком) через ScrollConfiguration — из-за
                      // этого рядом с нашим тонким бегунком читалась вторая
                      // толстая линия. ScrollConfiguration(scrollbars: false)
                      // отключает именно этот автоматический скроллбар.
                      // Правый padding у ListView увеличен, чтобы бегунок
                      // визуально стоял отдельно от края блока, а не
                      // сливался с его границей.
                      : RawScrollbar(
                          controller: _scrollController,
                          thumbColor: const Color(0x3DFFFFFF), // white @ 24%
                          thickness: 3,
                          radius: const Radius.circular(1.5),
                          thumbVisibility: true,
                          child: ScrollConfiguration(
                            behavior: ScrollConfiguration.of(
                              context,
                            ).copyWith(scrollbars: false),
                            child: ListView.separated(
                              controller: _scrollController,
                              padding: const EdgeInsets.only(
                                right: RSpacing.md,
                              ),
                              itemCount: playlists.length,
                              separatorBuilder: (context, index) =>
                                  const SizedBox(height: RSpacing.xs),
                              itemBuilder: (context, index) {
                                final playlist = playlists[index];
                                final now = provider.scheduleService
                                    .getNowSynced();
                                final isActive = playlist.isActiveAt(now);
                                final downloaded = provider.scheduleService
                                    .getPlaylistDownloadedCount(playlist.id);
                                final total = provider.scheduleService
                                    .getPlaylistTotalCount(playlist.id);

                                return _PlaylistRow(
                                  title: playlist.name,
                                  subtitle:
                                      '${playlist.startTime} - ${playlist.endTime}'
                                      ' · Скачано: $downloaded из $total',
                                  isActive: isActive,
                                  onTap: () => _openPlaylistTracks(playlist),
                                );
                              },
                            ),
                          ),
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _PlaylistRow extends StatelessWidget {
  const _PlaylistRow({
    required this.title,
    required this.subtitle,
    required this.isActive,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final bool isActive;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // Figma node 1:493 "playlist item" — и активная, и неактивная карточка
    // залиты радиальным градиентом (не плоским цветом), просто активная —
    // жёлтая и заметно ярче. Ховер накладывается сверху через
    // InkWell.hoverColor, не заменяет градиент.
    return ClipRRect(
      borderRadius: RRadius.mdBr,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: isActive
              ? RGradients.playlistCardSelected
              : RGradients.playlistCardDefault,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            focusColor: RColors.focusOverlay,
            hoverColor: RColors.rowHoverBg,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(RSpacing.lg),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: RText.trackTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: RText.trackSubtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  if (isActive) ...[
                    const SizedBox(width: RSpacing.sm),
                    const _ActiveTag(),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ActiveTag extends StatelessWidget {
  const _ActiveTag();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.only(
        left: RSpacing.sm,
        right: RSpacing.sm,
        top: 2,
        bottom: 4,
      ),
      decoration: BoxDecoration(
        color: RColors.accent,
        borderRadius: BorderRadius.circular(16),
      ),
      child: const Text(
        'активен',
        style: TextStyle(
          fontFamily: RText.fontFamily,
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: RColors.textOnAccent,
        ),
      ),
    );
  }
}
