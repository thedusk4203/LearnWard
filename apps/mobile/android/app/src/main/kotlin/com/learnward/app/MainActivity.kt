package com.learnward.app

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var recoveryExportShareHandler: RecoveryExportShareHandler? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        recoveryExportShareHandler?.detach()
        val handler = RecoveryExportShareHandler(
            activity = this,
            appContext = applicationContext,
        )
        handler.attach(flutterEngine.dartExecutor.binaryMessenger, this)
        recoveryExportShareHandler = handler
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        recoveryExportShareHandler?.detach()
        recoveryExportShareHandler = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (recoveryExportShareHandler?.onActivityResult(requestCode, resultCode) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        recoveryExportShareHandler?.detach()
        recoveryExportShareHandler = null
        super.onDestroy()
    }
}
