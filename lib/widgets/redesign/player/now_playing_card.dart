import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';
import '../../../providers/app_provider.dart';
import '../../../screens/player/streaming_player_progress_bar.dart';
import '../../../theme/breakpoints.dart';
import '../../../theme/redesign_tokens.dart';
import 'now_playing_cover.dart';
import 'player_action_button.dart';
import 'redesign_play_pause_button.dart';
import 'redesign_volume_control.dart';

/// Панель "Сейчас в эфире" (Figma node 1:1562/1:1803, "details") — обложка +
/// трек, прогресс-бар, кнопки управления. Бизнес-логику (готовность плеера,
/// добавление в чёрный список) переносим из `PlayerScreen` как есть, меняя
/// только визуал.
class NowPlayingCard extends StatefulWidget {
  const NowPlayingCard({super.key});

  @override
  State<NowPlayingCard> createState() => _NowPlayingCardState();
}

class _NowPlayingCardState extends State<NowPlayingCard> {
  String? _toastMessage;

  // ВАЖНО: Дублирует provider.isAddingToBlacklist локальным флагом, который
  // выставляется синхронно ДО первого await и не зависит от того, успел ли
  // Consumer перестроиться между кадрами. provider.isAddingToBlacklist сам
  // по себе уже защищает от повторной обработки (тот же синхронный паттерн
  // check-then-set), но кнопка визуально могла на мгновение оставаться
  // кликабельной между тапом и перестройкой — при быстрых повторных тапах
  // это выглядело так, будто чёрный список "не ждёт" ответа сервера.
  bool _isBlacklisting = false;

  void _showToast(String message) {
    setState(() => _toastMessage = message);
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _toastMessage = null);
    });
  }

  Future<void> _addToBlacklist(AppProvider provider) async {
    if (_isBlacklisting) return;
    setState(() => _isBlacklisting = true);
    try {
      final success = await provider.addCurrentTrackToBlacklist();
      if (!mounted) return;

      if (success) {
        _showToast('Трек добавлен в черный список');
      } else if (provider.blacklistError != null) {
        _showToast(provider.blacklistError!);
        provider.clearBlacklistError();
      } else {
        _showToast('Не удалось добавить трек в черный список');
      }
    } finally {
      if (mounted) setState(() => _isBlacklisting = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: _buildForConstraints);

  // Всё, что в карточке кроме обложки (заголовок 48+24, отступ 24, название/
  // автор ~56, прогресс ~52, кнопки 12+48, поля 32) — ~300px. Обложка
  // получает остаток, чтобы карточка влезала без скролла и на ТВ 960x540,
  // и на телефоне в ландшафте.
  static const double _nonCoverHeight = 300;
  static const double _minCoverSize = 96;
  static const double _maxCoverSize = 320;

  double _coverSizeFor(BuildContext context, BoxConstraints constraints) {
    final isCompact = context.isCompact;
    // Телефон: ~70% ширины, десктоп — макетные 180.
    final preferred = isCompact
        ? constraints.maxWidth * 0.75
        : NowPlayingCover.defaultSize;
    final byHeight = constraints.maxHeight.isFinite
        ? constraints.maxHeight - _nonCoverHeight
        : preferred;
    return (preferred < byHeight ? preferred : byHeight).clamp(
      _minCoverSize,
      isCompact ? _maxCoverSize : NowPlayingCover.defaultSize,
    );
  }

  Widget _buildForConstraints(
    BuildContext context,
    BoxConstraints constraints,
  ) {
    final coverSize = _coverSizeFor(context, constraints);
    final isCompact = context.isCompact;
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;
        final isPlaylistSwitching = provider.isPlaylistSwitching;
        final currentTrack = audioService.currentTrack;

        final topGroup = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              height: 48,
              child: Center(
                child: Text('Сейчас в эфире', style: RText.sectionLabel),
              ),
            ),
            const SizedBox(height: RSpacing.xl),
            NowPlayingCover(
              track: currentTrack,
              playlistName: currentTrack != null
                  ? provider.scheduleService.getPlaylistNameForTrack(
                      currentTrack.id,
                    )
                  : null,
              isSwitching: isPlaylistSwitching,
              size: coverSize,
            ),
          ],
        );

        final bottomGroup = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // pt-16 у "audio track details" в Figma — часть высоты этого
            // блока (116px), а не доп. отступ сверх gap-24 между группами.
            // Подрезано до 8px — реальный рендер текста выше расчётного.
            const SizedBox(height: RSpacing.sm),
            if (isPlaylistSwitching)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: RSpacing.lg),
                child: CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation<Color>(RColors.accent),
                ),
              )
            else if (currentTrack == null)
              // ВАЖНО: currentTrack == null бывает в двух разных ситуациях,
              // которые нельзя показывать одинаково:
              //  1) треки в пуле ЕСТЬ, но движок ещё не успел поставить
              //     первый (обычное явление сразу после старта/активации
              //     плейлиста, доли секунды) — тут нужен просто спиннер,
              //     иначе пользователь на миг видит "нет треков" прямо
              //     перед тем, как трек начинает играть (путает).
              //  2) треки в пуле закончились по-настоящему (например бан
              //     всех треков в маленьком тестовом плейлисте) — тут
              //     progress bar/controls рисовать нельзя (управление
              //     несуществующим треком, экран выглядит "схлопнутым"),
              //     показываем текст.
              (provider.scheduleService.megaPlaylistTracks.isNotEmpty
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: RSpacing.lg),
                      child: CircularProgressIndicator(
                        valueColor: AlwaysStoppedAnimation<Color>(
                          RColors.accent,
                        ),
                      ),
                    )
                  : const Padding(
                      padding: EdgeInsets.symmetric(vertical: RSpacing.lg),
                      child: Text(
                        'Нет доступных треков',
                        style: RText.trackSubtitle,
                        textAlign: TextAlign.center,
                      ),
                    ))
            else ...[
              StreamingPlayerProgressBar(
                positionStream: audioService.positionStream,
                durationStream: audioService.durationStream,
                onSeek: (position) => audioService.seek(position),
                onSeekStart: () => audioService.startSeeking(),
                onSeekEnd: () => audioService.endSeeking(),
                activeColor: RColors.accent,
                inactiveColor: RColors.border,
                thumbRadius: 5,
                sliderHeight: 28,
                timeTextStyle: RText.timeLabel,
                timeLabelPadding: const EdgeInsets.only(top: 6, bottom: 2),
              ),
              const SizedBox(height: RSpacing.md),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Невидимый спейсер для симметрии с кнопкой громкости
                  // справа (как "plug" в Figma) — держит группу
                  // prev/play/blacklist по центру.
                  const SizedBox(width: 48, height: 48),
                  Row(
                    children: [
                      PlayerActionButton(
                        tooltip: 'Предыдущий трек',
                        onTap: () => audioService.previous(),
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: SvgPicture.asset(
                            'assets/icon/player_previous.svg',
                            colorFilter: const ColorFilter.mode(
                              RColors.textSecondary,
                              BlendMode.srcIn,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: RSpacing.xs),
                      RedesignPlayPauseButton(
                        audioService: audioService,
                        onPlay: () => audioService.play(),
                        onPause: () => audioService.pause(),
                      ),
                      const SizedBox(width: RSpacing.xs),
                      _buildBlacklistButton(provider),
                    ],
                  ),
                  RedesignVolumeControl(audioService: audioService),
                ],
              ),
            ],
          ],
        );

        final card = Padding(
          padding: const EdgeInsets.all(RSpacing.lg),
          child: Stack(
            children: [
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  topGroup,
                  const SizedBox(height: RSpacing.xl),
                  bottomGroup,
                ],
              ),
              if (_toastMessage != null)
                Positioned(
                  top: 0,
                  right: 0,
                  child: _BlacklistToast(message: _toastMessage!),
                ),
            ],
          ),
        );

        // Страховка от overflow на совсем низких окнах (обложка уже на
        // минимуме) — прокрутка вместо жёлтой полосы. На телефоне карточка
        // по центру по вертикали, на широком — прижата кверху, как в макете.
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.maxHeight.isFinite
                  ? constraints.maxHeight
                  : 0,
            ),
            child: Align(
              alignment: isCompact ? Alignment.center : Alignment.topCenter,
              child: card,
            ),
          ),
        );
      },
    );
  }

  Widget _buildBlacklistButton(AppProvider provider) {
    final isBusy = provider.isAddingToBlacklist || _isBlacklisting;
    final canAdd = provider.canAddToBlacklist && !isBusy;
    return PlayerActionButton(
      hoverColor: canAdd ? RColors.playerButtonBgHover : null,
      tooltip: isBusy
          ? 'Добавление в черный список...'
          : provider.blacklistLimitTooltip,
      // Пока сервер не ответил, кнопка полностью отключена: не показываем
      // повторные тосты и не принимаем новые нажатия.
      onTap: canAdd ? () => _addToBlacklist(provider) : null,
      child: isBusy
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation<Color>(RColors.accent),
              ),
            )
          : SizedBox(
              width: 16,
              height: 16,
              child: SvgPicture.asset(
                'assets/icon/player_blacklist.svg',
                colorFilter: ColorFilter.mode(
                  canAdd ? RColors.textSecondary : RColors.textTertiary,
                  BlendMode.srcIn,
                ),
              ),
            ),
    );
  }
}

class _BlacklistToast extends StatelessWidget {
  const _BlacklistToast({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 213),
      padding: const EdgeInsets.symmetric(horizontal: RSpacing.lg, vertical: 8),
      decoration: BoxDecoration(
        color: RColors.toastSurface,
        borderRadius: RRadius.smBr,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              message,
              style: RText.toastText,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: RSpacing.xs),
          SizedBox(
            width: 16,
            height: 16,
            child: SvgPicture.asset(
              'assets/icon/player_blacklist.svg',
              colorFilter: const ColorFilter.mode(
                RColors.accent,
                BlendMode.srcIn,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
