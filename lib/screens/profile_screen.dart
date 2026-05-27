import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import '../services/log_service.dart';
import '../widgets/update_banner.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:permission_handler/permission_handler.dart';

class ProfileScreen extends StatefulWidget {
  final VoidCallback? onBack;
  const ProfileScreen({super.key, this.onBack});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final provider = context.read<AppProvider>();
      provider.refreshCacheSize();
      if (Platform.isWindows) provider.refreshAutostartState();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.primaryBackground,
      appBar: AppBar(
        backgroundColor: AppColors.primaryBackground,
        elevation: 0,
        leading: widget.onBack != null
            ? IconButton(
                icon: const Icon(Icons.arrow_back, color: AppColors.textPrimary),
                onPressed: widget.onBack,
                tooltip: 'Назад',
              )
            : null,
        automaticallyImplyLeading: false,
        title: const Text(
          'Настройки',
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout, color: AppColors.textPrimary),
            onPressed: () => _showLogoutDialog(context),
            tooltip: 'Выйти',
          ),
        ],
      ),
      body: Consumer<AppProvider>(
        builder: (context, provider, child) {
          return SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Информация об аккаунте
                _buildAccountInfo(provider),
                const SizedBox(height: 24),

                // Рекламный блок
                _buildCommercialSection(provider),
                const SizedBox(height: 24),

                // Автозапуск (только Windows)
                if (Platform.isWindows) ...[
                  _buildAutostartSection(provider),
                  const SizedBox(height: 24),
                ],

                // Автозапуск (только Android — для ТВ-приставок)
                if (Platform.isAndroid) ...[
                  _buildAndroidAutostartSection(provider),
                  const SizedBox(height: 24),
                ],

                // Логи (только Windows)
                if (Platform.isWindows) ...[
                  _buildLogsSection(),
                  const SizedBox(height: 24),
                ],

                // Логи (Android — сохранение в папку «Загрузки»)
                if (Platform.isAndroid) ...[
                  _buildAndroidLogsSection(),
                  const SizedBox(height: 24),
                ],

                // Информация о приложении
                _buildAppInfo(),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildAccountInfo(AppProvider provider) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            AppColors.accent.withOpacity(0.1),
            AppColors.accent.withOpacity(0.05),
          ],
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.accent.withOpacity(0.2), width: 1),
        boxShadow: [
          BoxShadow(
            color: AppColors.accent.withOpacity(0.1),
            blurRadius: 15,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Row(
          children: [
            Container(
              width: 70,
              height: 70,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [AppColors.accent, AppColors.accent.withOpacity(0.8)],
                ),
                borderRadius: BorderRadius.circular(35),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.accent.withOpacity(0.3),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: const Icon(
                Icons.business_rounded,
                color: Colors.white,
                size: 32,
              ),
            ),
            const SizedBox(width: 20),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    provider.pointName ?? provider.authCode ?? 'Профиль',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 0.5,
                    ),
                  ),
                  if (provider.orgAddress != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      provider.orgAddress!,
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 13,
                      ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Text(
                    'Код: ${provider.authCode ?? "Неизвестно"}',
                    style: TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: AppColors.accent.withOpacity(0.1),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: AppColors.accent.withOpacity(0.3),
                  width: 1,
                ),
              ),
              child: Text(
                'Активен',
                style: TextStyle(
                  color: AppColors.accent,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCommercialSection(AppProvider provider) {
    final downloadedTracks = provider.downloadedCommercialTracksCount;
    final totalTracks = provider.totalCommercialTracksCount;
    final progress = totalTracks > 0 ? downloadedTracks / totalTracks : 0.0;

    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            const Icon(Icons.campaign, color: AppColors.accent, size: 24),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Рекламные ролики',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '$downloadedTracks из $totalTracks треков',
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 8),
                  // Прогресс-бар
                  Container(
                    height: 6,
                    decoration: BoxDecoration(
                      color: AppColors.textSecondary.withOpacity(0.2),
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: progress,
                      child: Container(
                        decoration: BoxDecoration(
                          color: AppColors.accent,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: () => _refreshCommercials(context, provider),
              icon: const Icon(Icons.refresh, color: AppColors.accent),
              tooltip: 'Обновить рекламу',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAutostartSection(AppProvider provider) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
        child: Row(
          children: [
            const Icon(Icons.launch, color: AppColors.accent, size: 24),
            const SizedBox(width: 16),
            const Expanded(
              child: Text(
                'Автозапуск при старте Windows',
                style: TextStyle(color: AppColors.textPrimary, fontSize: 15),
              ),
            ),
            Switch(
              value: provider.autostartEnabled,
              activeColor: AppColors.accent,
              onChanged: (value) async {
                if (value) {
                  await provider.enableAutostart();
                } else {
                  await provider.disableAutostart();
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAndroidAutostartSection(AppProvider provider) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
        child: Row(
          children: [
            const Icon(Icons.launch, color: AppColors.accent, size: 24),
            const SizedBox(width: 16),
            const Expanded(
              child: Text(
                'Автозапуск при включении устройства',
                style: TextStyle(color: AppColors.textPrimary, fontSize: 15),
              ),
            ),
            Switch(
              value: provider.androidAutostartEnabled,
              activeColor: AppColors.accent,
              onChanged: (value) async {
                if (value) {
                  await provider.enableAndroidAutostart();
                } else {
                  await provider.disableAndroidAutostart();
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCacheSection(AppProvider provider) {
    final bytes = provider.cacheSizeBytes;
    const limitBytes = 20 * 1024 * 1024 * 1024; // 20 GB
    final fraction = (bytes / limitBytes).clamp(0.0, 1.0);

    String sizeLabel;
    if (bytes == 0) {
      sizeLabel = 'вычисляется...';
    } else if (bytes < 1024 * 1024) {
      sizeLabel = '${(bytes / 1024).toStringAsFixed(0)} KB';
    } else if (bytes < 1024 * 1024 * 1024) {
      sizeLabel = '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    } else {
      sizeLabel = '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
    }

    const limitLabel = '20 GB';
    final isNearLimit = fraction > 0.8;

    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.storage_outlined,
                  color: isNearLimit ? Colors.orangeAccent : AppColors.textSecondary,
                  size: 24,
                ),
                const SizedBox(width: 16),
                Text(
                  'Кеш треков',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                Text(
                  '$sizeLabel / $limitLabel',
                  style: TextStyle(
                    color: isNearLimit ? Colors.orangeAccent : AppColors.textSecondary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: fraction,
                backgroundColor: AppColors.primaryBackground,
                color: isNearLimit ? Colors.orangeAccent : AppColors.accent,
                minHeight: 6,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Треки удалённых плейлистов автоматически удаляются при превышении 20 GB (старше 30 дней).',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  // ── Android: сохранение лога в папку «Загрузки» ──
  static const MethodChannel _nativeChannel =
      MethodChannel('com.example.music_player_v3/audio');
  bool _savingLog = false;

  Future<void> _saveLogToDownloads() async {
    if (_savingLog) return;
    setState(() => _savingLog = true);
    try {
      AppLogger.flush();
      await Future.delayed(const Duration(milliseconds: 300)); // дать flush осесть
      final files = await AppLogger.listLogFiles();
      if (files.isEmpty) {
        _logToast('Лог-файл не найден');
        return;
      }
      final src = files.first;
      // На Android ≤9 запись в публичные «Загрузки» требует разрешения;
      // на 10+ MediaStore работает без него.
      if (await Permission.storage.isDenied) {
        await Permission.storage.request();
      }
      final saved = await _nativeChannel.invokeMethod<String>('saveToDownloads', {
        'name': src.uri.pathSegments.last,
        'path': src.path,
      });
      _logToast('Сохранено в Загрузки: ${saved ?? src.uri.pathSegments.last}');
    } catch (e) {
      _logToast('Ошибка сохранения: $e');
    } finally {
      if (mounted) setState(() => _savingLog = false);
    }
  }

  void _logToast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 4)),
    );
  }

  Widget _buildAndroidLogsSection() {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.article_outlined,
                    color: AppColors.textSecondary, size: 24),
                SizedBox(width: 16),
                Text(
                  'Логи приложения',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Если плеер ведёт себя странно — сохраните лог и пришлите в '
              'поддержку. Файл попадёт в папку «Загрузки».',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: _savingLog
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.download, size: 18),
                label: Text(
                  _savingLog ? 'Сохранение...' : 'Сохранить лог в Загрузки',
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.textPrimary,
                  side: const BorderSide(color: AppColors.textSecondary),
                ),
                onPressed: _savingLog ? null : _saveLogToDownloads,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLogsSection() {
    final logsPath = AppLogger.logsPath;
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.article_outlined, color: AppColors.textSecondary, size: 24),
                SizedBox(width: 16),
                Text(
                  'Логи приложения',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Если плеер завис или ведёт себя странно — пришлите лог-файл в поддержку.',
              style: const TextStyle(color: AppColors.textSecondary, fontSize: 13),
            ),
            const SizedBox(height: 12),
            // Путь к папке
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppColors.primaryBackground,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      logsPath.isEmpty ? 'Логи не инициализированы' : logsPath,
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        fontFamily: 'monospace',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (logsPath.isNotEmpty)
                    IconButton(
                      icon: const Icon(Icons.copy, color: AppColors.textSecondary, size: 18),
                      tooltip: 'Скопировать путь',
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: logsPath));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Путь скопирован в буфер'),
                            duration: Duration(seconds: 2),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.folder_open, size: 18),
                    label: const Text('Открыть папку'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.textPrimary,
                      side: const BorderSide(color: AppColors.textSecondary),
                    ),
                    onPressed: logsPath.isEmpty
                        ? null
                        : () async {
                            try {
                              AppLogger.flush();
                              await Process.run('explorer', [logsPath]);
                            } catch (_) {}
                          },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.save_alt, size: 18),
                    label: const Text('Сохранить сейчас'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.textPrimary,
                      side: const BorderSide(color: AppColors.textSecondary),
                    ),
                    onPressed: () {
                      AppLogger.flush();
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Лог сохранён'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAppInfo() {
    return Consumer<AppProvider>(
      builder: (context, provider, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Row(
                  children: [
                    const Icon(Icons.info,
                        color: AppColors.textSecondary, size: 24),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'О приложении',
                            style: TextStyle(
                              color: AppColors.textPrimary,
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text(
                            'Sound Service v${provider.appVersion}',
                            style: const TextStyle(
                              color: AppColors.textSecondary,
                              fontSize: 14,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // Баннер обновления — показывается прямо под версией
            const UpdateBanner(),
          ],
        );
      },
    );
  }

  void _showLogoutDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          'Выйти из аккаунта',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        content: const Text(
          'Вы уверены, что хотите выйти из аккаунта?',
          style: TextStyle(color: AppColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text(
              'Отмена',
              style: TextStyle(color: AppColors.textSecondary),
            ),
          ),
          TextButton(
            onPressed: () {
              final provider = Provider.of<AppProvider>(context, listen: false);
              provider.logout();
              Navigator.of(context).pop();
            },
            child: const Text(
              'Выйти',
              style: TextStyle(color: AppColors.accent),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _refreshCommercials(
    BuildContext context,
    AppProvider provider,
  ) async {
    final connectivityResult = await Connectivity().checkConnectivity();
    if (connectivityResult.contains(ConnectivityResult.none)) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Нет подключения к интернету'),
            backgroundColor: Colors.red,
            duration: Duration(seconds: 3),
          ),
        );
      }
      return;
    }

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                ),
              ),
              SizedBox(width: 12),
              Text('Обновление рекламы...'),
            ],
          ),
          backgroundColor: AppColors.accent,
          duration: Duration(seconds: 30),
        ),
      );
    }

    await provider.refreshCommercials();

    if (context.mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Реклама обновлена. Роликов: ${provider.commercialsCount}',
          ),
          backgroundColor: AppColors.accent,
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }
}
