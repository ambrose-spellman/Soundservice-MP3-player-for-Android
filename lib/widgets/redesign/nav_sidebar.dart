import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';
import 'sound_service_logo.dart';

/// Разделы бокового меню (Figma node 1:1504, "Navigation bar").
enum NavSection { nowPlaying, playlists, history, settings }

class _NavSectionData {
  const _NavSectionData(this.section, this.label, this.iconAsset);

  final NavSection section;
  final String label;
  final String iconAsset;
}

const _kSections = [
  _NavSectionData(
    NavSection.nowPlaying,
    'Сейчас в эфире',
    'assets/icon/music.svg',
  ),
  _NavSectionData(
    NavSection.playlists,
    'Плейлисты',
    'assets/icon/playlist.svg',
  ),
  // Пункт "История" временно скрыт — экран/логика ещё не подключены.
  // _NavSectionData(NavSection.history, 'История', 'assets/icon/history.svg'),
  _NavSectionData(NavSection.settings, 'Настройки', 'assets/icon/settings.svg'),
];

/// Боковое меню редизайна: лого, 4 пункта навигации, блок с адресом точки.
class NavSidebar extends StatelessWidget {
  const NavSidebar({
    super.key,
    required this.selected,
    required this.onSelected,
    this.venueName,
    this.address,
  });

  final NavSection selected;
  final ValueChanged<NavSection> onSelected;
  final String? venueName;
  final String? address;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 248,
      padding: const EdgeInsets.fromLTRB(4, 16, 4, 4),
      decoration: BoxDecoration(
        color: RColors.navBackground,
        borderRadius: RRadius.lgBr,
      ),
      child: Column(
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 12),
            child: SizedBox(
              height: 48,
              child: Align(
                alignment: Alignment.centerLeft,
                child: SoundServiceLogo(),
              ),
            ),
          ),
          const SizedBox(height: RSpacing.xl),
          Column(
            children: [
              for (final item in _kSections)
                Padding(
                  padding: const EdgeInsets.only(bottom: RSpacing.xs),
                  child: _NavItem(
                    data: item,
                    selected: selected == item.section,
                    onTap: () => onSelected(item.section),
                  ),
                ),
            ],
          ),
          const Spacer(),
          if (venueName != null || address != null)
            _AddressBlock(venueName: venueName, address: address),
        ],
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.data,
    required this.selected,
    required this.onTap,
  });

  final _NavSectionData data;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: RRadius.mdBr,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: selected
              ? RGradients.navItemSelected
              : RGradients.navItemDefault,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            focusColor: RColors.focusOverlay,
            borderRadius: RRadius.mdBr,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: RSpacing.lg,
                vertical: 20,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    data.label,
                    style: RText.navItem.copyWith(
                      color: selected
                          ? RColors.textPrimary
                          : RColors.textSecondary,
                    ),
                  ),
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: SvgPicture.asset(
                      data.iconAsset,
                      colorFilter: ColorFilter.mode(
                        selected
                            ? RColors.textPrimary
                            : RColors.navIconInactive,
                        BlendMode.srcIn,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AddressBlock extends StatelessWidget {
  const _AddressBlock({this.venueName, this.address});

  final String? venueName;
  final String? address;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(RSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (venueName != null)
            Text(
              venueName!,
              style: RText.navVenueName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          if (venueName != null && address != null) const SizedBox(height: 2),
          if (address != null)
            Text(
              address!,
              style: RText.navAddress,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
    );
  }
}
