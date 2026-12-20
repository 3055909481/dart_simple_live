import 'dart:convert';

import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/common/platform_identity.dart';
import 'package:simple_live_core/src/common/stripchat_mouflon.dart';
import 'package:simple_live_core/src/common/stripchat_proxy.dart';
import 'package:simple_live_core/src/danmaku/stripchat_danmaku.dart';
import 'package:simple_live_core/src/stripchat_categories.dart';

/// Stripchat 站点实现。
///
/// 数据接口为站点公开的 `api/front` 前端接口：
/// - 列表/分类：`GET /api/front/models?primaryTag=<tag>&limit=&offset=`
/// - 详情：模型主页 `https://stripchat.com/<username>` 内嵌的
///   `window.__PRELOADED_STATE__`（该站未开放单模型 JSON 接口）
/// - 播放：CDN master playlist 经本地 Mouflon 解密代理重写后播放（见 stripchat_proxy.dart）
///
/// 该站接口对请求头较敏感，统一带浏览器 UA + Referer + Accept。
class StripchatSite implements LiveSite {
  static const String _baseUrl = "https://stripchat.com";

  /// 超低时延开关（由 App 侧设置注入）。
  /// 开启后代理解输出小窗口 playlist（低缓冲、低延迟）。
  static bool lowLatencyEnabled = false;

  static final Map<String, String> _headers = {
    "User-Agent": PlatformIdentity.stripchatUserAgent,
    "Accept": "application/json, text/plain, */*",
    "Accept-Language": "en-US,en;q=0.9",
    "Referer": "$_baseUrl/",
    "Origin": _baseUrl,
  };

  /// 登录 Cookie（由 App 层账号服务注入），用于访问需登录的内容。
  String cookie = "";

  /// 带 Cookie 的请求头。
  Map<String, String> get requestHeaders {
    final headers = Map<String, String>.from(_headers);
    if (cookie.trim().isNotEmpty) headers["Cookie"] = cookie.trim();
    return headers;
  }

  /// primaryTag 是具有实际意义的分类维度。
  /// 站点 tag 接口未开放，这里按公开前端已知的取值内置。
  static final List<LiveSubCategory> _primaryTags = [
    LiveSubCategory(id: "girls", name: "女主播", parentId: "recommend"),
    LiveSubCategory(id: "men", name: "男主播", parentId: "recommend"),
    LiveSubCategory(id: "couples", name: "情侣", parentId: "recommend"),
    LiveSubCategory(id: "trans", name: "跨性别", parentId: "recommend"),
  ];

  /// 搜索缓存：按关键词缓存一定时间内拉到的全量模型，避免逐页重复请求。
  final Map<String, _SearchCache> _searchCache = {};

  @override
  String id = "stripchat";

  @override
  String name = "Stripchat";

  @override
  LiveDanmaku getDanmaku() => StripchatDanmaku();

  Future<dynamic> _getJson(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? extraHeaders,
  }) {
    final headers = requestHeaders;
    if (extraHeaders != null) {
      headers.addAll(extraHeaders);
    }
    return HttpClient.instance.getJson(
      "$_baseUrl$path",
      queryParameters: queryParameters,
      header: headers,
    );
  }

  Future<String> _getText(String path) {
    return HttpClient.instance.getText(
      "$_baseUrl$path",
      header: requestHeaders,
    );
  }

  @override
  Future<List<LiveCategory>> getCategores() async {
    // 一级分类为 4 个 primaryTag，子分类为侧边栏细分（国家/体型/玩法等）。
    // 子分类 id 形如 "girls/chinese"，getCategoryRooms 据此解析分类页。
    final children = StripchatCategories.all
        .map(
          (c) => LiveSubCategory(
            id: "girls/${c.slug}",
            name: c.name,
            parentId: "girls",
          ),
        )
        .toList();
    return [
      LiveCategory(
        id: "girls",
        name: "女主播",
        children: children,
      ),
      LiveCategory(id: "men", name: "男主播", children: const []),
      LiveCategory(id: "couples", name: "情侣", children: const []),
      LiveCategory(id: "trans", name: "跨性别", children: const []),
    ];
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    return _fetchModels(primaryTag: "girls", page: page);
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    final id = category.id;
    // 细分分类 id 形如 "girls/chinese"：解析分类页 SSR 数据。
    if (id.contains('/')) {
      return _fetchCategoryPage(id, page: page);
    }
    // 主分类 id 即 primaryTag（girls/men/couples/trans）。
    return _fetchModels(primaryTag: id, page: page);
  }

  /// 解析分类页 HTML 里的 __PRELOADED_STATE__.tagPage.models。
  /// 分类页只有第一页数据（约 37 个主播），不支持 offset 分页。
  Future<LiveCategoryResult> _fetchCategoryPage(
    String tagUrl, {
    int page = 1,
  }) async {
    if (page > 1) {
      return LiveCategoryResult(items: [], hasMore: false);
    }
    final html = await HttpClient.instance.getText(
      "$_baseUrl/$tagUrl",
      header: requestHeaders,
    );
    final state = _extractPreloadedState(html);
    if (state == null || state["tagPage"] is! Map) {
      throw CoreError("Stripchat 分类数据解析失败");
    }
    final tagPage = state["tagPage"] as Map;
    final models = tagPage["models"] as List? ?? const <dynamic>[];
    final items = models
        .map(_parseRoomItem)
        .whereType<LiveRoomItem>()
        .toList();
    return LiveCategoryResult(items: items, hasMore: false);
  }

  /// 统一的分页模型列表解析。
  Future<LiveCategoryResult> _fetchModels({
    required String primaryTag,
    int page = 1,
  }) async {
    const pageSize = 30;
    final offset = (page - 1) * pageSize;
    final result = await _getJson(
      "/api/front/models",
      queryParameters: {
        "limit": pageSize,
        "offset": offset,
        "primaryTag": primaryTag,
      },
    );

    if (result is! Map || result["models"] is! List) {
      throw CoreError("Stripchat 列表数据结构变更，请稍后重试");
    }

    final models = result["models"] as List;
    final items = <LiveRoomItem>[];
    for (final item in models) {
      final room = _parseRoomItem(item);
      if (room != null) {
        items.add(room);
      }
    }

    final total = (result["filteredCount"] ?? result["totalCount"] ?? 0);
    final totalInt = total is int ? total : int.tryParse("$total") ?? 0;
    return LiveCategoryResult(
      hasMore: offset + models.length < totalInt,
      items: items,
    );
  }

  LiveRoomItem? _parseRoomItem(dynamic item) {
    if (item is! Map) {
      return null;
    }
    final username = item["username"]?.toString() ?? "";
    if (username.isEmpty) {
      return null;
    }
    final topic = _firstNonEmptyString([
      item["topic"],
      item["groupShowTopic"],
    ]);
    final viewers = item["viewersCount"] ?? 0;
    return LiveRoomItem(
      roomId: username,
      title: topic.isEmpty ? username : topic,
      cover: _firstNonEmptyString([
        item["previewUrlThumbSmall"],
        item["previewUrl"],
        item["avatarUrl"],
      ]),
      userName: username,
      online: int.tryParse("$viewers") ?? 0,
    );
  }

  String _firstNonEmptyString(List<dynamic> values) {
    for (final value in values) {
      final text = value?.toString() ?? "";
      if (text.isNotEmpty) {
        return text;
      }
    }
    return "";
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    // 弹幕令牌（一次获取，两个构造路径共用）。失败不影响播放。
    Map<String, String>? wsToken;
    try {
      wsToken = await _fetchDanmakuToken();
    } catch (_) {
      wsToken = null;
    }

    // 优先解析模型主页内嵌的 SSR 状态：一次请求即可拿到用户名、头像、
    // 直播状态、streamName 与清晰度，且不受列表接口的 limit 上限影响。
    final html = await _getText("/$roomId");
    final state = _extractPreloadedState(html);
    if (state != null) {
      final viewCam = state["viewCam"];
      if (viewCam is Map && viewCam["isModelNotFounded"] != true) {
        return _detailFromPageState(state, roomId, wsToken);
      }
    }

    // 页面结构变更时，退回到列表接口按 username 查找。
    final cached = await _findModelInList(roomId);
    if (cached != null) {
      return _detailFromModel(cached, wsToken);
    }
    throw CoreError("Stripchat 房间数据解析失败，请稍后重试");
  }

  /// 组装弹幕参数；token/modelId 缺失时返回 null（静默降级）。
  StripchatDanmakuArgs? _danmakuArgs(
    String modelId,
    String roomUrl,
    Map<String, String>? wsToken,
  ) {
    if (modelId.isEmpty ||
        wsToken == null ||
        (wsToken['url'] ?? '').isEmpty ||
        (wsToken['token'] ?? '').isEmpty) {
      return null;
    }
    return StripchatDanmakuArgs(
      modelId: modelId,
      websocketUrl: wsToken['url']!,
      token: wsToken['token']!,
      roomUrl: roomUrl,
    );
  }

  /// 从 initial-dynamic 接口获取 WebSocket JWT/URL。
  Future<Map<String, String>?> _fetchDanmakuToken() async {
    final result = await _getJson(
      "/api/front/v3/config/initial-dynamic",
      queryParameters: {'requestPath': '/'},
    );
    if (result is! Map) return null;
    final dynamicState = result["initialDynamic"];
    if (dynamicState is! Map) return null;
    final ws = dynamicState["websocket"];
    if (ws is! Map) return null;
    return {
      'url': ws["url"]?.toString() ?? '',
      'token': ws["token"]?.toString() ?? '',
    };
  }

  /// 在若干页列表数据中查找指定 username，并缓存结果供详情/状态复用。
  Future<Map<String, dynamic>?> _findModelInList(String username) async {
    // 站点列表接口 limit 上限为 80，超过会返回 400 invalid 'limit' value。
    const pageSize = 60;
    const maxPages = 5;
    final lowerName = username.toLowerCase();

    for (final tag in _primaryTags) {
      for (var page = 0; page < maxPages; page += 1) {
        final result = await _getJson(
          "/api/front/models",
          queryParameters: {
            "limit": pageSize,
            "offset": page * pageSize,
            "primaryTag": tag.id,
          },
        );
        if (result is! Map || result["models"] is! List) {
          break;
        }
        for (final item in result["models"]) {
          if (item is! Map) {
            continue;
          }
          final name = item["username"]?.toString().toLowerCase() ?? "";
          if (name == lowerName) {
            return Map<String, dynamic>.from(item);
          }
        }
        final total = result["filteredCount"] ?? 0;
        final totalInt = total is int ? total : int.tryParse("$total") ?? 0;
        if ((page + 1) * pageSize >= totalInt) {
          break;
        }
      }
    }
    return null;
  }

  LiveRoomDetail _detailFromModel(
    Map<String, dynamic> model,
    Map<String, String>? wsToken,
  ) {
    final username = model["username"]?.toString() ?? "";
    final modelId = model["id"]?.toString() ?? "";
    final streamName = _resolveStreamName(model);
    final isLive = _parseIsLive(model["isLive"]) ||
        _parseIsLive(model["isOnline"]);
    final presets = _parsePresets(model["presets"]);
    final topic = _firstNonEmptyString([
      model["topic"],
      model["groupShowTopic"],
    ]);
    final viewers = model["viewersCount"] ?? 0;

    return LiveRoomDetail(
      roomId: username,
      title: topic.isEmpty ? username : topic,
      cover: _firstNonEmptyString([
        model["previewUrlThumbSmall"],
        model["previewUrl"],
        model["avatarUrl"],
      ]),
      userName: username,
      userAvatar: model["avatarUrl"]?.toString() ?? "",
      online: int.tryParse("$viewers") ?? 0,
      introduction: topic.isEmpty ? null : topic,
      status: isLive,
      url: "$_baseUrl/$username",
      data: StripchatRoomData(
        streamName: streamName,
        presets: presets,
        hlsPlaylist: model["hlsPlaylist"]?.toString(),
        modelId: modelId,
      ),
      danmakuData: _danmakuArgs(modelId, "$_baseUrl/$username", wsToken),
    );
  }

  LiveRoomDetail _detailFromPageState(
    Map<String, dynamic> state,
    String roomId,
    Map<String, String>? wsToken,
  ) {
    final viewCam = state["viewCam"];
    final viewCamBase = state["viewCamBase"];
    final model = viewCam is Map ? viewCam["model"] : null;
    final modelMap = model is Map ? model : <dynamic, dynamic>{};

    final username = modelMap["username"]?.toString() ?? roomId;
    final streamName = _resolveStreamNameFromState(viewCam, viewCamBase);
    final topic = viewCam is Map ? viewCam["topic"]?.toString() : null;
    final avatar = modelMap["avatarUrl"]?.toString() ?? "";
    // 多路径判断 isLive；不能用 streamName 兜底——下播后 streamName 常残留旧值。
    final isLive = _resolveIsLiveFromState(state, viewCam, modelMap);

    List<String> presets = const [];
    if (viewCamBase is Map) {
      final settings = viewCamBase["broadcastSettings"];
      if (settings is Map) {
        presets = _parsePresets(settings["presets"]);
      }
    }

    return LiveRoomDetail(
      roomId: username,
      title: _firstNonEmptyString([topic, username]),
      cover: avatar,
      userName: username,
      userAvatar: avatar,
      online: 0,
      introduction: topic,
      status: isLive,
      url: "$_baseUrl/$username",
      data: StripchatRoomData(
        streamName: streamName,
        presets: presets,
        modelId: _extractModelId(state, roomId),
      ),
      danmakuData: _danmakuArgs(
        _extractModelId(state, roomId),
        "$_baseUrl/$username",
        wsToken,
      ),
    );
  }

  /// 解析 isLive，兼容 bool / int / string 多种类型。
  static bool _parseIsLive(dynamic value) {
    if (value == null) return false;
    if (value is bool) return value;
    if (value is int) return value == 1;
    final text = value.toString().trim().toLowerCase();
    return text == 'true' || text == '1';
  }

  /// 多路径判断直播状态（兼容新旧 SSR 结构 + broadcast）。
  ///
  /// 关键：明确的下播信号（status=off/idle、showMode=private）优先于
  /// isLive/streamName——下播后页面常残留 isLive 或 streamName 旧值，
  /// 不能只看这些字段，否则下播房间会被误判为开播。
  static bool _resolveIsLiveFromState(
    Map<String, dynamic> state,
    dynamic viewCam,
    Map<dynamic, dynamic> modelMap,
  ) {
    Map<String, dynamic>? asMap(Object? value) =>
        value is Map ? Map<String, dynamic>.from(value) : null;

    final vc = asMap(viewCam) ?? <String, dynamic>{};
    final model = asMap(vc["model"]) ?? <String, dynamic>{};
    final cam = asMap(vc["cam"]) ?? <String, dynamic>{};
    final camUser = asMap(cam["user"]) ?? <String, dynamic>{};
    final camUserInner = asMap(camUser["user"]) ?? <String, dynamic>{};
    final broadcast = asMap(vc["broadcast"]) ?? <String, dynamic>{};
    final broadcastItem = asMap(broadcast["item"]) ?? <String, dynamic>{};
    final viewCamBase = asMap(state["viewCamBase"]) ?? <String, dynamic>{};
    final baseModel = asMap(viewCamBase["model"]) ?? <String, dynamic>{};
    final show = asMap(cam["show"]) ?? <String, dynamic>{};

    // 1) 明确下播状态：优先判定。
    final statuses = [
      modelMap["status"],
      model["status"],
      camUserInner["status"],
      camUser["status"],
      cam["status"],
      vc["status"],
      broadcastItem["status"],
      broadcast["status"],
      viewCamBase["status"],
      state["status"],
    ];
    for (final value in statuses) {
      final status = value?.toString().trim().toLowerCase() ?? '';
      if (status == 'off' || status == 'idle' || status == 'private' ||
          status == 'p2p' || status == 'spy') {
        return false;
      }
    }
    final showMode = show["mode"]?.toString().trim().toLowerCase() ?? '';
    if (showMode == 'private' || showMode == 'virtualprivate' ||
        showMode == 'spy') {
      return false;
    }

    // 2) 活跃的公开 broadcast（broadcast.status=public + 有效 streamName）。
    //    这是"正在对外播放"的最可靠信号。
    final broadcastStatus =
        broadcastItem["status"]?.toString().trim().toLowerCase() ?? '';
    final broadcastStreamName =
        broadcastItem["streamName"]?.toString().trim() ?? '';
    if (broadcastStatus == 'public' && broadcastStreamName.isNotEmpty) {
      return true;
    }

    // 3) 明确的 isLive 信号（任一路径为 true）。
    for (final value in [
      modelMap["isLive"],
      model["isLive"],
      camUserInner["isLive"],
      camUser["isLive"],
      vc["isLive"],
      broadcastItem["isLive"],
      baseModel["isLive"],
    ]) {
      if (_parseIsLive(value)) return true;
    }
    return false;
  }

  /// 从 SSR 状态里提取主播数字 ID（兼容新旧页面结构）。
  static String _extractModelId(Map<String, dynamic> state, String roomId) {
    Map<String, dynamic>? asMap(Object? value) =>
        value is Map ? Map<String, dynamic>.from(value) : null;

    final viewCam = asMap(state["viewCam"]) ?? <String, dynamic>{};
    final viewCamBase = asMap(state["viewCamBase"]) ?? <String, dynamic>{};
    final model = asMap(viewCam["model"]) ?? <String, dynamic>{};
    final cam = asMap(viewCam["cam"]) ?? <String, dynamic>{};
    final camUser = asMap(cam["user"]) ?? <String, dynamic>{};
    final camUserInner = asMap(camUser["user"]) ?? <String, dynamic>{};

    final candidates = <Object?>[
      viewCamBase["modelId"],
      viewCam["modelId"],
      viewCam["userId"],
      model["id"],
      model["modelId"],
      camUserInner["id"],
      camUser["id"],
    ];
    for (final value in candidates) {
      if (value == null) continue;
      final text = value.toString();
      if (text.isNotEmpty && text != '0' && RegExp(r'^\d+$').hasMatch(text)) {
        return text;
      }
    }
    return "";
  }

  /// 提取页面内嵌的 window.__PRELOADED_STATE__ JSON。
  Map<String, dynamic>? _extractPreloadedState(String html) {
    const marker = "window.__PRELOADED_STATE__";
    final start = html.indexOf(marker);
    if (start < 0) {
      return null;
    }
    final braceStart = html.indexOf("{", start);
    if (braceStart < 0) {
      return null;
    }

    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = braceStart; i < html.length; i += 1) {
      final char = html[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (char == "\\") {
          escaped = true;
        } else if (char == '"') {
          inString = false;
        }
        continue;
      }
      if (char == '"') {
        inString = true;
      } else if (char == "{") {
        depth += 1;
      } else if (char == "}") {
        depth -= 1;
        if (depth == 0) {
          final jsonText = html.substring(braceStart, i + 1);
          try {
            final decoded = json.decode(jsonText);
            return decoded is Map<String, dynamic> ? decoded : null;
          } catch (_) {
            return null;
          }
        }
      }
    }
    return null;
  }

  String _resolveStreamName(Map<String, dynamic> model) {
    final streamName = model["streamName"]?.toString() ?? "";
    if (streamName.isNotEmpty) {
      return streamName;
    }
    final id = model["id"]?.toString() ?? "";
    if (id.isNotEmpty) {
      return id;
    }
    final hls = model["hlsPlaylist"]?.toString() ?? "";
    return _streamNameFromHls(hls);
  }

  String _resolveStreamNameFromState(dynamic viewCam, dynamic viewCamBase) {
    if (viewCam is Map) {
      final name = viewCam["streamName"]?.toString() ?? "";
      if (name.isNotEmpty) {
        return name;
      }
    }
    if (viewCamBase is Map) {
      final model = viewCamBase["model"];
      if (model is Map) {
        final name = model["streamName"]?.toString() ?? "";
        if (name.isNotEmpty) {
          return name;
        }
      }
    }
    return "";
  }

  /// 从 hlsPlaylist 中反推 streamName：
  /// .../hls/<streamName>/master/<streamName>_<preset>.m3u8
  String _streamNameFromHls(String hls) {
    if (hls.isEmpty) {
      return "";
    }
    final uri = Uri.tryParse(hls);
    if (uri == null) {
      return "";
    }
    final segments = uri.pathSegments;
    final hlsIndex = segments.indexOf("hls");
    if (hlsIndex >= 0 && hlsIndex + 1 < segments.length) {
      return segments[hlsIndex + 1];
    }
    return "";
  }

  /// presets 形如 ["480p", "240p", "160p_blurred"]。
  List<String> _parsePresets(dynamic value) {
    if (value is! List) {
      return const [];
    }
    return value
        .map((e) => e?.toString() ?? "")
        .where((e) => e.isNotEmpty)
        .toList();
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    final data = detail.data;
    if (data is! StripchatRoomData || data.streamName.isEmpty) {
      return const [];
    }

    // 请求 CDN master playlist，解析出带 pkey 的所有清晰度变体。
    // 直接拼接的 edge-hls 地址对匿名请求只会返回广告流。
    StripchatMouflon.ensureKeysRefreshed();
    // 切换房间/清晰度时清空历史分片缓存，避免混入上一个流的分片。
    StripchatMouflon.clearSegmentCache();
    final resolved = await _resolveMaster(data.streamName);
    if (resolved == null || resolved.variants.isEmpty) {
      return const [];
    }

    final qualities = <LivePlayQuality>[];
    // App 的「最高/最低」偏好按列表索引选择（index 0 = 最高，末尾 = 最低）。
    // 固定清晰度必须从高到低排在前面，保证「默认最高」选到真正的最高画质。
    for (final variant in resolved.variants) {
      final label = variant.height > 0
          ? "${variant.name} ${variant.height}P"
          : variant.name;
      qualities.add(
        LivePlayQuality(
          quality: label,
          data: StripchatQualityData(
            streamUrl: StripchatMouflon.appendPkey(
              variant.url,
              resolved.pkey,
            ),
          ),
          sort: variant.height,
        ),
      );
    }
    return qualities;
  }

  /// 请求多个 CDN TLD 的 _auto.m3u8，解析出 pkey 与所有变体。
  Future<({String pkey, List<MasterVariant> variants})?> _resolveMaster(
    String modelId,
  ) async {
    // .media 后缀在国内网络可直连，优先尝试；其余作为兜底。
    const tlds = [
      "doppiocdn.media",
      "doppiocdn.com",
      "doppiocdn.org",
      "doppiocdn.net",
      "doppiocdn.live",
    ];
    for (final tld in tlds) {
      try {
        final masterUrl =
            "https://edge-hls.$tld/hls/$modelId/master/${modelId}_auto.m3u8";
        final text = await HttpClient.instance.getText(
          masterUrl,
          header: {
            "User-Agent": PlatformIdentity.stripchatUserAgent,
            "Referer": "$_baseUrl/",
          },
        );
        final parsed = StripchatMouflon.parseMasterVariants(text);
        if (parsed.variants.isEmpty) {
          continue;
        }
        return parsed;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    final data = quality.data;
    if (data is! StripchatQualityData || data.streamUrl.isEmpty) {
      return LivePlayUrl(urls: []);
    }

    // 经过本地解密代理播放真实流。
    // 超低时延是全局开关（不绑定具体清晰度）。
    final proxied = await StripchatProxy.instance.proxyUrlFor(
      data.streamUrl,
      lowLatency: lowLatencyEnabled,
    );
    return LivePlayUrl(urls: [proxied], headers: requestHeaders);
  }

  /// 免登录批量查询（按用户名）公开 models 列表的状态。
  ///
  /// 局限：只覆盖列表内的主播，冷门/离线房间查不到——调用方对未命中的
  /// roomId 必须回退到逐个 getLiveStatus。
  Future<Map<String, LiveBatchStatus>?> batchGetLiveStatus(
    List<String> roomIds,
  ) async {
    if (roomIds.isEmpty) return const {};
    try {
      final lowerToOriginal = <String, String>{
        for (final id in roomIds) id.toLowerCase(): id,
      };
      final wanted = lowerToOriginal.keys.toSet();
      final out = <String, LiveBatchStatus>{};
      // 公开列表每页 80，取前 3 页覆盖面尽量大
      for (int page = 0; page < 3; page++) {
        final result = await _getJson(
          "/api/front/models",
          queryParameters: {"limit": 80, "offset": page * 80},
        );
        final models = result is Map ? result["models"] : null;
        if (models is! List || models.isEmpty) break;
        for (final item in models) {
          if (item is! Map) continue;
          final username = item["username"]?.toString() ?? "";
          final lower = username.toLowerCase();
          if (username.isEmpty || !wanted.contains(lower)) {
            continue;
          }
          final status = LiveBatchStatus(
            isLive: _parseIsLive(item["isLive"] ?? item["isOnline"]),
            title: item["topic"]?.toString(),
            online: int.tryParse("${item["viewersCount"] ?? item["viewers"] ?? 0}"),
          );
          out[username] = status;
          final originalKey = lowerToOriginal[lower];
          if (originalKey != null && originalKey != username) {
            out[originalKey] = status;
          }
        }
        if (wanted.every((k) => out.containsKey(lowerToOriginal[k]))) break;
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    // 直接请求房间页 SSR 状态，与详情页同源；
    // 不再回退 _findModelInList（4 标签 × 5 页 = 20 次请求风暴）。
    final html = await _getText("/$roomId");
    final state = _extractPreloadedState(html);
    if (state == null) {
      return false;
    }
    final viewCam = state["viewCam"];
    if (viewCam is! Map || viewCam["isModelNotFounded"] == true) {
      return false;
    }
    final model = viewCam["model"];
    final modelMap = model is Map ? model : <dynamic, dynamic>{};
    return _resolveIsLiveFromState(state, viewCam, modelMap);
  }

  @override
  Future<LiveTimeInfo?> getLiveTimeInfo({required String roomId}) {
    return Future.value(null);
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
    LiveRoomDetail? detail,
  }) {
    // 该站不提供 SC 查询接口。
    return Future.value(<LiveSuperChatMessage>[]);
  }

  @override
  Future<List<LiveContributionRankItem>> getContributionRank({
    required String roomId,
    LiveRoomDetail? detail,
  }) {
    // 该站不提供贡献榜查询接口。
    return Future.value(<LiveContributionRankItem>[]);
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    final result = await _searchModels(keyword, page: page);
    return LiveSearchRoomResult(
      hasMore: result.hasMore,
      items: result.items.map(_parseRoomItem).whereType<LiveRoomItem>().toList(),
    );
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    final result = await _searchModels(keyword, page: page);
    final items = result.items
        .map(
          (item) => LiveAnchorItem(
            roomId: item["username"]?.toString() ?? "",
            avatar: item["avatarUrl"]?.toString() ?? "",
            userName: item["username"]?.toString() ?? "",
            liveStatus: item["isLive"] == true,
          ),
        )
        .where((item) => item.roomId.isNotEmpty)
        .toList();
    return LiveSearchAnchorResult(hasMore: result.hasMore, items: items);
  }

  Future<_SearchResult> _searchModels(String keyword, {int page = 1}) async {
    const pageSize = 20;
    const scanPages = 8;
    final key = keyword.trim().toLowerCase();
    if (key.isEmpty) {
      return _SearchResult(items: const [], hasMore: false);
    }

    var cache = _searchCache[key];
    if (cache == null ||
        DateTime.now().difference(cache.updatedAt) > const Duration(minutes: 5)) {
      final all = <Map<String, dynamic>>[];
      final tagBatches = await Future.wait(
        _primaryTags.map((tag) async {
          final tagItems = <Map<String, dynamic>>[];
          for (var p = 0; p < scanPages; p += 1) {
            final result = await _getJson(
              "/api/front/models",
              queryParameters: {
                "limit": 60,
                "offset": p * 60,
                "primaryTag": tag.id,
              },
            );
            if (result is! Map || result["models"] is! List) {
              break;
            }
            for (final item in result["models"]) {
              if (item is Map) {
                tagItems.add(Map<String, dynamic>.from(item));
              }
            }
            final total = result["filteredCount"] ?? 0;
            final totalInt = total is int ? total : int.tryParse("$total") ?? 0;
            if ((p + 1) * 60 >= totalInt) {
              break;
            }
          }
          return tagItems;
        }),
      );
      for (final items in tagBatches) {
        all.addAll(items);
      }
      final matched = all.where((item) {
        final username = item["username"]?.toString().toLowerCase() ?? "";
        final topic = item["topic"]?.toString().toLowerCase() ?? "";
        return username.contains(key) || topic.contains(key);
      }).toList();
      cache = _SearchCache(matched);
      _searchCache[key] = cache;
      if (_searchCache.length > 20) {
        _searchCache.remove(_searchCache.keys.first);
      }
    }

    final items = cache.items;
    final start = (page - 1) * pageSize;
    if (start >= items.length) {
      return _SearchResult(items: const [], hasMore: false);
    }
    final end = (start + pageSize) < items.length ? start + pageSize : items.length;
    return _SearchResult(
      items: items.sublist(start, end),
      hasMore: end < items.length,
    );
  }
}

class _SearchCache {
  final List<Map<String, dynamic>> items;
  final DateTime updatedAt = DateTime.now();

  _SearchCache(this.items);
}

class _SearchResult {
  final List<Map<String, dynamic>> items;
  final bool hasMore;

  _SearchResult({required this.items, required this.hasMore});
}

/// 房间弹幕/播放所需的附加数据。
class StripchatRoomData {
  final String streamName;
  final List<String> presets;
  final String? hlsPlaylist;

  /// 主播数字 ID（弹幕订阅频道需要）。
  final String modelId;

  StripchatRoomData({
    required this.streamName,
    this.presets = const [],
    this.hlsPlaylist,
    this.modelId = "",
  });

  @override
  String toString() {
    return json.encode({
      "streamName": streamName,
      "presets": presets,
      "hlsPlaylist": hlsPlaylist,
      "modelId": modelId,
    });
  }
}

/// 单个清晰度的播放参数。
class StripchatQualityData {
  /// 带 pkey 的真实变体 m3u8 地址（交给本地解密代理）。
  final String streamUrl;

  StripchatQualityData({required this.streamUrl});

  @override
  String toString() {
    return json.encode({"streamUrl": streamUrl});
  }
}
