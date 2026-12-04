import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var recoveryExportShareBridge: RecoveryExportShareBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "RecoveryExportSharePlugin") {
      let bridge = RecoveryExportShareBridge(messenger: registrar.messenger())
      recoveryExportShareBridge = bridge
    }
  }
}

/// Native iOS `MethodChannel('com.learnward.app/recovery_export_share')` bridge
/// for Slice 4C-1 scoped export sharing (`docs/27 §5.2, §6.5`, `Q3`, `C1-I19`,
/// `C1-32`, `R44-03`).
///
/// - Strictly confines shared files to `NSTemporaryDirectory()/exports/ready/`.
/// - Rejects missing files, symbolic links, traversal, and non-regular files.
/// - Marks shared temporary files with `isExcludedFromBackup = true` and never
///   copies into `Documents/`.
/// - Configures valid non-zero iPad `popoverPresentationController.sourceRect`
///   from Flutter `sharePositionOrigin` with a bounded viewport-center fallback.
/// - Immediately dismisses any active `UIActivityViewController` on
///   `revokeActiveGrantsAndPurge`.
private final class RecoveryExportShareBridge {
  static let channelName = "com.learnward.app/recovery_export_share"
  private static let allowedMimeTypes: Set<String> = [
    "application/zip",
    "application/json",
  ]
  private static let safeOpaqueFilenameRegex = try? NSRegularExpression(
    pattern: "^[a-zA-Z0-9._-]{1,120}$"
  )

  private let channel: FlutterMethodChannel
  private weak var activeActivityController: UIActivityViewController?
  private var pendingShareResult: FlutterResult?
  private var shareGeneration: Int = 0

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: RecoveryExportShareBridge.channelName,
      binaryMessenger: messenger
    )
    self.channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "shareExportFile":
      handleShareExportFile(call, result: result)
    case "revokeActiveGrantsAndPurge":
      handleRevokeActiveGrantsAndPurge(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleShareExportFile(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any] else {
      result(FlutterError(code: "INVALID_ARGUMENTS", message: "Missing share arguments.", details: nil))
      return
    }

    guard let mimeType = (args["mimeType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          RecoveryExportShareBridge.allowedMimeTypes.contains(mimeType) else {
      result(FlutterError(code: "INVALID_MIME_TYPE", message: "Unsupported export MIME type.", details: nil))
      return
    }

    guard let rawPath = args["filePath"] as? String,
          let validatedUrl = validateConfinedReadyFile(rawPath: rawPath) else {
      result(FlutterError(
        code: "INVALID_EXPORT_PATH",
        message: "Export file is missing, invalid, or outside NSTemporaryDirectory()/exports/ready/ confinement.",
        details: nil
      ))
      return
    }

    // Ensure temporary export file is excluded from iCloud / iTunes backups.
    var mutableUrl = validatedUrl
    var backupValues = URLResourceValues()
    backupValues.isExcludedFromBackup = true
    try? mutableUrl.setResourceValues(backupValues)

    let originRect = parseOriginRect(args["sharePositionOrigin"] as? [String: Any])

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }

      if self.activeActivityController != nil || self.pendingShareResult != nil {
        result(FlutterError(
          code: "SHARE_IN_PROGRESS",
          message: "Another export share sheet is already active.",
          details: nil
        ))
        return
      }

      guard let presenter = self.resolveTopViewController(),
            presenter.viewIfLoaded?.window != nil else {
        result(FlutterError(
          code: "PRESENTER_UNAVAILABLE",
          message: "No active view controller available to present share sheet.",
          details: nil
        ))
        return
      }

      self.shareGeneration += 1
      let activeGen = self.shareGeneration
      self.pendingShareResult = result

      let activityVC = UIActivityViewController(
        activityItems: [mutableUrl],
        applicationActivities: nil
      )

      if let popover = activityVC.popoverPresentationController {
        popover.sourceView = presenter.view
        popover.sourceRect = self.resolveSafePopoverRect(
          originRect: originRect,
          in: presenter.view.bounds
        )
        popover.permittedArrowDirections = [.any]
      }

      activityVC.completionWithItemsHandler = { [weak self] _, completed, _, activityError in
        DispatchQueue.main.async {
          guard let self = self else { return }
          guard self.shareGeneration == activeGen else {
            return
          }
          let callback = self.pendingShareResult
          self.pendingShareResult = nil
          self.activeActivityController = nil

          guard let callback = callback else { return }
          if activityError != nil {
            callback([
              "status": "failed",
              "reason": "iOS share sheet reported an error.",
            ])
          } else if completed {
            callback(["status": "shared"])
          } else {
            callback(["status": "dismissed"])
          }
        }
      }

      self.activeActivityController = activityVC
      presenter.present(activityVC, animated: true, completion: nil)
    }
  }

  private func handleRevokeActiveGrantsAndPurge(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(["ok": true, "dismissed": false])
        return
      }
      self.shareGeneration += 1
      let pendingCallback = self.pendingShareResult
      self.pendingShareResult = nil

      let activeVC = self.activeActivityController
      self.activeActivityController = nil
      var didDismiss = false

      if let vc = activeVC {
        didDismiss = true
        vc.dismiss(animated: false, completion: nil)
      }

      pendingCallback?([
        "status": "blocked_scope_invalidated",
        "reason": "Scope invalidated; active iOS share sheet dismissed.",
      ])

      result([
        "ok": true,
        "dismissed": didDismiss,
      ])
    }
  }

  private func validateConfinedReadyFile(rawPath: String) -> URL? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed.contains("\0") {
      return nil
    }

    let fm = FileManager.default
    let rawUrl = URL(fileURLWithPath: trimmed)
    if rawUrl.pathComponents.contains("..") {
      return nil
    }
    let fileName = rawUrl.lastPathComponent
    if fileName.isEmpty || fileName.hasPrefix(".") || fileName.contains("..") {
      return nil
    }

    if let regex = RecoveryExportShareBridge.safeOpaqueFilenameRegex {
      let range = NSRange(location: 0, length: fileName.utf16.count)
      if regex.firstMatch(in: fileName, options: [], range: range) == nil {
        return nil
      }
    }

    // Reject symlinks and non-regular files at the requested path itself.
    guard let attributes = try? fm.attributesOfItem(atPath: trimmed),
          let fileType = attributes[.type] as? FileAttributeType,
          fileType == .typeRegular else {
      return nil
    }

    // Reject non-positive file size.
    if let fileSize = attributes[.size] as? NSNumber, fileSize.int64Value <= 0 {
      return nil
    }

    // Resolve symlinks on both NSTemporaryDirectory()/exports/ready/ and the target file
    // (handles iOS /var -> /private/var canonicalization safely).
    let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .resolvingSymlinksInPath()
      .standardizedFileURL
    let exportsDir = tempRoot.appendingPathComponent("exports", isDirectory: true)
    let readyDir = exportsDir.appendingPathComponent("ready", isDirectory: true)
    guard let exportsAttrs = try? fm.attributesOfItem(atPath: exportsDir.path),
          (exportsAttrs[.type] as? FileAttributeType) == .typeDirectory,
          let readyAttrs = try? fm.attributesOfItem(atPath: readyDir.path),
          (readyAttrs[.type] as? FileAttributeType) == .typeDirectory else {
      return nil
    }

    let readyRoot = readyDir
      .resolvingSymlinksInPath()
      .standardizedFileURL

    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: readyRoot.path, isDirectory: &isDir), isDir.boolValue else {
      return nil
    }

    let resolvedTarget = rawUrl.resolvingSymlinksInPath().standardizedFileURL
    let resolvedParent = resolvedTarget.deletingLastPathComponent().standardizedFileURL

    // Strictly direct child of NSTemporaryDirectory()/exports/ready/
    guard resolvedParent.path == readyRoot.path,
          resolvedTarget.lastPathComponent == fileName,
          fm.isReadableFile(atPath: resolvedTarget.path) else {
      return nil
    }

    return resolvedTarget
  }

  private func parseOriginRect(_ map: [String: Any]?) -> CGRect? {
    guard let map = map,
          let x = (map["x"] as? NSNumber)?.doubleValue,
          let y = (map["y"] as? NSNumber)?.doubleValue,
          let w = (map["width"] as? NSNumber)?.doubleValue,
          let h = (map["height"] as? NSNumber)?.doubleValue,
          x.isFinite, y.isFinite, w.isFinite, h.isFinite,
          w > 0, h > 0 else {
      return nil
    }
    return CGRect(x: x, y: y, width: w, height: h)
  }

  private func resolveSafePopoverRect(originRect: CGRect?, in bounds: CGRect) -> CGRect {
    let safeBounds = bounds.width > 0 && bounds.height > 0
      ? bounds
      : CGRect(x: 0, y: 0, width: 320, height: 480)

    if let rect = originRect {
      let clampedX = min(max(rect.origin.x, safeBounds.minX), max(safeBounds.minX, safeBounds.maxX - 1))
      let clampedY = min(max(rect.origin.y, safeBounds.minY), max(safeBounds.minY, safeBounds.maxY - 1))
      let maxW = max(1, safeBounds.maxX - clampedX)
      let maxH = max(1, safeBounds.maxY - clampedY)
      let clampedW = min(max(1, rect.size.width), maxW)
      let clampedH = min(max(1, rect.size.height), maxH)
      return CGRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }

    return CGRect(
      x: max(safeBounds.minX, safeBounds.midX - 1),
      y: max(safeBounds.minY, safeBounds.midY - 1),
      width: 2,
      height: 2
    )
  }

  private func resolveTopViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let preferredWindow = scenes
      .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
      .flatMap { $0.windows }
      .first(where: { $0.isKeyWindow })
      ?? scenes.flatMap { $0.windows }.first(where: { !$0.isHidden })

    guard var top = preferredWindow?.rootViewController else {
      return nil
    }
    while let presented = top.presentedViewController {
      if presented.isBeingDismissed {
        break
      }
      top = presented
    }
    return top
  }
}
