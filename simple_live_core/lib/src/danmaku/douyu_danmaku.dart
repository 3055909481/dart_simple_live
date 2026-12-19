import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/web_socket_util.dart';

import '../common/binary_writer.dart';

class DouyuDanmaku implements LiveDanmaku {
  @override
  int heartbeatTime = 45 * 1000;

  @override
  Function(LiveMessage msg)? onMessage;
  @override
  Function(String msg)? onClose;
  @override
  Function()? onReady;
  String serverUrl = "wss://danmuproxy.douyu.com:8501";

  static List<String> get serverUrls => List<String>.generate(
    6,
    (index) => "wss://danmuproxy.douyu.com:${8501 + index}",
  );

  WebScoketUtils? webScoketUtils;

  @override
  Future start(dynamic args) async {
    webScoketUtils?.close();
    webScoketUtils = null;
    webScoketUtils = WebScoketUtils(
      url: serverUrl,
      backupUrls: serverUrls.where((url) => url != serverUrl).toList(),
      shuffleUrls: true,
      maxConnectAttempts: 5,
      connectTimeout: const Duration(seconds: 3),
      reconnectDelay: const Duration(seconds: 5),
      heartBeatTime: heartbeatTime,
      onMessage: (e) {
        decodeMessage(e);
      },
      onReady: () {
        onReady?.call();
        joinRoom(args);
      },
      onHeartBeat: () {
        heartbeat();
      },
      onReconnect: () {
        onClose?.call("与服务器断开连接，正在尝试重连");
      },
      onClose: (e) {
        CoreLog.w("[DouyuDanmaku] 弹幕连接失败：$e");
        onClose?.call("服务器连接失败$e");
      },
    );
    webScoketUtils?.connect();
  }

  void joinRoom(roomId) {
    webScoketUtils?.sendMessage(
      serializeDouyu("type@=loginreq/roomid@=$roomId/"),
    );
    webScoketUtils?.sendMessage(
      serializeDouyu("type@=joingroup/rid@=$roomId/gid@=-9999/"),
    );
  }

  @override
  void heartbeat() {
    var data = serializeDouyu("type@=mrkl/");
    webScoketUtils?.sendMessage(data);
  }

  @override
  Future stop() async {
    onMessage = null;
    onClose = null;
    onReady = null;
    webScoketUtils?.close();
    webScoketUtils = null;
  }

  void decodeMessage(List<int> data) {
    try {
      for (final result in deserializeDouyuAll(data)) {
        var jsonData = sttToJObject(result);

        var type = jsonData["type"]?.toString();
        //斗鱼好像不会返回人气值
        if (type == "chatmsg") {
          // 屏蔽阴间弹幕
          if (jsonData["dms"] == null) {
            continue;
          }
          var col = int.tryParse(jsonData["col"].toString()) ?? 0;
          var liveMsg = LiveMessage(
            type: LiveMessageType.chat,
            userName: jsonData["nn"].toString(),
            message: jsonData["txt"].toString(),
            color: getColor(col),
          );

          onMessage?.call(liveMsg);
        }
      }
    } catch (e) {
      CoreLog.error(e);
    }
  }

  List<int> serializeDouyu(String body) {
    try {
      const int clientSendToServer = 689;
      const int encrypted = 0;
      const int reserved = 0;

      List<int> buffer = utf8.encode(body);
      final packetLength = 4 + 4 + buffer.length + 1;

      var writer = BinaryWriter([]);
      writer.writeInt(packetLength, 4, endian: Endian.little);
      writer.writeInt(packetLength, 4, endian: Endian.little);
      writer.writeInt(clientSendToServer, 2, endian: Endian.little);
      writer.writeInt(encrypted, 1, endian: Endian.little);
      writer.writeInt(reserved, 1, endian: Endian.little);
      writer.writeBytes(buffer);
      writer.writeInt(0, 1, endian: Endian.little);
      return writer.buffer;
    } catch (e) {
      CoreLog.error(e);
      return [];
    }
  }

  List<String> deserializeDouyuAll(List<int> buffer) {
    final results = <String>[];
    final bytes = buffer is Uint8List ? buffer : Uint8List.fromList(buffer);
    final view = ByteData.sublistView(bytes);
    var offset = 0;
    while (offset + 12 <= bytes.length) {
      final fullMsgLength = view.getInt32(offset, Endian.little);
      if (fullMsgLength < 9 || offset + 4 + fullMsgLength > bytes.length) {
        break;
      }
      final bodyLength = fullMsgLength - 9;
      final bodyStart = offset + 12;
      final bodyEnd = bodyStart + bodyLength;
      if (bodyEnd > bytes.length) {
        break;
      }
      try {
        results.add(
          utf8.decode(
            Uint8List.sublistView(bytes, bodyStart, bodyEnd),
            allowMalformed: true,
          ),
        );
      } catch (e) {
        CoreLog.error(e);
      }
      offset += 4 + fullMsgLength;
    }
    return results;
  }

  String? deserializeDouyu(List<int> buffer) {
    final all = deserializeDouyuAll(buffer);
    return all.isEmpty ? null : all.first;
  }

  //辣鸡STT
  dynamic sttToJObject(String str) {
    if (str.contains("//")) {
      var result = [];
      for (var field in str.split("//")) {
        if (field.isEmpty) {
          continue;
        }
        result.add(sttToJObject(field));
      }
      return result;
    }
    if (str.contains("@=")) {
      var result = {};
      for (var field in str.split('/')) {
        if (field.isEmpty) {
          continue;
        }
        var tokens = field.split("@=");
        var k = tokens[0];
        var v = unscapeSlashAt(tokens[1]);
        result[k] = sttToJObject(v);
      }
      return result;
    } else if (str.contains("@A=")) {
      return sttToJObject(unscapeSlashAt(str));
    } else {
      return unscapeSlashAt(str);
    }
  }

  String unscapeSlashAt(String str) {
    return str.replaceAll("@S", "/").replaceAll("@A", "@");
  }

  LiveMessageColor getColor(int type) {
    switch (type) {
      case 1:
        return LiveMessageColor(255, 0, 0);
      case 2:
        return LiveMessageColor(30, 135, 240);
      case 3:
        return LiveMessageColor(122, 200, 75);
      case 4:
        return LiveMessageColor(255, 127, 0);
      case 5:
        return LiveMessageColor(155, 57, 244);
      case 6:
        return LiveMessageColor(255, 105, 180);
      default:
        return LiveMessageColor.white;
    }
  }
}
