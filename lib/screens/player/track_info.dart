import 'package:flutter/material.dart';
import '../../models/playlist.dart';

class TrackInfo extends StatelessWidget {
  final Track? track;

  const TrackInfo({super.key, required this.track});

  @override
  Widget build(BuildContext context) {
    if (track == null) {
      return const SizedBox.shrink();
    }

    return Column(
      children: [
        Text(
          track!.title,
          style: Theme.of(context).textTheme.headlineMedium,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 8),
        Text(
          track!.artist,
          style: Theme.of(context).textTheme.bodyMedium,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }
}
