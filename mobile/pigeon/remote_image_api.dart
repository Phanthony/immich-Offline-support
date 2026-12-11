import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/platform/remote_image_api.g.dart',
    swiftOut: 'ios/Runner/Images/RemoteImages.g.swift',
    swiftOptions: SwiftOptions(includeErrorClass: false),
    kotlinOut: 'android/app/src/main/kotlin/app/alextran/immich/images/RemoteImages.g.kt',
    kotlinOptions: KotlinOptions(package: 'app.alextran.immich.images', includeErrorClass: false),
    dartOptions: DartOptions(),
    dartPackageName: 'immich_mobile',
  ),
)
@HostApi()
abstract class RemoteImageApi {
  /// Width and height are the physical decode size, or null for the source size.
  @async
  Map<String, int>? requestImage(
    String url, {
    required int requestId,
    required bool preferEncoded,
    int? width,
    int? height,
  });

  void cancelRequest(int requestId);

  void releaseHeldImage();

  @async
  int clearCache();

  /// 0 = off, 1 = thumbnails, 2 = thumbnails and previews.
  void setOfflineMode(int mode);

  /// Maximum bytes the offline store may use; 0 = no limit.
  void setOfflineLimit(int bytes);

  /// Saves the thumbnail/preview at [url] to the offline store if missing. True if stored.
  /// [score] (ms since epoch, normally the photo's date) decides eviction order under the limit.
  /// Fails with LIMIT_REACHED or LOW_STORAGE when it can't be stored.
  @async
  bool prefetchOffline(String url, int score);

  @async
  int offlineStoreSize();

  /// Most the offline store could grow to: free space on the phone plus what the store already uses.
  @async
  int offlineCapacity();

  @async
  int clearOfflineStore();

  /// Deletes stored images of assets not in [keepAssetIds]. Returns the number of files deleted.
  @async
  int pruneOfflineStore(List<String> keepAssetIds);
}
