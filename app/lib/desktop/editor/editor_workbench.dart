import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dsh_remote/dsh_remote.dart';

const _commit = '5333c1dd678257d8b3d71cbd683e0923ad2d3d0d';
const _main = 'out/vs/workbench/workbench.web.main.internal';
const _workerFrame = 'out/vs/workbench/services/extensions/worker/webWorkerExtensionHostIframe.html';
const _mainHash = 'a4958f89fa9b9df6d1feaa9be3bd806fce5c28668e5e961139395bb3b651c8b6';

typedef EditorLauncher = Future<EditorWorkbench> Function(RemoteHostSession session, {required String sessionKey});

String _secret() {
  final random = Random.secure();
  return base64Url.encode(List.generate(32, (_) => random.nextInt(256))).replaceAll('=', '');
}

/// Per-window origin. Static resources come from the installed bundle only;
/// the separate EditorSession port accepts only ticketed WebSocket upgrades.
class EditorWorkbench {
  EditorWorkbench._(this.editor, this._server, this._shell, this._web);

  final EditorSession editor;
  final HttpServer _server;
  final String _shell, _web;
  final String _launch = _secret(), _access = _secret();
  bool _started = false;
  String get _origin => 'http://127.0.0.1:${_server.port}';
  String get url => '$_origin/#$_launch';

  static Future<EditorWorkbench> start(
    RemoteHostSession session, {
    required String sessionKey,
    Directory? dataRoot,
  }) async {
    dataRoot ??= Directory.fromUri(File(Platform.resolvedExecutable).parent.uri.resolve('data/'));
    final shell = Directory.fromUri(dataRoot.uri.resolve('editor/'));
    final web = Directory.fromUri(dataRoot.uri.resolve('vscode-web/'));
    final String shellPath, webPath;
    try {
      shellPath = await shell.resolveSymbolicLinks();
      webPath = await web.resolveSymbolicLinks();
      for (final path in const [
        'editor/index.html',
        'editor/boot.js',
        'editor/guard/package.json',
        'editor/guard/extension.js',
        'vscode-web/$_workerFrame',
        'vscode-web/out/nls.messages.js',
        'vscode-web/$_main.css',
        'vscode-web/out/vs/editor/common/services/editorWebWorkerMain.js',
        'vscode-web/out/vs/workbench/api/worker/extensionHostWorkerMain.js',
      ]) {
        if (!await File.fromUri(dataRoot.uri.resolve(path)).exists()) {
          throw const EditorException('EDITOR_NOT_INSTALLED');
        }
      }
      // The OSS Web package.json does not carry a commit. Pin the actual
      // entry module, not a version string supplied by the remote endpoint.
      final main = File.fromUri(web.uri.resolve('$_main.js'));
      // Hashing the 50 MiB workbench must not compete with chat rendering.
      final digest = await Isolate.run(() => sha256.bind(main.openRead()).single);
      if (digest.toString() != _mainHash) {
        throw const EditorException('EDITOR_LOCAL_VERSION_MISMATCH');
      }
    } on FileSystemException {
      throw const EditorException('EDITOR_NOT_INSTALLED');
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final editor = await EditorSession.open(
        session,
        sessionKey: sessionKey,
        origin: 'http://127.0.0.1:${server.port}',
        commit: _commit,
      );
      final page = EditorWorkbench._(editor, server, shellPath, webPath);
      server.listen(page._handle, onError: (Object _) => page.close().ignore());
      return page;
    } on Object {
      await server.close(force: true);
      rethrow;
    }
  }

  Future<void> close() async {
    await Future.wait([_server.close(force: true), editor.close()]);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      // Only the pinned OSS worker iframe needs its own inline loader and
      // CommonJS evaluation. Do not grant either to the host document.
      final policy = request.uri.path == '/$_workerFrame'
          ? "'unsafe-eval' 'sha256-daEgfo2VIXpx2Np71KqCCbkeQwv+68vPrx54XRcbdcs='"
          : "'wasm-unsafe-eval'";
      response.headers
        ..set('Cache-Control', 'no-store')
        ..set('Referrer-Policy', 'no-referrer')
        ..set('X-Content-Type-Options', 'nosniff')
        ..set('Cross-Origin-Resource-Policy', 'same-origin')
        ..set(
          'Content-Security-Policy',
          "default-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'self'; "
              "form-action 'none'; script-src 'self' $policy blob:; style-src 'self' 'unsafe-inline'; "
              "img-src 'self' data: blob:; font-src 'self' data:; worker-src 'self' blob:; "
              "connect-src 'self' ws://${editor.authority} blob: data:",
        );
      response.statusCode = HttpStatus.forbidden;
      final uri = request.uri;
      if (request.headers.value('host') != '127.0.0.1:${_server.port}' || uri.hasAuthority || uri.hasFragment) return;
      if (request.method == 'POST') {
        if (request.headers.value('origin') != _origin || editor.isClosed || uri.hasQuery) return;
        final authorization = request.headers.value('authorization');
        final Map<String, String> data;
        if (uri.path == '/bootstrap' && !_started && authorization == 'Bearer $_launch') {
          _started = true;
          data = {
            'authority': editor.authority,
            'folder': editor.folder,
            'token': editor.connectionToken,
            'access': _access,
          };
        } else if (uri.path == '/ticket' && _started && authorization == 'Bearer $_access') {
          data = {'ticket': editor.issueTicket()};
        } else {
          return;
        }
        response.statusCode = HttpStatus.ok;
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode(data));
        return;
      }
      if (request.method != 'GET') return;
      final parts = uri.path == '/' ? ['index.html'] : uri.pathSegments;
      if (parts.isEmpty || parts.any((s) => s.isEmpty || s == '.' || s == '..' || s.contains(RegExp(r'[\\/:\x00]')))) {
        return;
      }
      final root = switch (parts.first) {
        'out' || 'extensions' || 'node_modules' => _web,
        'index.html' || 'boot.js' || 'guard' => _shell,
        _ => null,
      };
      if (root == null) return;
      response.statusCode = HttpStatus.notFound;
      final file = File([root, ...parts].join(Platform.pathSeparator));
      if (!await file.exists()) return;
      final resolved = await file.resolveSymbolicLinks();
      if (!resolved.startsWith('$root${Platform.pathSeparator}')) return;
      response.statusCode = HttpStatus.ok;
      response.headers.set('Content-Type', _types[parts.last.split('.').last] ?? 'application/octet-stream');
      await response.addStream(File(resolved).openRead());
    } on Object {
      // A dropped WebView or malformed header must not escape the request.
      if (response.statusCode != HttpStatus.ok) response.persistentConnection = false;
    } finally {
      await response.close().catchError((Object _) {});
    }
  }

  static const _types = {
    'html': 'text/html; charset=utf-8',
    'js': 'text/javascript; charset=utf-8',
    'mjs': 'text/javascript; charset=utf-8',
    'css': 'text/css',
    'json': 'application/json',
    'wasm': 'application/wasm',
    'svg': 'image/svg+xml',
    'png': 'image/png',
    'jpg': 'image/jpeg',
    'gif': 'image/gif',
    'woff': 'font/woff',
    'woff2': 'font/woff2',
    'ttf': 'font/ttf',
  };
}
