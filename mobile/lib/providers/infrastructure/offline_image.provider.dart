import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/utils/image_url_builder.dart';
import 'package:logging/logging.dart';
import 'package:openapi/api.dart' show AssetMediaSize;

final offlineImageServiceProvider = Provider((ref) => OfflineImageService(ref.watch(driftProvider)));

/// Progress of the current or last [OfflineImageService.downloadAll] run, for the settings page.
typedef OfflineDownloadProgress = ({int done, int total, bool running, String? stoppedBecause});

/// Saves the thumbnail (and optionally preview) of every remote asset into the native offline store.
/// The native loader then serves them without the network; see OfflineImageStore.kt.
class OfflineImageService {
  final Drift _db;
  static final _log = Logger('OfflineImageService');

  static final progress = ValueNotifier<OfflineDownloadProgress?>(null);

  // Parallel downloads; the native fetcher queues the rest.
  static const _workers = 4;

  // Stop after this many failures in a row: the server is gone, no point hammering it.
  static const _maxConsecutiveFailures = 20;

  OfflineImageService(this._db);

  static bool get isRunning => progress.value?.running ?? false;

  /// 0 = off, 1 = thumbnails, 2 = thumbnails and previews. Safe to call repeatedly; only one run at a time.
  Future<void> downloadAll(int mode) async {
    if (mode == 0 || isRunning) {
      return;
    }
    progress.value = (done: 0, total: 0, running: true, stoppedBecause: null);
    final stopwatch = Stopwatch()..start();
    var done = 0;
    var total = 0;
    String? stoppedBecause;
    try {
      final t = _db.remoteAssetEntity;
      final query = _db.selectOnly(t)
        ..addColumns([t.id, t.thumbHash, t.createdAt])
        ..where(t.deletedAt.isNull() & t.visibility.isInValues([AssetVisibility.timeline, AssetVisibility.archive]))
        // Newest first: under a size limit the store fills with the most recent photos, then stops.
        ..orderBy([OrderingTerm.desc(t.createdAt)]);
      final assets = [
        for (final row in await query.get())
          (row.read(t.id)!, row.read(t.thumbHash) ?? '', row.read(t.createdAt)!.millisecondsSinceEpoch),
      ];

      final pruned = await remoteImageApi.pruneOfflineStore([for (final a in assets) a.$1]);

      // Same URLs the timeline and viewer build, so the native store keys match.
      // The photo's date is its eviction score: newer photos outlast older ones under the limit.
      final urls = [
        for (final (id, thumbhash, date) in assets) ...[
          (getThumbnailUrlForRemoteId(id, thumbhash: thumbhash), date),
          if (mode == 2) (getThumbnailUrlForRemoteId(id, type: AssetMediaSize.preview, thumbhash: thumbhash), date),
        ],
      ];
      total = urls.length;

      final queue = urls.iterator;
      var failures = 0;
      var failed = 0;
      Future<void> worker() async {
        while (stoppedBecause == null && queue.moveNext()) {
          try {
            final (url, score) = queue.current;
            await remoteImageApi.prefetchOffline(url, score);
            failures = 0;
          } catch (e) {
            failed++;
            if (e.toString().contains('LIMIT_REACHED')) {
              // Everything after this is older, so it wouldn't fit either.
              stoppedBecause = 'Storage limit reached';
            } else if (e.toString().contains('LOW_STORAGE')) {
              stoppedBecause = 'Phone storage is full';
            } else if (++failures >= _maxConsecutiveFailures) {
              stoppedBecause = 'Server unreachable';
            }
          }
          done++;
          if (done % 25 == 0 || done == total) {
            progress.value = (done: done, total: total, running: true, stoppedBecause: null);
          }
        }
      }

      await Future.wait(List.generate(_workers, (_) => worker()));
      _log.info(
        'Offline images: $done/$total checked, $failed failed, $pruned pruned in ${stopwatch.elapsed.inSeconds}s'
        '${stoppedBecause != null ? ' (stopped: $stoppedBecause)' : ''}',
      );
    } catch (e, s) {
      stoppedBecause = 'Failed: $e';
      _log.warning('Offline image download failed', e, s);
    } finally {
      progress.value = (done: done, total: total, running: false, stoppedBecause: stoppedBecause);
    }
  }
}
