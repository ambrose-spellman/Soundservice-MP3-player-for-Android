import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/playlist.dart';
import '../../constants/colors.dart';
import '../../providers/app_provider.dart';
import 'dart:io';

class PlaylistTracksModal extends StatefulWidget {
  final Playlist playlist;
  final Track? currentTrack;

  const PlaylistTracksModal({
    super.key,
    required this.playlist,
    required this.currentTrack,
  });

  @override
  State<PlaylistTracksModal> createState() => _PlaylistTracksModalState();
}

class _PlaylistTracksModalState extends State<PlaylistTracksModal> {
  Map<int, bool> _downloadingTracks = {};
  Map<int, bool> _downloadedTracks = {};

  @override
  void initState() {
    super.initState();
    _initializeTrackStatuses();
  }

  Future<void> _initializeTrackStatuses() async {
    final appProvider = Provider.of<AppProvider>(context, listen: false);

    // Получаем текущий статус скачиваний
    _downloadingTracks = appProvider.scheduleService.cacheService
        .getDownloadingTracks();

    // Подписываемся на изменения статуса скачивания
    appProvider.scheduleService.cacheService.downloadStatusStream.listen((
      status,
    ) async {
      if (mounted) {
        // Проверяем, есть ли треки которые перестали скачиваться
        for (final trackId in _downloadingTracks.keys) {
          if (!status.containsKey(trackId) || status[trackId] == false) {
            // Трек завершил скачивание - проверяем, скачался ли он успешно
            final track = widget.playlist.tracks.firstWhere(
              (t) => t.id == trackId,
              orElse: () =>
                  Track(id: -1, title: '', artist: '', url: '', duration: 0),
            );
            if (track.id != -1) {
              final isDownloaded = await _checkIfTrackDownloaded(track);
              _downloadedTracks[trackId] = isDownloaded;
            }
          }
        }

        setState(() {
          _downloadingTracks = status;
        });
      }
    });

    // Проверяем все треки плейлиста - скачаны или нет
    for (final track in widget.playlist.tracks) {
      final isDownloaded = await _checkIfTrackDownloaded(track);
      _downloadedTracks[track.id] = isDownloaded;
    }

    if (mounted) {
      setState(() {
        // Инициализация завершена
      });
    }
  }

  Future<bool> _checkIfTrackDownloaded(Track track) async {
    if (track.localPath != null && track.localPath!.isNotEmpty) {
      final file = File(track.localPath!);
      return await file.exists();
    }
    return false;
  }

  Widget _buildTrailingWidget(Track track, bool isActive) {
    // Если трек играет - показываем иконку play
    if (isActive) {
      return Icon(Icons.play_arrow, color: AppColors.accent);
    }

    // Если трек скачивается - показываем текст
    if (_downloadingTracks[track.id] == true) {
      return Text(
        'Скачивается...',
        style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
      );
    }

    // Если трек скачан - показываем иконку download
    if (_downloadedTracks[track.id] == true) {
      return Icon(Icons.download_done, color: Colors.green, size: 20);
    }

    // Трек не скачан
    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    final screenHeight = MediaQuery.of(context).size.height;
    final maxHeight = screenHeight * 0.7; // Максимум 70% высоты экрана

    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Заголовок с кнопкой закрытия
          Container(
            padding: const EdgeInsets.all(16.0),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: AppColors.textSecondary.withValues(alpha: 0.1),
                  width: 1,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.playlist_play, color: AppColors.accent, size: 24),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    widget.playlist.name,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      color: AppColors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close, color: AppColors.textSecondary),
                  tooltip: 'Закрыть',
                ),
              ],
            ),
          ),

          // Список треков с прокруткой
          Flexible(
            child: ListView.builder(
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: widget.playlist.tracks.length,
              itemBuilder: (context, index) {
                final track = widget.playlist.tracks[index];
                final isActive =
                    widget.currentTrack != null &&
                    track.id == widget.currentTrack!.id;
                return Tooltip(
                  message: isActive
                      ? 'Текущий трек'
                      : 'Нажмите, чтобы закрыть список',
                  child: Container(
                    color: isActive
                        ? AppColors.accent.withValues(alpha: 0.1)
                        : Colors.transparent,
                    child: ListTile(
                      leading: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: isActive ? AppColors.accent : AppColors.surface,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Icon(
                          isActive ? Icons.equalizer : Icons.music_note,
                          color: isActive
                              ? Colors.white
                              : AppColors.textSecondary,
                          size: 20,
                        ),
                      ),
                      title: Text(
                        track.title,
                        style: TextStyle(
                          color: isActive
                              ? AppColors.accent
                              : AppColors.textPrimary,
                          fontWeight: isActive
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        track.artist,
                        style: TextStyle(color: AppColors.textSecondary),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: _buildTrailingWidget(track, isActive),
                      onTap: () {
                        // Здесь можно добавить логику для переключения на трек
                        Navigator.of(context).pop();
                      },
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
