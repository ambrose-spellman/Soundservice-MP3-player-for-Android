import 'dart:ffi';
import 'dart:io';

/// Проверяет наличие аудиоустройств вывода через Win32 API.
///
/// Использует [waveOutGetNumDevs] из winmm.dll — очень старый, стабильный
/// API, который никогда не крашится и не затрагивает SoLoud/miniaudio.
/// Возвращает количество доступных устройств вывода звука.
/// На не-Windows всегда возвращает 1 (считаем что устройство есть).
int getWaveOutDeviceCount() {
  if (!Platform.isWindows) return 1;
  try {
    final winmm = DynamicLibrary.open('winmm.dll');
    final waveOutGetNumDevs = winmm.lookupFunction<
        Uint32 Function(),
        int Function()>('waveOutGetNumDevs');
    return waveOutGetNumDevs();
  } catch (_) {
    return 1; // если не смогли проверить — не блокируем
  }
}

/// Есть ли хотя бы одно рабочее аудиоустройство вывода.
bool hasAudioOutputDevice() => getWaveOutDeviceCount() > 0;
