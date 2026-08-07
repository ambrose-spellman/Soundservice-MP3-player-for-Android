import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/playlist.dart';
import '../../providers/app_provider.dart';
import '../../theme/redesign_tokens.dart';
import 'playlist/playlist_details_popup.dart';

/// Панель "Плейлисты" (Figma node 1:347) — список плейлистов внутри
/// сайдбара, не отдельный полноэкранный push (как раньше). Бизнес-логика
/// (активность по расписанию, статус кеша, открытие треков) — из старого
/// `PlaylistsScreen`, который остаётся как есть для мобильной версии.
class PlaylistsPanel extends StatefulWidget {
  const PlaylistsPanel({super.key});

  @override
  State<PlaylistsPanel> createState() => _PlaylistsPanelState();
}

class _PlaylistsPanelState extends State<PlaylistsPanel> {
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

  void _openPlaylistTracks(Playlist playlist) {
    showPlaylistDetailsPopup(context, playlist: playlist);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final playlists = provider.playlists;

        return Padding(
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
                    : ListView.separated(
                        itemCount: playlists.length,
                        separatorBuilder: (context, index) =>
                            const SizedBox(height: RSpacing.xs),
                        itemBuilder: (context, index) {
                          final playlist = playlists[index];
                          final now = provider.scheduleService.getNowSynced();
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
            ],
          ),
        );
      },
    );
  }
}

class _PlaylistRow extends StatefulWidget {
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
  State<_PlaylistRow> createState() => _PlaylistRowState();
}

class _PlaylistRowState extends State<_PlaylistRow> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final background = widget.isActive
        ? RColors.navSelectedBg
        : (_hovering ? RColors.rowHoverBg : RColors.border);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: Material(
        color: background,
        borderRadius: RRadius.mdBr,
        child: InkWell(
          borderRadius: RRadius.mdBr,
          onTap: widget.onTap,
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
                        widget.title,
                        style: RText.trackTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        widget.subtitle,
                        style: RText.trackSubtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                if (widget.isActive) ...[
                  const SizedBox(width: RSpacing.sm),
                  const _ActiveTag(),
                ],
              ],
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
