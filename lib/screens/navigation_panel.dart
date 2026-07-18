import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../constants/colors.dart';
import '../providers/app_provider.dart';
import 'player_screen.dart';
import 'profile_screen.dart';

class NavigationPanel extends StatefulWidget {
  const NavigationPanel({super.key});

  @override
  State<NavigationPanel> createState() => _NavigationPanelState();
}

class _NavigationPanelState extends State<NavigationPanel> {
  bool _showSettings = false;
  final GlobalKey<ScaffoldState> _mobileScaffoldKey = GlobalKey<ScaffoldState>();

  // Автозапуск на Windows прописывает установщик в HKLM\Run (см. installer.iss).
  // UI-диалог "включить автозапуск?" больше не показываем — оператору не нужно
  // решать это, установка делает всё сама.

  @override
  Widget build(BuildContext context) {
    if (Platform.isWindows) {
      return _buildDesktopLayout();
    }
    return _buildMobileLayout();
  }

  // ── DESKTOP: sidebar + main content ──────────────────────────────────────

  Widget _buildDesktopLayout() {
    return WillPopScope(
      onWillPop: () async {
        debugPrint('[NavigationPanel] onWillPop (desktop) fired — closing via SystemNavigator.pop()');
        SystemNavigator.pop();
        return false;
      },
      child: Scaffold(
        backgroundColor: AppColors.primaryBackground,
        body: Row(
          children: [
            _buildSidebar(),
            const VerticalDivider(width: 1, thickness: 1, color: AppColors.divider),
            Expanded(
              child: _showSettings
                  ? ProfileScreen(onBack: () => setState(() => _showSettings = false))
                  : const PlayerScreen(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSidebar() {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return Container(
          width: 210,
          color: AppColors.surface,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Logo + название приложения
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 24, 16, 20),
                child: Row(
                  children: [
                    Image.asset(
                      'assets/icon/app_icon.png',
                      width: 32,
                      height: 32,
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Sound Service',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),

              const Divider(height: 1, color: AppColors.divider),

              // Информация о точке вещания
              if (provider.pointName != null || provider.orgAddress != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (provider.pointName != null) ...[
                        Text(
                          provider.pointName!,
                          style: const TextStyle(
                            color: AppColors.textPrimary,
                            fontWeight: FontWeight.w600,
                            fontSize: 14,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                      if (provider.orgAddress != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          provider.orgAddress!,
                          style: const TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 12,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),

              const Spacer(),

              const Divider(height: 1, color: AppColors.divider),

              // Кнопка настроек
              ListTile(
                leading: Icon(
                  _showSettings ? Icons.settings : Icons.settings_outlined,
                  color: _showSettings ? AppColors.accent : AppColors.textSecondary,
                  size: 22,
                ),
                title: Text(
                  'Настройки',
                  style: TextStyle(
                    color: _showSettings ? AppColors.accent : AppColors.textPrimary,
                    fontSize: 14,
                  ),
                ),
                selected: _showSettings,
                onTap: () => setState(() => _showSettings = !_showSettings),
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              ),

              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  // ── MOBILE: drawer + no bottom navigation ────────────────────────────────

  Widget _buildMobileLayout() {
    return WillPopScope(
      onWillPop: () async {
        if (_showSettings) {
          setState(() => _showSettings = false);
          return false;
        }
        debugPrint('[NavigationPanel] onWillPop (mobile) fired — closing via SystemNavigator.pop()');
        SystemNavigator.pop();
        return false;
      },
      child: Scaffold(
        key: _mobileScaffoldKey,
        drawer: _buildMobileDrawer(),
        body: _showSettings
            ? ProfileScreen(onBack: () => setState(() => _showSettings = false))
            : PlayerScreen(
                onOpenMenu: () => _mobileScaffoldKey.currentState?.openDrawer(),
              ),
      ),
    );
  }

  Widget _buildMobileDrawer() {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return Drawer(
          backgroundColor: AppColors.surface,
          child: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Лого + название
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
                  child: Row(
                    children: [
                      Image.asset('assets/icon/app_icon.png', width: 32, height: 32),
                      const SizedBox(width: 12),
                      const Text(
                        'Sound Service',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                        ),
                      ),
                    ],
                  ),
                ),

                const Divider(height: 1, color: AppColors.divider),

                // Информация о точке
                if (provider.pointName != null || provider.orgAddress != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (provider.pointName != null)
                          Text(
                            provider.pointName!,
                            style: const TextStyle(
                              color: AppColors.textPrimary,
                              fontWeight: FontWeight.w600,
                              fontSize: 15,
                            ),
                          ),
                        if (provider.orgAddress != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            provider.orgAddress!,
                            style: const TextStyle(
                              color: AppColors.textSecondary,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                const Spacer(),

                const Divider(height: 1, color: AppColors.divider),

                // Настройки
                ListTile(
                  leading: const Icon(Icons.settings_outlined, color: AppColors.textSecondary),
                  title: const Text(
                    'Настройки',
                    style: TextStyle(color: AppColors.textPrimary, fontSize: 15),
                  ),
                  onTap: () {
                    Navigator.pop(context); // закрыть drawer
                    setState(() => _showSettings = true);
                  },
                ),

                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }

}
