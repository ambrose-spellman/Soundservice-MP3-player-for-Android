import 'package:flutter/material.dart';

class PlaylistDownloadingWidget extends StatelessWidget {
  final String playlistName;
  final int downloadedCount;
  final int requiredCount;
  final int? playlistTrackCount;
  final int bytesReceived;
  final int bytesTotal;

  const PlaylistDownloadingWidget({
    super.key,
    required this.playlistName,
    required this.downloadedCount,
    required this.requiredCount,
    this.playlistTrackCount,
    this.bytesReceived = 0,
    this.bytesTotal = 0,
  });

  @override
  Widget build(BuildContext context) {
    // Fractional track progress: completed tracks + fraction of the current one
    final double progress;
    if (requiredCount <= 0) {
      progress = 0.0;
    } else if (bytesTotal > 0) {
      progress = ((downloadedCount + bytesReceived / bytesTotal) / requiredCount)
          .clamp(0.0, 1.0);
    } else {
      progress = (downloadedCount / requiredCount).clamp(0.0, 1.0);
    }

    final bool isDownloadingTrack = bytesTotal > 0;
    final String progressText = isDownloadingTrack
        ? 'Скачан $downloadedCount из $requiredCount  •  ${_mbStr(bytesReceived)} / ${_mbStr(bytesTotal)}'
        : playlistTrackCount != null
            ? 'Скачано $downloadedCount из $requiredCount необходимых треков\n(в плейлисте: $playlistTrackCount)'
            : 'Скачано $downloadedCount из $requiredCount треков';

    return Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.downloading, size: 80, color: Color(0xFF4CAF50)),
              const SizedBox(height: 24),
              const Text(
                'Подготовка плейлиста',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                playlistName,
                style: TextStyle(
                  fontSize: 18,
                  color: Colors.grey[300],
                ),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 32),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 8,
                  backgroundColor: Colors.grey[800],
                  valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF4CAF50)),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                progressText,
                style: TextStyle(
                  fontSize: 15,
                  color: Colors.grey[400],
                ),
              ),
              const SizedBox(height: 32),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.grey[900],
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.grey[700]!),
                ),
                child: Row(
                  children: [
                    Icon(Icons.info_outline, color: Colors.blue[400], size: 20),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Text(
                        'Воспроизведение начнётся автоматически после загрузки',
                        style: TextStyle(fontSize: 14, color: Colors.white70),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _mbStr(int bytes) {
    if (bytes <= 0) return '0 МБ';
    final mb = bytes / (1024 * 1024);
    return mb >= 1
        ? '${mb.toStringAsFixed(1)} МБ'
        : '${(bytes / 1024).toStringAsFixed(0)} КБ';
  }
}
