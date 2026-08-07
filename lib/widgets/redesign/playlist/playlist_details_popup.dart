import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';
import '../../../models/playlist.dart';
import '../../../providers/app_provider.dart';
import '../../../theme/redesign_tokens.dart';
import 'song_item_row.dart';

enum _PopupTab { songs, details }

/// Открывает попап плейлиста (Figma node 1:428 "Песни" / 1:747 "Детали") —
/// центрированная карточка с блюром фона, а не bottom sheet (как было раньше).
Future<void> showPlaylistDetailsPopup(
  BuildContext context, {
  required Playlist playlist,
}) {
  return showGeneralDialog(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Закрыть',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 200),
    pageBuilder: (context, animation, secondaryAnimation) =>
        const SizedBox.shrink(),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final opacity = animation.value.clamp(0.0, 1.0);
      return BackdropFilter(
        filter: ImageFilter.blur(
          sigmaX: 8 * opacity,
          sigmaY: 8 * opacity,
        ),
        child: GestureDetector(
          // Наш блюр-контейнер закрывает весь экран и перехватывал бы тапы
          // до barrierDismissible-барьера под ним — закрываем явно сами.
          onTap: () => Navigator.of(context).pop(),
          child: Container(
            color: const Color(0x7A09080F), // Main black @ 48%
            child: FadeTransition(
              opacity: animation,
              child: Center(
                // Тап по самой карточке не должен закрывать попап.
                child: GestureDetector(
                  onTap: () {},
                  child: _PlaylistDetailsCard(playlist: playlist),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _PlaylistDetailsCard extends StatefulWidget {
  const _PlaylistDetailsCard({required this.playlist});

  final Playlist playlist;

  @override
  State<_PlaylistDetailsCard> createState() => _PlaylistDetailsCardState();
}

class _PlaylistDetailsCardState extends State<_PlaylistDetailsCard> {
  _PopupTab _tab = _PopupTab.songs;

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final now = provider.scheduleService.getNowSynced();
        final isActive = widget.playlist.isActiveAt(now);

        return SizedBox(
          width: 636,
          height: 476,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: RSpacing.lg,
              vertical: RSpacing.xl,
            ),
            decoration: BoxDecoration(
              color: RColors.navBackground,
              borderRadius: RRadius.lgBr,
            ),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: RSpacing.sm),
                  child: Column(
                    children: [
                      _Header(name: widget.playlist.name, isActive: isActive),
                      const SizedBox(height: RSpacing.sm),
                      _TabControl(
                        selected: _tab,
                        onSelected: (tab) => setState(() => _tab = tab),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: RSpacing.xl),
                Expanded(
                  child: _tab == _PopupTab.songs
                      ? _SongsTab(playlist: widget.playlist)
                      : _DetailsTab(
                          playlist: widget.playlist,
                          provider: provider,
                          now: now,
                          isActive: isActive,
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

class _Header extends StatelessWidget {
  const _Header({required this.name, required this.isActive});

  final String name;
  final bool isActive;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        const SizedBox(width: 48, height: 48),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(name, style: RText.playlistTitle),
            if (isActive) ...[
              const SizedBox(width: RSpacing.xs),
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  color: RColors.accent,
                  shape: BoxShape.circle,
                ),
              ),
            ],
          ],
        ),
        Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: RRadius.mdBr,
            onTap: () => Navigator.of(context).pop(),
            child: const SizedBox(
              width: 48,
              height: 48,
              child: Center(
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: _CloseIcon(),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CloseIcon extends StatelessWidget {
  const _CloseIcon();

  @override
  Widget build(BuildContext context) {
    return SvgPicture.asset(
      'assets/icon/close.svg',
      colorFilter: const ColorFilter.mode(
        RColors.textPrimary,
        BlendMode.srcIn,
      ),
    );
  }
}

class _TabControl extends StatelessWidget {
  const _TabControl({required this.selected, required this.onSelected});

  final _PopupTab selected;
  final ValueChanged<_PopupTab> onSelected;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 48,
      padding: const EdgeInsets.all(RSpacing.xs),
      decoration: BoxDecoration(
        color: RColors.border,
        borderRadius: RRadius.mdBr,
      ),
      child: Row(
        children: [
          _tabButton('Песни', _PopupTab.songs),
          const SizedBox(width: RSpacing.xs),
          _tabButton('Детали', _PopupTab.details),
        ],
      ),
    );
  }

  Widget _tabButton(String label, _PopupTab tab) {
    final isSelected = tab == selected;
    return Expanded(
      child: Material(
        color: isSelected ? RColors.border : Colors.transparent,
        borderRadius: RRadius.smBr,
        child: InkWell(
          borderRadius: RRadius.smBr,
          onTap: () => onSelected(tab),
          child: SizedBox(
            height: double.infinity,
            child: Center(
              child: Text(
                label,
                style: RText.toastText.copyWith(
                  color: isSelected
                      ? RColors.textPrimary
                      : RColors.textSecondary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SongsTab extends StatelessWidget {
  const _SongsTab({required this.playlist});

  final Playlist playlist;

  @override
  Widget build(BuildContext context) {
    if (playlist.tracks.isEmpty) {
      return const Center(
        child: Text('В плейлисте пока нет треков', style: RText.body),
      );
    }

    return ListView.builder(
      itemCount: playlist.tracks.length,
      itemBuilder: (context, index) {
        final track = playlist.tracks[index];
        return SongItemRow(track: track, playlistName: playlist.name);
      },
    );
  }
}

class _DetailsTab extends StatelessWidget {
  const _DetailsTab({
    required this.playlist,
    required this.provider,
    required this.now,
    required this.isActive,
  });

  final Playlist playlist;
  final AppProvider provider;
  final DateTime now;
  final bool isActive;

  static const _dayNames = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];

  String get _formattedDays =>
      playlist.days.map((d) => _dayNames[d]).join(', ');

  @override
  Widget build(BuildContext context) {
    final downloaded = provider.scheduleService.getPlaylistDownloadedCount(
      playlist.id,
    );
    final total = provider.scheduleService.getPlaylistTotalCount(playlist.id);
    final weekdayApi = now.weekday - 1;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _detailRow('Время:', '${playlist.startTime} - ${playlist.endTime}'),
          const SizedBox(height: RSpacing.lg),
          _detailRow('Статус:', isActive ? 'Активен' : 'Неактивен'),
          const SizedBox(height: RSpacing.lg),
          _detailRow('Дни:', _formattedDays),
          const SizedBox(height: RSpacing.lg),
          _detailRow('Период:', '${playlist.startDate} - ${playlist.endDate}'),
          const SizedBox(height: RSpacing.xl),
          _ProgressBar(downloaded: downloaded, total: total),
          const SizedBox(height: RSpacing.xl),
          Row(
            children: [
              Text(
                'Сейчас (сервер) · ${now.hour}:${now.minute.toString().padLeft(2, '0')}',
                style: RText.timeLabel,
              ),
              const SizedBox(width: RSpacing.xl),
              Text(
                'День недели · ${_dayNames[weekdayApi]}',
                style: RText.timeLabel,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _detailRow(String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 64, child: Text(label, style: RText.body)),
        const SizedBox(width: RSpacing.sm),
        Expanded(
          child: Text(
            value,
            style: RText.body.copyWith(color: RColors.textPrimary),
          ),
        ),
      ],
    );
  }
}

class _ProgressBar extends StatefulWidget {
  const _ProgressBar({required this.downloaded, required this.total});

  final int downloaded;
  final int total;

  @override
  State<_ProgressBar> createState() => _ProgressBarState();
}

class _ProgressBarState extends State<_ProgressBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _shimmer;

  @override
  void initState() {
    super.initState();
    _shimmer = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _shimmer.dispose();
    super.dispose();
  }

  double get _progress => widget.total <= 0
      ? 0.0
      : (widget.downloaded / widget.total).clamp(0.0, 1.0);

  @override
  Widget build(BuildContext context) {
    // width: double.infinity — раньше Stack без него схлопывался до ширины
    // текста (единственного non-positioned child с реальным intrinsic
    // размером), и весь фон бара был невидим независимо от цветов.
    return SizedBox(
      height: 48,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: RRadius.mdBr,
            child: Container(
              // Собственный видимый серый фон на весь бар (не полупрозрачный
              // намёк) — скачанная часть мигает поверх него.
              color: RColors.surfaceRaised,
              child: FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: _progress == 0 ? 0.001 : _progress,
                child: AnimatedBuilder(
                  animation: _shimmer,
                  builder: (context, child) {
                    return CustomPaint(
                      painter: _StripePainter(
                        opacity: 0.10 + _shimmer.value * 0.16,
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
          Center(
            child: Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: 'Скачано', style: RText.timeLabel),
                  const TextSpan(text: ' · ', style: RText.timeLabel),
                  TextSpan(
                    text: '${widget.downloaded} из ${widget.total}',
                    style: RText.timeLabel.copyWith(color: RColors.textPrimary),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StripePainter extends CustomPainter {
  const _StripePainter({required this.opacity});

  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: opacity)
      ..strokeWidth = 8;
    const gap = 16.0;
    for (double x = -size.height; x < size.width; x += gap) {
      canvas.drawLine(
        Offset(x, size.height),
        Offset(x + size.height, 0),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _StripePainter oldDelegate) =>
      oldDelegate.opacity != opacity;
}
