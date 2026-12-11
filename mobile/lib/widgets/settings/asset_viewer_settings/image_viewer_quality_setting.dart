import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/providers/app_settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/offline_image.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_ui/immich_ui.dart';

class ImageViewerQualitySetting extends HookConsumerWidget {
  const ImageViewerQualitySetting({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isOriginal = useState(ref.watch(appConfigProvider).image.loadOriginal);
    useValueChanged<bool, void>(isOriginal.value, (_, _) {
      unawaited(ref.read(settingsProvider).write(.imageLoadOriginal, isOriginal.value));
    });

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SettingGroupTitle(
          title: context.t.photos,
          icon: Icons.image_outlined,
          subtitle: context.t.setting_image_viewer_help,
        ),
        SettingsSwitchListTile(
          valueNotifier: isOriginal,
          title: context.t.setting_image_viewer_original_title,
          subtitle: context.t.setting_image_viewer_original_subtitle,
          onChanged: (_) => ref.invalidate(appSettingsServiceProvider),
        ),
        const _OfflineImagesSetting(),
      ],
    );
  }
}

// ponytail: English-only strings; this is a personal build, add i18n keys if it ever goes upstream.
class _OfflineImagesSetting extends HookConsumerWidget {
  const _OfflineImagesSetting();

  static const _labels = ['Off', 'Thumbnails', 'Thumbnails and previews'];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = useState(ref.watch(appConfigProvider).image.offlineMode);
    final limitGb = useState(ref.watch(appConfigProvider).image.offlineLimitGb);
    // Live slider position while dragging; applied on release so the store isn't trimmed every notch.
    final dragPosition = useState<int?>(null);
    final sizeBytes = useState<int?>(null);
    final capacityBytes = useState<int?>(null);

    Future<void> refreshSize() async {
      final size = await remoteImageApi.offlineStoreSize();
      final capacity = await remoteImageApi.offlineCapacity();
      if (context.mounted) {
        sizeBytes.value = size;
        capacityBytes.value = capacity;
      }
    }

    final progress = useValueListenable(OfflineImageService.progress);
    final running = progress?.running ?? false;
    // Refresh on open and whenever a download run finishes.
    useEffect(() {
      if (!running) {
        unawaited(refreshSize());
      }
      return null;
    }, [running]);

    Future<void> setMode(int value) async {
      mode.value = value;
      await remoteImageApi.setOfflineMode(value);
      await ref.read(settingsProvider).write(.imageOfflineMode, value);
      ref.invalidate(appSettingsServiceProvider);
      unawaited(ref.read(offlineImageServiceProvider).downloadAll(value));
    }

    Future<void> setLimit(int gb) async {
      limitGb.value = gb;
      // Lowering trims the store natively (oldest-scored first); raising lets the next run fill more.
      await remoteImageApi.setOfflineLimit(gb * 1024 * 1024 * 1024);
      await ref.read(settingsProvider).write(.imageOfflineLimitGb, gb);
      ref.invalidate(appSettingsServiceProvider);
      unawaited(ref.read(offlineImageServiceProvider).downloadAll(mode.value));
    }

    Future<void> clear() async {
      await remoteImageApi.clearOfflineStore();
      await refreshSize();
    }

    final size = sizeBytes.value;
    return Column(
      children: [
        ListTile(
          title: const Text('Keep offline copies'),
          subtitle: const Text(
            'Save every photo on this phone so it can be viewed without a connection. '
            'Downloads automatically when the app opens.',
          ),
          trailing: DropdownButton<int>(
            value: mode.value,
            items: [for (var i = 0; i < _labels.length; i++) DropdownMenuItem(value: i, child: Text(_labels[i]))],
            onChanged: (value) {
              if (value != null) {
                unawaited(setMode(value));
              }
            },
          ),
        ),
        if (mode.value != 0)
          Builder(
            builder: (context) {
              // Slider runs from 1 GB to everything the store could use. The far end saves 0 ("all
              // available"), which keeps following the phone's free space as it changes.
              final maxGb = (capacityBytes.value ?? 0) ~/ (1024 * 1024 * 1024);
              if (maxGb < 2) {
                return ListTile(
                  title: const Text('Storage limit'),
                  subtitle: Text(capacityBytes.value == null ? '…' : 'Not enough free space on this phone'),
                );
              }
              final saved = limitGb.value == 0 ? maxGb : limitGb.value.clamp(1, maxGb);
              final position = dragPosition.value ?? saved;
              final overCapacity = dragPosition.value == null && limitGb.value > maxGb;
              final label = overCapacity
                  // Saved limit no longer fits: the store tops out at what's free, evicting oldest first.
                  ? '${limitGb.value} GB (only $maxGb GB available)'
                  : position == maxGb
                  ? 'All available ($maxGb GB)'
                  : '$position GB';
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ListTile(
                    title: Text('Storage limit: $label'),
                    subtitle: const Text(
                      'Keeps the newest photos. Opening an older photo saves it too, '
                      'removing the oldest saved photos to make room.',
                    ),
                  ),
                  Slider(
                    value: position.toDouble(),
                    min: 1,
                    max: maxGb.toDouble(),
                    divisions: maxGb - 1,
                    label: label,
                    onChanged: (value) => dragPosition.value = value.round(),
                    onChangeEnd: (value) {
                      dragPosition.value = null;
                      final gb = value.round();
                      unawaited(setLimit(gb >= maxGb ? 0 : gb));
                    },
                  ),
                ],
              );
            },
          ),
        if (mode.value != 0)
          ListTile(
            title: const Text('Download all now'),
            subtitle: Text(_progressText(progress)),
            trailing: running
                ? const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2))
                : IconButton(
                    icon: const Icon(Icons.download_rounded),
                    onPressed: () => unawaited(ref.read(offlineImageServiceProvider).downloadAll(mode.value)),
                  ),
          ),
        ListTile(
          title: const Text('Offline storage used'),
          subtitle: Text(size == null ? '…' : '${(size / (1024 * 1024)).toStringAsFixed(1)} MB'),
          trailing: TextButton(onPressed: size == 0 || running ? null : clear, child: const Text('Clear')),
        ),
      ],
    );
  }

  static String _progressText(OfflineDownloadProgress? p) {
    if (p == null) {
      return 'Also runs automatically each time the app opens.';
    }
    if (p.running) {
      return p.total == 0 ? 'Preparing…' : 'Downloading ${p.done} / ${p.total}';
    }
    if (p.stoppedBecause != null) {
      return 'Stopped at ${p.done} / ${p.total}: ${p.stoppedBecause}';
    }
    return 'Up to date (${p.total} checked)';
  }
}
