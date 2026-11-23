import 'package:flutter/material.dart';
import '../theme/breakpoints.dart';
import 'redesign/full_bleed_scaffold.dart';
import '../theme/redesign_tokens.dart';
import 'redesign/glow_background.dart';
import 'redesign/sound_service_logo.dart';
import 'save_log_button.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _fadeAnimation;
  late Animation<double> _scaleAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: const Duration(seconds: 2),
      vsync: this,
    );

    _fadeAnimation = Tween<double>(
      begin: 0.0,
      end: 1.0,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeIn));

    _scaleAnimation = Tween<double>(
      begin: 0.8,
      end: 1.0,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.elasticOut));

    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GlowBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  return SingleChildScrollView(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minWidth: constraints.maxWidth,
                        minHeight: constraints.maxHeight,
                      ),
                      child: Padding(
                        padding: context.isCompact
                            ? FullBleedScaffold.kCompactScreenPadding
                            : const EdgeInsets.all(36),
                        child: Column(
                          // Без Expanded/Spacer — SingleChildScrollView
                          // скроллит при нехватке места, а Spacer падает с
                          // "unbounded height" внутри скролла.
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const SoundServiceLogo(),
                            AnimatedBuilder(
                              animation: _controller,
                              builder: (context, child) {
                                return FadeTransition(
                                  opacity: _fadeAnimation,
                                  child: ScaleTransition(
                                    scale: _scaleAnimation,
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        SizedBox(
                                          width: 64,
                                          height: 64,
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: RColors.border,
                                              borderRadius: RRadius.mdBr,
                                            ),
                                            child: Center(
                                              child: SizedBox(
                                                width: 28,
                                                height: 28,
                                                child: CircularProgressIndicator(
                                                  valueColor:
                                                      AlwaysStoppedAnimation<
                                                        Color
                                                      >(RColors.textPrimary),
                                                  strokeWidth: 2,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        SizedBox(height: RSpacing.xl),
                                        Text(
                                          'Идет подключение...',
                                          style: RText.screenTitle,
                                          textAlign: TextAlign.center,
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(width: 82, height: 34),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),

            // Кнопка сохранения лога — маленькая, в правом верхнем углу
            const Positioned(top: 8, right: 8, child: SaveLogButton()),
          ],
        ),
      ),
    );
  }
}
