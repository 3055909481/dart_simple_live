import 'dart:async';
import 'dart:io';

import 'package:simple_live_core/simple_live_core.dart';

void main(List<String> arguments) async {
  CoreLog.enableLog = false;
  if (arguments.isEmpty) {
    printHelp();
    return;
  }

  var action = arguments.first.toLowerCase().replaceAll("-", "");
  if (action == "h") {
    printHelp();
    return;
  }
  if (arguments.length < 2) {
    print("错误的参数");
    printHelp();
    return;
  }
  var url = arguments[1];
  if (url.isEmpty) {
    print("[URL]不能为空");
    printHelp();
    return;
  }
  if (action == "i") {
    await printInfo(url);
  } else if (action == "d") {
    await printDanmaku(url);
  } else {
    print("未知指令:$action");
    printHelp();
  }
}

void printHelp() {
  print("-i [URL] ：获取直播间信息及播放直链");
  print("-d [URL] ：持续输出直播间弹幕");
}

Future printInfo(String url) async {
  var urlInfo = await parseUrl(url);
  LiveSite site = urlInfo.first;
  var id = urlInfo.last;
  var detail = await site.getRoomDetail(roomId: id);
  print("来源：${site.name}");
  print("房间号：${detail.roomId}");
  print("房间标题：${detail.title}");
  print("直播用户：${detail.userName}");
  print("人气值：${detail.online}");
  print("状态：${(detail.status ? "直播中" : "未开播")}");
  if (detail.status) {
    print("可用清晰度：");
    var quality = await site.getPlayQualites(detail: detail);
    if (quality.isEmpty) {
      print("暂无可用清晰度");
      return;
    }

    for (int i = 0; i < quality.length; i++) {
      print("【${i + 1}】${quality[i].quality}");
    }
    print("请输入【】内数字，获取对应清晰度的直链");
    var input = stdin.readLineSync() ?? "";
    var index = int.tryParse(input) ?? 0;
    if (index > 0 && index <= quality.length) {
      print("正在获取直链...");
      var url =
          await site.getPlayUrls(detail: detail, quality: quality[index - 1]);
      for (int i = 0; i < url.urls.length; i++) {
        print("线路${i + 1}:\r\n${url.urls[i]}");
      }
    } else {
      print("无效的清晰度编号");
    }
  }
}

Future printDanmaku(String url) async {
  var urlInfo = await parseUrl(url);
  LiveSite site = urlInfo.first;
  var id = urlInfo.last;
  var detail = await site.getRoomDetail(roomId: id);
  print("来源：${site.name}");
  print("房间号：${detail.roomId}");
  print("房间标题：${detail.title}");
  print("直播用户：${detail.userName}");
  print("状态：${(detail.status ? "直播中" : "未开播")}");
  var danmaku = site.getDanmaku();
  danmaku.onMessage = (LiveMessage e) {
    if (e.type == LiveMessageType.online) {
      print("-----人气值：${e.data}-----");
    } else if (e.type == LiveMessageType.chat) {
      print("${e.userName}：${e.message}");
    }
  };
  final done = Completer<void>();
  danmaku.onClose = (String e) {
    print(e);
    if (!done.isCompleted) {
      done.complete();
    }
  };
  StreamSubscription<ProcessSignal>? sigSub;
  try {
    sigSub = ProcessSignal.sigint.watch().listen((_) async {
      await danmaku.stop();
      if (!done.isCompleted) {
        done.complete();
      }
    });
  } catch (_) {}

  print("【开始获取弹幕】");
  await danmaku.start(detail.danmakuData);
  await done.future;
  await sigSub?.cancel();
}

const int _maxParseDepth = 3;

Future<List> parseUrl(String url) async {
  var parsed = LiveUrlParser.parse(url);
  if (parsed == null) {
    throw Exception("链接解析失败");
  }
  var depth = 0;
  while (parsed.isShortLink) {
    if (depth >= _maxParseDepth) {
      throw Exception("链接解析失败");
    }
    final location = await _resolveLocation(parsed.uri);
    parsed = location == null ? null : LiveUrlParser.parse(location);
    if (parsed == null) {
      throw Exception("链接解析失败");
    }
    depth++;
  }
  if (parsed.roomId.isEmpty) {
    throw Exception("链接解析失败");
  }
  switch (parsed.siteId) {
    case LiveUrlParser.siteBilibili:
      return [BiliBiliSite(), parsed.roomId];
    case LiveUrlParser.siteDouyu:
      return [DouyuSite(), parsed.roomId];
    case LiveUrlParser.siteHuya:
      return [HuyaSite(), parsed.roomId];
    case LiveUrlParser.siteDouyin:
      return [DouyinSite(), parsed.roomId];
    case LiveUrlParser.siteKuaishou:
      return [KuaishouSite(), parsed.roomId];
    case LiveUrlParser.siteStripchat:
      return [StripchatSite(), parsed.roomId];
  }
  throw Exception("链接解析失败");
}

Future<String?> _resolveLocation(Uri uri) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    final response = await request.close();
    if (!response.isRedirect) {
      return null;
    }
    final location = response.headers.value(HttpHeaders.locationHeader);
    return location == null ? null : uri.resolve(location).toString();
  } catch (e) {
    return null;
  } finally {
    client.close();
  }
}
