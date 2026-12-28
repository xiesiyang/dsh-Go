import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:image/image.dart' as image;

import 'image_clipboard.dart';

const _cfDib = 8;
const _gmemMoveable = 0x0002;
const _biRgb = 0;
const _dibHeaderBytes = 40;
const _isolateThreshold = 256 * 1024;

_Win32Clipboard? _win32;

final class WindowsImageClipboard implements ImageClipboard {
  const WindowsImageClipboard();

  @override
  bool get supported => Platform.isWindows;

  @override
  Future<void> copy(Uint8List png) async {
    if (!supported) throw UnsupportedError('Image clipboard is only available on Windows');
    final api = _win32 ??= _Win32Clipboard.load();
    final owner = api.activeWindow();
    if (owner == nullptr) throw PlatformException(code: 'clipboard_failed', message: 'No active window');
    final dib = png.length > _isolateThreshold
        ? await Isolate.run(() => buildClipboardDib(png))
        : buildClipboardDib(png);
    final formats = <(int, Uint8List)>[(api.pngFormat, png), (api.imagePngFormat, png), (_cfDib, dib)];
    var opened = false;
    for (var attempt = 0; attempt < 4; attempt++) {
      if (api.open(owner)) {
        opened = true;
        break;
      }
      if (attempt != 3) await Future<void>.delayed(const Duration(milliseconds: 8));
    }
    if (!opened) throw PlatformException(code: 'clipboard_busy', message: 'The Windows clipboard is busy');
    try {
      if (!api.empty()) throw PlatformException(code: 'clipboard_failed', message: 'Could not clear the clipboard');
      var wrote = false;
      for (final (format, bytes) in formats) {
        if (format == 0) continue;
        if (api.setFormat(format, bytes)) wrote = true;
      }
      if (!wrote) throw PlatformException(code: 'clipboard_failed', message: 'Could not write the image');
    } finally {
      api.close();
    }
  }
}

Uint8List buildClipboardDib(Uint8List png) {
  final decoded = image.decodePng(png);
  if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
    throw const FormatException('not a PNG image');
  }
  final width = decoded.width;
  final height = decoded.height;
  final rowBytes = width * 4;
  final pixels = decoded.getBytes(order: image.ChannelOrder.bgra, alpha: 255);
  final dib = Uint8List(_dibHeaderBytes + rowBytes * height);
  final header = ByteData.sublistView(dib, 0, _dibHeaderBytes);
  header
    ..setUint32(0, _dibHeaderBytes, Endian.little)
    ..setInt32(4, width, Endian.little)
    ..setInt32(8, height, Endian.little)
    ..setUint16(12, 1, Endian.little)
    ..setUint16(14, 32, Endian.little)
    ..setUint32(16, _biRgb, Endian.little)
    ..setUint32(20, rowBytes * height, Endian.little)
    ..setInt32(24, 2835, Endian.little)
    ..setInt32(28, 2835, Endian.little)
    ..setUint32(32, 0, Endian.little)
    ..setUint32(36, 0, Endian.little);
  for (var row = 0; row < height; row++) {
    final source = (height - 1 - row) * rowBytes;
    dib.setRange(_dibHeaderBytes + row * rowBytes, _dibHeaderBytes + (row + 1) * rowBytes, pixels, source);
  }
  return dib;
}

final class _Win32Clipboard {
  _Win32Clipboard._({
    required this.activeWindow,
    required this._openClipboard,
    required this._emptyClipboard,
    required this._closeClipboard,
    required this._setClipboardData,
    required this._globalAlloc,
    required this._globalLock,
    required this._globalUnlock,
    required this._globalFree,
    required this._registerClipboardFormat,
  });

  static _Win32Clipboard load() {
    final user32 = DynamicLibrary.open('user32.dll');
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    return _Win32Clipboard._(
      activeWindow: user32.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('GetActiveWindow'),
      openClipboard: user32.lookupFunction<_OpenClipboardC, _OpenClipboardD>('OpenClipboard'),
      emptyClipboard: user32.lookupFunction<_EmptyClipboardC, _EmptyClipboardD>('EmptyClipboard'),
      closeClipboard: user32.lookupFunction<_CloseClipboardC, _CloseClipboardD>('CloseClipboard'),
      setClipboardData: user32.lookupFunction<_SetClipboardDataC, _SetClipboardDataD>('SetClipboardData'),
      registerClipboardFormat: user32.lookupFunction<_RegisterClipboardFormatC, _RegisterClipboardFormatD>(
        'RegisterClipboardFormatW',
      ),
      globalAlloc: kernel32.lookupFunction<_GlobalAllocC, _GlobalAllocD>('GlobalAlloc'),
      globalLock: kernel32.lookupFunction<_GlobalLockC, _GlobalLockD>('GlobalLock'),
      globalUnlock: kernel32.lookupFunction<_GlobalUnlockC, _GlobalUnlockD>('GlobalUnlock'),
      globalFree: kernel32.lookupFunction<_GlobalFreeC, _GlobalFreeD>('GlobalFree'),
    );
  }

  final Pointer<Void> Function() activeWindow;
  final int Function(Pointer<Void>) _openClipboard;
  final int Function() _emptyClipboard;
  final int Function() _closeClipboard;
  final Pointer<Void> Function(int, Pointer<Void>) _setClipboardData;
  final Pointer<Void> Function(int, int) _globalAlloc;
  final Pointer<Void> Function(Pointer<Void>) _globalLock;
  final int Function(Pointer<Void>) _globalUnlock;
  final Pointer<Void> Function(Pointer<Void>) _globalFree;
  final int Function(Pointer<Utf16>) _registerClipboardFormat;

  late final int pngFormat = _register('PNG');
  late final int imagePngFormat = _register('image/png');

  bool open(Pointer<Void> owner) => _openClipboard(owner) != 0;

  bool empty() => _emptyClipboard() != 0;

  void close() => _closeClipboard();

  bool setFormat(int format, Uint8List bytes) {
    final handle = _globalAlloc(_gmemMoveable, bytes.length);
    if (handle == nullptr) return false;
    final data = _globalLock(handle);
    if (data == nullptr) {
      _globalFree(handle);
      return false;
    }
    data.cast<Uint8>().asTypedList(bytes.length).setAll(0, bytes);
    _globalUnlock(handle);
    if (_setClipboardData(format, handle) == nullptr) {
      _globalFree(handle);
      return false;
    }
    return true;
  }

  int _register(String name) {
    final pointer = name.toNativeUtf16();
    try {
      return _registerClipboardFormat(pointer);
    } finally {
      malloc.free(pointer);
    }
  }
}

typedef _OpenClipboardC = Int32 Function(Pointer<Void>);
typedef _OpenClipboardD = int Function(Pointer<Void>);
typedef _EmptyClipboardC = Int32 Function();
typedef _EmptyClipboardD = int Function();
typedef _CloseClipboardC = Int32 Function();
typedef _CloseClipboardD = int Function();
typedef _SetClipboardDataC = Pointer<Void> Function(Uint32, Pointer<Void>);
typedef _SetClipboardDataD = Pointer<Void> Function(int, Pointer<Void>);
typedef _GlobalAllocC = Pointer<Void> Function(Uint32, UintPtr);
typedef _GlobalAllocD = Pointer<Void> Function(int, int);
typedef _GlobalLockC = Pointer<Void> Function(Pointer<Void>);
typedef _GlobalLockD = Pointer<Void> Function(Pointer<Void>);
typedef _GlobalUnlockC = Int32 Function(Pointer<Void>);
typedef _GlobalUnlockD = int Function(Pointer<Void>);
typedef _GlobalFreeC = Pointer<Void> Function(Pointer<Void>);
typedef _GlobalFreeD = Pointer<Void> Function(Pointer<Void>);
typedef _RegisterClipboardFormatC = Uint32 Function(Pointer<Utf16>);
typedef _RegisterClipboardFormatD = int Function(Pointer<Utf16>);
