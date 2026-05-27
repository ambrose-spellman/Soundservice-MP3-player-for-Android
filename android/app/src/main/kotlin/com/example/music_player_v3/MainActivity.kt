package com.example.music_player_v3

import android.content.ContentValues
import android.content.Intent
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

class MainActivity : FlutterActivity() {

    private val CHANNEL = "com.example.music_player_v3/audio"

    /**
     * Сохраняет файл [path] (или пустой файл, если path=null) в публичную папку
     * Загрузки под именем [name]. На Android 10+ (Q) — через MediaStore без
     * каких-либо разрешений; на старых — прямой записью (нужен WRITE_EXTERNAL_STORAGE,
     * который Dart запрашивает заранее). Возвращает человекочитаемый путь.
     */
    private fun saveToDownloads(name: String, path: String?): String {
        val bytes = if (path != null && File(path).exists()) {
            File(path).readBytes()
        } else {
            ByteArray(0)
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.MIME_TYPE, "text/plain")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IOException("MediaStore insert failed")
            resolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: throw IOException("openOutputStream failed")
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            return "Download/$name"
        }

        @Suppress("DEPRECATION")
        val downloads = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOWNLOADS
        )
        if (!downloads.exists()) downloads.mkdirs()
        val outFile = File(downloads, name)
        outFile.writeBytes(bytes)
        return outFile.absolutePath
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startForeground" -> {
                        val title = call.argument<String>("title") ?: "SoundService"
                        val intent = Intent(this, AudioForegroundService::class.java).apply {
                            action = AudioForegroundService.ACTION_START
                            putExtra("title", title)
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(null)
                    }
                    "stopForeground" -> {
                        val intent = Intent(this, AudioForegroundService::class.java).apply {
                            action = AudioForegroundService.ACTION_STOP
                        }
                        startService(intent)
                        result.success(null)
                    }
                    "saveToDownloads" -> {
                        val name = call.argument<String>("name") ?: "soundservice_log.txt"
                        val path = call.argument<String>("path")
                        try {
                            val saved = saveToDownloads(name, path)
                            result.success(saved)
                        } catch (e: Exception) {
                            result.error("SAVE_FAILED", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
