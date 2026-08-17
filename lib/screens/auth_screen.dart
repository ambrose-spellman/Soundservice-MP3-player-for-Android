import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../providers/app_provider.dart';
import '../theme/redesign_tokens.dart';
import '../widgets/redesign/glow_background.dart';
import '../widgets/redesign/sound_service_logo.dart';
import '../widgets/redesign/segmented_code_input.dart';
import '../widgets/redesign/primary_button.dart';
import '../widgets/loading_skeleton.dart';

class AuthScreen extends StatefulWidget {
  const AuthScreen({super.key});

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  static const int _codeLength = 6;

  String _code = '';

  late final TapGestureRecognizer _siteLinkRecognizer;

  @override
  void initState() {
    super.initState();
    _siteLinkRecognizer = TapGestureRecognizer()..onTap = _openSoundServiceSite;
  }

  @override
  void dispose() {
    _siteLinkRecognizer.dispose();
    super.dispose();
  }

  bool get _isButtonEnabled => _code.length == _codeLength;

  void _handleCodeChanged(String code) {
    setState(() => _code = code);
  }

  void _authenticate() async {
    if (_code.length != _codeLength) return;
    final provider = Provider.of<AppProvider>(context, listen: false);
    await provider.authenticateAndInitialize(_code);
  }

  Future<void> _openSoundServiceSite() async {
    final uri = Uri.parse('https://soundservice.me/');
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return GlowBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            resizeToAvoidBottomInset: true,
            body: Stack(
              children: [
                SafeArea(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final keyboardHeight = MediaQuery.of(
                        context,
                      ).viewInsets.bottom;
                      return SingleChildScrollView(
                        padding: EdgeInsets.only(bottom: keyboardHeight),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minWidth: constraints.maxWidth,
                            minHeight: constraints.maxHeight - keyboardHeight,
                          ),
                          child: Padding(
                            // Отступы формы по макету: 36 px от верхнего края
                            // (и от боковых краёв) до логотипа.
                            padding: const EdgeInsets.fromLTRB(36, 36, 36, 36),
                            child: provider.isLoading
                                ? _buildCheckingContent()
                                : _buildFormContent(provider),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                // Тост — только для "вход с другого устройства" и прочих
                // не-кодовых ошибок (сеть/сервер). Неверный код показывает
                // только инлайн-текст под SegmentedCodeInput, без тоста.
                if (provider.errorMessage != null)
                  Positioned(
                    top: 20,
                    right: 20,
                    child: _ErrorToast(
                      title: provider.errorTitle,
                      message: provider.errorMessage!,
                      onDismiss: provider.clearError,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildFormContent(AppProvider provider) {
    // Figma node 1:1215 — контент не отцентрован вертикально: отступ сверху
    // (36px, тот же что и общий Padding вокруг формы) заметно меньше отступа
    // снизу (158px). MainAxisAlignment.center визуально сдвигал всё ниже,
    // чем в макете.
    return Column(
      mainAxisAlignment: MainAxisAlignment.start,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SoundServiceLogo(),
        // Между логотипом и заголовком — 90 px.
        const SizedBox(height: 90),
        const Text(
          'Введите код безопасности\nдля запуска плеера',
          style: RText.screenTitle,
          textAlign: TextAlign.center,
        ),
        // Группа заголовок → код: 24 px.
        const SizedBox(height: 24),
        SegmentedCodeInput(
          onChanged: _handleCodeChanged,
        ),
        // Инлайн-текст под кодом — только для реально неверного кода (Figma
        // node 74:934). "Вход с другого устройства" и прочие ошибки — только
        // тост сверху, без этого текста (см. AppProvider.isCodeError).
        const SizedBox(height: 24),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: RSpacing.md),
          child: Text.rich(
            TextSpan(
              style: RText.body,
              children: [
                const TextSpan(
                  text: 'Код безопасности вы можете найти в вашем личном\n'
                      'кабинете объекта по адресу ',
                ),
                TextSpan(
                  text: 'soundservice.me',
                  style: RText.body.copyWith(
                    color: RColors.accent,
                    decoration: TextDecoration.underline,
                    decorationColor: RColors.accent,
                  ),
                  recognizer: _siteLinkRecognizer,
                ),
              ],
            ),
            textAlign: TextAlign.center,
          ),
        ),
        // От поясняющего текста до кнопки — 36 px.
        const SizedBox(height: 36),
        PrimaryButton(
          label: 'Запустить плеер',
          onPressed: _isButtonEnabled ? _authenticate : null,
        ),
      ],
    );
  }

  /// "Проверяем плейлисты..." (Figma node 1:1287) — показывается пока идёт
  /// проверка кода и загрузка расписания/плейлистов, до того как появится
  /// реальный счётчик скачанных треков (тот уже отдельный экран,
  /// PlaylistDownloadingWidget). Цифр тут нет намеренно — на этом этапе
  /// ещё не известно, сколько треков и с какой скоростью будет качаться.
  Widget _buildCheckingContent() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        const SoundServiceLogo(),
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Проверяем плейлисты...',
              style: RText.screenTitle,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: RSpacing.xl),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 572),
              child: LoadingSkeleton(
                isLoading: true,
                child: Container(
                  height: 48,
                  decoration: BoxDecoration(
                    color: RColors.border,
                    borderRadius: RRadius.mdBr,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(width: 82, height: 34),
      ],
    );
  }
}

class _ErrorToast extends StatelessWidget {
  const _ErrorToast({
    required this.title,
    required this.message,
    required this.onDismiss,
  });

  final String title;
  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 213,
      height: 90,
      child: Container(
        decoration: BoxDecoration(
          color: RColors.errorSurface,
          borderRadius: RRadius.smBr,
          boxShadow: const [
            BoxShadow(
              color: Color(0x5C19161E),
              blurRadius: 117,
              offset: Offset(0, 9),
            ),
          ],
        ),
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.max,
                children: [
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: RText.fontFamily,
                      color: Color(0xFFFFFFFF),
                      fontWeight: FontWeight.w500,
                      fontSize: 14,
                      height: 20 / 14,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    message,
                    textAlign: TextAlign.center,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: RText.fontFamily,
                      color: Color(0xA3FFFFFF),
                      fontWeight: FontWeight.w500,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            Positioned(
              top: 4,
              right: 4,
              child: InkWell(
                onTap: onDismiss,
                borderRadius: RRadius.smBr,
                child: const Padding(
                  padding: EdgeInsets.all(2),
                  child: Icon(
                    Icons.close,
                    size: 18,
                    color: RColors.textPrimary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
