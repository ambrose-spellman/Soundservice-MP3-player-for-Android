import 'dart:io';
import 'package:flutter/material.dart';
import '../services/cache_service.dart';
import '../services/log_service.dart';

/// Маленькая кнопка в углу экрана загрузки для сохранения лог-файла на рабочий стол.
/// Нужна чтобы получить логи из релизной версии без доступа к AppData.
class SaveLogButton extends StatefulWidget {
  const SaveLogButton({super.key});

  @override
  State<SaveLogButton> createState() => _SaveLogButtonState();
}

class _SaveLogButtonState extends State<SaveLogButton> {
  bool _saving = false;

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      // Дампим в лог сводку повторных скачиваний за сессию — нужно для
      // диагностики роста трафика на сервер.
      AppLogger.log(CacheService.dumpDownloadAttemptsSummary());
      AppLogger.flush();
      await Future.delayed(const Duration(milliseconds: 300)); // дать flush осесть
      final files = await AppLogger.listLogFiles();
      if (files.isEmpty) {
        final reason = AppLogger.lastInitError;
        _show(
          reason == null
              ? 'Лог-файл не найден'
              : 'Лог-файл не найден (логирование не запустилось: $reason)',
        );
        return;
      }
      final src = files.first;
      final desktopDir = '${Platform.environment['USERPROFILE']}\\Desktop';
      final dst = File('$desktopDir\\${src.uri.pathSegments.last}');
      await src.copy(dst.path);
      _show('Сохранено: ${dst.path}');
    } catch (e) {
      _show('Ошибка сохранения: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _show(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg, style: const TextStyle(fontSize: 12)),
        duration: const Duration(seconds: 5),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) return const SizedBox.shrink();
    return Tooltip(
      message: 'Сохранить лог на рабочий стол',
      child: SizedBox(
        width: 32,
        height: 32,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: _saving ? null : _save,
            child: _saving
                ? const Padding(
                    padding: EdgeInsets.all(7),
                    child: CircularProgressIndicator(
                      strokeWidth: 1.5,
                      valueColor: AlwaysStoppedAnimation<Color>(Colors.white38),
                    ),
                  )
                : const Icon(Icons.save_alt_rounded, size: 16, color: Colors.white38),
          ),
        ),
      ),
    );
  }
}
