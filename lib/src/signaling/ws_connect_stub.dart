import 'package:web_socket_channel/web_socket_channel.dart';

/// Opens a WebSocket on platforms without `dart:io` (browsers handle WebSocket ping frames themselves).
WebSocketChannel connectWebSocket(Uri uri, {Duration? pingInterval}) =>
    WebSocketChannel.connect(uri);
