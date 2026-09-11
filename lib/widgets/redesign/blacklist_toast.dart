import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';

/// Тост для сообщений о чёрном списке (тёмная плашка с иконкой ЧС, тот же
/// визуал, что и в NowPlayingCard). В отличие от
/// ScaffoldMessenger.showSnackBar() — рисуется через rootOverlay, поэтому
/// остаётся видимым поверх открытых диалогов/попапов (например попапа
/// плейлиста), а не прячется под их затемняющей подложкой.
class BlacklistToast {
  BlacklistToast._();

  static void show(BuildContext context, String message) {
    final overlay = Overlay.of(context, rootOverlay: true);
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (context) => Positioned(
        top: MediaQuery.of(context).padding.top + RSpacing.lg,
        right: RSpacing.lg,
        child: _BlacklistToastCard(message: message),
      ),
    );
    overlay.insert(entry);
    Future.delayed(const Duration(seconds: 2), () {
      entry.remove();
    });
  }
}

class _BlacklistToastCard extends StatelessWidget {
  const _BlacklistToastCard({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 213),
        padding: const EdgeInsets.symmetric(
          horizontal: RSpacing.lg,
          vertical: 8,
        ),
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
      ),
    );
  }
}
