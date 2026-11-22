import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../theme/redesign_tokens.dart';
import 'nav_sidebar.dart';

/// Нижняя навигация для телефона (compact) — те же разделы и та же
/// визуальная система, что у сайдбара (NavSidebar): тёмная подложка
/// navBackground, активный пункт с жёлтым радиальным свечением сверху.
/// Макета нет — экстраполировано из Figma-сайдбара (node 1:1504).
class RBottomNav extends StatelessWidget {
  const RBottomNav({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final NavSection selected;
  final ValueChanged<NavSection> onSelected;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(
        RSpacing.xs,
        RSpacing.xs,
        RSpacing.xs,
        RSpacing.xs + bottomInset,
      ),
      decoration: const BoxDecoration(
        color: RColors.navBackground,
        borderRadius: BorderRadius.vertical(top: Radius.circular(RRadius.lg)),
      ),
      child: Row(
        children: [
          for (var i = 0; i < kNavSections.length; i++) ...[
            if (i > 0) const SizedBox(width: RSpacing.xs),
            Expanded(
              child: _BottomNavItem(
                data: kNavSections[i],
                selected: kNavSections[i].section == selected,
                onTap: () => onSelected(kNavSections[i].section),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _BottomNavItem extends StatelessWidget {
  const _BottomNavItem({
    required this.data,
    required this.selected,
    required this.onTap,
  });

  final NavSectionData data;
  final bool selected;
  final VoidCallback onTap;

  // Градиент сайдбара рассчитан под пункт 240x59; для пункта ~120x60
  // нужен эллипс уже — иначе свечение «вылезает» за пункт сплошной заливкой.
  static const _selectedGradient = RadialGradient(
    center: Alignment(0, -1),
    radius: 1.4,
    colors: [Color(0x5AFAC114), Color(0x00FAC114)],
    transform: REllipticalGradientTransform(1.6, 1),
  );

  @override
  Widget build(BuildContext context) {
    final color = selected ? RColors.textPrimary : RColors.navIconInactive;
    return Semantics(
      selected: selected,
      button: true,
      label: data.label,
      excludeSemantics: true,
      child: ClipRRect(
        borderRadius: RRadius.mdBr,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: selected ? _selectedGradient : null,
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              focusColor: RColors.focusOverlay,
              borderRadius: RRadius.mdBr,
              onTap: onTap,
              child: SizedBox(
                height: 56,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: SvgPicture.asset(
                        data.iconAsset,
                        colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
                      ),
                    ),
                    const SizedBox(height: RSpacing.xs),
                    Text(
                      data.shortLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: RText.navAddress.copyWith(color: color),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
