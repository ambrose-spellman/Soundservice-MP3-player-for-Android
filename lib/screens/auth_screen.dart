import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../constants/colors.dart';
import '../widgets/loading_skeleton.dart';
import '../services/api_service.dart';

class AuthScreen extends StatefulWidget {
  const AuthScreen({super.key});

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  final TextEditingController _codeController = TextEditingController();
  final FocusNode _codeFocusNode = FocusNode();
  bool _isButtonEnabled = false;

  @override
  void initState() {
    super.initState();
    _codeController.addListener(_onCodeChanged);
    // Инициализируем состояние кнопки
    _isButtonEnabled = _codeController.text.length == 6;
  }

  @override
  void dispose() {
    _codeController.removeListener(_onCodeChanged);
    _codeController.dispose();
    _codeFocusNode.dispose();
    super.dispose();
  }

  void _onCodeChanged() {
    final textLength = _codeController.text.length;
    final shouldEnable = textLength == 6;

    debugPrint(
      '[AuthScreen] Code changed: length=$textLength, shouldEnable=$shouldEnable, current _isButtonEnabled=$_isButtonEnabled',
    );

    if (_isButtonEnabled != shouldEnable) {
      setState(() {
        _isButtonEnabled = shouldEnable;
      });
      debugPrint(
        '[AuthScreen] State updated: _isButtonEnabled=$_isButtonEnabled',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // Принудительно обновляем состояние кнопки
    final currentLength = _codeController.text.length;
    if (_isButtonEnabled != (currentLength == 6)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        setState(() {
          _isButtonEnabled = currentLength == 6;
        });
      });
    }

    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return Container(
          decoration: const BoxDecoration(gradient: AppColors.accentGradient),
          child: Scaffold(
            backgroundColor: Colors.transparent,
            resizeToAvoidBottomInset: true,
            body: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final keyboardHeight = MediaQuery.of(context).viewInsets.bottom;
                  
                  return SingleChildScrollView(
                    padding: EdgeInsets.only(
                      bottom: MediaQuery.of(context).viewInsets.bottom,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight: constraints.maxHeight - keyboardHeight,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(24.0),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            // Заголовок
                            const Text(
                              'Добро пожаловать',
                              style: TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                              ),
                              textAlign: TextAlign.center,
                            ),

                            const SizedBox(height: 8),

                            const Text(
                              'Введите код доступа для продолжения',
                              style: TextStyle(fontSize: 16, color: Colors.white70),
                              textAlign: TextAlign.center,
                            ),

                            const SizedBox(height: 48),

                      // Поле ввода кода с скелетоном - оранжевый цвет на 10% темнее
                      LoadingSkeleton(
                        isLoading: provider.isLoading,
                        child: Container(
                          decoration: BoxDecoration(
                            color: const Color(0xFFe85d04).withOpacity(
                              0.3,
                            ), // Оранжевый на 10% темнее с прозрачностью
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: const Color(
                                0xFFe85d04,
                              ).withOpacity(0.5), // Граница того же цвета
                              width: 1,
                            ),
                          ),
                          child: TextField(
                            controller: _codeController,
                            focusNode: _codeFocusNode,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                              letterSpacing: 2,
                            ),
                            decoration: const InputDecoration(
                              hintText: 'Введите код',
                              hintStyle: TextStyle(
                                color: Colors.white70,
                                letterSpacing: 1,
                              ),
                              border: InputBorder.none,
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: 24,
                                vertical: 16,
                              ),
                            ),
                            maxLength: 6,
                          ),
                        ),
                      ),

                      const SizedBox(height: 24),

                      LoadingSkeleton(
                        isLoading: provider.isLoading,
                        child: SizedBox(
                          width: double.infinity,
                          child: ElevatedButton(
                            onPressed: (_isButtonEnabled && !provider.isLoading)
                                ? () {
                                    debugPrint(
                                      '[AuthScreen] Button pressed, code: ${_codeController.text}',
                                    );
                                    _authenticate(_codeController.text);
                                  }
                                : null,
                            style: ElevatedButton.styleFrom(
                              backgroundColor: _isButtonEnabled
                                  ? (provider.isLoading
                                        ? const Color(
                                            0xFFe85d04,
                                          ).withOpacity(0.7)
                                        : const Color(0xFFe85d04))
                                  : const Color(0xFFe85d04).withOpacity(0.3),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 24,
                                vertical: 16,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              elevation: _isButtonEnabled ? 2 : 0,
                            ),
                            child: provider.isLoading
                                ? Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          valueColor:
                                              AlwaysStoppedAnimation<Color>(
                                                Colors.white,
                                              ),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      const Text(
                                        'Загрузка...',
                                        style: TextStyle(
                                          fontSize: 16,
                                          fontWeight: FontWeight.w600,
                                          letterSpacing: 0.5,
                                        ),
                                      ),
                                    ],
                                  )
                                : const Text(
                                    'Показать плейлисты',
                                    style: TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: 0.5,
                                    ),
                                  ),
                          ),
                        ),
                      ),

                      if (provider.errorMessage != null) ...[
                        const SizedBox(height: 24),
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: const Color.fromARGB(
                              255,
                              43,
                              43,
                              43,
                            ).withOpacity(0.15),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: const Color.fromARGB(
                                255,
                                43,
                                43,
                                43,
                              ).withOpacity(0.15),
                              width: 1.5,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.1),
                                blurRadius: 8,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.wifi_off_rounded,
                                color: Colors.black,
                                size: 24,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  provider.errorMessage!,
                                  style: const TextStyle(
                                    color: Colors.black,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  void _authenticate(String code) async {
    if (code.length == 6) {
      final provider = Provider.of<AppProvider>(context, listen: false);

      // ВАЖНО: Устанавливаем loading сразу при нажатии, чтобы показать лоадер
      provider.setLoading(true);

      // Очищаем предыдущие ошибки перед началом нового запроса
      provider.clearError();

      try {
        // Вызываем getPlaylists напрямую через ApiService
        final apiService = ApiService();
        final playlists = await apiService.getPlaylists(code);

        debugPrint(
          '[AuthScreen] Playlists loaded successfully: ${playlists.length} playlists',
        );

        // Если плейлисты загружены успешно, инициализируем приложение
        await provider.initializeWithCode(code, showErrors: true);
      } catch (e) {
        debugPrint('[AuthScreen] Error loading playlists: $e');

        // Обрабатываем ошибки и устанавливаем сообщения
        String errorMessage;

        if (e.toString().contains('Неверный код') ||
            e.toString().contains('404') ||
            e.toString().contains('401') ||
            e.toString().contains('код доступа') ||
            e.toString().contains('Unauthorized')) {
          errorMessage = 'Неверный код доступа';
        } else if (e.toString().contains('timeout') ||
            e.toString().contains('TimeoutException') ||
            e.toString().contains('connection timeout')) {
          errorMessage =
              'Превышено время ожидания. Проверьте интернет соединение';
        } else if (e.toString().contains('SocketException') ||
            e.toString().contains('connection') ||
            e.toString().contains('network')) {
          errorMessage = 'Нет подключения к интернету. Проверьте соединение';
        } else if (e.toString().contains('500') ||
            e.toString().contains('Internal Server Error')) {
          errorMessage = 'Ошибка сервера. Попробуйте позже';
        } else {
          errorMessage = 'Ошибка авторизации. Проверьте код и соединение';
        }

        // Устанавливаем ошибку в провайдере только если она действительно произошла
        provider.setError(errorMessage);
      } finally {
        // ВАЖНО: Сбрасываем loading в любом случае (успех или ошибка)
        provider.setLoading(false);
      }
    }
  }
}
