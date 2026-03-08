import 'dart:ffi';
import 'dart:io';

// Windows SetThreadExecutionState flags
const int _ES_CONTINUOUS = 0x80000000;
const int _ES_SYSTEM_REQUIRED = 0x00000001;

/// Запретить Windows засыпать пока играет музыка.
/// Экран может гаснуть — только системный сон блокируется.
void preventWindowsSleep() {
  if (!Platform.isWindows) return;
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final setThreadExecutionState = kernel32.lookupFunction<
        Uint32 Function(Uint32), int Function(int)>(
      'SetThreadExecutionState',
    );
    setThreadExecutionState(_ES_CONTINUOUS | _ES_SYSTEM_REQUIRED);
  } catch (_) {}
}

/// Разрешить Windows засыпать (вызывать при паузе/стопе).
void allowWindowsSleep() {
  if (!Platform.isWindows) return;
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final setThreadExecutionState = kernel32.lookupFunction<
        Uint32 Function(Uint32), int Function(int)>(
      'SetThreadExecutionState',
    );
    setThreadExecutionState(_ES_CONTINUOUS);
  } catch (_) {}
}
