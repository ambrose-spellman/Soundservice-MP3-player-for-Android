import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';
import '../../providers/app_provider.dart';
import '../../theme/redesign_tokens.dart';

/// Плашка "Доступно обновление" — редизайн-версия старого UpdateBanner
/// (lib/widgets/update_banner.dart, который остаётся как есть для мобильной
/// раскладки). Стиль скопирован с готового Figma-тоста (node 1:1728,
/// "Трек добавлен в черный список") — плоская жёлтая пилюля без бордера,
/// rounded-8, тот же RColors.toastSurface/RText.toastText — просто с другим
/// текстом и добавленными кнопками (закрыть/обновить), которых у
/// того тоста нет, потому что он не интерактивный.
class RedesignUpdateBanner extends StatelessWidget {
  const RedesignUpdateBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        if (!provider.hasUpdate) return const SizedBox.shrink();
        final update = provider.pendingUpdate!;
        final isUpdating = provider.isUpdating;
        final progress = provider.updateProgress;
        final error = provider.updateError;

        return Container(
          constraints: const BoxConstraints(minWidth: 240, maxWidth: 320),
          padding: const EdgeInsets.symmetric(
            horizontal: RSpacing.lg,
            vertical: RSpacing.sm,
          ),
          decoration: BoxDecoration(
            color: error != null ? RColors.errorSurface : RColors.toastSurface,
            borderRadius: RRadius.smBr,
          ),
          child: isUpdating
              ? _Downloading(
                  progress: progress,
                  onDismiss: provider.dismissUpdate,
                )
              : error != null
              ? _ErrorState(
                  error: error,
                  version: update.version,
                  onRetry: provider.startUpdate,
                  onDismiss: provider.dismissUpdate,
                )
              : _Available(
                  version: update.version,
                  onUpdate: provider.startUpdate,
                  onDismiss: provider.dismissUpdate,
                ),
        );
      },
    );
  }
}

class _CloseButton extends StatelessWidget {
  const _CloseButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        focusColor: RColors.focusOverlay,
        borderRadius: RRadius.smBr,
        onTap: onTap,
        child: const Padding(
          padding: EdgeInsets.all(RSpacing.xs),
          child: SizedBox(width: 12, height: 12, child: _CloseIcon()),
        ),
      ),
    );
  }
}

class _CloseIcon extends StatelessWidget {
  const _CloseIcon();

  @override
  Widget build(BuildContext context) {
    return SvgPicture.asset(
      'assets/icon/close.svg',
      colorFilter: const ColorFilter.mode(RColors.accent, BlendMode.srcIn),
    );
  }
}

class _ActionText extends StatelessWidget {
  const _ActionText({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        focusColor: RColors.focusOverlay,
        borderRadius: RRadius.smBr,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: RSpacing.sm,
            vertical: 2,
          ),
          child: Text(label, style: RText.toastText),
        ),
      ),
    );
  }
}

class _Available extends StatelessWidget {
  const _Available({
    required this.version,
    required this.onUpdate,
    required this.onDismiss,
  });

  final String version;
  final VoidCallback onUpdate;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 16,
          height: 16,
          child: SvgPicture.asset(
            'assets/icon/download.svg',
            colorFilter: const ColorFilter.mode(
              RColors.accent,
              BlendMode.srcIn,
            ),
          ),
        ),
        const SizedBox(width: RSpacing.sm),
        Flexible(
          child: Text(
            'Доступно обновление v$version',
            style: RText.toastText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        _ActionText(label: 'Обновить', onTap: onUpdate),
        _CloseButton(onTap: onDismiss),
      ],
    );
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({
    required this.error,
    required this.version,
    required this.onRetry,
    required this.onDismiss,
  });

  final String error;
  final String version;
  final VoidCallback onRetry;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 16,
          height: 16,
          child: SvgPicture.asset(
            'assets/icon/warning.svg',
            colorFilter: const ColorFilter.mode(
              RColors.validationError,
              BlendMode.srcIn,
            ),
          ),
        ),
        const SizedBox(width: RSpacing.sm),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Ошибка загрузки v$version', style: RText.toastText),
              const SizedBox(height: 2),
              Text(
                error,
                style: RText.caption.copyWith(color: RColors.validationError),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        _CloseButton(onTap: onDismiss),
        _ActionText(label: 'Повторить', onTap: onRetry),
      ],
    );
  }
}

class _Downloading extends StatelessWidget {
  const _Downloading({required this.progress, required this.onDismiss});

  final double progress;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final pct = (progress * 100).toStringAsFixed(0);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(
            value: progress > 0 ? progress : null,
            strokeWidth: 2,
            valueColor: const AlwaysStoppedAnimation<Color>(RColors.accent),
          ),
        ),
        const SizedBox(width: RSpacing.sm),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                progress > 0 ? 'Скачивание... $pct%' : 'Подготовка...',
                style: RText.toastText,
              ),
              if (progress > 0) ...[
                const SizedBox(height: RSpacing.xs),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: progress,
                    backgroundColor: RColors.border,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      RColors.accent,
                    ),
                    minHeight: 3,
                  ),
                ),
              ],
            ],
          ),
        ),
        _CloseButton(onTap: onDismiss),
      ],
    );
  }
}
