import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:simple_live_app/models/db/follow_user.dart';
import 'package:simple_live_app/models/db/follow_user_tag.dart';
import 'package:simple_live_app/models/db/history.dart';
import 'package:simple_live_app/services/local_storage_service.dart';
import 'package:uuid/uuid.dart';
import 'package:collection/collection.dart';

class DBService extends GetxService {
  static DBService get instance => Get.find<DBService>();
  late Box<History> historyBox;
  late Box<FollowUser> followBox;
  late Box<FollowUserTag> tagBox;
  final Uuid uuid = const Uuid();

  Future init() async {
    historyBox = await Hive.openBox("History");
    followBox = await Hive.openBox("FollowUser");
    tagBox = await Hive.openBox("FollowUserTag");
    await _repairLegacyTagKeys();
  }

  /// 修复历史版本 updateFollowTagOrder 用 int 下标作为 Hive key 的数据损坏问题。
  Future<void> _repairLegacyTagKeys() async {
    final legacyKeys = tagBox.keys.where((k) => k is! String).toList();
    if (legacyKeys.isEmpty) {
      return;
    }
    final orderedIds = <String>[];
    final byId = <String, FollowUserTag>{};
    for (final key in tagBox.keys) {
      final value = tagBox.get(key);
      if (value == null) continue;
      if (!byId.containsKey(value.id)) {
        orderedIds.add(value.id);
      }
      byId[value.id] = value;
    }
    await tagBox.clear();
    await tagBox.putAll(byId);
    if (Get.isRegistered<LocalStorageService>()) {
      await LocalStorageService.instance.setValue(
        LocalStorageService.kFollowTagOrder,
        orderedIds,
      );
    }
  }

  // follow_user_tag 相关逻辑
  bool getFollowTagExist(String id) {
    return tagBox.containsKey(id);
  }

  // 删除标签
  Future deleteFollowTag(String id) async {
    await tagBox.delete(id);
  }

  FollowUserTag? getFollowTag(String tag) {
    return tagBox.values.firstWhereOrNull((item) => item.tag == tag);
  }

  // 判断标签名称是否重复
  bool getFollowTagExistByTag(String tag) {
    return tagBox.values.any((item) => item.tag == tag);
  }

  // 获取标签列表
  List<FollowUserTag> getFollowTagList() {
    final tags = tagBox.values.toList();
    if (!Get.isRegistered<LocalStorageService>()) {
      return tags;
    }
    final savedOrder = LocalStorageService.instance.getValue<List>(
      LocalStorageService.kFollowTagOrder,
      const <String>[],
    );
    if (savedOrder.isEmpty) {
      return tags;
    }
    final rank = <String, int>{};
    for (var i = 0; i < savedOrder.length; i++) {
      final id = savedOrder[i]?.toString() ?? '';
      if (id.isNotEmpty && !rank.containsKey(id)) {
        rank[id] = i;
      }
    }
    tags.sort((a, b) {
      final ra = rank[a.id];
      final rb = rank[b.id];
      if (ra != null && rb != null) return ra.compareTo(rb);
      if (ra != null) return -1;
      if (rb != null) return 1;
      return 0;
    });
    return tags;
  }

  // 修改标签
  Future updateFollowTag(FollowUserTag followTag) async {
    await tagBox.put(followTag.id, followTag);
  }

  // 添加标签
  // 限制标签唯一且长度不超过8个字符，非法输入返回 null
  Future<FollowUserTag?> addFollowTag(String tag) async {
    final String name = tag.trim();
    if (name.isEmpty) {
      return null;
    }
    if (getFollowTagExistByTag(name)) {
      return getFollowTag(name);
    }
    if (name.length > 8) {
      return null;
    }
    final String uniqueId = uuid.v4();
    final followUserTag = FollowUserTag(id: uniqueId, tag: name, userId: []);
    await tagBox.put(uniqueId, followUserTag);
    return followUserTag;
  }

  // 调整标签顺序（始终保持 followTag.id 作为 Hive key）
  Future updateFollowTagOrder(List<FollowUserTag> userTagList) async {
    final orderedIds = <String>[];
    final updates = <String, FollowUserTag>{};
    for (final tag in userTagList) {
      orderedIds.add(tag.id);
      updates[tag.id] = tag;
    }
    if (updates.isNotEmpty) {
      await tagBox.putAll(updates);
    }
    if (Get.isRegistered<LocalStorageService>()) {
      await LocalStorageService.instance.setValue(
        LocalStorageService.kFollowTagOrder,
        orderedIds,
      );
    }
  }

  bool getFollowExist(String id) {
    return followBox.containsKey(id);
  }

  List<FollowUser> getFollowList() {
    return followBox.values.toList();
  }

  Future addFollow(FollowUser follow) async {
    await followBox.put(follow.id, follow);
  }

  Future addFollows(Iterable<FollowUser> follows) async {
    await followBox.putAll({
      for (final follow in follows) follow.id: follow,
    });
  }

  Future deleteFollow(String id) async {
    await followBox.delete(id);
  }

  History? getHistory(String id) {
    if (historyBox.containsKey(id)) {
      return historyBox.get(id);
    }
    return null;
  }

  Future addOrUpdateHistory(History history) async {
    await historyBox.put(history.id, history);
  }

  List<History> getHistores() {
    var his = historyBox.values.toList();
    his.sort((a, b) => b.updateTime.compareTo(a.updateTime));
    return his;
  }
}
