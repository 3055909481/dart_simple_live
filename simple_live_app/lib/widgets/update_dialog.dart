import 'dart:io';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/services/update_service.dart';

/// 更新提示对话框。
///
/// - 非强制：用户可选择"立即更新"、"手动下载"或"暂不更新"
/// - 手动检查时忽略曾跳过的版本
/// - 下载中支持"取消下载"并展示当前状态与进度
class UpdateDialog {
  static bool _isShowing = false;

  /// 检查并处理更新。
  ///
  /// [manual] = true 表示用户主动点击，忽略跳过版本并给出反馈。
  static Future<void> check(BuildContext context, {bool manual = false}) async {
    if (_isShowing) return;
    final service = UpdateService.instance;
    if (service.checking.value) return;

    final info = await service.check(silent: !manual, ignoreSkipped: manual);
    if (info == null) {
      if (manual && context.mounted) {
        Get.snackbar(
          "检查更新",
          service.error.value != null
              ? "检查失败：${service.error.value}"
              : "当前已是最新版本",
          snackPosition: SnackPosition.BOTTOM,
        );
      }
      return;
    }
    if (!context.mounted) return;
    show(context, info);
  }

  /// 显示更新对话框。
  static void show(BuildContext context, AppRelease info) {
    if (_isShowing) return;
    _isShowing = true;

    final service = UpdateService.instance;
    service.clearUpdateError();

    final primaryLabel = Platform.isWindows ? "立即更新" : "前往下载";

    Get.dialog(
      AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.system_update, size: 22),
            SizedBox(width: 8),
            Text("发现新版本"),
          ],
        ),
        content: SizedBox(
          width: 360,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  "当前版本 ${service.currentVersion} → 新版本 ${info.version}",
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
                if (info.publishedAt.trim().isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    "发布时间：${info.publishedAt.trim()}",
                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                ],
                const SizedBox(height: 12),
                if (info.body.trim().isNotEmpty)
                  Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 200),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(15),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: SingleChildScrollView(
                      child: Text(
                        info.body.trim(),
                        style: const TextStyle(fontSize: 12, height: 1.5),
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                Obx(
                  () {
                    if (service.downloading.value) {
                      final statusText = service.downloadStatus.value.isNotEmpty
                          ? service.downloadStatus.value
                          : "下载中...";
                      final pct =
                          (service.downloadProgress.value * 100).toStringAsFixed(0);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          LinearProgressIndicator(
                            value: service.downloadProgress.value > 0
                                ? service.downloadProgress.value
                                : null,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            service.downloadProgress.value > 0
                                ? "$statusText $pct%"
                                : statusText,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ],
                      );
                    }
                    if (service.updateError.value != null) {
                      return Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          service.updateError.value!,
                          style: TextStyle(
                            fontSize: 12,
                            color: Get.theme.colorScheme.error,
                          ),
                        ),
                      );
                    }
                    return const SizedBox.shrink();
                  },
                ),
              ],
            ),
          ),
        ),
        actions: [
          Obx(
            () => TextButton(
              onPressed: () {
                if (service.downloading.value) {
                  service.cancelDownload();
                } else {
                  service.skipVersion(info.version);
                  Get.back();
                }
              },
              child: Text(service.downloading.value ? "取消下载" : "暂不更新"),
            ),
          ),
          if (Platform.isWindows)
            Obx(
              () => service.downloading.value
                  ? const SizedBox.shrink()
                  : TextButton(
                      onPressed: () => service.openReleasePage(info),
                      child: const Text("手动下载"),
                    ),
            ),
          Obx(
            () => ElevatedButton(
              onPressed: service.downloading.value
                  ? null
                  : () async {
                      try {
                        final ok = await service.update(info);
                        if (ok && Get.isDialogOpen == true) {
                          Get.back();
                        }
                      } catch (e) {
                        Log.e("更新失败: $e", StackTrace.current);
                        Get.snackbar(
                          "更新失败",
                          "$e",
                          snackPosition: SnackPosition.BOTTOM,
                        );
                      }
                    },
              child: Text(primaryLabel),
            ),
          ),
        ],
      ),
      barrierDismissible: false,
    ).whenComplete(() => _isShowing = false);
  }
}
