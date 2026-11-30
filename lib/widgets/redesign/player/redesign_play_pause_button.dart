import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:just_audio/just_audio.dart' as ja;
import 'package:provider/provider.dart';
import '../../../providers/app_provider.dart';
import '../../../services/audio_service.dart';
import '../../../theme/redesign_tokens.dart';

/// Кнопка play/pause панели "Сейчас в эфире" (Figma node 1:1596 "pause") —
/// 48x48, rounded 12, жёлтая когда доступна. Логика готовности (плейлист
/// загружен и есть текущий трек) перенесена из удалённого старого
/// `PlayPauseButton`. Размер задаёт NowPlayingCard (на телефоне крупнее).
class RedesignPlayPauseButton extends StatefulWidget {
  const RedesignPlayPauseButton({
    super.key,
    required this.audioService,
    required this.onPlay,
    required this.onPause,
    this.size = 48,
    this.iconSize = 16,
  });

  final AudioPlayerService audioService;
  final VoidCallback onPlay;
  final VoidCallback onPause;
  final double size;
  final double iconSize;

  @override
  State<RedesignPlayPauseButton> createState() =>
      _RedesignPlayPauseButtonState();
}

class _RedesignPlayPauseButtonState extends State<RedesignPlayPauseButton> {
  late Stream<ja.PlayerState> _playerStateStream;

  @override
  void initState() {
    super.initState();
    _playerStateStream = widget.audioService.playerStateStream
        .cast<ja.PlayerState>();
  }

  @override
  void didUpdateWidget(RedesignPlayPauseButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.audioService, widget.audioService)) {
      _playerStateStream = widget.audioService.playerStateStream
          .cast<ja.PlayerState>();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return StreamBuilder<ja.PlayerState>(
          stream: _playerStateStream,
          initialData: widget.audioService.playerState as ja.PlayerState?,
          builder: (context, snapshot) {
            final playerState =
                snapshot.data ??
                (widget.audioService.playerState as ja.PlayerState);
            final isPlaying = playerState.playing;

            final currentPlaylist = provider.currentPlaylist;
            final audioPlaylist = widget.audioService.currentPlaylist;
            final playlistId = audioPlaylist?.id ?? currentPlaylist?.id ?? -1;
            final isPlaylistReady =
                (currentPlaylist != null || audioPlaylist != null) &&
                provider.scheduleService.isPlaylistReadyToPlay(playlistId);
            final hasCurrentTrack = widget.audioService.currentTrack != null;
            final isButtonEnabled = isPlaylistReady && hasCurrentTrack;

            return Material(
              color: isButtonEnabled ? RColors.accent : RColors.playerButtonBg,
              borderRadius: RRadius.mdBr,
              child: InkWell(
                focusColor: RColors.accentPressed,
                borderRadius: RRadius.mdBr,
                onTap: isButtonEnabled
                    ? (isPlaying ? widget.onPause : widget.onPlay)
                    : null,
                child: SizedBox(
                  width: widget.size,
                  height: widget.size,
                  child: Tooltip(
                    message: isButtonEnabled
                        ? (isPlaying ? 'Пауза' : 'Воспроизведение')
                        : 'Ожидание загрузки трека',
                    child: Center(
                      child: isPlaying
                          ? SizedBox(
                              width: widget.iconSize,
                              height: widget.iconSize,
                              child: SvgPicture.asset(
                                'assets/icon/player_pause.svg',
                                colorFilter: ColorFilter.mode(
                                  isButtonEnabled
                                      ? RColors.textOnAccent
                                      : RColors.textTertiary,
                                  BlendMode.srcIn,
                                ),
                              ),
                            )
                          : SizedBox(
                              width: widget.iconSize,
                              height: widget.iconSize,
                              child: SvgPicture.asset(
                                'assets/icon/play.svg',
                                colorFilter: ColorFilter.mode(
                                  isButtonEnabled
                                      ? RColors.textOnAccent
                                      : RColors.textTertiary,
                                  BlendMode.srcIn,
                                ),
                              ),
                            ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}
