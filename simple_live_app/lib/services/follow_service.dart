import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_app/app/event_bus.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/models/db/follow_user.dart';
import 'package:simple_live_app/models/db/follow_user_tag.dart';
import 'package:simple_live_app/services/bulk_data_import_service.dart';
import 'package:simple_live_app/services/current_room_service.dart';
import 'package:simple_live_app/services/db_service.dart';
import 'package:simple_live_app/services/live_notification_service.dart';
import 'package:simple_live_app/services/local_storage_service.dart';
import 'package:simple_live_core/simple_live_core.dart';

class FollowService extends GetxService {
  static const Duration updateStatusCooldown = Duration(seconds: 30);
  static const Duration refreshProgressCompletionHold = Duration(seconds: 2);
  static const int kDouyinLimitedAutoResumeMaxAttempts = 2;
  static const Duration kDouyinLimitedAutoResumeBaseDelay = Duration(
    seconds: 45,
  );
  static const int kFollowProgressUiBurstThreshold = 500;
  static const String _refreshTaskStateStorageKey =
      LocalStorageService.kFollowRefreshTaskState;
  static const String _refreshTaskTargetsStorageKey =
      LocalStorageService.kFollowRefreshTaskTargets;
  StreamSubscription<dynamic>? subscription;
  static FollowService get instance => Get.find<FollowService>();
  Timer? _eventReloadTimer;

  final StreamController _updatedListController = StreamController.broadcast();
  Stream get updatedListStream => _updatedListController.stream;
  final Set<String> _previewRefreshingKeys = <String>{};

  /// 关注用户列表
  RxList<FollowUser> followList = RxList<FollowUser>();

  /// 直播中的用户列表
  RxList<FollowUser> liveList = RxList<FollowUser>();

  /// 未直播的用户列表
  RxList<FollowUser> notLiveList = RxList<FollowUser>();

  /// 用户自定义的tag
  RxList<FollowUserTag> followTagList = RxList<FollowUserTag>();

  /// 当前tag的用户列表
  RxList<FollowUser> curTagFollowList = RxList<FollowUser>();

  /// 是否正在更新
  var updating = false.obs;
  var refreshProgress = const FollowRefreshProgress.idle().obs;

  Timer? updateTimer;
  Timer? _refreshProgressResetTimer;
  final Set<String> _liveNotifySentIds = <String>{};
  final Set<String> _liveNotifyReadyIds = <String>{};
  int _updateGeneration = 0;
  DateTime? _lastUpdateStatusStartedAt;

  @override
  void onInit() {
    subscription = EventBus.instance.listen(Constant.kUpdateFollow, (p0) {
      _eventReloadTimer?.cancel();
      _eventReloadTimer = Timer(const Duration(milliseconds: 150), () {
        loadData(updateStatus: false);
      });
    });
    _initializeLiveNotificationBaselines();
    if ((Platform.isAndroid || Platform.isIOS) &&
        DBService.instance
            .getFollowList()
            .any((item) => item.isSpecialFollow)) {
      // Ask while the app is available so background/queued refreshes can
      // post a notification without waiting for the next room visit.
      unawaited(LiveNotificationService.requestPermissionIfNeeded());
    }
    initTimer();
    super.onInit();
  }

  void _initializeLiveNotificationBaselines() {
    for (final item in DBService.instance.getFollowList()) {
      if (!item.isSpecialFollow) {
        continue;
      }
      _liveNotifyReadyIds.add(item.id);
      if (item.liveStatus.value == 2) {
        _liveNotifySentIds.add(item.id);
      }
    }
  }

  // 添加标签
  Future<bool> addFollowUserTag(String tag) async {
    final String name = tag.trim();
    if (name.isEmpty) {
      SmartDialog.showToast("标签名不能为空");
      return false;
    }
    // 判断待添加tag是否已存在，存在则return
    if (followTagList.any((item) => item.tag == name)) {
      SmartDialog.showToast("标签名重复，添加失败");
      return false;
    }
    if (name.length > 8) {
      SmartDialog.showToast("标签名长度不能超过8个字符");
      return false;
    }
    FollowUserTag? item = await DBService.instance.addFollowTag(name);
    if (item == null) {
      return false;
    }
    followTagList.add(item);
    return true;
  }

  // 删除标签
  Future<void> delFollowUserTag(FollowUserTag tag) async {
    followTagList.remove(tag);
    await DBService.instance.deleteFollowTag(tag.id);
  }

  // 获取用户自定义标签列表
  void getAllTagList() {
    var list = DBService.instance.getFollowTagList();
    followTagList.assignAll(list);
  }

  // 修改标签
  void updateFollowUserTag(FollowUserTag tag) {
    DBService.instance.updateFollowTag(tag);
    // 查找并修改
    var index = followTagList.indexWhere((oTag) => oTag.id == tag.id);
    if (index >= 0) {
      followTagList[index] = tag;
    }
  }

  // 根据标签筛选数据
  void filterDataByTag(FollowUserTag tag) {
    curTagFollowList.clear();
    // 用一个新的列表来存储需要删除的 userId
    List<String> toRemove = [];
    for (var id in tag.userId) {
      if (followList.any((x) => x.id == id)) {
        // 找到对应的 followUser 添加到 curTagFollowList
        curTagFollowList.add(followList.firstWhere((x) => x.id == id));
      } else {
        // 标记要删除的 id
        toRemove.add(id);
      }
    }
    // 双向确认用户取消关注后标签内是否还有该用户
    // 在遍历结束后统一移除不在 followList 中的 id
    tag.userId.removeWhere((id) => toRemove.contains(id));
    // 更新数据库
    if (toRemove.isNotEmpty) {
      DBService.instance.updateFollowTag(tag);
    }
    curTagFollowList.assignAll(sortFollowUsers(curTagFollowList));
  }

  // 添加关注
  Future<void> addFollow(FollowUser follow) async {
    await DBService.instance.addFollow(follow);
  }

  Future<void> updateSpecialFollow(FollowUser follow, bool value) async {
    follow.isSpecialFollow = value;
    if (value) {
      await LiveNotificationService.requestPermissionIfNeeded();
      if (follow.liveStatus.value != 0) {
        _liveNotifyReadyIds.add(follow.id);
      }
      if (follow.liveStatus.value == 2) {
        _liveNotifySentIds.add(follow.id);
      }
    } else {
      _liveNotifySentIds.remove(follow.id);
    }
    await DBService.instance.addFollow(follow);
    filterData();
  }

  void initTimer() {
    if (AppSettingsController.instance.autoUpdateFollowEnable.value) {
      updateTimer?.cancel();
      updateTimer = Timer.periodic(
        Duration(
            minutes:
                AppSettingsController.instance.autoUpdateFollowDuration.value),
        (timer) {
          Log.logPrint("Update Follow Timer");
          loadData();
        },
      );
    } else {
      updateTimer?.cancel();
    }
  }

  Future<void> loadData({
    bool updateStatus = true,
    bool forceUpdateStatus = false,
  }) async {
    var list = DBService.instance.getFollowList();
    getAllTagList();
    if (list.isEmpty) {
      updating.value = false;
      _resetRefreshProgress();
      followList.assignAll(list);
      return;
    }
    followList.assignAll(list);
    if (updateStatus) {
      unawaited(startUpdateStatus(force: forceUpdateStatus));
    }
  }

  /// 获取关注刷新全局并发上限。
  /// 0 = 自动（各平台独立限流，全局放宽至 8 以免多平台相互拖慢）；手动 1-8 直接生效。
  int getOptimalConcurrency({
    int? totalCount,
  }) {
    final count = totalCount ?? followList.length;
    if (count <= 0) {
      return 1;
    }
    final manual =
        AppSettingsController.instance.effectiveUpdateFollowThreadCount;
    if (manual > 0) {
      return manual.clamp(1, count).toInt();
    }
    return count < 8 ? count : 8;
  }

  String _getConcurrencyMode() {
    final manual =
        AppSettingsController.instance.effectiveUpdateFollowThreadCount;
    return manual > 0 ? "手动($manual)" : "自动";
  }

  /// 单个平台的 worker 数。
  /// 各平台域名独立，按平台风险等级限制单平台并发，避免触发风控。
  int _concurrencyForSite(String siteId, int totalConcurrency) {
    if (siteId == Constant.kDouyin) {
      final manual =
          AppSettingsController.instance.effectiveDouyinFollowThreadCount;
      if (manual > 0) {
        return manual;
      }
      return totalConcurrency.clamp(1, 2).toInt();
    }
    if (siteId == Constant.kKuaishou || siteId == Constant.kStripchat) {
      return totalConcurrency.clamp(1, 2).toInt();
    }
    return totalConcurrency.clamp(1, 3).toInt();
  }

  /// 按平台交错排列，避免单一平台阻塞
  List<FollowUser> interleaveByPlatform(List<FollowUser> list) {
    // 按平台分组
    var grouped = <String, Queue<FollowUser>>{};
    for (var item in list) {
      grouped.putIfAbsent(item.siteId, () => Queue<FollowUser>()).add(item);
    }

    // 交错处理
    var result = <FollowUser>[];
    while (grouped.values.any((queue) => queue.isNotEmpty)) {
      for (var queue in grouped.values) {
        if (queue.isNotEmpty) {
          result.add(queue.removeFirst());
        }
      }
    }

    return result;
  }

  List<FollowUser> deprioritizeCurrentRoom(List<FollowUser> items) {
    final currentKey = CurrentRoomService.instance.currentKey;
    if (currentKey.isEmpty) {
      return items;
    }
    final currentItems = <FollowUser>[];
    final others = <FollowUser>[];
    for (final item in items) {
      final itemKey = "${item.siteId}_${item.roomId}";
      if (itemKey == currentKey) {
        currentItems.add(item);
      } else {
        others.add(item);
      }
    }
    return [...others, ...currentItems];
  }

  List<String> _orderedRefreshSiteIds(Iterable<String> siteIds) {
    const preferredOrder = <String>[
      Constant.kBiliBili,
      Constant.kHuya,
      Constant.kDouyu,
      Constant.kDouyin,
      Constant.kKuaishou,
      Constant.kStripchat,
      Constant.kBigoTv,
      Constant.kSooplive,
    ];
    final seen = <String>{};
    final result = <String>[];
    for (final siteId in preferredOrder) {
      if (siteIds.contains(siteId) && seen.add(siteId)) {
        result.add(siteId);
      }
    }
    final remaining = siteIds.where((siteId) => seen.add(siteId)).toList()
      ..sort();
    result.addAll(remaining);
    return result;
  }

  List<FollowUser> _orderRefreshBucketBySite(
    List<FollowUser> items, {
    bool moveCurrentRoomToEnd = false,
  }) {
    final grouped = <String, List<FollowUser>>{};
    for (final item in items) {
      grouped.putIfAbsent(item.siteId, () => <FollowUser>[]).add(item);
    }
    final ordered = <FollowUser>[];
    for (final siteId in _orderedRefreshSiteIds(grouped.keys)) {
      var bucket = sortFollowUsers(grouped[siteId] ?? const <FollowUser>[]);
      if (moveCurrentRoomToEnd) {
        bucket = deprioritizeCurrentRoom(bucket);
      }
      ordered.addAll(bucket);
    }
    return ordered;
  }

  List<FollowUser> _buildOrderedRefreshTargets(Iterable<FollowUser> items) {
    final uniqueItems = _distinctFollowUsers(items);
    final specials = uniqueItems.where((item) => item.isSpecialFollow).toList();
    final normals = uniqueItems.where((item) => !item.isSpecialFollow).toList();
    final orderedSpecials = _orderRefreshBucketBySite(specials);
    final orderedNormals = _orderRefreshBucketBySite(
      normals,
      moveCurrentRoomToEnd: true,
    );
    return [...orderedSpecials, ...orderedNormals];
  }

  Duration _douyinLimitedAutoResumeDelay(int attempt) {
    return Duration(
      seconds: kDouyinLimitedAutoResumeBaseDelay.inSeconds * attempt,
    );
  }

  Future<void> startUpdateStatus({bool force = false}) async {
    return refreshSelectedStatus(
      followList,
      force: force,
      scope: FollowRefreshScope.all(automatic: !force),
      allowDetailRefresh: force,
    );
  }

  /// 免登录批量查询前置阶段：B站/Stripchat 一次请求查多个房间。
  /// 命中的回填状态并从 pendingKeys 移除，未命中/失败的留给逐房间 worker。
  Future<void> _applyBatchStatusBeforeWorkers({
    required List<String> pendingKeys,
    required Map<String, FollowUser> targetByKey,
    required int generation,
    required void Function(int) onApplied,
  }) async {
    // 按平台分组
    final bySite = <String, List<FollowUser>>{};
    for (final key in List<String>.from(pendingKeys)) {
      final item = targetByKey[key];
      if (item == null) continue;
      bySite.putIfAbsent(item.siteId, () => <FollowUser>[]).add(item);
    }

    var appliedCount = 0;
    final dirtyItems = <FollowUser>[];
    final batchTasks = <Future<void>>[];

    for (final entry in bySite.entries) {
      final siteId = entry.key;
      final items = entry.value;
      if (siteId != Constant.kBiliBili &&
          (siteId != Constant.kStripchat || items.length < 5)) {
        continue;
      }
      batchTasks.add(() async {
        if (generation != _updateGeneration) return;
        Map<String, LiveBatchStatus>? result;

        if (siteId == Constant.kBiliBili) {
          final site = Sites.allSites[siteId]?.liveSite;
          if (site is BiliBiliSite) {
            final chunks = <List<FollowUser>>[];
            for (int start = 0; start < items.length; start += 50) {
              chunks.add(items.skip(start).take(50).toList());
            }
            // 每批 50 个，最多 2 批并发
            for (int i = 0; i < chunks.length; i += 2) {
              if (generation != _updateGeneration) return;
              final group = chunks.skip(i).take(2).toList();
              try {
                final responses = await Future.wait(
                  group.map(
                    (batch) => site.batchGetLiveStatus(
                      batch.map((e) => e.roomId).toList(),
                    ),
                  ),
                );
                var abort = false;
                for (final r in responses) {
                  if (r == null) {
                    abort = true;
                    continue;
                  }
                  result ??= {};
                  result.addAll(r);
                }
                if (abort) break;
              } catch (e) {
                Log.w("B站批量查询触发风控，跳过剩余批量请求: $e");
                break;
              }
            }
          }
        } else if (siteId == Constant.kStripchat) {
          final site = Sites.allSites[siteId]?.liveSite;
          if (site is StripchatSite) {
            result = await site.batchGetLiveStatus(
              items.map((e) => e.roomId).toList(),
            );
          }
        }

        if (generation != _updateGeneration || result == null || result.isEmpty) {
          return;
        }
        final now = DateTime.now();
        for (final item in items) {
          final status =
              result[item.roomId] ?? result[item.roomId.toLowerCase()];
          if (status == null) continue;
          final previousStatus = item.liveStatus.value;
          final notifyReady = _liveNotifyReadyIds.contains(item.id);
          item.liveStatus.value = status.isLive ? 2 : 1;
          if (status.isLive) {
            item.consecutiveOffline = 0;
            item.invalidStrike = 0;
            if (status.title != null && status.title!.isNotEmpty) {
              item.roomTitle = status.title!;
            }
            if (status.cover != null && status.cover!.isNotEmpty) {
              item.roomCover = status.cover!;
              item.previewUpdatedAt = now;
            }
            if (item.isSpecialFollow &&
                notifyReady &&
                previousStatus != 2 &&
                !_liveNotifySentIds.contains(item.id)) {
              _liveNotifySentIds.add(item.id);
              unawaited(LiveNotificationService.showLiveStart(item));
            }
          } else {
            item.consecutiveOffline += 1;
            item.liveStartTime = null;
            _liveNotifySentIds.remove(item.id);
          }
          _liveNotifyReadyIds.add(item.id);
          item.lastCheckedAt = now;
          dirtyItems.add(item);
          pendingKeys.remove(_refreshTargetKey(item));
          appliedCount++;
        }
      }());
    }

    if (batchTasks.isNotEmpty) {
      await Future.wait(batchTasks);
    }
    if (dirtyItems.isNotEmpty) {
      await DBService.instance.addFollows(dirtyItems);
    }
    if (appliedCount > 0) {
      onApplied(appliedCount);
      Log.d("批量查询命中 $appliedCount 个房间，跳过逐个刷新");
    }
  }

  /// 智能降频：判断该房间是否跳过本次刷新。
  /// 返回 true 表示跳过（降频探活未到期）。
  /// 手动刷新(force=true)或特别关注永不跳过。
  bool _shouldSkipBySmartRefresh(FollowUser item, {required bool force}) {
    if (force) return false;
    final settings = AppSettingsController.instance;
    if (!settings.smartRefreshEnabled.value) return false;
    // 特别关注依赖开播通知，不能跳过
    if (item.isSpecialFollow) return false;
    // 当前直播中或状态未知，正常刷新
    if (item.liveStatus.value == 2 || item.liveStatus.value == 0) return false;

    final now = DateTime.now();
    final lastChecked = item.lastCheckedAt;
    final probeDuration = Duration(hours: settings.smartRefreshProbeHours.value);
    final idleDays = settings.smartRefreshIdleDays.value;

    // 依据1：服务端上次直播时间（斗鱼/虎牙等）
    final lastLive = item.lastLiveAt ?? item.lastEndAt;
    if (lastLive != null) {
      final idle = now.difference(lastLive).inDays;
      if (idle >= idleDays) {
        // 长期未播：仅按探活频率刷新
        if (lastChecked != null && now.difference(lastChecked) < probeDuration) {
          return true;
        }
      }
    }

    // 依据2：本地连续未开播次数（所有平台通用）
    final offlineThreshold = idleDays * 4; // 按每4小时刷新一次估算
    if (item.consecutiveOffline >= offlineThreshold) {
      if (lastChecked != null && now.difference(lastChecked) < probeDuration) {
        return true;
      }
    }

    // 依据3：连续失效（房间不存在/账号注销）→ 降频探活
    if (item.invalidStrike >= 5 &&
        lastChecked != null &&
        now.difference(lastChecked) < probeDuration) {
      return true;
    }
    return false;
  }

  Future<_FollowRefreshItemResult> _updateLiveStatus(
    FollowUser item, {
    int? generation,
    DouyinFollowRefreshLimiter? douyinLimiter,
    int workerIndex = 0,
    bool pauseRemainingOnLimited = false,
    bool force = false,
  }) async {
    // 智能降频：到期未到的房间跳过本次刷新
    if (_shouldSkipBySmartRefresh(item, force: force)) {
      return const _FollowRefreshItemResult(_FollowRefreshItemOutcome.skipped);
    }
    final previousStatus = item.liveStatus.value;
    final notifyReady = _liveNotifyReadyIds.contains(item.id);
    try {
      if (item.siteId == Constant.kDouyin && douyinLimiter != null) {
        await douyinLimiter.beforeRequest(workerIndex);
      }
      var site = Sites.allSites[item.siteId]!;
      // 手动/自动关注刷新统一走状态优先，不在主链路同步补详情。
      var isLiving = await site.liveSite
          .getLiveStatus(roomId: item.roomId)
          .timeout(const Duration(seconds: 10));
      if (generation != null && generation != _updateGeneration) {
        return const _FollowRefreshItemResult(
            _FollowRefreshItemOutcome.deferred);
      }
      if (item.siteId == Constant.kDouyin && douyinLimiter != null) {
        douyinLimiter.onSuccess();
      }
      item.liveStatus.value = isLiving ? 2 : 1;
      // 智能降频统计：记录检查时间、连续未播次数、服务端上次直播时间。
      // 先保存旧值用于判断是否需要取 timeInfo（避免刚写入后比较永远为0）。
      final previousCheckedAt = item.lastCheckedAt;
      final now = DateTime.now();
      final needTimeInfo =
          AppSettingsController.instance.smartRefreshEnabled.value &&
              (item.lastLiveAt == null ||
                  previousCheckedAt == null ||
                  now.difference(previousCheckedAt).inHours >= 24);
      item.lastCheckedAt = now;
      if (isLiving) {
        item.consecutiveOffline = 0;
        item.invalidStrike = 0;
      } else {
        item.consecutiveOffline += 1;
      }
      if (needTimeInfo) {
        try {
          final timeInfo = await site.liveSite.getLiveTimeInfo(
            roomId: item.roomId,
          );
          if (timeInfo != null) {
            if (timeInfo.lastLiveAt != null) {
              item.lastLiveAt = DateTime.fromMillisecondsSinceEpoch(
                timeInfo.lastLiveAt! * 1000,
              );
            }
            if (timeInfo.lastEndAt != null && timeInfo.lastEndAt! > 0) {
              item.lastEndAt = DateTime.fromMillisecondsSinceEpoch(
                timeInfo.lastEndAt! * 1000,
              );
            }
          }
        } catch (_) {}
      }
      if (item.liveStatus.value != 2) {
        item.liveStartTime = null;
        _liveNotifySentIds.remove(item.id);
      }
      if (item.isSpecialFollow &&
          notifyReady &&
          previousStatus != 2 &&
          item.liveStatus.value == 2 &&
          !_liveNotifySentIds.contains(item.id)) {
        _liveNotifySentIds.add(item.id);
        unawaited(LiveNotificationService.showLiveStart(item));
      }
      _liveNotifyReadyIds.add(item.id);
      return const _FollowRefreshItemResult(_FollowRefreshItemOutcome.success);
    } catch (e) {
      if (generation != null && generation != _updateGeneration) {
        return const _FollowRefreshItemResult(
            _FollowRefreshItemOutcome.deferred);
      }
      var limited = false;
      if (_isSiteRateLimited(item.siteId, e)) {
        limited = true;
        if (item.siteId == Constant.kDouyin) {
          douyinLimiter?.onLimited();
          _handleDouyinLimited(
            pauseRemainingOnLimited: pauseRemainingOnLimited,
          );
        } else {
          Log.w("${item.siteId} 访问受限，已自动暂停本平台剩余任务并退避: $e");
        }
      }
      Log.logPrint(e);
      if (limited) {
        if (pauseRemainingOnLimited) {
          return const _FollowRefreshItemResult(
            _FollowRefreshItemOutcome.deferred,
            limited: true,
            keepPending: true,
            pauseRemaining: true,
          );
        }
        return const _FollowRefreshItemResult(
          _FollowRefreshItemOutcome.failed,
          limited: true,
        );
      }
      // 瞬时网络错误/超时保留上一次已知状态，避免把正在开播的主播误置为未知。
      if (e is CoreError && e.statusCode == 404) {
        item.invalidStrike += 1;
      }
      return _FollowRefreshItemResult(
        _FollowRefreshItemOutcome.failed,
        limited: limited,
      );
    }
  }

  Future<void> _reconcileDouyinFollowIdentity(
    FollowUser item,
    dynamic liveSite, {
    required bool isLiving,
    required int? generation,
    LiveRoomDetail? detail,
  }) async {
    final resolvedDetail =
        detail ?? await liveSite.getRoomDetail(roomId: item.roomId);
    if (generation != null && generation != _updateGeneration) {
      return;
    }
    final resolvedRoomId = resolvedDetail.roomId.trim();
    if (resolvedRoomId.isNotEmpty && resolvedRoomId != item.roomId) {
      final oldId = item.id;
      final newId = "${item.siteId}_$resolvedRoomId";
      await DBService.instance.deleteFollow(oldId);
      item.id = newId;
      item.roomId = resolvedRoomId;
      await DBService.instance.addFollow(item);
      await _migrateFollowTagReferences(oldId, newId);
    }
    final title = resolvedDetail.title.trim();
    final cover = resolvedDetail.cover.trim();
    if (title.isNotEmpty) {
      item.roomTitle = title;
    }
    if (cover.isNotEmpty) {
      item.roomCover = cover;
    }
    if (title.isNotEmpty || cover.isNotEmpty) {
      item.previewUpdatedAt = DateTime.now();
    }
    item.liveStatus.value = resolvedDetail.status ? 2 : 1;
    item.liveStartTime =
        resolvedDetail.status && isLiving ? resolvedDetail.showTime : null;
    if (item.liveStatus.value != 2) {
      _liveNotifySentIds.remove(item.id);
    }
    await DBService.instance.addFollow(item);
  }

  Future<void> _migrateFollowTagReferences(String oldId, String newId) async {
    if (oldId == newId) {
      return;
    }
    for (final tag in followTagList) {
      final index = tag.userId.indexOf(oldId);
      if (index < 0) {
        continue;
      }
      tag.userId[index] = newId;
      final deduplicated = <String>{};
      tag.userId.removeWhere((id) => !deduplicated.add(id));
      await DBService.instance.updateFollowTag(tag);
    }
  }

  bool _isSiteRateLimited(String siteId, Object error) {
    if (error is! CoreError) return false;
    final code = error.statusCode;
    if (siteId == Constant.kDouyin) {
      return code == 444 || code == 429;
    }
    if (siteId == Constant.kBiliBili) {
      return code == 412 || code == 429;
    }
    return code == 429 || code == 403;
  }

  bool _isDouyinLimited(FollowUser item, Object error) {
    return item.siteId == Constant.kDouyin && _isSiteRateLimited(item.siteId, error);
  }

  void _handleDouyinLimited({required bool pauseRemainingOnLimited}) {
    if (pauseRemainingOnLimited) {
      Log.w("抖音访问受限，已自动降速并保留剩余任务供后续继续");
      return;
    }
    Log.w("抖音访问受限，已自动降速并继续处理剩余任务");
  }

  int compareFollowUsers(FollowUser a, FollowUser b) {
    final aBucket = _sortBucket(a);
    final bBucket = _sortBucket(b);
    final liveCompare = aBucket.compareTo(bBucket);
    if (liveCompare != 0) {
      return liveCompare;
    }
    return b.addTime.compareTo(a.addTime);
  }

  int _sortBucket(FollowUser item) {
    final isLiving = item.liveStatus.value == 2;
    if (item.isSpecialFollow) {
      return isLiving ? 0 : 1;
    }
    return isLiving ? 2 : 3;
  }

  List<FollowUser> sortFollowUsers(Iterable<FollowUser> items) {
    return items.toList()..sort(compareFollowUsers);
  }

  List<FollowUser> _distinctFollowUsers(Iterable<FollowUser> items) {
    final result = <FollowUser>[];
    final seenIds = <String>{};
    for (final item in items) {
      final uniqueId = item.id.trim().isNotEmpty
          ? item.id.trim()
          : "${item.siteId}_${item.roomId}";
      if (seenIds.add(uniqueId)) {
        result.add(item);
      }
    }
    return result;
  }

  List<FollowUser> _buildRefreshTargets(Iterable<FollowUser> normalTargets) {
    final boundedTargets = _distinctFollowUsers(normalTargets);
    final specials =
        boundedTargets.where((item) => item.isSpecialFollow).toList();
    final normals =
        boundedTargets.where((item) => !item.isSpecialFollow).toList();
    return _distinctFollowUsers([
      ...sortFollowUsers(specials),
      ...sortFollowUsers(normals),
    ]);
  }

  List<FollowUser> buildPageFrontTargets(Iterable<FollowUser> pageItems) {
    return _distinctFollowUsers(sortFollowUsers(pageItems));
  }

  String buildPageRefreshScopeKey(String pageKey) => "page:$pageKey";

  String _refreshTargetKey(FollowUser item) {
    final uniqueId = item.id.trim().isNotEmpty
        ? item.id.trim()
        : "${item.siteId}_${item.roomId}";
    return "${item.siteId}|${item.roomId}|$uniqueId";
  }

  bool _sameStringList(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  _PersistedFollowRefreshTaskState? _loadPersistedRefreshTask(String scopeKey) {
    try {
      final rawState = LocalStorageService.instance.getValue(
        _refreshTaskStateStorageKey,
        "",
      );
      final rawTargets = LocalStorageService.instance.getValue(
        _refreshTaskTargetsStorageKey,
        "",
      );
      if (rawState.isEmpty || rawTargets.isEmpty) {
        return null;
      }
      final stateMap = jsonDecode(rawState);
      final targetsMap = jsonDecode(rawTargets);
      if (stateMap is! Map || targetsMap is! Map) {
        return null;
      }
      final state = _PersistedFollowRefreshTaskState.fromMaps(
        stateMap.cast<String, dynamic>(),
        targetsMap.cast<String, dynamic>(),
      );
      if (state.scopeKey != scopeKey) {
        return null;
      }
      return state;
    } catch (e) {
      Log.w("读取关注刷新续跑状态失败: $e");
      return null;
    }
  }

  DateTime? _lastPersistRefreshTaskAt;
  static const Duration _persistRefreshTaskInterval = Duration(seconds: 3);

  Future<void> _persistRefreshTask({
    required FollowRefreshScope scope,
    required int total,
    required List<String> orderedKeys,
    required List<String> pendingKeys,
    required int successCount,
    required int failedCount,
    required int deferredCount,
    bool compact = false,
  }) async {
    if (!scope.includeAllNormals) {
      return;
    }
    final statePayload = {
      "scopeKey": scope.scopeKey,
      "total": total,
      "successCount": successCount,
      "failedCount": failedCount,
      "deferredCount": deferredCount,
      "updatedAt": DateTime.now().toIso8601String(),
    };
    final targetPayload = {
      "orderedKeys": orderedKeys,
      "pendingKeys": pendingKeys,
    };
    await LocalStorageService.instance.setValue(
      _refreshTaskStateStorageKey,
      jsonEncode(statePayload),
    );
    await LocalStorageService.instance.setValue(
      _refreshTaskTargetsStorageKey,
      jsonEncode(targetPayload),
    );
    _lastPersistRefreshTaskAt = DateTime.now();
    // 仅在整轮刷新结束/暂停时执行 compact，避免刷新期间并发压缩卡顿。
    if (compact) {
      try {
        await LocalStorageService.instance.settingsBox.compact();
      } catch (e) {
        // compact失败不影响刷新，静默忽略
      }
    }
  }

  Future<void> _clearPersistedRefreshTask() async {
    await LocalStorageService.instance.removeValue(_refreshTaskStateStorageKey);
    await LocalStorageService.instance
        .removeValue(_refreshTaskTargetsStorageKey);
  }

  List<FollowUser> _buildManualDetailTargets(List<FollowUser> items) {
    final candidates = _distinctFollowUsers(
      items.where(
        (item) => item.siteId == Constant.kDouyin || item.liveStatus.value == 2,
      ),
    );
    return _orderRefreshBucketBySite(candidates);
  }

  List<FollowUser> _buildPreviewTargets(
    Iterable<FollowUser> items, {
    bool force = false,
  }) {
    final now = DateTime.now();
    return _orderRefreshBucketBySite(
      _distinctFollowUsers(
        items.where((item) {
          if (item.liveStatus.value != 2) {
            return false;
          }
          final targetKey = _refreshTargetKey(item);
          if (_previewRefreshingKeys.contains(targetKey)) {
            return false;
          }
          if (force) {
            return true;
          }
          final missingPreview =
              item.roomTitle.trim().isEmpty || item.roomCover.trim().isEmpty;
          if (missingPreview) {
            return true;
          }
          final updatedAt = item.previewUpdatedAt;
          if (updatedAt == null) {
            return true;
          }
          return now.difference(updatedAt) > const Duration(minutes: 30);
        }),
      ),
    );
  }

  Future<void> refreshVisiblePreviews(
    Iterable<FollowUser> pageItems, {
    bool force = false,
  }) async {
    final targets = _buildPreviewTargets(pageItems, force: force);
    if (targets.isEmpty) {
      return;
    }
    final keys = targets.map(_refreshTargetKey).toList(growable: false);
    _previewRefreshingKeys.addAll(keys);
    try {
      await _refreshMetadataTargets(
        targets,
        scope: const FollowRefreshScope(
          scopeKey: "preview",
          includeAllNormals: false,
          automatic: true,
          allowBackgroundSpecials: false,
          stage: "正在补齐封面与标题",
          backgroundStage: "",
        ),
        stage: "正在补齐封面与标题",
        refreshProgressUi: false,
        reconcileDouyinIdentity: true,
      );
    } finally {
      _previewRefreshingKeys.removeAll(keys);
    }
  }

  Future<FollowUser> resolveFollowBeforeEnter(FollowUser item) async {
    if (item.siteId != Constant.kDouyin) {
      return item;
    }
    await _refreshMetadataTargets(
      [item],
      scope: const FollowRefreshScope(
        scopeKey: "room-enter",
        includeAllNormals: false,
        automatic: false,
        allowBackgroundSpecials: false,
        stage: "正在校正直播间",
        backgroundStage: "",
      ),
      stage: "正在校正直播间",
      refreshProgressUi: false,
      reconcileDouyinIdentity: true,
    );
    return item;
  }

  Future<void> _refreshMetadataTargets(
    List<FollowUser> targets, {
    required FollowRefreshScope scope,
    required String stage,
    required bool refreshProgressUi,
    required bool reconcileDouyinIdentity,
  }) async {
    if (targets.isEmpty) {
      return;
    }
    final orderedTargets =
        _orderRefreshBucketBySite(_distinctFollowUsers(targets));
    final generation = _updateGeneration;
    var completed = 0;
    var successCount = 0;
    var failedCount = 0;
    var changed = false;

    void updateProgress({required bool done}) {
      if (!refreshProgressUi) {
        return;
      }
      final detail = [
        "成功 $successCount",
        if (failedCount > 0) "失败 $failedCount",
      ].join("  ");
      _setRefreshProgress(
        active: !done,
        automatic: scope.automatic,
        scopeKey: scope.scopeKey,
        stage: stage,
        current: completed,
        total: orderedTargets.length,
        successCount: successCount,
        failedCount: failedCount,
        detail: detail,
        completed: done,
      );
    }

    Future<void> worker(
      Queue<FollowUser> queue, {
      required bool isDouyinQueue,
      DouyinFollowRefreshLimiter? douyinLimiter,
    }) async {
      while (queue.isNotEmpty) {
        if (generation != _updateGeneration) {
          return;
        }
        final item = queue.removeFirst();
        try {
          if (isDouyinQueue && douyinLimiter != null) {
            await douyinLimiter.beforeRequest(0);
          }
          final site = Sites.allSites[item.siteId]!;
          final detail = await site.liveSite
              .getRoomDetail(roomId: item.roomId)
              .timeout(const Duration(seconds: 12));
          if (isDouyinQueue && douyinLimiter != null) {
            douyinLimiter.onSuccess();
          }
          if (generation != _updateGeneration) {
            return;
          }
          if (reconcileDouyinIdentity && isDouyinQueue) {
            await _reconcileDouyinFollowIdentity(
              item,
              site.liveSite,
              isLiving: item.liveStatus.value == 2 || detail.status,
              generation: generation,
              detail: detail,
            );
          } else {
            final title = detail.title.trim();
            final cover = detail.cover.trim();
            if (title.isNotEmpty && title != item.roomTitle) {
              item.roomTitle = title;
              changed = true;
            }
            if (cover.isNotEmpty && cover != item.roomCover) {
              item.roomCover = cover;
              changed = true;
            }
            if (detail.status && item.liveStartTime != detail.showTime) {
              item.liveStartTime = detail.showTime;
              changed = true;
            }
            if (title.isNotEmpty || cover.isNotEmpty) {
              item.previewUpdatedAt = DateTime.now();
              changed = true;
            }
            await DBService.instance.addFollow(item);
          }
          changed = true;
          successCount++;
        } catch (e) {
          if (generation != _updateGeneration) {
            return;
          }
          failedCount++;
          Log.logPrint("关注详情补齐失败(${item.siteId}/${item.roomId}): $e");
        } finally {
          completed++;
          updateProgress(done: false);
        }
      }
    }

    if (refreshProgressUi) {
      _cancelRefreshProgressReset();
      updating.value = true;
      _setRefreshProgress(
        active: true,
        automatic: scope.automatic,
        scopeKey: scope.scopeKey,
        stage: stage,
        current: 0,
        total: orderedTargets.length,
      );
      Log.logPrint(
        "关注详情补齐阶段开始，目标数: ${orderedTargets.length}，scope=${scope.scopeKey}",
      );
    }

    try {
      final douyinTargets = orderedTargets
          .where((item) => item.siteId == Constant.kDouyin)
          .toList(growable: false);
      final otherTargets = orderedTargets
          .where((item) => item.siteId != Constant.kDouyin)
          .toList(growable: false);
      for (final group in [douyinTargets, otherTargets]) {
        if (group.isEmpty) {
          continue;
        }
        final queue = Queue<FollowUser>.from(group);
        final isDouyinQueue = group.first.siteId == Constant.kDouyin;
        final douyinLimiter = isDouyinQueue
            ? DouyinFollowRefreshLimiter.forTargetCount(group.length)
            : null;
        final workerCount =
            isDouyinQueue ? 1 : group.length.clamp(1, 2).toInt();
        final workers = <Future<void>>[];
        for (var i = 0; i < workerCount; i++) {
          workers.add(worker(
            queue,
            isDouyinQueue: isDouyinQueue,
            douyinLimiter: douyinLimiter,
          ));
        }
        await Future.wait(workers);
        if (generation != _updateGeneration) {
          return;
        }
      }
      if (changed) {
        filterData();
      }
      updateProgress(done: true);
      if (refreshProgressUi) {
        Log.logPrint(
          "关注详情补齐阶段完成，成功: $successCount，失败: $failedCount，scope=${scope.scopeKey}",
        );
      }
    } finally {
      if (refreshProgressUi && generation == _updateGeneration) {
        updating.value = false;
        _finishRefreshProgressLifecycle(generation);
      }
    }
  }

  _RefreshTargetPolicyResult _applyDouyinRefreshPolicy(
    List<FollowUser> orderedTargets, {
    required FollowRefreshScope scope,
    required bool hasFullDouyinCookie,
  }) {
    return _RefreshTargetPolicyResult(
      allowedTargets: orderedTargets,
      deferredTargets: const [],
      toastMessage:
          hasFullDouyinCookie ? "" : "抖音未登录时将自动降速刷新；若出现 444，会暂停并保留剩余任务供后续继续。",
    );
  }

  Future<void> refreshSelectedStatus(
    Iterable<FollowUser> normalTargets, {
    bool force = true,
    FollowRefreshScope? scope,
    bool allowDetailRefresh = true,
  }) async {
    final resolvedScope = scope ??
        FollowRefreshScope.all(
          automatic: !force,
        );
    final targets = resolvedScope.includeAllNormals
        ? _buildRefreshTargets(normalTargets)
        : buildPageFrontTargets(normalTargets);
    await _refreshStatusTargets(
      targets,
      force: force,
      scope: resolvedScope,
    );
    if (!allowDetailRefresh || resolvedScope.automatic || targets.isEmpty) {
      return;
    }
    final detailTargets = _buildManualDetailTargets(targets);
    await _refreshMetadataTargets(
      detailTargets,
      scope: resolvedScope,
      stage: "正在补齐封面与标题",
      refreshProgressUi: true,
      reconcileDouyinIdentity: true,
    );
  }

  Future<void> _refreshStatusTargets(
    List<FollowUser> targets, {
    bool force = false,
    required FollowRefreshScope scope,
  }) async {
    final now = DateTime.now();
    // 先判重进行中的同范围任务，避免冷却判断误清当前进度条。
    if (updating.value &&
        refreshProgress.value.active &&
        refreshProgress.value.scopeKey == scope.scopeKey &&
        !refreshProgress.value.completed) {
      Log.logPrint("同一刷新任务仍在进行，复用当前进度: ${scope.scopeKey}");
      return;
    }
    final lastStartedAt = _lastUpdateStatusStartedAt;
    if (!force &&
        lastStartedAt != null &&
        now.difference(lastStartedAt) < updateStatusCooldown) {
      Log.logPrint("关注状态刷新仍在冷却中，跳过本次自动刷新");
      if (!updating.value) {
        _resetRefreshProgress();
        filterData();
      }
      return;
    }
    _lastUpdateStatusStartedAt = now;
    final generation = ++_updateGeneration;
    final automatic = scope.automatic;
    _cancelRefreshProgressReset();
    if (updating.value) {
      Log.logPrint("新的关注刷新任务已启动，旧任务将按 generation 自动退出: ${scope.scopeKey}");
    }
    updating.value = true;
    _setRefreshProgress(
      active: true,
      automatic: automatic,
      scopeKey: scope.scopeKey,
      stage: scope.stage,
      current: 0,
      total: targets.length,
    );

    if (targets.isEmpty) {
      updating.value = false;
      _resetRefreshProgress();
      filterData();
      return;
    }

    try {
      var concurrency = getOptimalConcurrency(
        totalCount: targets.length,
      );
      final policy = BulkDataImportService.policyForCount(targets.length);
      final hasFullDouyinCookie = DouyinCookieHelper.hasFullCookie(
        (Sites.allSites[Constant.kDouyin]?.liveSite as DouyinSite?)?.cookie ??
            "",
      );

      Log.logPrint(
        "关注状态阶段开始，并发数: $concurrency，模式: ${_getConcurrencyMode()}，目标数: ${targets.length}，策略: ${policy.label}，"
        "scope=${scope.scopeKey} fullDouyinCookie=$hasFullDouyinCookie",
      );

      final orderedTargets = _buildOrderedRefreshTargets(targets);
      final filteredTargets = _applyDouyinRefreshPolicy(
        orderedTargets,
        scope: scope,
        hasFullDouyinCookie: hasFullDouyinCookie,
      );
      final allowedTargets = filteredTargets.allowedTargets;
      final orderedAllowedKeys = allowedTargets.map(_refreshTargetKey).toList();
      final targetByKey = <String, FollowUser>{
        for (final item in allowedTargets) _refreshTargetKey(item): item,
      };
      final persistedTask = _loadPersistedRefreshTask(scope.scopeKey);
      final resumeTask = scope.includeAllNormals &&
          persistedTask != null &&
          _sameStringList(persistedTask.orderedKeys, orderedAllowedKeys) &&
          persistedTask.pendingKeys.isNotEmpty;
      final pendingKeys = resumeTask
          ? persistedTask.pendingKeys
              .where(targetByKey.containsKey)
              .toList(growable: true)
          : orderedAllowedKeys.toList(growable: true);
      final isHugeTask = targets.length >= kFollowProgressUiBurstThreshold;
      final douyinTargetCount = filteredTargets.allowedTargets
          .where((item) => item.siteId == Constant.kDouyin)
          .length;
      final douyinLimiter = douyinTargetCount > 0
          ? DouyinFollowRefreshLimiter.forTargetCount(douyinTargetCount)
          : null;

      final resumedSuccessCount = persistedTask?.successCount ?? 0;
      final resumedFailedCount = persistedTask?.failedCount ?? 0;
      var completed = resumeTask ? resumedSuccessCount + resumedFailedCount : 0;
      var successCount = resumeTask ? resumedSuccessCount : 0;
      var failedCount = resumeTask ? resumedFailedCount : 0;
      var deferredCount = filteredTargets.deferredTargets.length;
      var limitedCount = 0;

      if (scope.includeAllNormals) {
        unawaited(
          _persistRefreshTask(
            scope: scope,
            total: targets.length,
            orderedKeys: orderedAllowedKeys,
            pendingKeys: pendingKeys,
            successCount: successCount,
            failedCount: failedCount,
            deferredCount: deferredCount,
          ),
        );
      }

      if (filteredTargets.deferredTargets.isNotEmpty) {
        Log.w(
          "抖音全量刷新受限：scope=${scope.scopeKey} deferred=$deferredCount "
          "allowedDouyin=$douyinTargetCount requiresFullCookie=true",
        );
        if (filteredTargets.toastMessage.isNotEmpty) {
          SmartDialog.showToast(filteredTargets.toastMessage);
        }
      }
      if (resumeTask) {
        Log.logPrint(
          "继续上次未完成的全量关注刷新：scope=${scope.scopeKey} remaining=$pendingKeys.length",
        );
      }

      void updateProgress({required bool active, required bool done}) {
        final detail = [
          "成功 $successCount",
          if (failedCount > 0) "失败 $failedCount",
          if (deferredCount > 0) "待续跑 $deferredCount",
        ].join("  ");
        _setRefreshProgress(
          active: active,
          automatic: automatic,
          scopeKey: scope.scopeKey,
          stage: scope.stage,
          current: completed,
          total: targets.length,
          successCount: successCount,
          failedCount: failedCount,
          deferredCount: deferredCount,
          detail: detail,
          completed: done,
        );
      }

      updateProgress(active: true, done: false);

      // ===== 每平台独立队列 + 全局并发闸 =====
      // 每个平台一个独立队列和 worker 池，抖音触发限流时只暂停抖音自己的队列，
      // 不再用全局 pausedForResume 拖累其他平台。全局 semaphore 保证瞬时
      // 并发总数不超过用户设置的线程数（含自动档）。
      final semaphore = _FollowRefreshSemaphore(concurrency);
      final sitePaused = <String, bool>{};
      final siteResumeAttempt = <String, int>{};
      final dirtyFollows = <FollowUser>[];

      Future<void> flushDirtyFollows() async {
        if (dirtyFollows.isEmpty) return;
        final batch = List<FollowUser>.from(dirtyFollows);
        dirtyFollows.clear();
        try {
          await DBService.instance.addFollows(batch);
        } catch (e) {
          Log.logPrint(e);
        }
      }

      Future<void> runSiteGroup(
        String siteId,
        DouyinFollowRefreshLimiter? limiter, {
        required List<String> siteKeys,
      }) async {
        if (siteKeys.isEmpty) return;
        final siteConcurrency = _concurrencyForSite(siteId, concurrency);
        sitePaused[siteId] = false;

        Future<void> siteWorker(int workerId) async {
          while (siteKeys.isNotEmpty) {
            if (generation != _updateGeneration || sitePaused[siteId] == true) {
              return;
            }
            // 同步取任务（Dart 单线程，取任务过程无 await，天然原子）
            final key = siteKeys.removeAt(0);
            final item = targetByKey[key];
            if (item == null) continue;

            await semaphore.acquire();
            try {
              if (generation != _updateGeneration) {
                return;
              }
              final result = await _updateLiveStatus(
                item,
                generation: generation,
                douyinLimiter: limiter,
                workerIndex: workerId,
                pauseRemainingOnLimited: scope.includeAllNormals,
                // 手动刷新(force)绕过智能降频
                force: force,
              );
              if (generation != _updateGeneration) {
                return;
              }
              if (result.limited) {
                limitedCount++;
              }
              if (!result.keepPending) {
                pendingKeys.remove(key);
              }

              switch (result.outcome) {
                case _FollowRefreshItemOutcome.success:
                  successCount++;
                  completed++;
                  dirtyFollows.add(item);
                  break;
                case _FollowRefreshItemOutcome.failed:
                  failedCount++;
                  completed++;
                  break;
                case _FollowRefreshItemOutcome.deferred:
                  break;
                case _FollowRefreshItemOutcome.skipped:
                  // 跳过的房间也算处理完成，避免进度条卡住
                  completed++;
                  break;
              }
              if (dirtyFollows.length >= 20) {
                unawaited(flushDirtyFollows());
              }
              if (result.pauseRemaining) {
                // 只暂停本平台队列，其他平台 worker 不受影响。
                sitePaused[siteId] = true;
                deferredCount =
                    filteredTargets.deferredTargets.length + pendingKeys.length;
              }
              final lastPersist = _lastPersistRefreshTaskAt;
              final shouldPersist = scope.includeAllNormals &&
                  (result.pauseRemaining ||
                      pendingKeys.isEmpty ||
                      lastPersist == null ||
                      DateTime.now().difference(lastPersist) >=
                          _persistRefreshTaskInterval);
              if (shouldPersist) {
                unawaited(
                  _persistRefreshTask(
                    scope: scope,
                    total: targets.length,
                    orderedKeys: orderedAllowedKeys,
                    pendingKeys: pendingKeys,
                    successCount: successCount,
                    failedCount: failedCount,
                    deferredCount: deferredCount,
                    compact: result.pauseRemaining || pendingKeys.isEmpty,
                  ),
                );
              }
              if (!isHugeTask || completed % 20 == 0 || pendingKeys.isEmpty) {
                updateProgress(active: true, done: false);
              }
            } finally {
              semaphore.release();
            }
          }
        }

        final workers = <Future>[
          for (var i = 0; i < siteConcurrency; i++) siteWorker(i),
        ];
        await Future.wait(workers);
      }

      // ===== 免登录批量查询前置阶段（B站/Stripchat） =====
      // 对支持批量的平台，先一次请求查多个房间状态；命中的直接回填并
      // 从 pendingKeys 移除，未命中的留给下面的逐房间 worker。
      if (AppSettingsController.instance.batchQueryEnabled.value) {
        await _applyBatchStatusBeforeWorkers(
          pendingKeys: pendingKeys,
          targetByKey: targetByKey,
          generation: generation,
          onApplied: (int n) {
            successCount += n;
            completed += n;
          },
        );
      }

      while (pendingKeys.isNotEmpty) {
        // 按平台把待处理项拆成独立队列。
        final siteQueues = <String, List<String>>{};
        for (final key in pendingKeys) {
          final item = targetByKey[key];
          if (item == null) continue;
          siteQueues.putIfAbsent(item.siteId, () => <String>[]).add(key);
        }
        sitePaused.clear();
        updateProgress(active: true, done: false);

        // 所有平台队列并行跑；抖音用限流器，其余平台独立全速。
        await Future.wait(
          siteQueues.entries.map(
            (entry) => runSiteGroup(
              entry.key,
              entry.key == Constant.kDouyin ? douyinLimiter : null,
              siteKeys: entry.value,
            ),
          ),
        );

        if (generation != _updateGeneration) {
          return;
        }
        // 找出本轮被限流暂停、且 pendingKeys 中仍有剩余任务的平台。
        // 检查 pendingKeys 而非 siteQueues，避免最后一个触发 444 的房间被漏掉。
        final pendingSiteIds = pendingKeys
            .map((k) => targetByKey[k]?.siteId)
            .whereType<String>()
            .toSet();
        final pausedSites = sitePaused.entries
            .where((e) => e.value && pendingSiteIds.contains(e.key))
            .map((e) => e.key)
            .toList();
        if (pausedSites.isEmpty || !scope.includeAllNormals) {
          break;
        }

        // 逐平台独立计算续刷次数与延迟，互不影响。
        var shouldResume = false;
        var maxDelay = Duration.zero;
        for (final siteId in pausedSites) {
          final attempt = (siteResumeAttempt[siteId] ?? 0) + 1;
          if (attempt > kDouyinLimitedAutoResumeMaxAttempts) continue;
          siteResumeAttempt[siteId] = attempt;
          final delay = _douyinLimitedAutoResumeDelay(attempt);
          if (delay > maxDelay) maxDelay = delay;
          shouldResume = true;
          Log.w(
            "$siteId 触发限流，${delay.inSeconds}s后单独续刷剩余任务 "
            "scope=${scope.scopeKey} attempt=$attempt",
          );
        }
        if (!shouldResume) {
          break;
        }
        await Future.delayed(maxDelay);
        if (generation != _updateGeneration) {
          return;
        }
        deferredCount = filteredTargets.deferredTargets.length;
      }

      if (generation != _updateGeneration) {
        return;
      }
      await flushDirtyFollows();
      if (douyinLimiter != null) {
        final summary = douyinLimiter.finish(douyinTargetCount);
        Log.logPrint(
          "抖音关注刷新总结 scope=${scope.scopeKey} target=${summary.targetCount} "
          "startConcurrency=${summary.initialConcurrency} "
          "startInterval=${summary.initialInterval.inMilliseconds}ms "
          "finalInterval=${summary.finalInterval.inMilliseconds}ms "
          "success=${summary.successCount} limited=${summary.limitedCount} "
          "cooldown=${summary.cooledDown} elapsed=${summary.elapsed.inMilliseconds}ms "
          "failed=$failedCount deferred=$deferredCount limitedObserved=$limitedCount",
        );
      }
      if (pendingKeys.isNotEmpty) {
        if (scope.includeAllNormals) {
          deferredCount =
              filteredTargets.deferredTargets.length + pendingKeys.length;
        } else {
          failedCount += pendingKeys.length;
          completed += pendingKeys.length;
          pendingKeys.clear();
          deferredCount = filteredTargets.deferredTargets.length;
        }
      }
      updateProgress(active: false, done: true);
      if (scope.includeAllNormals) {
        if (pendingKeys.isEmpty) {
          await _clearPersistedRefreshTask();
        } else {
          await _persistRefreshTask(
            scope: scope,
            total: targets.length,
            orderedKeys: orderedAllowedKeys,
            pendingKeys: pendingKeys,
            successCount: successCount,
            failedCount: failedCount,
            deferredCount: deferredCount,
          );
        }
      }
      filterData();

      Log.logPrint("关注状态阶段完成");
    } finally {
      if (generation == _updateGeneration) {
        updating.value = false;
        _finishRefreshProgressLifecycle(generation);
      }
    }
  }

  void _setRefreshProgress({
    required bool active,
    required bool automatic,
    required String scopeKey,
    required String stage,
    required int current,
    required int total,
    int successCount = 0,
    int failedCount = 0,
    int deferredCount = 0,
    int skippedCount = 0,
    bool completed = false,
    bool background = false,
    String detail = "",
  }) {
    refreshProgress.value = FollowRefreshProgress(
      active: active,
      automatic: automatic,
      scopeKey: scopeKey,
      stage: stage,
      current: current.clamp(0, total).toInt(),
      total: total,
      successCount: successCount,
      failedCount: failedCount,
      deferredCount: deferredCount,
      skippedCount: skippedCount,
      completed: completed,
      background: background,
      detail: detail,
    );
  }

  void _resetRefreshProgress() {
    _cancelRefreshProgressReset();
    refreshProgress.value = const FollowRefreshProgress.idle();
  }

  void _cancelRefreshProgressReset() {
    _refreshProgressResetTimer?.cancel();
    _refreshProgressResetTimer = null;
  }

  void _finishRefreshProgressLifecycle(int generation) {
    if (refreshProgress.value.completed) {
      _scheduleRefreshProgressReset(generation);
      return;
    }
    _resetRefreshProgress();
  }

  void _scheduleRefreshProgressReset(int generation) {
    _cancelRefreshProgressReset();
    _refreshProgressResetTimer = Timer(
      refreshProgressCompletionHold,
      () {
        if (generation != _updateGeneration) {
          return;
        }
        if (updating.value || !refreshProgress.value.completed) {
          return;
        }
        _resetRefreshProgress();
      },
    );
  }

  void filterData() {
    followList.assignAll(sortFollowUsers(followList));
    liveList.assignAll(
      sortFollowUsers(followList.where((x) => x.liveStatus.value == 2)),
    );
    notLiveList.assignAll(
      sortFollowUsers(followList.where((x) => x.liveStatus.value != 2)),
    );
    _updatedListController.add(0);
  }

  void exportFile() async {
    if (followList.isEmpty) {
      SmartDialog.showToast("列表为空");
      return;
    }

    try {
      var status = await Utils.checkStorgePermission();
      if (!status) {
        SmartDialog.showToast("无权限");
        return;
      }

      var dir = "";
      if (Platform.isIOS) {
        dir = (await getApplicationDocumentsDirectory()).path;
      } else {
        dir = await FilePicker.platform.getDirectoryPath() ?? "";
      }

      if (dir.isEmpty) {
        return;
      }
      var jsonFile = File(
          '$dir/SimpleLive_${DateTime.now().millisecondsSinceEpoch ~/ 1000}.json');
      var jsonText = generateJson();
      await jsonFile.writeAsString(jsonText);
      SmartDialog.showToast("已导出关注列表");
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("导出失败：$e");
    }
  }

  void inputFile() async {
    try {
      var status = await Utils.checkStorgePermission();
      if (!status) {
        SmartDialog.showToast("无权限");
        return;
      }
      var file = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (file == null) {
        return;
      }
      var jsonFile = File(file.files.single.path!);
      await inputJson(await jsonFile.readAsString());
      SmartDialog.showToast("导入成功");
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("导入失败:$e");
    } finally {
      loadData(updateStatus: false);
    }
  }

  void exportText() {
    if (followList.isEmpty) {
      SmartDialog.showToast("列表为空");
      return;
    }
    var content = generateJson();
    Get.dialog(
      AlertDialog(
        title: const Text("导出为文本"),
        content: TextField(
          controller: TextEditingController(text: content),
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
          ),
          minLines: 5,
          maxLines: 8,
        ),
        actions: [
          TextButton(
            onPressed: () {
              Get.back();
            },
            child: const Text("关闭"),
          ),
          TextButton(
            onPressed: () {
              Utils.copyToClipboard(content);
              Get.back();
            },
            child: const Text("复制"),
          ),
        ],
      ),
    );
  }

  void inputText() async {
    final TextEditingController textController = TextEditingController();
    await Get.dialog(
      AlertDialog(
        title: const Text("从文本导入"),
        content: TextField(
          controller: textController,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            hintText: "请输入内容",
          ),
          minLines: 5,
          maxLines: 8,
        ),
        actions: [
          TextButton(
            onPressed: () {
              Get.back();
            },
            child: const Text("关闭"),
          ),
          TextButton(
            onPressed: () async {
              var content = await Utils.getClipboard();
              if (content != null) {
                textController.text = content;
              }
            },
            child: const Text("粘贴"),
          ),
          TextButton(
            onPressed: () async {
              if (textController.text.isEmpty) {
                SmartDialog.showToast("内容为空");
                return;
              }
              try {
                await inputJson(textController.text);
                SmartDialog.showToast("导入成功");
                Get.back();
                loadData(updateStatus: false);
              } catch (e) {
                SmartDialog.showToast("导入失败，请检查内容是否正确");
              }
            },
            child: const Text("导入"),
          ),
        ],
      ),
    );
  }

  String generateJson() {
    var data = followList
        .map(
          (item) => {
            "siteId": item.siteId,
            "id": item.id,
            "roomId": item.roomId,
            "userName": item.userName,
            "face": item.face,
            "addTime": item.addTime.toString(),
            "tag": item.tag,
            "isSpecialFollow": item.isSpecialFollow
          },
        )
        .toList();
    return jsonEncode(data);
  }

  Future inputJson(String content) async {
    var data = jsonDecode(content);
    if (data is! List) {
      throw const FormatException("关注列表格式不是数组");
    }
    final stopwatch = Stopwatch()..start();
    final result = await BulkDataImportService.importFollowUsers(
      data,
      syncTagsFromUserField: true,
    );
    stopwatch.stop();
    Log.i(
      "文本/文件关注导入完成：${result.logSummary} elapsed=${stopwatch.elapsedMilliseconds}ms",
    );
  }

  @override
  void onClose() {
    _updateGeneration++;
    updating.value = false;
    _cancelRefreshProgressReset();
    _resetRefreshProgress();
    updateTimer?.cancel();
    _eventReloadTimer?.cancel();
    subscription?.cancel();
    super.onClose();
  }
}

enum _FollowRefreshItemOutcome {
  success,
  failed,
  deferred,
  skipped,
}

class _FollowRefreshItemResult {
  final _FollowRefreshItemOutcome outcome;
  final bool limited;
  final bool keepPending;
  final bool pauseRemaining;

  const _FollowRefreshItemResult(
    this.outcome, {
    this.limited = false,
    this.keepPending = false,
    this.pauseRemaining = false,
  });
}

class _RefreshTargetPolicyResult {
  final List<FollowUser> allowedTargets;
  final List<FollowUser> deferredTargets;
  final String toastMessage;

  const _RefreshTargetPolicyResult({
    required this.allowedTargets,
    required this.deferredTargets,
    this.toastMessage = "",
  });
}

class _PersistedFollowRefreshTaskState {
  final String scopeKey;
  final int total;
  final int successCount;
  final int failedCount;
  final int deferredCount;
  final List<String> orderedKeys;
  final List<String> pendingKeys;

  const _PersistedFollowRefreshTaskState({
    required this.scopeKey,
    required this.total,
    required this.successCount,
    required this.failedCount,
    required this.deferredCount,
    required this.orderedKeys,
    required this.pendingKeys,
  });

  factory _PersistedFollowRefreshTaskState.fromMaps(
    Map<String, dynamic> state,
    Map<String, dynamic> targets,
  ) {
    List<String> readList(dynamic value) {
      if (value is! List) {
        return const [];
      }
      return value.map((item) => item.toString()).toList();
    }

    return _PersistedFollowRefreshTaskState(
      scopeKey: state["scopeKey"]?.toString() ?? "",
      total: (state["total"] as num?)?.toInt() ?? 0,
      successCount: (state["successCount"] as num?)?.toInt() ?? 0,
      failedCount: (state["failedCount"] as num?)?.toInt() ?? 0,
      deferredCount: (state["deferredCount"] as num?)?.toInt() ?? 0,
      orderedKeys: readList(targets["orderedKeys"]),
      pendingKeys: readList(targets["pendingKeys"]),
    );
  }
}

/// 全局并发闸：限制所有平台 worker 的瞬时请求总数。
/// 基于 Completer 队列实现，Dart 单线程下无需额外锁。
class _FollowRefreshSemaphore {
  _FollowRefreshSemaphore(this.max) : assert(max > 0);

  final int max;
  int _active = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  Future<void> acquire() {
    if (_active < max && _waiters.isEmpty) {
      _active++;
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      // 把名额直接交给等待者，_active 不变。
      final next = _waiters.removeFirst();
      if (!next.isCompleted) next.complete();
      return;
    }
    if (_active > 0) {
      _active--;
    }
  }
}

class DouyinFollowRefreshLimiter {
  final int initialConcurrency;
  final Duration initialInterval;
  Duration _currentInterval;
  final Stopwatch _stopwatch = Stopwatch()..start();
  Future<void> _gate = Future.value();
  DateTime? _lastRequestAt;
  int _successCount = 0;
  int _limitedCount = 0;
  bool _cooledDown = false;

  DouyinFollowRefreshLimiter._({
    required this.initialConcurrency,
    required this.initialInterval,
  }) : _currentInterval = initialInterval;

  factory DouyinFollowRefreshLimiter.forTargetCount(int targetCount) {
    if (targetCount <= 20) {
      return DouyinFollowRefreshLimiter._(
        initialConcurrency: targetCount.clamp(1, 4).toInt(),
        initialInterval: const Duration(milliseconds: 220),
      );
    }
    if (targetCount <= 100) {
      return DouyinFollowRefreshLimiter._(
        initialConcurrency: 4,
        initialInterval: const Duration(milliseconds: 360),
      );
    }
    return DouyinFollowRefreshLimiter._(
      initialConcurrency: 4,
      initialInterval: const Duration(milliseconds: 520),
    );
  }

  Future<void> beforeRequest(int workerIndex) {
    final next = _gate.then((_) async {
      final lastRequestAt = _lastRequestAt;
      if (lastRequestAt != null) {
        final elapsed = DateTime.now().difference(lastRequestAt);
        if (elapsed < _currentInterval) {
          await Future.delayed(_currentInterval - elapsed);
        }
      }
      _lastRequestAt = DateTime.now();
    });
    _gate = next.catchError((_) {});
    return next;
  }

  void onSuccess() {
    _successCount++;
  }

  void onLimited() {
    _limitedCount++;
    _cooledDown = true;
    final nextMs = (_currentInterval.inMilliseconds * 1.8).round();
    _currentInterval = Duration(
      milliseconds: nextMs.clamp(600, 2600).toInt(),
    );
  }

  DouyinFollowRefreshSummary finish(int targetCount) {
    _stopwatch.stop();
    return DouyinFollowRefreshSummary(
      targetCount: targetCount,
      initialConcurrency: initialConcurrency,
      initialInterval: initialInterval,
      finalInterval: _currentInterval,
      successCount: _successCount,
      limitedCount: _limitedCount,
      cooledDown: _cooledDown,
      elapsed: _stopwatch.elapsed,
    );
  }
}

class DouyinFollowRefreshSummary {
  final int targetCount;
  final int initialConcurrency;
  final Duration initialInterval;
  final Duration finalInterval;
  final int successCount;
  final int limitedCount;
  final bool cooledDown;
  final Duration elapsed;

  const DouyinFollowRefreshSummary({
    required this.targetCount,
    required this.initialConcurrency,
    required this.initialInterval,
    required this.finalInterval,
    required this.successCount,
    required this.limitedCount,
    required this.cooledDown,
    required this.elapsed,
  });
}
