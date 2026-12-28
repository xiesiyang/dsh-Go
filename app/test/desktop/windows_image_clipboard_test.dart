import 'dart:typed_data';

import 'package:dsh_app/clipboard/windows_image_clipboard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;

void main() {
  test('builds a bottom-up 32-bit CF_DIB from a PNG', () {
    final source = image.Image(width: 2, height: 2, numChannels: 4);
    source.setPixelRgba(0, 0, 255, 0, 0, 255);
    source.setPixelRgba(1, 0, 0, 255, 0, 255);
    source.setPixelRgba(0, 1, 0, 0, 255, 255);
    source.setPixelRgba(1, 1, 255, 255, 255, 255);

    final dib = buildClipboardDib(image.encodePng(source));
    expect(dib.length, 40 + 2 * 2 * 4);
    final header = ByteData.sublistView(dib, 0, 40);
    expect(header.getUint32(0, Endian.little), 40);
    expect(header.getInt32(4, Endian.little), 2);
    expect(header.getInt32(8, Endian.little), 2);
    expect(header.getUint16(12, Endian.little), 1);
    expect(header.getUint16(14, Endian.little), 32);
    expect(header.getUint32(16, Endian.little), 0);
    expect(header.getUint32(20, Endian.little), 16);
    expect(dib.sublist(40, 44), [255, 0, 0, 255], reason: 'bottom-left blue, BGR');
    expect(dib.sublist(44, 48), [255, 255, 255, 255], reason: 'bottom-right white');
    expect(dib.sublist(48, 52), [0, 0, 255, 255], reason: 'top-left red, BGR');
    expect(dib.sublist(52, 56), [0, 255, 0, 255], reason: 'top-right green');
  });

  test('rejects bytes that are not a PNG', () {
    expect(() => buildClipboardDib(Uint8List.fromList([1, 2, 3])), throwsFormatException);
  });
}
