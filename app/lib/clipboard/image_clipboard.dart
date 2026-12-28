import 'dart:typed_data';

abstract interface class ImageClipboard {
  bool get supported;

  Future<void> copy(Uint8List png);
}

final class UnsupportedImageClipboard implements ImageClipboard {
  const UnsupportedImageClipboard();

  @override
  bool get supported => false;

  @override
  Future<void> copy(Uint8List png) => throw UnsupportedError('Image clipboard is not supported on this platform');
}
