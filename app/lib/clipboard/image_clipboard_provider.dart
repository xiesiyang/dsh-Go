import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/android_features.dart' show operatingSystemProvider;
import 'image_clipboard.dart';
import 'windows_image_clipboard.dart';

final imageClipboardProvider = Provider<ImageClipboard>((ref) {
  return switch (ref.watch(operatingSystemProvider)) {
    'windows' => const WindowsImageClipboard(),
    _ => const UnsupportedImageClipboard(),
  };
});
