// Фиксирует баг из лога 28.12 (00:02–09:30): на сервере в плейлист
// "Christmas Jazz" добавили 4 трека, а поиск недокачанных шёл по старому
// закэшированному перемешанному списку — "4/41 tracks not yet cached" и тут же
// "No undownloaded tracks found". Новые треки скачались только после
// перезапуска плеера. Кэш должен догонять состав плейлиста.
import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';
import 'package:sound_service/services/schedule_service.dart';

Track tk(int id, {String? localPath}) => Track(
      id: id,
      title: 'T$id',
      artist: 'A',
      url: 'https://x/$id',
      duration: 100,
      localPath: localPath,
    );

List<int> ids(List<Track> l) => l.map((t) => t.id).toList();

void main() {
  test('состав не изменился — кэш не трогаем', () {
    final cached = [tk(3), tk(1), tk(2)];
    expect(ScheduleService.syncShuffledTracks(cached, [tk(1), tk(2), tk(3)]),
        isNull);
  });

  test('добавленные на сервере треки попадают в список (случай 28.12)', () {
    final cached = [for (var i = 1; i <= 37; i++) tk(i)];
    final current = [
      ...[for (var i = 1; i <= 37; i++) tk(i)],
      tk(90998), tk(90999), tk(63645), tk(63682),
    ];
    final synced = ScheduleService.syncShuffledTracks(cached, current)!;
    expect(synced.length, 41);
    expect(ids(synced).toSet(), ids(current).toSet());
    // Порядок уже перемешанных сохраняется, новые — в конце.
    expect(ids(synced).take(37), ids(cached));
  });

  test('удалённые с сервера треки убираются, localPath оставшихся цел', () {
    final cached = [tk(2, localPath: '/c/2.mp3'), tk(1), tk(3)];
    final synced =
        ScheduleService.syncShuffledTracks(cached, [tk(1), tk(2)])!;
    expect(ids(synced), [2, 1]);
    expect(synced.first.localPath, '/c/2.mp3');
  });
}
