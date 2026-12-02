import 'dart:async';
import 'dart:convert';

import 'package:get/get.dart';
import 'package:get_storage/get_storage.dart';
import 'package:oasx/api/api_client.dart';
import 'package:oasx/modules/common/controllers/progress_snackbar_controller.dart';
import 'package:oasx/modules/common/models/storage_key.dart';
import 'package:oasx/modules/home/models/config_model.dart';
import 'package:oasx/modules/home/models/taskitem_model.dart';
import 'package:oasx/service/websocket_service.dart';
import 'package:oasx/translation/i18n_content.dart';
import 'package:oasx/utils/extension_utils.dart';
import 'package:oasx/utils/platform_utils.dart';
import 'package:oasx/utils/time_utils.dart';
import 'package:oasx/modules/log/script_log_controller.dart';
import 'package:oasx/modules/log/script_log_browser_controller.dart';

part 'script_service_ws.dart';
part 'script_service_auto.dart';
part 'script_service_config.dart';

class ScriptService extends GetxService {
  final _storage = GetStorage();
  final wsService = Get.find<WebSocketService>();
  final scriptModelMap = <String, ScriptModel>{}.obs;
  final scriptOrderList = <String>[].obs;
  final autoScriptList = <String>[].obs;

  bool get _shouldSkipBackendReload {
    return PlatformUtils.isWeb && !ApiClient().hasConfiguredBackendAddress;
  }

  @override
  Future<void> onInit() async {
    _loadAutoScriptListFromStorage();
    await reloadFromServer();
    super.onInit();
  }

  @override
  Future<void> onClose() async {
    await Future.wait([
      ...scriptModelMap.keys.map(
        (e) => Future.wait([
          stopScript(e),
          wsService.close(e),
          Get.delete<ScriptLogController>(tag: e, force: true),
          Get.delete<ScriptLogBrowserController>(tag: e, force: true),
        ]),
      ),
    ]);
    scriptModelMap.clear();
    super.onClose();
  }

  void addScriptModel(dynamic sm) {
    if (sm is String) {
      sm = ScriptModel(sm);
    }
    if (scriptModelMap.containsKey(sm.name)) return;
    scriptModelMap[sm.name] = sm;
    if (!scriptOrderList.contains(sm.name)) {
      scriptOrderList.add(sm.name);
    }
  }

  void updateScriptModel(ScriptModel sm) {
    if (!scriptModelMap.containsKey(sm.name)) return;
    scriptModelMap[sm.name] = sm;
  }

  void addOrUpdateScriptModel(ScriptModel sm) {
    if (scriptModelMap.containsKey(sm.name)) {
      updateScriptModel(sm);
    } else {
      addScriptModel(sm);
    }
  }

  void deleteScriptModel(String name) {
    if (!scriptModelMap.containsKey(name)) return;
    scriptModelMap.remove(name);
    wsService.close(name);
    autoScriptList.removeWhere((e) => e == name);
    scriptOrderList.removeWhere((e) => e == name);
  }

  void syncScriptOrder(Iterable<String> scripts) {
    final normalized = scripts
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final savedOrder = _storage.read(StorageKey.homeScriptOrder.name);
    final validSet = normalized.toSet();
    scriptOrderList.value = <String>{
      if (savedOrder is List)
        ...savedOrder.whereType<String>().where(validSet.contains),
      ...normalized,
    }.toList();
    for (final name in normalized) {
      if (!scriptModelMap.containsKey(name)) {
        addScriptModel(name);
      }
    }
    final stale = scriptModelMap.keys
        .where((e) => !validSet.contains(e))
        .toList();
    for (final name in stale) {
      deleteScriptModel(name);
    }
  }

  void reorderScripts(List<String> visibleNames, int oldIndex, int newIndex) {
    if (oldIndex < 0 ||
        oldIndex >= visibleNames.length ||
        newIndex < 0 ||
        newIndex > visibleNames.length ||
        visibleNames.toSet().length != visibleNames.length ||
        visibleNames.any((name) => !scriptOrderList.contains(name))) {
      return;
    }
    final reordered = List<String>.of(visibleNames);
    if (newIndex > oldIndex) newIndex--;
    if (newIndex == oldIndex) return;
    reordered.insert(newIndex, reordered.removeAt(oldIndex));
    final visibleSet = visibleNames.toSet();
    final order = scriptOrderList.toList();
    var next = 0;
    // Keep filtered-out instances in their existing slots.
    for (var i = 0; i < order.length; i++) {
      if (visibleSet.contains(order[i])) order[i] = reordered[next++];
    }
    _storage.write(StorageKey.homeScriptOrder.name, order);
    scriptOrderList.value = order;
  }

  ScriptModel? findScriptModel(String name) {
    return scriptModelMap[name];
  }

  bool isRunning(String scriptName) {
    return scriptModelMap.containsKey(scriptName) &&
        scriptModelMap[scriptName]!.state.value == ScriptState.running;
  }

  Future<bool> tryCloseScriptWithReason(String scriptName) async {
    try {
      final scriptModel = findScriptModel(scriptName);
      if (scriptModel != null &&
          scriptModel.state.value == ScriptState.running) {
        Get.snackbar(
          I18n.tip.tr,
          I18n.configUpdateTip.tr,
          duration: const Duration(milliseconds: 2000),
        );
        return false;
      }
      await wsService.close(scriptName);
      return true;
    } catch (e) {
      if (e.toString().contains('not found')) {
        return true;
      }
      return false;
    }
  }

  Future<void> refreshScriptsFromServer() async {
    if (_shouldSkipBackendReload) {
      await resetDashboardState();
      return;
    }
    final latest = await ApiClient().getScriptList();
    syncScriptOrder(latest);
  }

  Future<void> reloadFromServer() async {
    if (_shouldSkipBackendReload) {
      await resetDashboardState();
      return;
    }
    final scriptList = await ApiClient().getScriptList();
    syncScriptOrder(scriptList);
    if (scriptList.isEmpty) {
      return;
    }
    await Future.wait(scriptList.map((name) => connectScript(name)));
  }

  Future<void> resetDashboardState() async {
    await wsService.closeAll();
    final names = scriptModelMap.keys.toList();
    for (final name in names) {
      if (Get.isRegistered<ScriptLogController>(tag: name)) {
        try {
          Get.delete<ScriptLogController>(tag: name, force: true);
        } catch (_) {}
      }
      if (Get.isRegistered<ScriptLogBrowserController>(tag: name)) {
        try {
          Get.delete<ScriptLogBrowserController>(tag: name, force: true);
        } catch (_) {}
      }
    }
    scriptModelMap.clear();
    scriptOrderList.clear();
  }
}
