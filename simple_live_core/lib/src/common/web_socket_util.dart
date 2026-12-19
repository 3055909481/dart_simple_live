import 'dart:async';
import 'dart:math';

import 'package:web_socket_channel/io.dart';

enum SocketStatus { connected, failed, closed }

class WebScoketUtils {
  SocketStatus status = SocketStatus.closed;

  /// 链接
  final String url;

  /// 备用链接
  final String? backupUrl;

  /// 备用链接列表
  final List<String> backupUrls;

  /// 心跳时间
  final int heartBeatTime;

  /// 接收到信息
  final Function(dynamic)? onMessage;

  /// 连接关闭
  final Function(String msg)? onClose;

  /// 尝试重连
  final Function()? onReconnect;

  /// 准备就绪
  final Function()? onReady;

  /// 心跳
  final Function()? onHeartBeat;

  /// 请求头
  Map<String, dynamic>? headers;

  /// 单个候选地址的连接超时时间。
  final Duration connectTimeout;

  /// 是否随机化候选地址顺序。
  final bool shuffleUrls;

  /// 每轮最多尝试的候选地址数量，null 表示全部尝试。
  final int? maxConnectAttempts;

  /// 连接断开后的重连间隔。
  final Duration reconnectDelay;

  WebScoketUtils({
    required this.url,
    required this.heartBeatTime,
    this.onMessage,
    this.onClose,
    this.onReconnect,
    this.onReady,
    this.onHeartBeat,
    this.headers,
    this.backupUrl,
    this.backupUrls = const [],
    this.connectTimeout = const Duration(seconds: 10),
    this.shuffleUrls = false,
    this.maxConnectAttempts,
    this.reconnectDelay = const Duration(seconds: 5),
  });
  IOWebSocketChannel? webSocket;
  Timer? heartBeatTimer;

  /// 重连次数
  int reconnectTime = 0;
  Timer? reconnectTimer;

  /// 最大重连次数
  int maxReconnectTime = 5;

  StreamSubscription<dynamic>? streamSubscription;

  bool _manualClosed = true;
  int _connectGen = 0;

  List<String> get _connectUrls {
    final urls = <String>[url];
    if (backupUrl != null && backupUrl!.isNotEmpty) {
      urls.add(backupUrl!);
    }
    urls.addAll(backupUrls.where((url) => url.isNotEmpty));
    return urls.toSet().toList();
  }

  /// Exposes the de-duplicated candidate order for diagnostics and tests.
  List<String> get connectUrls => List.unmodifiable(_connectUrls);

  void connect({bool retry = false, bool isReconnect = false}) async {
    final gen = ++_connectGen;
    _manualClosed = false;
    reconnectTimer?.cancel();
    reconnectTimer = null;
    streamSubscription?.cancel();
    streamSubscription = null;
    heartBeatTimer?.cancel();
    heartBeatTimer = null;
    final previousSocket = webSocket;
    webSocket = null;
    if (previousSocket != null) {
      try {
        await previousSocket.sink.close();
      } catch (_) {}
    }
    if (gen != _connectGen || _manualClosed) {
      return;
    }
    final urls = _connectUrls.toList();
    if (shuffleUrls) {
      urls.shuffle(Random());
    }
    final candidates = retry && urls.length > 1 ? urls.skip(1).toList() : urls;
    final limitedUrls = maxConnectAttempts == null
        ? candidates
        : candidates.take(maxConnectAttempts!).toList();
    Object? lastError;
    StackTrace? lastStackTrace;
    for (final wsurl in limitedUrls) {
      if (gen != _connectGen || _manualClosed) {
        return;
      }
      IOWebSocketChannel? candidate;
      try {
        candidate = IOWebSocketChannel.connect(
          wsurl,
          connectTimeout: connectTimeout,
          headers: headers,
        );
        webSocket = candidate;

        await candidate.ready;
        if (gen != _connectGen || _manualClosed) {
          try {
            candidate.sink.close();
          } catch (_) {}
          if (identical(webSocket, candidate)) {
            webSocket = null;
          }
          return;
        }
        ready();
        return;
      } catch (e, s) {
        lastError = e;
        lastStackTrace = s;
        try {
          await candidate?.sink.close();
        } catch (_) {}
        if (identical(webSocket, candidate)) {
          webSocket = null;
        }
      }
    }
    if (gen == _connectGen && !_manualClosed) {
      if (isReconnect && reconnectTime < maxReconnectTime) {
        onReconnect?.call();
        reconnect();
      } else {
        onError(lastError ?? "WebSocket connection failed", lastStackTrace);
      }
    }
  }

  /// 连接完成
  void ready() {
    status = SocketStatus.connected;

    heartBeatTimer?.cancel();

    streamSubscription = webSocket?.stream.listen(
      (data) => receiveMessage(data),
      onError: (e, s) => onError(e, s),
      onDone: onDone,
    );

    onReady?.call();
    initHeartBeat();
  }

  void initHeartBeat() {
    heartBeatTimer = Timer.periodic(Duration(milliseconds: heartBeatTime), (
      timer,
    ) {
      onHeartBeat?.call();
    });
  }

  void receiveMessage(dynamic data) {
    //接受到一条信息才算重连成功
    reconnectTime = 0;
    onMessage?.call(data);
  }

  void onError(e, s) {
    heartBeatTimer?.cancel();
    heartBeatTimer = null;
    streamSubscription?.cancel();
    streamSubscription = null;
    status = SocketStatus.failed;
    onClose?.call(e.toString());
  }

  void onDone() {
    heartBeatTimer?.cancel();
    heartBeatTimer = null;
    streamSubscription?.cancel();
    streamSubscription = null;
    if (_manualClosed || status != SocketStatus.connected) {
      return;
    }
    onReconnect?.call();
    reconnect();
  }

  void sendMessage(dynamic message) {
    if (status == SocketStatus.connected) {
      webSocket?.sink.add(message);
    }
  }

  void close() {
    _manualClosed = true;
    _connectGen++;
    status = SocketStatus.closed;

    streamSubscription?.cancel();
    streamSubscription = null;

    reconnectTimer?.cancel();
    reconnectTimer = null;

    webSocket?.sink.close();
    webSocket = null;

    heartBeatTimer?.cancel();
    heartBeatTimer = null;
  }

  void reconnect() {
    if (_manualClosed || reconnectTimer != null) {
      return;
    }
    status = SocketStatus.closed;
    if (reconnectTime < maxReconnectTime) {
      reconnectTime++;
      reconnectTimer = Timer(reconnectDelay, () {
        reconnectTimer = null;
        connect(isReconnect: true);
      });
    } else {
      onClose?.call("重连超过最大次数，与服务器断开连接");
      reconnectTimer?.cancel();
      reconnectTimer = null;
      close();
      return;
    }
  }
}
