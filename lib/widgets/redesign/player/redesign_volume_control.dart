import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../../theme/breakpoints.dart';
import '../../../theme/redesign_tokens.dart';
import '../back_dismiss.dart';

/// Кнопка громкости панели "Сейчас в эфире" (Figma node 1:1605/1:1852,
/// "volume" + "volume settings") — 48x48, rounded 12, при hover раскрывает
/// вертикальный слайдер в белой панели над кнопкой.
///
/// С мышью: hover-показ через OverlayPortal, тап по кнопке — mute toggle
/// (audioService.volume/setVolume).
///
/// Без мыши (телефон, ТВ-приставка) hover не бывает — там тап / OK на
/// пульте открывает слайдер (с фокусом на нём, стрелки меняют громкость),
/// тап вне попапа или уход фокуса — закрывает. Mute на таких устройствах —
/// перетаскиванием слайдера в ноль.
class RedesignVolumeControl extends StatefulWidget {
  const RedesignVolumeControl({
    super.key,
    required this.audioService,
    this.size = 48,
    this.iconSize = 16,
  });

  final dynamic audioService;
  final double size;
  final double iconSize;

  @override
  State<RedesignVolumeControl> createState() => _RedesignVolumeControlState();
}

class _RedesignVolumeControlState extends State<RedesignVolumeControl> {
  late double _volume;
  double _volumeBeforeMute = 1.0;
  bool _muted = false;
  bool _hoveringButton = false;
  bool _hoveringPopup = false;

  final OverlayPortalController _portal = OverlayPortalController();
  final LayerLink _layerLink = LayerLink();

  bool get _popupVisible => _hoveringButton || _hoveringPopup;

  final bool _hasHover = RBreakpoints.hasHover;
  final Object _tapRegionGroup = Object();
  final FocusNode _sliderFocus = FocusNode(debugLabel: 'volumeSlider');

  @override
  void dispose() {
    RBackDismiss.remove(_closeTouchPopup);
    _sliderFocus.dispose();
    super.dispose();
  }

  void _openTouchPopup() {
    if (_portal.isShowing) {
      _closeTouchPopup();
      return;
    }
    _portal.show();
    // «Назад» на пульте/телефоне сначала закрывает слайдер.
    RBackDismiss.push(_closeTouchPopup);
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _portal.isShowing) _sliderFocus.requestFocus();
    });
  }

  void _closeTouchPopup() {
    RBackDismiss.remove(_closeTouchPopup);
    if (_portal.isShowing) {
      _portal.hide();
      setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    _volume = (widget.audioService.volume as double).clamp(0.0, 1.0);
    _volumeBeforeMute = _volume > 0 ? _volume : 1.0;
  }

  void _toggleMute() {
    setState(() {
      if (_muted || _volume == 0) {
        _muted = false;
        _volume = _volumeBeforeMute;
      } else {
        _volumeBeforeMute = _volume;
        _muted = true;
        _volume = 0.0;
      }
    });
    widget.audioService.setVolume(_volume);
  }

  void _setVolume(double v) {
    setState(() {
      _volume = v;
      if (v > 0) _muted = false;
    });
    widget.audioService.setVolume(v);
  }

  void _syncPopup() {
    if (_popupVisible) {
      if (!_portal.isShowing) _portal.show();
    } else {
      if (_portal.isShowing) _portal.hide();
    }
  }

  String get _iconAsset {
    if (_muted || _volume == 0) return 'assets/icon/player_volume_off.svg';
    return 'assets/icon/player_volume.svg';
  }

  @override
  Widget build(BuildContext context) {
    return CompositedTransformTarget(
      link: _layerLink,
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: (ctx) => Align(
          alignment: Alignment.topLeft,
          child: CompositedTransformFollower(
            link: _layerLink,
            targetAnchor: Alignment.topCenter,
            followerAnchor: Alignment.bottomCenter,
            offset: const Offset(0, -8),
            showWhenUnlinked: false,
            child: _hasHover
                ? MouseRegion(
                    onEnter: (_) => setState(() {
                      _hoveringPopup = true;
                      _syncPopup();
                    }),
                    onExit: (_) => setState(() {
                      _hoveringPopup = false;
                      Future.delayed(
                        const Duration(milliseconds: 80),
                        _syncPopup,
                      );
                    }),
                    child: _buildPopup(),
                  )
                : TapRegion(
                    groupId: _tapRegionGroup,
                    onTapOutside: (_) => _closeTouchPopup(),
                    child: Focus(
                      // Пульт увёл фокус со слайдера (вниз/в сторону) —
                      // попап больше не нужен.
                      onFocusChange: (has) {
                        if (!has) _closeTouchPopup();
                      },
                      child: _buildPopup(),
                    ),
                  ),
          ),
        ),
        child: _hasHover
            ? MouseRegion(
                onEnter: (_) => setState(() {
                  _hoveringButton = true;
                  _syncPopup();
                }),
                onExit: (_) => setState(() {
                  _hoveringButton = false;
                  Future.delayed(const Duration(milliseconds: 80), _syncPopup);
                }),
                child: _buildButton(),
              )
            : TapRegion(groupId: _tapRegionGroup, child: _buildButton()),
      ),
    );
  }

  Widget _buildButton() {
    return Material(
      color: RColors.playerButtonBg,
      borderRadius: RRadius.mdBr,
      child: InkWell(
        borderRadius: RRadius.mdBr,
        focusColor: RColors.focusOverlay,
        onTap: _hasHover ? _toggleMute : _openTouchPopup,
        child: SizedBox(
          width: widget.size,
          height: widget.size,
          child: Center(
            child: SizedBox(
              width: widget.iconSize,
              height: widget.iconSize,
              child: SvgPicture.asset(
                _iconAsset,
                colorFilter: const ColorFilter.mode(
                  RColors.textSecondary,
                  BlendMode.srcIn,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPopup() {
    return Container(
      width: widget.size,
      // Палец на телефоне — слайдер чуть выше, чтобы громкость было проще
      // попадать (152 — макет).
      height: widget.size > 48 ? 184 : 152,
      decoration: BoxDecoration(
        color: RColors.textPrimary,
        borderRadius: RRadius.mdBr,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 12,
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(vertical: RSpacing.lg),
      child: RotatedBox(
        quarterTurns: -1,
        child: SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            activeTrackColor: RColors.accent,
            inactiveTrackColor: Colors.black.withValues(alpha: 0.15),
            thumbColor: RColors.accent,
            overlayColor: RColors.accent.withValues(alpha: 0.15),
          ),
          child: Slider(
            focusNode: _sliderFocus,
            value: _volume,
            min: 0.0,
            max: 1.0,
            onChanged: _setVolume,
          ),
        ),
      ),
    );
  }
}
