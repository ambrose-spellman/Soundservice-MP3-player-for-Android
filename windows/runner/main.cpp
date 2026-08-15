#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Запрет запуска второго экземпляра — если уже запущен, показываем его окно
  HANDLE hMutex = ::CreateMutex(nullptr, TRUE, L"SoundServiceSingleInstanceMutex");
  if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    // Ищем уже открытое окно и выводим его на передний план
    HWND hWnd = ::FindWindow(nullptr, L"Sound Service Music Player");
    if (hWnd == nullptr) {
      // Попробуем более широкий поиск по части заголовка
      hWnd = ::FindWindowEx(nullptr, nullptr, nullptr, nullptr);
      HWND candidate = nullptr;
      while (hWnd != nullptr) {
        wchar_t title[256];
        ::GetWindowText(hWnd, title, 256);
        if (wcsstr(title, L"Sound") != nullptr || wcsstr(title, L"SoundService") != nullptr) {
          candidate = hWnd;
          break;
        }
        hWnd = ::GetNextWindow(hWnd, GW_HWNDNEXT);
      }
      hWnd = candidate;
    }
    if (hWnd != nullptr) {
      if (::IsIconic(hWnd)) ::ShowWindow(hWnd, SW_RESTORE);
      ::SetForegroundWindow(hWnd);
    }
    ::ReleaseMutex(hMutex);
    ::CloseHandle(hMutex);
    return EXIT_SUCCESS;
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(960, 600);
  if (!window.Create(L"Sound Service Music Player", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  ::ReleaseMutex(hMutex);
  ::CloseHandle(hMutex);
  return EXIT_SUCCESS;
}
