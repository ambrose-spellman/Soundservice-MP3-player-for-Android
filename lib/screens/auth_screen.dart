import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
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

  bool get _isButtonEnabled => _code.length == _codeLength;

  void _handleCodeChanged(String code) {
    setState(() => _code = code);
  }

  void _authenticate() async {
    if (_code.length != _codeLength) return;
    final provider = Provider.of<AppProvider>(context, listen: false);
    await provider.authenticateAndInitialize(_code);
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
                            padding: const EdgeInsets.all(36),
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
                if (provider.errorMessage != null && !provider.isCodeError)
                  Positioned(
                    top: 10,
                    right: 10,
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
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SoundServiceLogo(),
        const SizedBox(height: 90),
        const Text(
          'Введите код безопасности\nдля запуска плеера',
          style: RText.screenTitle,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: RSpacing.xl),
        SegmentedCodeInput(
          onChanged: _handleCodeChanged,
        ),
        // Инлайн-текст под кодом — только для реально неверного кода (Figma
        // node 74:934). "Вход с другого устройства" и прочие ошибки — только
        // тост сверху, без этого текста (см. AppProvider.isCodeError).
        if (provider.isCodeError) ...[
          const SizedBox(height: RSpacing.md),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: RSpacing.md),
            child: Text(
              provider.errorMessage!,
              textAlign: TextAlign.center,
              style: RText.trackSubtitle.copyWith(color: RColors.validationError),
            ),
          ),
        ],
        const SizedBox(height: RSpacing.xl),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: RSpacing.md),
          child: Text(
            'Код безопасности вы можете найти в вашем личном\n'
            'кабинете объекта по адресу soundservice.me',
            style: RText.body,
            textAlign: TextAlign.center,
          ),
        ),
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
    return Container(
      constraints: const BoxConstraints(minWidth: 168, maxWidth: 260),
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
            padding: const EdgeInsets.only(
              left: RSpacing.lg,
              right: RSpacing.lg,
              top: RSpacing.lg,
              bottom: 20,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontFamily: RText.fontFamily,
                    color: RColors.textPrimary,
                    fontWeight: FontWeight.w500,
                    fontSize: 14,
                    height: 20 / 14,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontFamily: RText.fontFamily,
                    color: RColors.textSecondary,
                    fontWeight: FontWeight.w500,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            top: 2,
            right: 2,
            child: InkWell(
              onTap: onDismiss,
              borderRadius: RRadius.smBr,
              child: const Padding(
                padding: EdgeInsets.all(RSpacing.xs),
                child: Icon(Icons.close, size: 16, color: RColors.textPrimary),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
