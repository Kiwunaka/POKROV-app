import 'dart:async';

import 'package:flutter/services.dart';

final class PokrovAcquisitionLinks {
  PokrovAcquisitionLinks({
    MethodChannel channel = const MethodChannel(
      'space.pokrov/acquisition-links',
    ),
  }) : _channel = channel {
    _controller = StreamController<Uri>.broadcast(onListen: () {
      final pending = _pendingUri;
      _pendingUri = null;
      if (pending != null) _controller.add(pending);
    });
  }

  final MethodChannel _channel;
  late final StreamController<Uri> _controller;
  Uri? _pendingUri;

  Stream<Uri> get stream => _controller.stream;

  Future<String?> televisionPlatform() =>
      _channel.invokeMethod<String>('getTelevisionPlatform');

  Future<Uri?> start() async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'uriChanged') {
        final uri = tryParse(call.arguments);
        if (uri != null && !_controller.isClosed) {
          if (_controller.hasListener) {
            _controller.add(uri);
          } else {
            // main awaits startup services before the shell subscribes.
            _pendingUri = uri;
          }
        }
      }
    });
    try {
      return tryParse(await _channel.invokeMethod<String>('getInitialUri'));
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    _pendingUri = null;
    await _controller.close();
  }

  static Uri? tryParse(Object? value) {
    // All supported payloads are URL-safe ASCII. Invalid UTF-8 escapes can
    // pass Uri.tryParse and throw when the shell reads queryParametersAll.
    if (value is! String ||
        value.length > 512 ||
        value.contains('%') ||
        value.trim() != value) {
      return null;
    }
    // A plain launch only foregrounds the existing window. It must not
    // replace a pending install or trigger an account action.
    if (!value.startsWith('pokrov://acquisition/continue?') &&
        !value.startsWith('pokrov://pair?') &&
        !value.startsWith('pokrov://pair/?') &&
        !value.startsWith('pokrov://renew?') &&
        !value.startsWith('pokrov://renew/?') &&
        !value.startsWith('https://app.pokrov.space/device-link/#')) {
      return null;
    }
    return Uri.tryParse(value);
  }
}
