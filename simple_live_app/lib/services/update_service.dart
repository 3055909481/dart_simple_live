import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/services/local_storage_service.dart';
import 'package:url_launcher/url_launcher_string.dart';

/// GitHub Releases 在线更新服务。
///
/// - 多源检测：raw version.json → jsDelivr version.json → releases.atom → GitHub API
/// - 支持跳过版本（手动检查时忽略跳过）
/// - Windows：支持 zip 覆盖更新与 exe/msix 安装包，含文件名兼容（`+` → `.`）、
///   镜像回退、文件完整性校验、PID 精确等待、目录可写检测（UAC 提权或切换安装包）、
///   失败自动回滚与日志弹窗
class UpdateService extends GetxService {
  static UpdateService get instance => Get.find<UpdateService>();

  static const String _repo = "3055909481/dart_simple_live";
  static const String _versionJsonUrl =
      "https://raw.githubusercontent.com/$_repo/master/version.json";
  static const String _versionJsonMirrorUrl =
      "https://cdn.jsdelivr.net/gh/$_repo@master/version.json";
  static const String _atomUrl = "https://github.com/$_repo/releases.atom";
  static const String _latestApiUrl =
      "https://api.github.com/repos/$_repo/releases/latest";
  static const String _ghProxyPrefix = "https://gh-proxy.com/";
  static const String _skipVersionKey = "UpdateSkipVersion";
  static const String _lastCheckKey = "UpdateLastCheck";
  static const int _minValidAssetBytes = 100 * 1024;

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 20),
    headers: {
      "User-Agent": "SimpleLive-UpdateChecker",
    },
  ));

  /// 退出前优雅清理回调（由 main.dart 注入，避免循环依赖）。
  Future<void> Function()? onBeforeExit;

  final RxBool checking = false.obs;
  final Rxn<AppRelease> release = Rxn<AppRelease>();
  final RxnString error = RxnString();
  final RxDouble downloadProgress = 0.0.obs;
  final RxBool downloading = false.obs;
  final RxString downloadStatus = "".obs;

  /// 更新过程中的错误，供对话框内直接展示（snackbar 会被 dialog 遮挡）。
  final RxnString updateError = RxnString();

  CancelToken? _downloadCancelToken;
  static String? _cachedSkipVersion;

  String get currentVersion => Utils.packageInfo.version;

  @override
  void onInit() {
    super.onInit();
    unawaited(loadSkipVersion());
  }

  @override
  void onClose() {
    _downloadCancelToken?.cancel("service closed");
    _downloadCancelToken = null;
    _dio.close(force: true);
    super.onClose();
  }

  void clearUpdateError() {
    updateError.value = null;
    downloadStatus.value = "";
  }

  void cancelDownload() {
    _downloadCancelToken?.cancel("user cancelled");
  }

  /// 检查更新。返回是否有新版本；静默模式不弹错误。
  ///
  /// [ignoreSkipped] 为 true 时忽略用户曾跳过的版本（手动检查场景）。
  Future<AppRelease?> check({
    bool silent = true,
    bool ignoreSkipped = false,
  }) async {
    checking.value = true;
    error.value = null;
    try {
      final ts = DateTime.now().millisecondsSinceEpoch;
      AppRelease? info;

      // 1) 主源：raw version.json
      info = await _tryFetchVersionJson("$_versionJsonUrl?ts=$ts");
      // 2) 镜像：jsDelivr version.json
      info ??= await _tryFetchVersionJson("$_versionJsonMirrorUrl?ts=$ts");
      // 3) 兜底：releases.atom（无限流）
      info ??= await _tryCheckViaAtom();
      // 4) 最后兜底：GitHub Releases API latest
      info ??= await _tryCheckViaApi();

      if (info == null) {
        error.value = "无法获取版本信息，请检查网络或代理设置";
        return null;
      }
      release.value = info;

      try {
        await LocalStorageService.instance.setValue(
          _lastCheckKey,
          DateTime.now().millisecondsSinceEpoch,
        );
      } catch (_) {}

      if (!_isNewer(info.version, currentVersion)) {
        return null;
      }
      if (!ignoreSkipped && _isSkipped(info.version)) {
        return null;
      }
      return info;
    } catch (e) {
      error.value = _friendlyUpdateError(e);
      if (!silent) {
        Log.e("检查更新失败: $e", StackTrace.current);
      }
      return null;
    } finally {
      checking.value = false;
    }
  }

  Future<AppRelease?> _tryFetchVersionJson(String url) async {
    try {
      final resp = await _dio.get(
        url,
        options: Options(
          responseType: ResponseType.plain,
          headers: {"Accept": "text/plain, application/json"},
        ),
      );
      if (resp.statusCode != 200 || resp.data == null) return null;
      final decoded = resp.data is String
          ? jsonDecode(resp.data as String)
          : resp.data;
      if (decoded is Map) {
        return _parseVersionJson(decoded);
      }
    } catch (e) {
      Log.d("检查更新源失败 ($url): $e");
    }
    return null;
  }

  Future<AppRelease?> _tryCheckViaAtom() async {
    try {
      final resp = await _dio.get(
        _atomUrl,
        options: Options(
          responseType: ResponseType.plain,
          headers: {"User-Agent": "Mozilla/5.0"},
        ),
      );
      if (resp.statusCode != 200 || resp.data == null) return null;
      final xml = resp.data.toString();
      final linkMatch = RegExp(
        r'<entry>[\s\S]*?<link[^>]*href="([^"]+)"',
      ).firstMatch(xml);
      final contentMatch =
          RegExp(r'<entry>[\s\S]*?<content[^>]*>([\s\S]*?)</content>')
              .firstMatch(xml);
      if (linkMatch == null) return null;

      final htmlUrl = linkMatch.group(1) ?? "";
      final tag = htmlUrl.split('/').last;
      if (tag.isEmpty) return null;
      final body = _decodeHtml(contentMatch?.group(1) ?? "");
      final base = "https://github.com/$_repo/releases/download/$tag/";
      final ver = _normalizeVersion(tag);
      final assets = <ReleaseAsset>[
        for (final name in <String>[
          "simple_live_app-$ver-windows.zip",
          "simple_live_app-$ver-windows.exe",
          "simple_live_app-$ver-windows.msix",
        ])
          ReleaseAsset(name: name, downloadUrl: "$base$name", size: 0),
      ];
      return AppRelease(
        version: ver,
        tag: tag,
        body: body,
        htmlUrl: htmlUrl,
        publishedAt: "",
        assets: assets,
      );
    } catch (e) {
      Log.d("检查更新 atom 源失败: $e");
      return null;
    }
  }

  Future<AppRelease?> _tryCheckViaApi() async {
    try {
      final resp = await _dio.get(
        _latestApiUrl,
        options: Options(
          headers: {"Accept": "application/vnd.github+json"},
        ),
      );
      if (resp.statusCode != 200 || resp.data == null) return null;
      final raw = resp.data is String
          ? jsonDecode(resp.data as String)
          : resp.data;
      if (raw is! Map) return null;
      final tag = (raw["tag_name"] ?? "").toString();
      if (tag.isEmpty) return null;
      final assets = <ReleaseAsset>[];
      final rawAssets = raw["assets"];
      if (rawAssets is List) {
        for (final a in rawAssets) {
          if (a is! Map) continue;
          final name = a["name"]?.toString() ?? "";
          final url = a["browser_download_url"]?.toString() ?? "";
          final size = (a["size"] as num?)?.toInt() ?? 0;
          if (name.isNotEmpty && url.isNotEmpty) {
            assets.add(ReleaseAsset(name: name, downloadUrl: url, size: size));
          }
        }
      }
      return AppRelease(
        version: _normalizeVersion(tag),
        tag: tag,
        body: (raw["body"] ?? "").toString(),
        htmlUrl: (raw["html_url"] ??
                "https://github.com/$_repo/releases/tag/$tag")
            .toString(),
        publishedAt: (raw["published_at"] ?? "").toString(),
        assets: assets,
      );
    } catch (e) {
      Log.d("检查更新 GitHub API 失败: $e");
      return null;
    }
  }

  AppRelease? _parseVersionJson(Map data) {
    final version = (data["version"] ?? "").toString();
    if (version.isEmpty) return null;
    final tag = (data["tag"] ?? "v$version").toString();
    final assets = <ReleaseAsset>[];
    final rawAssets = data["assets"];
    if (rawAssets is Map) {
      final base = "https://github.com/$_repo/releases/download/$tag/";
      rawAssets.forEach((key, value) {
        if (value is Map) {
          value.forEach((k, name) {
            if (name is String && name.isNotEmpty) {
              assets.add(ReleaseAsset(
                name: name,
                downloadUrl: "$base$name",
                size: 0,
              ));
            }
          });
        } else if (value is String && value.isNotEmpty) {
          assets.add(ReleaseAsset(
            name: value,
            downloadUrl: "$base$value",
            size: 0,
          ));
        }
      });
    }
    return AppRelease(
      version: _normalizeVersion(version),
      tag: tag,
      body: (data["notes"] ?? "").toString(),
      htmlUrl: (data["releasePage"] ??
              "https://github.com/$_repo/releases/tag/$tag")
          .toString(),
      publishedAt: (data["released"] ?? "").toString(),
      assets: assets,
    );
  }

  /// 简易 HTML 实体解码（atom content 是转义的 HTML）。
  String _decodeHtml(String text) {
    return text
        .replaceAll("&lt;", "<")
        .replaceAll("&gt;", ">")
        .replaceAll("&quot;", '"')
        .replaceAll("&#39;", "'")
        .replaceAll("&amp;", "&")
        .replaceAll(RegExp(r'<[^>]+>'), " ")
        .replaceAll(RegExp(r'[ \t]+'), " ")
        .trim();
  }

  /// 用户选择"暂不更新"：记住该版本，启动时不再提示。
  Future<void> skipVersion(String version) async {
    try {
      await LocalStorageService.instance.setValue(_skipVersionKey, version);
      _cachedSkipVersion = version;
    } catch (_) {}
  }

  bool _isSkipped(String version) => _cachedSkipVersion == version;

  /// 启动时载入跳过版本（在 initServices 之后调用）。
  Future<void> loadSkipVersion() async {
    try {
      _cachedSkipVersion = LocalStorageService.instance.getValue<String>(
        _skipVersionKey,
        "",
      );
    } catch (_) {
      _cachedSkipVersion = null;
    }
  }

  /// 打开 Release 页面供手动下载。
  Future<bool> openReleasePage(AppRelease info) async {
    final url = info.htmlUrl.isNotEmpty
        ? info.htmlUrl
        : "https://github.com/$_repo/releases";
    try {
      return await launchUrlString(url, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  /// 执行更新。非 Windows 平台打开下载页。
  Future<bool> update(AppRelease info) async {
    if (Platform.isWindows) {
      return _updateWindows(info);
    }
    return openReleasePage(info);
  }

  /// Windows 自动更新。
  Future<bool> _updateWindows(AppRelease info) async {
    final appDir = p.dirname(Platform.resolvedExecutable);
    final writable = await _canWriteDirectory(appDir);

    final asset = _pickWindowsAsset(info, preferInstaller: !writable);
    if (asset == null || asset.downloadUrl.isEmpty) {
      updateError.value = "未找到适用于 Windows 的安装包，请点击“手动下载”。";
      return false;
    }

    final lowerName = asset.name.toLowerCase();
    // msix 交由系统浏览器/安装器处理
    if (lowerName.endsWith(".msix")) {
      return await launchUrlString(
        asset.downloadUrl,
        mode: LaunchMode.externalApplication,
      );
    }

    final isExe = lowerName.endsWith(".exe");
    final ext = isExe ? ".exe" : ".zip";

    downloading.value = true;
    downloadProgress.value = 0;
    downloadStatus.value = "正在准备下载...";
    updateError.value = null;
    final cancelToken = CancelToken();
    _downloadCancelToken = cancelToken;

    try {
      final tempDir = await getTemporaryDirectory();
      final savePath = p.join(tempDir.path, "simple_live_update$ext");
      final saveFile = File(savePath);
      if (await saveFile.exists()) {
        await saveFile.delete();
      }

      await _downloadAssetWithFallbacks(
        info: info,
        asset: asset,
        ext: ext,
        savePath: savePath,
        cancelToken: cancelToken,
      );

      if (isExe) {
        downloadStatus.value = "正在启动安装程序...";
        await Process.start(
          savePath,
          const [],
          mode: ProcessStartMode.detached,
          runInShell: true,
        );
      } else {
        downloadStatus.value = "正在启动更新脚本...";
        final scriptPath = p.join(tempDir.path, "simple_live_update.ps1");
        final logPath = p.join(tempDir.path, "simple_live_update.log");
        final launcherPath =
            p.join(tempDir.path, "simple_live_update_launcher.cmd");
        final script = _buildWindowsUpdateScript(
          zipPath: savePath,
          appDir: appDir,
          exeName: p.basename(Platform.resolvedExecutable),
          targetPid: pid,
          logPath: logPath,
        );
        await File(scriptPath).writeAsString('\uFEFF$script', encoding: utf8);

        if (writable) {
          // Use a .cmd launcher + `cmd /c start /min` so the updater survives
          // the Flutter GUI process exiting (detached powershell.exe alone can
          // terminate before executing the script under Windows GUI subsystems).
          final launcher = '@echo off\r\n'
              'echo [%date% %time%] Launcher started >> "$logPath"\r\n'
              'powershell.exe -NoProfile -NonInteractive -InputFormat None '
              '-ExecutionPolicy Bypass -WindowStyle Hidden '
              '-File "$scriptPath"\r\n';
          await File(launcherPath).writeAsString(launcher, encoding: utf8);
          await Process.start(
            "cmd.exe",
            ["/c", "start", "", "/min", launcherPath],
            mode: ProcessStartMode.detached,
          );
        } else {
          // 目录不可写（例如 Program Files），请求 UAC 提权执行替换脚本
          final escapedScript = scriptPath.replaceAll("'", "''");
          await Process.start(
            "cmd.exe",
            [
              "/c",
              "powershell.exe",
              "-NoProfile",
              "-NonInteractive",
              "-InputFormat",
              "None",
              "-Command",
              "Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList '-NoProfile','-NonInteractive','-InputFormat','None','-ExecutionPolicy','Bypass','-File','$escapedScript'",
            ],
            mode: ProcessStartMode.detached,
          );
        }
        // 给 cmd.exe 留出创建独立子进程的时间，避免 exit(0) 过快终止启动器
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }

      await _prepareForExit();
      exit(0);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        updateError.value = "已取消下载";
        return false;
      }
      Log.e("Windows 自动更新失败: $e", StackTrace.current);
      updateError.value = _friendlyUpdateError(e);
      return false;
    } catch (e) {
      Log.e("Windows 自动更新失败: $e", StackTrace.current);
      updateError.value = _friendlyUpdateError(e);
      return false;
    } finally {
      if (identical(_downloadCancelToken, cancelToken)) {
        _downloadCancelToken = null;
      }
      downloading.value = false;
      downloadStatus.value = "";
    }
  }

  /// 多候选 URL 下载并校验文件完整性。
  Future<void> _downloadAssetWithFallbacks({
    required AppRelease info,
    required ReleaseAsset asset,
    required String ext,
    required String savePath,
    required CancelToken cancelToken,
  }) async {
    final candidates = <String>[];
    void addCandidate(String url) {
      if (url.isNotEmpty && !candidates.contains(url)) {
        candidates.add(url);
      }
    }

    addCandidate(asset.downloadUrl);
    // GitHub Release 上传时会自动将文件名中的 '+' 转为 '.'
    if (asset.name.contains('+')) {
      final dotName = asset.name.replaceAll('+', '.');
      addCandidate(asset.downloadUrl.replaceFirst(asset.name, dotName));
    }

    Object? lastError;
    bool apiQueried = false;

    for (var i = 0; i < candidates.length; i++) {
      if (cancelToken.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: candidates[i]),
          reason: "user cancelled",
        );
      }
      final url = candidates[i];
      downloadStatus.value = i == 0 ? "正在下载更新包..." : "主源失败，正在尝试备用地址...";
      downloadProgress.value = 0;
      try {
        await _downloadToFile(url, savePath, cancelToken: cancelToken);
        downloadStatus.value = "正在校验安装包...";
        final valid = await _verifyDownloadedFile(File(savePath), ext);
        if (!valid) {
          await _safeDeleteFile(savePath);
          throw const FormatException("下载的更新包不完整或已损坏");
        }
        return;
      } catch (e) {
        if (cancelToken.isCancelled ||
            (e is DioException && e.type == DioExceptionType.cancel)) {
          await _safeDeleteFile(savePath);
          rethrow;
        }
        await _safeDeleteFile(savePath);
        lastError = e;

        // 遇到 404 时用 GitHub API 查询该 tag 的真实资产名
        if (!apiQueried &&
            e is DioException &&
            e.response?.statusCode == 404) {
          apiQueried = true;
          final realUrl = await _resolveRealAssetUrl(info.tag, asset.name);
          if (realUrl != null) {
            addCandidate(realUrl);
          }
        }
        // 直连 github.com 网络失败/超时时追加镜像地址
        if (url.startsWith("https://github.com/") &&
            e is DioException &&
            (e.type == DioExceptionType.connectionError ||
                e.type == DioExceptionType.connectionTimeout ||
                e.type == DioExceptionType.receiveTimeout ||
                e.type == DioExceptionType.sendTimeout)) {
          addCandidate("$_ghProxyPrefix$url");
        }
      }
    }

    if (lastError != null) {
      throw lastError;
    }
    throw const FormatException("未找到可用的下载地址");
  }

  Future<bool> _verifyDownloadedFile(File file, String ext) async {
    try {
      if (!await file.exists()) return false;
      final size = await file.length();
      if (size < _minValidAssetBytes) return false;
      final raf = await file.open(mode: FileMode.read);
      try {
        final header = await raf.read(4);
        if (ext == ".zip") {
          return header.length >= 4 &&
              header[0] == 0x50 &&
              header[1] == 0x4B &&
              header[2] == 0x03 &&
              header[3] == 0x04;
        }
        if (ext == ".exe") {
          return header.length >= 2 && header[0] == 0x4D && header[1] == 0x5A;
        }
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  Future<bool> _canWriteDirectory(String dirPath) async {
    final probe = File(
      p.join(dirPath, ".sl_write_probe_${DateTime.now().microsecondsSinceEpoch}"),
    );
    try {
      await probe.writeAsString("", flush: true);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _safeDeleteFile(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }

  Future<void> _prepareForExit() async {
    final callback = onBeforeExit;
    if (callback != null) {
      try {
        await callback().timeout(const Duration(seconds: 4));
      } catch (_) {}
    }
    try {
      await Hive.close();
    } catch (_) {}
  }

  /// 把下载异常转成简短的中文提示。
  String _friendlyUpdateError(Object e) {
    if (e is FormatException) {
      return e.message;
    }
    if (e is DioException) {
      final status = e.response?.statusCode;
      if (status == 404) {
        return "新版本安装包尚未就绪，请稍后再试，或点击“手动下载”。";
      }
      if (status != null && status >= 500) {
        return "更新服务器暂时不可用（$status），请稍后重试。";
      }
      switch (e.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.sendTimeout:
          return "下载超时，请检查网络或尝试“手动下载”。";
        case DioExceptionType.connectionError:
          return "无法连接更新服务器，请检查网络或代理设置。";
        case DioExceptionType.cancel:
          return "已取消下载。";
        default:
          return "下载更新包失败，请稍后重试。";
      }
    }
    return "更新失败，请稍后重试或点击“手动下载”。";
  }

  Future<void> _downloadToFile(
    String url,
    String savePath, {
    required CancelToken cancelToken,
  }) async {
    await _dio.download(
      url,
      savePath,
      cancelToken: cancelToken,
      options: Options(receiveTimeout: const Duration(minutes: 5)),
      onReceiveProgress: (received, total) {
        if (total > 0) {
          downloadProgress.value = (received / total).clamp(0.0, 1.0);
        }
      },
    );
  }

  /// 404 时通过 GitHub API 查询 tag 下的真实资产名。
  Future<String?> _resolveRealAssetUrl(String tag, String requestedName) async {
    try {
      final resp = await _dio.get(
        "https://api.github.com/repos/$_repo/releases/tags/$tag",
        options: Options(
          headers: {"Accept": "application/vnd.github+json"},
        ),
      );
      final raw = resp.data is String
          ? jsonDecode(resp.data as String)
          : resp.data;
      if (raw is! Map) return null;
      final assets = raw["assets"];
      if (assets is! List) return null;
      final wanted = requestedName.toLowerCase();
      for (final a in assets) {
        if (a is! Map) continue;
        final name = a["name"]?.toString() ?? "";
        if (name.toLowerCase() == wanted) {
          return a["browser_download_url"]?.toString();
        }
      }
      final wantedExt = p.extension(wanted);
      for (final a in assets) {
        if (a is! Map) continue;
        final name = a["name"]?.toString() ?? "";
        final lower = name.toLowerCase();
        if (lower.contains("windows") && lower.endsWith(wantedExt)) {
          return a["browser_download_url"]?.toString();
        }
      }
    } catch (_) {}
    return null;
  }

  /// 选择 Windows 更新包：默认优先 zip（免安装覆盖），目录不可写时优先 exe 安装器。
  ReleaseAsset? _pickWindowsAsset(
    AppRelease info, {
    bool preferInstaller = false,
  }) {
    final order = preferInstaller
        ? const [".exe", ".zip", ".msix"]
        : const [".zip", ".exe", ".msix"];
    for (final ext in order) {
      for (final a in info.assets) {
        final name = a.name.toLowerCase();
        if (name.contains("windows") && name.endsWith(ext)) {
          return a;
        }
      }
    }
    return null;
  }

  String _buildWindowsUpdateScript({
    required String zipPath,
    required String appDir,
    required String exeName,
    required int targetPid,
    required String logPath,
  }) {
    return r'''
$ErrorActionPreference = 'Stop'
$zip = 'ZIPPATH'
$appDir = 'APPDIR'
$exeName = 'EXENAME'
$targetPid = TARGETPID
$logFile = 'LOGPATH'
$exeFull = Join-Path $appDir $exeName
$backup = Join-Path $env:TEMP 'simple_live_update_backup'
$tempExtract = Join-Path $env:TEMP 'simple_live_update_extract'

function Write-Log($msg) {
  try {
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Add-Content -Path $logFile -Value "[$ts] $msg" -Encoding UTF8 -ErrorAction SilentlyContinue
  } catch {}
}

function Show-ErrorBox($msg) {
  try {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show(
      "$msg`nLog: $logFile",
      'Simple Live Update Failed',
      [System.Windows.Forms.MessageBoxButtons]::OK,
      [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
  } catch {}
}

$backedUp = $false
try {
  Write-Log "Update started. pid=$targetPid appDir=$appDir zip=$zip"

  # Wait for the exact app process to exit
  try {
    Wait-Process -Id $targetPid -Timeout 30 -ErrorAction SilentlyContinue
  } catch {}
  Start-Sleep -Milliseconds 800

  # Extract archive into temp dir
  if (Test-Path $tempExtract) { Remove-Item -Recurse -Force $tempExtract }
  New-Item -ItemType Directory -Path $tempExtract -Force | Out-Null
  Write-Log "Extracting archive..."
  Expand-Archive -Path $zip -DestinationPath $tempExtract -Force

  $sourceDir = $tempExtract
  $exeInZip = Get-ChildItem -Path $tempExtract -Filter $exeName -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($exeInZip) { $sourceDir = $exeInZip.Directory.FullName }
  Write-Log "Source dir: $sourceDir"

  # Backup current app dir to TEMP
  if (Test-Path $backup) { Remove-Item -Recurse -Force $backup }
  Copy-Item -Recurse -Force $appDir $backup
  $backedUp = $true
  Write-Log "Backup created at $backup"

  # Copy with retry to handle transient DLL/AV locks
  $copied = $false
  for ($attempt = 1; $attempt -le 10; $attempt++) {
    try {
      Copy-Item -Recurse -Force (Join-Path $sourceDir '*') $appDir
      $copied = $true
      break
    } catch {
      Write-Log "Copy attempt $attempt failed: $($_.Exception.Message)"
      Start-Sleep -Milliseconds 500
    }
  }
  if (-not $copied) {
    throw "Failed to copy extracted files after 10 attempts."
  }

  # Cleanup temp artifacts
  Remove-Item -Recurse -Force $tempExtract -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $backup -ErrorAction SilentlyContinue
  Remove-Item -Force $zip -ErrorAction SilentlyContinue

  Write-Log "Update succeeded. Restarting $exeFull"
  Start-Process -FilePath $exeFull -WorkingDirectory $appDir
} catch {
  $err = $_.Exception.Message
  Write-Log "Update failed: $err"
  if ($backedUp -and (Test-Path $backup)) {
    try {
      Copy-Item -Recurse -Force (Join-Path $backup '*') $appDir
      Write-Log "Rollback succeeded."
    } catch {
      Write-Log "Rollback failed: $($_.Exception.Message)"
    }
  }
  Show-ErrorBox "Update failed: $err"
  if (Test-Path $exeFull) {
    Start-Process -FilePath $exeFull -WorkingDirectory $appDir
  }
  exit 1
}
'''
        .replaceAll("ZIPPATH", zipPath.replaceAll("'", "''"))
        .replaceAll("APPDIR", appDir.replaceAll("'", "''"))
        .replaceAll("EXENAME", exeName.replaceAll("'", "''"))
        .replaceAll("TARGETPID", targetPid.toString())
        .replaceAll("LOGPATH", logPath.replaceAll("'", "''"));
  }

  /// 版本比较：1.10.0 > 1.9.0；同主版本时 1.0.38 > 1.0.38-beta.1。
  bool _isNewer(String latest, String current) {
    final a = _parseSemver(latest);
    final b = _parseSemver(current);
    for (var i = 0; i < 3; i += 1) {
      if (a.parts[i] > b.parts[i]) return true;
      if (a.parts[i] < b.parts[i]) return false;
    }
    if (a.prerelease.isEmpty && b.prerelease.isNotEmpty) return true;
    if (a.prerelease.isNotEmpty && b.prerelease.isEmpty) return false;
    if (a.prerelease.isNotEmpty && b.prerelease.isNotEmpty) {
      return a.prerelease.compareTo(b.prerelease) > 0;
    }
    return false;
  }

  ({List<int> parts, String prerelease}) _parseSemver(String version) {
    final normalized = _normalizeVersion(version);
    final dashIndex = normalized.indexOf('-');
    final core = dashIndex >= 0 ? normalized.substring(0, dashIndex) : normalized;
    final prerelease = dashIndex >= 0 ? normalized.substring(dashIndex + 1) : "";
    final parts = core.split(".");
    return (
      parts: [
        int.tryParse(parts.isNotEmpty ? parts[0] : "0") ?? 0,
        int.tryParse(parts.length > 1 ? parts[1] : "0") ?? 0,
        int.tryParse(parts.length > 2 ? parts[2] : "0") ?? 0,
      ],
      prerelease: prerelease,
    );
  }

  String _normalizeVersion(String v) {
    return v.replaceFirst(RegExp(r'^[vV]'), '').split('+').first.trim();
  }
}

/// Release 信息。
class AppRelease {
  final String version;
  final String tag;
  final String body;
  final String htmlUrl;
  final String publishedAt;
  final List<ReleaseAsset> assets;

  AppRelease({
    required this.version,
    required this.tag,
    required this.body,
    required this.htmlUrl,
    required this.publishedAt,
    required this.assets,
  });
}

class ReleaseAsset {
  final String name;
  final String downloadUrl;
  final int size;

  ReleaseAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
  });
}
