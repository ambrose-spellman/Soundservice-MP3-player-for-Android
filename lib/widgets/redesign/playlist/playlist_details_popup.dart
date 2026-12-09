import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';
import '../../../models/playlist.dart';
import '../../../providers/app_provider.dart';
import '../../../theme/breakpoints.dart';
import '../../../theme/redesign_tokens.dart';
import '../r_modal.dart';
import '../shimmer_progress_bar.dart';
import 'song_item_row.dart';

enum _PopupTab { songs, details }

/// Открывает попап плейлиста (Figma node 1:428 "Песни" / 1:747 "Детали") —
/// центрированная карточка с блюром фона на широком экране, лист снизу на
/// телефоне (см. showRModal).
Future<void> showPlaylistDetailsPopup(
  BuildContext context, {
  required Playlist playlist,
}) {
  return showRModal<void>(
    context,
    builder: (context) => _PlaylistDetailsCard(playlist: playlist),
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

        return RModalCard(
          height: 476,
          padding: const EdgeInsets.symmetric(
            horizontal: RSpacing.lg,
            vertical: RSpacing.xl,
          ),
          compactPadding: const EdgeInsets.fromLTRB(
            RSpacing.sm,
            RSpacing.lg,
            RSpacing.sm,
            RSpacing.sm,
          ),
          // Figma node 1:505/1:824 "colored bg" — у попапа своё цветное
          // блюр-свечение (не общий фон плеера), экспортировано под размер
          // попапа (636x476 @2x); на телефоне растягивается cover-ом.
          background: Image.asset(
            'assets/images/popup_bg_glow.png',
            fit: BoxFit.cover,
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
              // Figma: gap между табами и контентом разный —
              // 16 у "Песни" (node 1:504, top-level gap-16), 36 у
              // "Детали" (node 1:823, gap-[36px] у 1:829).
              SizedBox(
                height: _tab == _PopupTab.songs
                    ? RSpacing.lg
                    : RSpacing.xl + RSpacing.md,
              ),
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
    final compact = context.isCompact;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        const SizedBox(width: 48, height: 48),
        Expanded(
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            // Figma node 1:515/1:835 "active" — точка стоит у верхнего края
            // названия (top-right), а не по центру его высоты.
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(
                child: Text(
                  name,
                  style: RText.playlistTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (isActive) ...[
                const SizedBox(width: RSpacing.xs),
                const Padding(
                  padding: EdgeInsets.only(top: 4),
                  child: SizedBox(
                    width: 6,
                    height: 6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: RColors.accent,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        // На телефоне крестик 16px без фона был мелкой целью для пальца —
        // там кнопка с фоном и иконкой 22; на широком экране — как в макете.
        Material(
          color: compact ? RColors.playerButtonBg : Colors.transparent,
          borderRadius: RRadius.mdBr,
          child: InkWell(
            borderRadius: RRadius.mdBr,
            focusColor: RColors.focusOverlay,
            onTap: () => Navigator.of(context).pop(),
            child: SizedBox(
              width: 48,
              height: 48,
              child: Center(
                child: SizedBox(
                  width: compact ? 22 : 16,
                  height: compact ? 22 : 16,
                  child: const _CloseIcon(),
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
      colorFilter: const ColorFilter.mode(RColors.textPrimary, BlendMode.srcIn),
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
          focusColor: RColors.focusOverlay,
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

class _SongsTab extends StatefulWidget {
  const _SongsTab({required this.playlist});

  final Playlist playlist;

  @override
  State<_SongsTab> createState() => _SongsTabState();
}

class _SongsTabState extends State<_SongsTab> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.playlist.tracks.isEmpty) {
      return const Center(
        child: Text('В плейлисте пока нет треков', style: RText.body),
      );
    }

    // Figma node 1:527 "scroll bar" — тонкий (3px) скролл у самого правого
    // края попапа. child оборачиваем в ScrollConfiguration(scrollbars:
    // false), иначе Flutter на десктопе сам добавляет поверх свой (толстый,
    // со своим треком) Material-скроллбар — рядом с нашим тонким бегунком
    // читалась вторая толстая линия.
    return RawScrollbar(
      controller: _scrollController,
      thumbColor: const Color(0x3DFFFFFF), // white @ 24%
      thickness: 3,
      radius: const Radius.circular(1.5),
      thumbVisibility: true,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: ListView.separated(
          controller: _scrollController,
          padding: const EdgeInsets.only(
            right: RSpacing.md,
            bottom: RSpacing.sm,
          ),
          itemCount: widget.playlist.tracks.length,
          separatorBuilder: (context, index) =>
              const SizedBox(height: RSpacing.sm),
          itemBuilder: (context, index) {
            final track = widget.playlist.tracks[index];
            return SongItemRow(
              track: track,
              playlistName: widget.playlist.name,
            );
          },
        ),
      ),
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

    // Figma node 1:823 — "text+progress" блок сверху, "data" (день недели +
    // время сервера) прибит к самому низу попапа и центрирован по ширине
    // (items-center justify-between на всём попапе), а не идёт сразу под
    // прогресс-баром с фиксированным отступом.
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _detailRow(
                      'Время:',
                      '${playlist.startTime} - ${playlist.endTime}',
                    ),
                    const SizedBox(height: RSpacing.lg),
                    _detailRow('Статус:', isActive ? 'Активен' : 'Неактивен'),
                    const SizedBox(height: RSpacing.lg),
                    _detailRow('Дни:', _formattedDays),
                    const SizedBox(height: RSpacing.lg),
                    _detailRow(
                      'Период:',
                      '${playlist.startDate} - ${playlist.endDate}',
                    ),
                    // Анимированный бар читается как "идёт загрузка" — для
                    // полностью скачанного плейлиста он вводил в заблуждение.
                    // Тогда показываем обычную строку, как остальные детали.
                    if (total > 0 && downloaded >= total) ...[
                      const SizedBox(height: RSpacing.lg),
                      _detailRow('Кэш:', 'Все песни скачаны ($total)'),
                    ] else ...[
                      const SizedBox(height: RSpacing.xl),
                      ShimmerProgressBar(downloaded: downloaded, total: total),
                    ],
                  ],
                ),
                // Wrap, а не Row: на узком телефоне две подписи
                // переносятся на вторую строку вместо overflow.
                Padding(
                  padding: const EdgeInsets.only(top: RSpacing.lg),
                  child: Wrap(
                    alignment: WrapAlignment.center,
                    spacing: RSpacing.xl,
                    runSpacing: RSpacing.xs,
                    children: [
                      Text(
                        'Сейчас (сервер) · ${now.hour}:${now.minute.toString().padLeft(2, '0')}',
                        style: RText.timeLabel,
                      ),
                      Text(
                        'День недели · ${_dayNames[weekdayApi]}',
                        style: RText.timeLabel,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _detailRow(String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 76,
          child: Text(label, style: RText.body, maxLines: 1, softWrap: false),
        ),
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
