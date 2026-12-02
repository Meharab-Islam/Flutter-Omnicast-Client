import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Opens a WebSocket on native platforms. [pingInterval] makes `dart:io` send WebSocket ping frames and close the
/// socket when the peer does not answer in time, which detects a half-open connection (Wi-Fi to cellular handoff,
/// a NAT that dropped the mapping) without any application message.
WebSocketChannel connectWebSocket(Uri uri, {Duration? pingInterval}) =>
    IOWebSocketChannel.connect(uri, pingInterval: pingInterval);
