import 'package:flutter/foundation.dart';
import 'package:freezed_annotation/freezed_annotation.dart';

part 'image_config.freezed.dart';

@freezed
abstract class ImageConfig with _$ImageConfig {
  const factory ImageConfig({
    @Default(false) bool preferRemote,
    @Default(false) bool loadOriginal,

    /// 0 = off, 1 = thumbnails, 2 = thumbnails and previews.
    @Default(0) int offlineMode,

    /// Offline store size limit in GB; 0 = no limit.
    @Default(0) int offlineLimitGb,
  }) = _ImageConfig;
}
