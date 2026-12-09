import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import '../../providers/app_provider.dart';
import '../../services/log_service.dart';
import '../../theme/redesign_tokens.dart';
import 'logout_confirm_dialog.dart';

/// Панель "Настройки" (Figma node 1:36) — панель контента внутри сайдбара
/// на широком экране, отдельная вкладка нижней навигации на телефоне.
/// Заменяет старый `ProfileScreen` на всех платформах: Android-only строки
/// (автозапуск для ТВ-приставок, сохранение лога в «Загрузки») перенесены
/// оттуда.
///
/// "Громкость рекламы" и "Объём кэширования" — реальные настройки (см.
/// AppProvider.adVolumeBoostLevel/setAdVolumeBoostLevel и
/// AppProvider.cacheLimitGb/setCacheLimitGb).
class SettingsPanel extends StatelessWidget {
  const SettingsPanel({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        // Используем тот же корневой контейнер, что и PlaylistsPanel:
        // единая тёмная поверхность navBackground с большим радиусом.
        return DecoratedBox(
          decoration: BoxDecoration(
            color: RColors.navBackground,
            borderRadius: RRadius.lgBr,
          ),
          child: Padding(
            padding: const EdgeInsets.all(RSpacing.lg),
            child: Column(
              children: [
                const SizedBox(
                  height: 48,
                  child: Center(
                    child: Text('Настройки', style: RText.sectionLabel),
                  ),
                ),
                const SizedBox(height: RSpacing.md),
                Expanded(
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        _OrgCard(provider: provider),
                        const SizedBox(height: 2),
                        _CommercialsRow(provider: provider),
                        const SizedBox(height: 2),
                        _AdVolumeRow(provider: provider),
                        const SizedBox(height: 2),
                        _CacheLimitRow(provider: provider),
                        const SizedBox(height: 2),
                        if (Platform.isAndroid) ...[
                          _AndroidAutostartRow(provider: provider),
                          const SizedBox(height: 2),
                          const _AndroidSaveLogRow(),
                          const SizedBox(height: 2),
                        ],
                        _VersionRow(provider: provider),
                        const SizedBox(height: 2),
                        const _LogoutRow(),
                      ],
                    ),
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

class _OrgCard extends StatelessWidget {
  const _OrgCard({required this.provider});

  final AppProvider provider;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(RSpacing.lg),
      decoration: BoxDecoration(
        color: RColors.navSelectedBg,
        borderRadius: RRadius.lgBr,
      ),
      // Figma node 1:105 — тег "активен" стоит по верхнему краю карточки
      // (та же y=16, что и у иконки/текста), а не по центру всей карточки.
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              color: RColors.playerButtonBgHover,
              borderRadius: RRadius.mdBr,
            ),
            child: Center(
              child: SizedBox(
                width: 24,
                height: 24,
                child: SvgPicture.asset('assets/icon/building.svg'),
              ),
            ),
          ),
          const SizedBox(width: RSpacing.lg),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  provider.pointName ?? provider.authCode ?? 'Профиль',
                  style: RText.screenTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                if (provider.orgAddress != null)
                  Text(
                    provider.orgAddress!,
                    style: RText.trackSubtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                Text(
                  'Код: ${provider.authCode ?? "неизвестно"}',
                  style: RText.trackSubtitle,
                ),
              ],
            ),
          ),
          const SizedBox(width: RSpacing.sm),
          const _ActiveTag(),
        ],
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

class _CommercialsRow extends StatefulWidget {
  const _CommercialsRow({required this.provider});

  final AppProvider provider;

  @override
  State<_CommercialsRow> createState() => _CommercialsRowState();
}

class _CommercialsRowState extends State<_CommercialsRow> {
  bool _refreshing = false;

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await widget.provider.refreshCommercials();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Реклама обновлена. Роликов: ${widget.provider.commercialsCount}',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloaded = widget.provider.downloadedCommercialTracksCount;
    final total = widget.provider.totalCommercialTracksCount;

    return _SettingsRow(
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Рекламные ролики', style: RText.navItem),
                const SizedBox(height: 2),
                Text(
                  '$downloaded из $total треков',
                  style: RText.trackSubtitle,
                ),
              ],
            ),
          ),
          Material(
            color: Colors.transparent,
            child: InkWell(
              focusColor: RColors.focusOverlay,
              borderRadius: RRadius.smBr,
              onTap: _refresh,
              child: Padding(
                padding: const EdgeInsets.all(RSpacing.xs),
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: _refreshing
                      ? const CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            RColors.accent,
                          ),
                        )
                      : Transform.flip(
                          flipX: true,
                          child: SvgPicture.asset('assets/icon/restart.svg'),
                        ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Реальная настройка — 4 дискретных уровня буста громкости рекламы над
/// музыкой (см. AppProvider.adVolumeBoostLevel/setAdVolumeBoostLevel).
/// Единый Slider с divisions вместо самодельной сегментированной шкалы —
/// та поддерживала только тап (без drag) и давала не всегда точное
/// попадание по сегменту; стандартный Slider даёт и тап, и перетаскивание
/// «из коробки», со снэпом к 4 фиксированным уровням.
class _AdVolumeRow extends StatelessWidget {
  const _AdVolumeRow({required this.provider});

  final AppProvider provider;

  @override
  Widget build(BuildContext context) {
    final level = provider.adVolumeBoostLevel;
    final labels = AppProvider.adVolumeBoostLabels;
    return _SettingsRow(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('Громкость рекламы', style: RText.navItem),
              Text(
                labels[level],
                style: RText.trackSubtitle.copyWith(color: RColors.textPrimary),
              ),
            ],
          ),
          SliderTheme(
            data: SliderThemeData(
              trackHeight: 4,
              activeTrackColor: RColors.accent,
              inactiveTrackColor: const Color(0x3DFFFFFF), // white @ 24%
              thumbColor: RColors.accent,
              overlayColor: RColors.accent.withValues(alpha: 0.16),
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
              trackShape: const RectangularSliderTrackShape(),
            ),
            child: SizedBox(
              height: 24,
              child: Slider(
                value: level.toDouble(),
                min: 0,
                max: (labels.length - 1).toDouble(),
                divisions: labels.length - 1,
                onChanged: (v) => provider.setAdVolumeBoostLevel(v.round()),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Реальный лимит объёма кэша — режимы из AppProvider.cacheLimitGbOptions
/// (2/4/6/16 ГБ) плюс "без ограничений" (ни одна кнопка не активна).
/// Кнопки-переключатели: тап по уже активной кнопке возвращает "без
/// ограничений" (см. AppProvider.cacheLimitGb/setCacheLimitGb). Если лимит
/// не вмещает библиотеку точки — под кнопками предупреждение.
class _CacheLimitRow extends StatelessWidget {
  const _CacheLimitRow({required this.provider});

  final AppProvider provider;

  @override
  Widget build(BuildContext context) {
    final selectedGb = provider.cacheLimitGb;
    return _SettingsRow(
      padding: const EdgeInsets.only(
        left: RSpacing.lg,
        right: RSpacing.xs,
        top: RSpacing.xs,
        bottom: RSpacing.xs,
      ),
      // Подпись + 4 кнопки в одну строку требуют ~400px — на телефоне не
      // влезают. Узко: подпись сверху, сегменты на всю ширину под ней.
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stacked = constraints.maxWidth < 400;
          final options = Container(
            height: 48,
            padding: const EdgeInsets.all(RSpacing.xs),
            decoration: BoxDecoration(
              color: RColors.border,
              borderRadius: RRadius.mdBr,
            ),
            child: Row(
              mainAxisSize: stacked ? MainAxisSize.max : MainAxisSize.min,
              children: [
                for (final gb in AppProvider.cacheLimitGbOptions)
                  _wrapOption(
                    stacked,
                    _gbOption(
                      '$gb ГБ',
                      selected: gb == selectedGb,
                      onTap: () => provider.setCacheLimitGb(gb),
                    ),
                  ),
              ],
            ),
          );
          const label = Text('Объем кэширования', style: RText.navItem);
          final shortfall = provider.cacheLimitShortfall;
          final warning = shortfall == null
              ? null
              : Padding(
                  padding: const EdgeInsets.only(
                    top: RSpacing.xs,
                    bottom: RSpacing.sm,
                    right: RSpacing.md - RSpacing.xs,
                  ),
                  child: Text(
                    'В кэш помещается ${shortfall.cached} из ${shortfall.total} '
                    'песен — остальные не играют. Увеличьте объём кэширования.',
                    style: RText.caption.copyWith(color: RColors.accent),
                  ),
                );

          if (!stacked) {
            final row = Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [label, options],
            );
            if (warning == null) return row;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [row, warning],
            );
          }
          return Padding(
            padding: const EdgeInsets.only(right: RSpacing.md - RSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: RSpacing.sm),
                  child: label,
                ),
                options,
                ?warning,
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _wrapOption(bool expand, Widget child) =>
      expand ? Expanded(child: child) : child;

  Widget _gbOption(
    String label, {
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected ? RColors.border : Colors.transparent,
      borderRadius: RRadius.smBr,
      child: InkWell(
        focusColor: RColors.focusOverlay,
        borderRadius: RRadius.smBr,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: RSpacing.md),
          child: SizedBox(
            height: double.infinity,
            child: Center(
              child: Text(
                label,
                style: RText.codeDigit.copyWith(
                  color: selected ? RColors.textPrimary : RColors.textSecondary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _VersionRow extends StatelessWidget {
  const _VersionRow({required this.provider});

  final AppProvider provider;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 48,
      child: Center(
        child: Text(
          'Music Player · v${provider.appVersion}',
          style: RText.timeLabel,
        ),
      ),
    );
  }
}

/// "Скачать логи за · [дата]" (Figma node 90:1117) — сохраняет лог за
/// последние 24 часа на рабочий стол. В отличие от SaveLogButton (маленькая
/// иконка на экране загрузки, сохраняет файл ТЕКУЩЕГО дня целиком) — этот
/// именно "последние 24 часа" (см. AppLogger.exportLastHours), потому что
/// сутки почти всегда затрагивают и вчерашний, и сегодняшний файл.
// Download logs link removed per request. Keep AppLogger.exportLastHours() available.

class _LogoutRow extends StatelessWidget {
  const _LogoutRow();

  @override
  Widget build(BuildContext context) {
    return _SettingsRow(
      onTap: () => _showLogoutDialog(context),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const Text('Выход из профиля', style: RText.navItem),
          SizedBox(
            width: 16,
            height: 16,
            child: SvgPicture.asset(
              'assets/icon/log_out.svg',
              colorFilter: const ColorFilter.mode(
                RColors.textSecondary,
                BlendMode.srcIn,
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _showLogoutDialog(BuildContext context) {
    showLogoutConfirmDialog(
      context,
      onConfirm: () =>
          Provider.of<AppProvider>(context, listen: false).logout(),
    );
  }
}

/// Автозапуск при включении устройства — нужен на ТВ-приставках, которые
/// включают вместе с заведением (перенесено из ProfileScreen).
class _AndroidAutostartRow extends StatelessWidget {
  const _AndroidAutostartRow({required this.provider});

  final AppProvider provider;

  Future<void> _set(bool value) async {
    if (value) {
      await provider.enableAndroidAutostart();
    } else {
      await provider.disableAndroidAutostart();
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = provider.androidAutostartEnabled;
    return _SettingsRow(
      onTap: () => _set(!enabled),
      padding: const EdgeInsets.symmetric(
        horizontal: RSpacing.lg,
        vertical: RSpacing.xs,
      ),
      child: Row(
        children: [
          const Expanded(
            child: Text(
              'Автозапуск при включении устройства',
              style: RText.navItem,
            ),
          ),
          const SizedBox(width: RSpacing.sm),
          // Фокус/OK обрабатывает вся строка (_SettingsRow) — сам свитч
          // из обхода пультом исключаем, иначе на него нужен второй шаг.
          ExcludeFocus(
            child: Switch(
              value: enabled,
              onChanged: _set,
              activeThumbColor: RColors.textOnAccent,
              activeTrackColor: RColors.accent,
              inactiveThumbColor: RColors.textSecondary,
              inactiveTrackColor: RColors.border,
              trackOutlineColor: const WidgetStatePropertyAll(
                Colors.transparent,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// «Сохранить лог в Загрузки» — оператор пересылает файл в поддержку
/// (перенесено из ProfileScreen; на Windows логи пишутся в известную папку,
/// там строка не нужна).
class _AndroidSaveLogRow extends StatefulWidget {
  const _AndroidSaveLogRow();

  @override
  State<_AndroidSaveLogRow> createState() => _AndroidSaveLogRowState();
}

class _AndroidSaveLogRowState extends State<_AndroidSaveLogRow> {
  static const MethodChannel _nativeChannel = MethodChannel(
    'com.example.music_player_v3/audio',
  );
  bool _saving = false;

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      AppLogger.flush();
      await Future.delayed(const Duration(milliseconds: 300));
      final files = await AppLogger.listLogFiles();
      if (files.isEmpty) {
        _toast('Лог-файл не найден');
        return;
      }
      final src = files.first;
      // Android <=9: запись в публичные «Загрузки» требует разрешения;
      // на 10+ MediaStore работает без него.
      if (await Permission.storage.isDenied) {
        await Permission.storage.request();
      }
      final saved = await _nativeChannel.invokeMethod<String>(
        'saveToDownloads',
        {'name': src.uri.pathSegments.last, 'path': src.path},
      );
      _toast('Сохранено в Загрузки: ${saved ?? src.uri.pathSegments.last}');
    } catch (e) {
      _toast('Ошибка сохранения: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 4)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _SettingsRow(
      onTap: _saving ? null : _save,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _saving ? 'Сохранение лога...' : 'Сохранить лог в Загрузки',
                  style: RText.navItem,
                ),
                const SizedBox(height: 2),
                const Text(
                  'Для поддержки, если плеер ведёт себя странно',
                  style: RText.trackSubtitle,
                ),
              ],
            ),
          ),
          const SizedBox(width: RSpacing.sm),
          SizedBox(
            width: 16,
            height: 16,
            child: _saving
                ? const CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(RColors.accent),
                  )
                : const Icon(
                    Icons.download_rounded,
                    size: 16,
                    color: RColors.textSecondary,
                  ),
          ),
        ],
      ),
    );
  }
}

/// Общая обёртка строки настроек: полупрозрачный фон, rounded12, padding12.
class _SettingsRow extends StatelessWidget {
  const _SettingsRow({required this.child, this.onTap, this.padding});

  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final content = Container(
      width: double.infinity,
      padding: padding ?? const EdgeInsets.all(RSpacing.md),
      decoration: BoxDecoration(
        color: RColors.border,
        borderRadius: RRadius.mdBr,
      ),
      child: child,
    );

    if (onTap == null) return content;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        focusColor: RColors.focusOverlay,
        borderRadius: RRadius.mdBr,
        onTap: onTap,
        child: content,
      ),
    );
  }
}
