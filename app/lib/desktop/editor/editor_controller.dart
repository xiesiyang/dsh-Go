import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../window.dart';
import 'editor_workbench.dart';

// Unlike a conversation panel this provider lives for the entire app. Hiding
// the panel or changing the active Host must not discard unsaved buffers.
final editorControllerProvider = Provider<EditorController>((ref) {
  final controller = EditorController();
  DesktopWindow.instance.confirmEditorExit = controller.confirmExit;
  ref.onDispose(() {
    DesktopWindow.instance.confirmEditorExit = null;
    controller.dispose();
  });
  return controller;
});

typedef _Key = (RemoteHostSession, String);

class EditorController {
  EditorController([this._launch = EditorWorkbench.start]) {
    _channel.setMethodCallHandler(_event);
  }

  static const _channel = MethodChannel('dsh/editor');
  final EditorLauncher _launch;
  final _opening = <_Key, Future<void>>{};
  final _active = <_Key, EditorWorkbench>{};
  final _windows = <String, EditorWorkbench>{};
  bool _disposed = false;

  Future<void> open(
    RemoteHostSession session, {
    required String sessionKey,
    required String title,
    required String confirmClose,
    required String disconnected,
  }) {
    final key = (session, sessionKey);
    return _opening.putIfAbsent(
      key,
      () => _show(key, {'title': title, 'confirmClose': confirmClose, 'disconnected': disconnected}).whenComplete(() {
        _opening.remove(key);
      }),
    );
  }

  Future<void> _show(_Key key, Map<String, String> labels) async {
    try {
      final existing = _active[key];
      if (existing != null && !existing.editor.isClosed) {
        return await _invoke('focus', existing);
      }
      final page = await _launch(key.$1, sessionKey: key.$2);
      final id = page.editor.profileId;
      try {
        if (_disposed || page.editor.isClosed) throw const EditorException('EDITOR_CLOSED');
        _windows[id] = page;
        _active[key] = page;
        unawaited(
          page.editor.closed.then((_) {
            if (_active[key] == page) _active.remove(key);
            if (_windows.containsKey(id)) _invoke('disconnected', page).ignore();
          }),
        );
        await _channel.invokeMethod<void>('open', {...labels, 'profileId': id, 'url': page.url});
      } on Object {
        if (_active[key] == page) _active.remove(key);
        _windows.remove(id);
        await page.close();
        rethrow;
      }
    } on EditorException {
      rethrow;
    } on RemoteRpcException catch (error) {
      throw EditorException(error.isTransportClosed ? 'CONNECTION_NOT_FOUND' : error.code);
    } on PlatformException catch (error) {
      throw EditorException(error.code);
    } on Object {
      throw const EditorException('EDITOR_WINDOW_FAILED');
    }
  }

  Future<void> _invoke(String method, EditorWorkbench page) =>
      _channel.invokeMethod<void>(method, {'profileId': page.editor.profileId});

  Future<void> _event(MethodCall call) async {
    if (call.method != 'closed') throw MissingPluginException();
    final page = _windows.remove(call.arguments);
    if (page != null) await page.close();
  }

  Future<bool> confirmExit() async {
    if (_windows.isEmpty && _opening.isEmpty) return true;
    try {
      return await _channel.invokeMethod<bool>('closeAll') == true;
    } on Object {
      // Missing acknowledgement cannot be treated as permission to discard.
      return false;
    }
  }

  void dispose() {
    _disposed = true;
    _channel.setMethodCallHandler(null);
    for (final page in _windows.values) {
      _invoke('dispose', page).ignore();
      page.close().ignore();
    }
    _windows.clear();
    _active.clear();
  }
}
