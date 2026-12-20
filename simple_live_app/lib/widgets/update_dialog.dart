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
                      child: _ReleaseNotesView(markdown: info.body.trim()),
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

/// 轻量级更新说明 Markdown 渲染组件（零第三方依赖）。
class _ReleaseNotesView extends StatelessWidget {
  final String markdown;

  const _ReleaseNotesView({required this.markdown});

  static final RegExp _headingReg = RegExp(r'^(#{1,4})\s+(.*)$');
  static final RegExp _unorderedReg = RegExp(r'^(\s*)[-*+]\s+(.*)$');
  static final RegExp _orderedReg = RegExp(r'^(\s*)(\d+)\.\s+(.*)$');
  static final RegExp _quoteReg = RegExp(r'^>\s?(.*)$');
  static final RegExp _hrReg = RegExp(r'^(-{3,}|\*{3,}|_{3,})$');
  static final RegExp _inlineReg = RegExp(
    r'`([^`]+)`|\*\*([^*]+)\*\*|__([^_]+)__|\[([^\]]+)\]\(([^)]+)\)|\*([^*]+)\*',
  );

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final baseStyle = DefaultTextStyle.of(context).style.copyWith(
          fontSize: 12,
          height: 1.5,
        );
    final lines = markdown.split(RegExp(r'\r?\n'));
    final children = <Widget>[];
    var lastWasBlank = false;

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) {
        if (!lastWasBlank && children.isNotEmpty) {
          children.add(const SizedBox(height: 6));
          lastWasBlank = true;
        }
        continue;
      }
      lastWasBlank = false;

      if (_hrReg.hasMatch(trimmed)) {
        children.add(const Divider(height: 12));
        continue;
      }

      final headingMatch = _headingReg.firstMatch(trimmed);
      if (headingMatch != null) {
        final level = headingMatch.group(1)!.length;
        final text = headingMatch.group(2)!.trim();
        final fontSize = level <= 2 ? 14.0 : 13.0;
        if (children.isNotEmpty) {
          children.add(const SizedBox(height: 6));
        }
        children.add(
          Text.rich(
            TextSpan(
              children: _parseInlineSpans(
                text,
                baseStyle.copyWith(
                  fontSize: fontSize,
                  fontWeight: FontWeight.w600,
                ),
                colorScheme,
              ),
            ),
          ),
        );
        children.add(const SizedBox(height: 4));
        continue;
      }

      final unorderedMatch = _unorderedReg.firstMatch(rawLine);
      if (unorderedMatch != null) {
        final indent = unorderedMatch.group(1)!.length;
        final content = unorderedMatch.group(2)!.trim();
        final nested = indent >= 2;
        children.add(
          Padding(
            padding: EdgeInsets.only(
              left: nested ? 14 : 2,
              bottom: 3,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  nested ? '◦ ' : '• ',
                  style: baseStyle.copyWith(fontWeight: FontWeight.w600),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: _parseInlineSpans(
                        content,
                        baseStyle,
                        colorScheme,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        continue;
      }

      final orderedMatch = _orderedReg.firstMatch(rawLine);
      if (orderedMatch != null) {
        final indent = orderedMatch.group(1)!.length;
        final number = orderedMatch.group(2)!;
        final content = orderedMatch.group(3)!.trim();
        children.add(
          Padding(
            padding: EdgeInsets.only(
              left: indent >= 2 ? 14 : 2,
              bottom: 3,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$number. ',
                  style: baseStyle.copyWith(fontWeight: FontWeight.w500),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: _parseInlineSpans(
                        content,
                        baseStyle,
                        colorScheme,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        continue;
      }

      final quoteMatch = _quoteReg.firstMatch(trimmed);
      if (quoteMatch != null) {
        final content = quoteMatch.group(1)!.trim();
        children.add(
          Container(
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: const EdgeInsets.only(left: 8, top: 2, bottom: 2),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: colorScheme.primary.withAlpha(140),
                  width: 3,
                ),
              ),
            ),
            child: Text.rich(
              TextSpan(
                children: _parseInlineSpans(
                  content,
                  baseStyle.copyWith(color: colorScheme.onSurface.withAlpha(200)),
                  colorScheme,
                ),
              ),
            ),
          ),
        );
        continue;
      }

      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: Text.rich(
            TextSpan(
              children: _parseInlineSpans(trimmed, baseStyle, colorScheme),
            ),
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }

  List<InlineSpan> _parseInlineSpans(
    String text,
    TextStyle baseStyle,
    ColorScheme colorScheme,
  ) {
    final spans = <InlineSpan>[];
    var start = 0;
    for (final match in _inlineReg.allMatches(text)) {
      if (match.start > start) {
        spans.add(TextSpan(
          text: text.substring(start, match.start),
          style: baseStyle,
        ));
      }
      if (match.group(1) != null) {
        spans.add(TextSpan(
          text: ' ${match.group(1)!} ',
          style: baseStyle.copyWith(
            fontFamily: 'monospace',
            fontSize: (baseStyle.fontSize ?? 12) - 0.5,
            backgroundColor: colorScheme.onSurface.withAlpha(24),
          ),
        ));
      } else if (match.group(2) != null || match.group(3) != null) {
        spans.add(TextSpan(
          text: match.group(2) ?? match.group(3)!,
          style: baseStyle.copyWith(fontWeight: FontWeight.w600),
        ));
      } else if (match.group(4) != null) {
        spans.add(TextSpan(
          text: match.group(4)!,
          style: baseStyle.copyWith(
            color: colorScheme.primary,
            decoration: TextDecoration.underline,
          ),
        ));
      } else if (match.group(6) != null) {
        spans.add(TextSpan(
          text: match.group(6)!,
          style: baseStyle.copyWith(fontStyle: FontStyle.italic),
        ));
      }
      start = match.end;
    }
    if (start < text.length) {
      spans.add(TextSpan(
        text: text.substring(start),
        style: baseStyle,
      ));
    }
    return spans;
  }
}
