import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'dart:io';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'config/share_links.dart';
import 'controllers/ble_controller.dart';
import 'controllers/monitor_controller.dart';
import 'ota/ota_device_observation.dart';
import 'ota/ota_diagnostics.dart';
import 'ota/ota_experiment_config.dart';
import 'pages/main_app_page.dart';
import 'pages/home_page.dart';
import 'pages/monitor_page.dart';
import 'pages/ota_upgrade_page.dart';
import 'pages/saved_devices_page.dart';
import 'pages/speedometer_page.dart';
import 'pages/test_notification_page.dart';
import 'services/database_service.dart';
import 'services/android_gpx_import.dart';
import 'services/windows_gpx_import.dart';
import 'services/windows_gpx_launch.dart' show finishWindowsGpxSecondary;
import 'services/scan_settings_service.dart';
import 'services/alert_service.dart';
import 'services/app_update_service.dart';
import 'services/app_prompt_coordinator.dart';
import 'services/version_inventory_service.dart';
import 'services/feedback_service.dart';
import 'services/background_optimization_service.dart';
import 'services/deep_link_service.dart';
import 'services/ota_service.dart';
import 'services/account_service.dart';
import 'services/bluetooth_service.dart' as bt_service;
import 'services/responsive_service.dart';
import 'services/notification_service.dart';
import 'services/background_task_service.dart';
import 'companion/companion_runtime.dart';
import 'pages/companion_setup_page.dart';

bool _applicationVisible = false;
void showApplication() {
  if (_applicationVisible) return;
  _applicationVisible = true;
  runApp(const MyApp());
  if (Platform.isAndroid) unawaited(AndroidGpxImport.instance.start());
}

void registerCoreServices() {
  if (!Get.isRegistered<AccountService>()) Get.put(AccountService(), permanent: true);
  if (!Get.isRegistered<ScanSettingsService>()) Get.put(ScanSettingsService(), permanent: true);
  if (!Get.isRegistered<bt_service.BluetoothService>()) Get.put(bt_service.BluetoothService(), permanent: true);
  if (!Get.isRegistered<BleController>()) Get.put(BleController(), permanent: true);
  if (!Get.isRegistered<MonitorController>()) Get.put(MonitorController(loadHistory: false), permanent: true);
  if (!Get.isRegistered<AppUpdateService>()) Get.put(AppUpdateService(), permanent: true);
  if (!Get.isRegistered<OtaService>()) {
    Get.put(OtaService(onOpenTask: () {
      if (Get.currentRoute != '/device-ota') Get.toNamed('/device-ota');
    }), permanent: true);
  }
  if (!Get.isRegistered<CompanionRuntime>()) Get.put(CompanionRuntime(onShowUi: showApplication), permanent: true);
}

void main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    int? secondaryExit;
    try {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final startup = await WindowsGpxImport.instance.start(arguments);
      secondaryExit = startup.exitCode;
    } catch (_) {
      // Never log paths or prevent an ordinary launch on a GPX setup error.
      debugPrint('Windows GPX startup unavailable');
    }
    // Returning from Dart main alone leaves the Windows message loop alive.
    // Only a file-only secondary can request exit, after closing its mailbox.
    if (secondaryExit != null) {
      await finishWindowsGpxSecondary(secondaryExit, () async {
        final response = await ServicesBinding.instance.exitApplication(
          ui.AppExitType.required,
          secondaryExit,
        );
        return response == ui.AppExitResponse.exit;
      });
      return;
    }
  }

  const observation = OtaDeviceObservationConfig.fromBuild;
  await OtaExperimentRuntime.current.initialize(expectedTarget: observation.target);
  await OtaDiagnostics.current.initialize(
    enabled: observation.enabled,
    target: observation.target,
    sentinel: observation.sentinel,
  );
  final experiment = OtaExperimentRuntime.current.config;
  if (experiment != null) emitOtaObservation(experiment.observationLine);

  // Linux/macOS平台数据库初始化
  if (Platform.isLinux || Platform.isMacOS) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  try {
    // 初始化数据库
    await DatabaseService().database;
  } catch (e) {
    debugPrint('Database initialization error: $e');
  }

  // This also runs in the native retained engine before any Activity/page exists.
  registerCoreServices();
  if (Platform.isAndroid) {
    final hasActivity = await const MethodChannel('trace/companion').invokeMethod<bool>('hasActivity');
    if (hasActivity == true) showApplication();
  } else {
    showApplication();
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    // 初始化响应式服务的屏幕信息
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (Get.isRegistered<ResponsiveService>()) {
        Get.find<ResponsiveService>()
            .updateScreenInfo(MediaQuery.of(context).size);
      }
    });
    return LayoutBuilder(
      builder: (context, constraints) {
        // 实时更新屏幕尺寸
        if (Get.isRegistered<ResponsiveService>()) {
          Get.find<ResponsiveService>().updateScreenInfo(
              Size(constraints.maxWidth, constraints.maxHeight));
        }

        return GetMaterialApp(
          navigatorObservers: [AppPromptCoordinator.instance],
          title: ShareLinks.appName,
          theme: ThemeData(
            primarySwatch: Colors.blue,
            fontFamily: 'Roboto',
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF4A90E2),
              brightness: Brightness.light,
            ),
            appBarTheme: const AppBarTheme(
              backgroundColor: Colors.white,
              foregroundColor: Color(0xFF2E3A59),
              elevation: 0,
              centerTitle: false,
            ),
            elevatedButtonTheme: ElevatedButtonThemeData(
              style: ElevatedButton.styleFrom(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
            cardTheme: const CardThemeData(
              elevation: 0,
            ),
          ),
          home: const MainAppPage(),
          initialBinding: BindingsBuilder(() {
            // 按依赖顺序注册服务
            Get.put(ResponsiveService(), permanent: true); // 首先注册响应式服务
            registerCoreServices();
            Get.put(AlertService(), permanent: true);
            Get.put(VersionInventoryService(
              readAppIdentity: Get.find<AppUpdateService>().getInstalledInventoryIdentity,
              canReport: () => !Get.find<OtaService>().isUpgrading &&
                  !Get.find<AppUpdateService>().isUpdating.value,
              runtimeActivity: [
                Get.find<OtaService>().taskActivity,
                Get.find<AppUpdateService>().isUpdating.stream,
              ],
            ), permanent: true);
            Get.find<MonitorController>().attachHistoryForUi();
            Get.put(FeedbackService(canSend: () => !Get.find<OtaService>().isUpgrading &&
              !Get.find<AppUpdateService>().isUpdating.value), permanent: true);
            Get.put(BackgroundOptimizationService(), permanent: true);

            // 初始化通知服务
            Get.put(NotificationService(), permanent: true);
            Get.put(BackgroundTaskService(), permanent: true);
            Get.put(DeepLinkService(), permanent: true);

            WidgetsBinding.instance.addPostFrameCallback((_) {
              Get.find<NotificationService>().initialize().catchError((Object error) {
                debugPrint('Notification initialization failed: $error');
              });
              if (!OtaExperimentRuntime.current.ready) return;
              // P3-3 T1a 设备观测（dev 分支 + dev APK 专用）。未显式注入
              // TRACE_DEV_DEVICE_OBSERVATION 时返回 null：不启动扫描、不产生
              // 任何日志，默认行为与改动前一致。启用但配置缺失/非法时只输出
              // 一行 OTA_OBS config=INVALID，不启动观测。
              OtaDeviceObserver.startFromBuild(
                startScan: () => Get.find<bt_service.BluetoothService>()
                    .startObservationScan(),
                stopScan: () => Get.find<BleController>().stopScan(),
                connect: (advertisement) =>
                    Get.find<bt_service.BluetoothService>()
                        .connectObservedDevice(advertisement),
                readIdentity: (address) =>
                    Get.find<OtaService>().readDeviceInfo(address),
                identityStatus: () => Get.find<OtaService>().upgradeStatus,
                // 终局清理（OBS-02）：观测连接占用的物理链路在 done 行之后
                // 拆除；从未绑定时（null）只需观测器已自理的停扫描。
                cleanup: (address) async {
                  if (address == null) return;
                  await Get.find<bt_service.BluetoothService>()
                      .disconnectOtaDeviceByAddress(address);
                },
              );
            });
          }),
          getPages: [
            GetPage(name: '/companion-setup', page: () => const CompanionSetupPage()),
            GetPage(name: '/device-ota', page: () => const OtaUpgradePage()),
            GetPage(name: '/main', page: () => const MainAppPage()),
            GetPage(name: '/', page: () => const HomePage()),
            GetPage(name: '/monitor', page: () => const MonitorPage()),
            GetPage(
                name: '/saved-devices', page: () => const SavedDevicesPage()),
            GetPage(
                name: '/test-notification',
                page: () => const TestNotificationPage()),
            GetPage(
                name: '/speedometer', page: () => const SpeedometerPage()),
          ],
          debugShowCheckedModeBanner: false,
        );
      },
    );
  }
}
