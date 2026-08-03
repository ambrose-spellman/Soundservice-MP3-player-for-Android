import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../theme/redesign_tokens.dart';
import '../widgets/redesign/glow_background.dart';
import '../widgets/redesign/sound_service_logo.dart';
import '../widgets/redesign/segmented_code_input.dart';
import '../widgets/loading_skeleton.dart';
import '../widgets/save_log_button.dart';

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
                      final keyboardHeight =
                          MediaQuery.of(context).viewInsets.bottom;
                      return SingleChildScrollView(
                        padding: EdgeInsets.only(bottom: keyboardHeight),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: constraints.maxHeight - keyboardHeight,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.all(RSpacing.xl),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                const SoundServiceLogo(),
                                const SizedBox(height: RSpacing.xxxl),
                                const Text(
                                  'Введите код безопасности\nдля запуска плеера',
                                  style: RText.screenTitle,
                                  textAlign: TextAlign.center,
                                ),
                                const SizedBox(height: RSpacing.xl),
                                LoadingSkeleton(
                                  isLoading: provider.isLoading,
                                  child: SegmentedCodeInput(
                                    hasError: provider.errorMessage != null,
                                    onChanged: _handleCodeChanged,
                                    onSubmitted: provider.isLoading
                                        ? null
                                        : _authenticate,
                                  ),
                                ),
                                const SizedBox(height: RSpacing.xl),
                                const Padding(
                                  padding: EdgeInsets.symmetric(
                                    horizontal: RSpacing.md,
                                  ),
                                  child: Text(
                                    'Код безопасности вы можете найти в вашем '
                                    'личном кабинете объекта по адресу '
                                    'soundservice.me',
                                    style: RText.body,
                                    textAlign: TextAlign.center,
                                  ),
                                ),
                                const SizedBox(height: RSpacing.xxl),
                                ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 280,
                                  ),
                                  child: LoadingSkeleton(
                                    isLoading: provider.isLoading,
                                    child: SizedBox(
                                      width: double.infinity,
                                      height: 52,
                                      child: ElevatedButton(
                                        onPressed:
                                            (_isButtonEnabled &&
                                                !provider.isLoading)
                                            ? _authenticate
                                            : null,
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: _isButtonEnabled
                                              ? RColors.accent
                                              : RColors.accentDisabled,
                                          disabledBackgroundColor:
                                              RColors.accentDisabled,
                                          foregroundColor:
                                              RColors.textOnAccent,
                                          shape: RoundedRectangleBorder(
                                            borderRadius: RRadius.mdBr,
                                          ),
                                          elevation: 0,
                                        ),
                                        child: provider.isLoading
                                            ? const SizedBox(
                                                width: 20,
                                                height: 20,
                                                child:
                                                    CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                      valueColor:
                                                          AlwaysStoppedAnimation<
                                                            Color
                                                          >(
                                                            RColors
                                                                .textOnAccent,
                                                          ),
                                                    ),
                                              )
                                            : const Text(
                                                'Запустить плеер',
                                                style: RText.button,
                                              ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                if (provider.errorMessage != null)
                  Positioned(
                    top: RSpacing.lg,
                    right: RSpacing.lg,
                    child: _ErrorToast(
                      message: 'Вероятнее всего, вы перепутали букву или цифру',
                      onDismiss: provider.clearError,
                    ),
                  ),
                const Positioned(top: 8, right: 8, child: SaveLogButton()),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ErrorToast extends StatelessWidget {
  const _ErrorToast({required this.message, required this.onDismiss});

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 260),
      child: Container(
        padding: const EdgeInsets.all(RSpacing.md),
        decoration: BoxDecoration(
          color: RColors.errorSurface,
          borderRadius: RRadius.mdBr,
          border: Border.all(color: RColors.errorBorder),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Ошибка',
                    style: TextStyle(
                      color: RColors.textPrimary,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: RSpacing.xs),
                  Text(
                    message,
                    style: const TextStyle(
                      color: RColors.errorText,
                      fontSize: 13,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            InkWell(
              onTap: onDismiss,
              borderRadius: RRadius.smBr,
              child: const Padding(
                padding: EdgeInsets.all(RSpacing.xs),
                child: Icon(Icons.close, size: 16, color: RColors.textTertiary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
