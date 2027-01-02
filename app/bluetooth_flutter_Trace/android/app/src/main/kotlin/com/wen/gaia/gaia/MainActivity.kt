package com.wen.gaia.gaia

import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.lifecycle.Lifecycle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity: FlutterActivity() {
    private var deepLinkChannel: MethodChannel? = null
    private var appUpdateChannel: MethodChannel? = null
    private val gpxImports by lazy { GpxImportBridge.shared(applicationContext) }
    internal val gpxIntake by lazy { GpxIntake(gpxImports::enqueue) }

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        FlutterEngineCache.getInstance().get(DeviceOtaBridge.ENGINE_ID)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        CompanionLifecycle.created(applicationContext, intent)
        val original = intent
        val internal = DeviceOtaBridge.isInternalOpen(original)
        gpxIntake.restore(savedInstanceState)
        if (internal) {
            setIntent(withoutInternalUri(original))
        } else {
            gpxIntake.external(original, cold = true, restored = savedInstanceState != null)
                ?.let { setIntent(it) }
        }
        // Flutter reads the initial Intent during this call, before configuration.
        super.onCreate(savedInstanceState)
        if (internal) DeviceOtaBridge.consumeOpen(original)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        gpxIntake.save(outState)
        super.onSaveInstanceState(outState)
    }

    private fun withoutInternalUri(intent: Intent): Intent = Intent(intent).setData(null)

    override fun onResume() {
        super.onResume()
        CompanionLifecycle.ui(applicationContext, "resumed")
        DeviceOtaBridge.lifecycle(this, true)
        CompanionBridge.lifecycle(this, true)
        gpxImports.lifecycle(this, true)
        if (CompanionBridge.enabled(applicationContext)) {
            try {
                CompanionBridge.restore(applicationContext)
                CompanionService.start(applicationContext, "foreground")
            } catch (_: Exception) {
                CompanionBridge.preferences(applicationContext).edit().putString("lastResult", "SCHEDULING_REJECTED").apply()
            }
        }
    }

    override fun onPause() {
        CompanionLifecycle.ui(applicationContext, "paused")
        DeviceOtaBridge.lifecycle(this, false)
        CompanionBridge.lifecycle(this, false)
        gpxImports.lifecycle(this, false)
        super.onPause()
    }

    override fun onStop() {
        CompanionLifecycle.ui(applicationContext, "stopped")
        super.onStop()
    }

    override fun onDestroy() {
        gpxImports.lifecycle(this, false)
        CompanionLifecycle.ui(applicationContext, if (isChangingConfigurations) "recreated" else "destroyed")
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        DeviceOtaBridge.install(flutterEngine, this)
        CompanionBridge.install(flutterEngine, applicationContext, this)
        AppPatchBridge.install(flutterEngine, applicationContext)
        gpxImports.install(flutterEngine.dartExecutor.binaryMessenger)
        deepLinkChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DEEP_LINK_CHANNEL
        )
        deepLinkChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialLink" -> result.success(intent?.dataString)
                else -> result.notImplemented()
            }
        }
        appUpdateChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            APP_UPDATE_CHANNEL
        )
        appUpdateChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppInfo" -> result.success(getAppInfo())
                "canRequestPackageInstalls" -> result.success(canRequestPackageInstalls())
                "installApk" -> {
                    val apkPath = call.argument<String>("apkPath")
                    installApk(apkPath, result)
                }
                "startUpdateForegroundService" -> {
                    val status = call.argument<String>("status") ?: "正在准备更新..."
                    val progress = call.argument<Int>("progress") ?: -1
                    result.success(UpdateForegroundService.start(applicationContext, status, progress))
                }
                "updateUpdateForegroundService" -> {
                    val status = call.argument<String>("status") ?: "正在更新..."
                    val progress = call.argument<Int>("progress") ?: -1
                    result.success(UpdateForegroundService.start(applicationContext, status, progress))
                }
                "stopUpdateForegroundService" -> {
                    result.success(UpdateForegroundService.stop(applicationContext))
                }
                "showInstallReadyNotification" -> {
                    val apkPath = call.argument<String>("apkPath")
                    val status = call.argument<String>("status")
                        ?: "安装包已就绪，请点按继续安装"
                    result.success(
                        UpdateForegroundService.showInstallReadyNotification(
                            applicationContext,
                            apkPath,
                            packageName,
                            status,
                        )
                    )
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        val internal = DeviceOtaBridge.isInternalOpen(intent)
        val file = if (internal) null else gpxIntake.external(intent, cold = false)
        val delivered = if (internal) withoutInternalUri(intent) else file ?: intent
        // Still deliver to embedding/plugins, but never auto-route the private URI.
        super.onNewIntent(delivered)
        setIntent(delivered)
        if (internal) {
            DeviceOtaBridge.consumeOpen(intent)
            return
        }
        if (file != null) return
        intent.dataString?.let { link ->
            deepLinkChannel?.invokeMethod("onDeepLink", link)
        }
    }


    companion object {
        private const val DEEP_LINK_CHANNEL = "trace/deep_link"
        private const val APP_UPDATE_CHANNEL = "trace/app_update"
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        CompanionBridge.activityResult(applicationContext, requestCode, resultCode)
        gpxIntake.result(requestCode, resultCode, data)
    }

    private fun getAppInfo(): Map<String, Any> = CompanionBridge.appInfo(applicationContext)

    private fun installApk(apkPath: String?, result: MethodChannel.Result) {
        if (apkPath.isNullOrBlank()) {
            result.error("APK_PATH_EMPTY", "APK path is empty", null)
            return
        }
        val apkFile = File(apkPath)
        if (!apkFile.exists()) {
            result.error("APK_NOT_FOUND", "APK file does not exist", null)
            return
        }

        if (!lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
            result.error(
                "APP_NOT_FOREGROUND",
                "E-Track must be foreground before launching the package installer",
                null,
            )
            return
        }

        if (!canRequestPackageInstalls()) {
            val settingsIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName")
            )
            settingsIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                startActivity(settingsIntent)
            } catch (_: Exception) {
                // Flutter still needs the explicit permission error instead of a hung method call.
            }
            result.error("UNKNOWN_APP_SOURCES", "Unknown app source permission required", null)
            return
        }

        val installIntent = UpdateForegroundService.installIntentFor(
            this,
            apkFile.path,
            packageName,
        )
        try {
            startActivity(installIntent)
            result.success(mapOf("requested" to true, "launched" to true))
        } catch (e: ActivityNotFoundException) {
            result.error(
                "INSTALLER_LAUNCH_FAILED",
                e.message ?: "No package installer activity found",
                null,
            )
        } catch (e: SecurityException) {
            result.error(
                "INSTALLER_LAUNCH_FAILED",
                e.message ?: "Package installer launch was denied",
                null,
            )
        } catch (e: Exception) {
            result.error(
                "INSTALLER_LAUNCH_FAILED",
                e.message ?: "Failed to launch package installer",
                null,
            )
        }
    }

    private fun canRequestPackageInstalls(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
            packageManager.canRequestPackageInstalls()
    }
}
