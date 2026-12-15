// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation
import CoreImage
import Flutter
import ImageIO

final class DefaultCamera: NSObject, Camera {
  var dartAPI: CameraEventApi?
  var onFrameAvailable: (() -> Void)?

  /// The pixel format of the buffers delivered to image streaming and recording. Setting it
  /// requests a format; the value read back is the one actually applied, which is the 10-bit
  /// format while an HLG format is active.
  var videoFormat: FourCharCode {
    get { appliedVideoFormat }
    set {
      requestedVideoFormat = newValue
      applyVideoSettings()
    }
  }

  private var requestedVideoFormat: FourCharCode = kCVPixelFormatType_32BGRA
  private var appliedVideoFormat: FourCharCode = kCVPixelFormatType_32BGRA

  private(set) var previewDynamicRange = PlatformPreviewDynamicRange.sdr

  private(set) var isPreviewPaused = false

  var minimumExposureOffset: CGFloat { CGFloat(captureDevice.minExposureTargetBias) }
  var maximumExposureOffset: CGFloat { CGFloat(captureDevice.maxExposureTargetBias) }
  var minimumAvailableZoomFactor: CGFloat { captureDevice.minAvailableVideoZoomFactor }
  var maximumAvailableZoomFactor: CGFloat { captureDevice.maxAvailableVideoZoomFactor }

  /// The queue on which `latestPixelBuffer` property is accessed.
  /// To avoid unnecessary contention, do not access `latestPixelBuffer` on the `captureSessionQueue`.
  private let pixelBufferSynchronizationQueue = DispatchQueue(
    label: "io.flutter.camera.pixelBufferSynchronizationQueue")

  /// The queue on which captured photos (not videos) are written to disk.
  /// Videos are written to disk by `videoAdaptor` on an internal queue managed by AVFoundation.
  private let photoIOQueue = DispatchQueue(label: "io.flutter.camera.photoIOQueue")

  /// All DefaultCamera's state access and capture session related operations should be run on this queue.
  private let captureSessionQueue: DispatchQueue

  private let mediaSettings: PlatformMediaSettings
  private var framesPerSecond: Double?
  private let mediaSettingsAVWrapper: FLTCamMediaSettingsAVWrapper

  let videoCaptureSession: CaptureSession
  let audioCaptureSession: CaptureSession

  /// A wrapper for AVCaptureDevice creation to allow for dependency injection in tests.
  private let videoCaptureDeviceFactory: VideoCaptureDeviceFactory
  private let audioCaptureDeviceFactory: AudioCaptureDeviceFactory
  private let captureDeviceInputFactory: CaptureDeviceInputFactory
  private let assetWriterFactory: AssetWriterFactory
  private let inputPixelBufferAdaptorFactory: InputPixelBufferAdaptorFactory

  /// A wrapper for CMVideoFormatDescriptionGetDimensions.
  /// Allows for alternate implementations in tests.
  private let videoDimensionsConverter: VideoDimensionsConverter

  private let deviceOrientationProvider: DeviceOrientationProvider

  private(set) var captureDevice: CaptureDevice
  // Setter exposed for tests.
  var captureVideoOutput: CaptureVideoDataOutput {
    didSet {
      // Writing a property of the output through this protocol-typed property also calls didSet,
      // as setting `videoFormat` does, and by then the connection may already be rotated. Only a
      // different output brings a new connection whose initial angle has to be read again.
      if captureVideoOutput.avOutput !== oldValue.avOutput {
        portraitVideoRotationAngle = nil
      }
    }
  }
  // Setter exposed for tests.
  var capturePhotoOutput: CapturePhotoOutput
  private var captureVideoInput: CaptureInput

  private var videoWriter: AssetWriter?
  private var videoWriterInput: AssetWriterInput?
  private var audioWriterInput: AssetWriterInput?
  private var assetWriterPixelBufferAdaptor: AssetWriterInputPixelBufferAdaptor?
  private var videoAdaptor: AssetWriterInputPixelBufferAdaptor?

  /// A dictionary to retain all in-progress SavePhotoDelegates. The key of the dictionary is the
  /// AVCapturePhotoSettings's uniqueID for each photo capture operation, and the value is the
  /// SavePhotoDelegate that handles the result of each photo capture operation. Note that photo
  /// capture operations may overlap, so FLTCam has to keep track of multiple delegates in progress,
  /// instead of just a single delegate reference.
  private(set) var inProgressSavePhotoDelegates = [Int64: SavePhotoDelegate]()

  private var imageStreamHandler: ImageStreamHandler?
  private let hdrFrameConverter = HDRFrameConverter()

  private var previewSize: CGSize?
  /// The orientation of the app's interface, which the preview and image stream follow.
  var deviceOrientation: UIDeviceOrientation {
    didSet {
      guard deviceOrientation != oldValue else { return }
      updateOrientation()
    }
  }

  /// Tracks the latest pixel buffer sent from AVFoundation's sample buffer delegate callback.
  /// Used to deliver the latest pixel buffer to the flutter engine via the `copyPixelBuffer` API.
  private var latestPixelBuffer: CVPixelBuffer?
  /// Whether gain map photos were requested via `setGainMapPhotoEnabled`.
  private var gainMapPhotoEnabled = false
  /// The latest 10-bit HLG video frame, kept while gain map photos are enabled to make a photo's gain
  /// map. Accessed on the capture session queue.
  private var latestGainMapFrame: CVPixelBuffer?

  /// The latest HLG frame, kept for `capturePreviewFrame`. Accessed on
  /// `pixelBufferSynchronizationQueue`.
  private var latestHDRFrame: CVPixelBuffer?

  /// Whether `previewFrameStarted` was sent since the last `start()`.
  private var isPreviewFrameStartedReported = false

  /// The layer that renders the HLG preview, if the platform view attached one.
  private weak var hdrPreviewLayer: AVCaptureVideoPreviewLayer?
  private var hdrPreviewConnection: AVCaptureConnection?

  private var videoRecordingPath: String?
  private(set) var isRecording = false
  private var isRecordingPaused = false
  private var isFirstVideoSample = false
  private var isAudioSetup = false
  /// Time of the end of the last sample.
  private var lastSampleEndTime = CMTime.invalid
  /// Whether the recording is disconnected.
  private var isRecordingDisconnected = false
  /// Represents sum of all pauses/interruptions during recording.
  private var recordingTimeOffset = CMTime.invalid
  /// Output to use for adjusting of recording time offset.
  private var outputForOffsetAdjusting: AVCaptureOutput?
  /// Time of the last appended video sample.
  private var lastAppendedVideoSampleTime = CMTime.invalid

  /// True when images from the camera are being streamed.
  private(set) var isStreamingImages = false

  /// Number of frames currently pending processing.
  private var streamingPendingFramesCount = 0

  /// Maximum number of frames pending processing.
  /// To limit memory consumption, limit the number of frames pending processing.
  /// After some testing, 4 was determined to be the best maximum value.
  /// https://github.com/flutter/plugins/pull/4520#discussion_r766335637
  private var maxStreamingPendingFramesCount = 4

  private var fileFormat = PlatformImageFileFormat.jpeg
  private var imageQuality: Int64 = 100

  /// The zero-shutter-lag state last requested via [setZeroShutterLagEnabled],
  /// if any. Session reconfiguration (e.g. switching cameras) silently resets
  /// `isZeroShutterLagEnabled`, so the requested state is kept here and
  /// reapplied afterwards.
  private var zeroShutterLagRequested: Bool?
  /// The formats that the aspect ratio and the resolution preset chose, best first. They have the
  /// same size and dynamic range, so any of them can replace the active one.
  private var aspectRatioFormats: [CaptureDeviceFormat] = []
  private var lockedCaptureOrientation = UIDeviceOrientation.unknown
  /// The orientation last applied to the capture connections.
  private var appliedCaptureOrientation: UIDeviceOrientation?
  /// The `videoRotationAngle` that makes frames from the current camera upright in portrait, or
  /// `nil` until it has been read from the video connection. See `portraitRotationAngle()`.
  private var portraitVideoRotationAngle: CGFloat?
  private var exposureMode = PlatformExposureMode.auto
  private var focusMode = PlatformFocusMode.auto
  private var flashMode: PlatformFlashMode

  private static func pigeonErrorFromNSError(_ error: NSError) -> PigeonError {
    return PigeonError(
      code: "Error \(error.code)",
      message: error.localizedDescription,
      details: error.domain)
  }

  /// Prepares the photo output when the session starts. In HDR mode a deferred photo output is set
  /// up by the first capture request, and that request fails.
  private static func disableDeferredStart(of output: AVCapturePhotoOutput) {
    #if compiler(>=6.2)
      if #available(iOS 26.0, macOS 26.0, *), output.isDeferredStartSupported {
        output.isDeferredStartEnabled = false
      }
    #endif
  }

  private static func createConnection(
    captureDevice: CaptureDevice,
    videoFormat: FourCharCode,
    captureDeviceInputFactory: CaptureDeviceInputFactory
  ) throws -> (CaptureInput, CaptureVideoDataOutput, AVCaptureConnection) {
    // Setup video capture input.
    let captureVideoInput = try captureDeviceInputFactory.deviceInput(with: captureDevice)

    // Setup video capture output.
    let captureVideoOutput = AVCaptureVideoDataOutput()
    // The output is not attached to a session yet, so it offers the default formats; the format is
    // checked again once the session configuration is final.
    if let format = FormatUtils.resolveVideoPixelFormat(
      requested: videoFormat,
      available: captureVideoOutput.availableVideoPixelFormatTypes,
      hlgActive: false)
    {
      captureVideoOutput.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: format
      ]
    }
    captureVideoOutput.alwaysDiscardsLateVideoFrames = true

    // Setup video capture connection.
    let connection = AVCaptureConnection(
      inputPorts: captureVideoInput.ports,
      output: captureVideoOutput.avOutput)

    if captureDevice.position == .front {
      connection.isVideoMirrored = true
    }

    return (captureVideoInput, captureVideoOutput, connection)
  }

  init(configuration: CameraConfiguration) throws {
    captureSessionQueue = configuration.captureSessionQueue
    mediaSettings = configuration.mediaSettings
    mediaSettingsAVWrapper = configuration.mediaSettingsWrapper
    videoCaptureSession = configuration.videoCaptureSession
    audioCaptureSession = configuration.audioCaptureSession
    videoCaptureDeviceFactory = configuration.videoCaptureDeviceFactory
    audioCaptureDeviceFactory = configuration.audioCaptureDeviceFactory
    captureDeviceInputFactory = configuration.captureDeviceInputFactory
    assetWriterFactory = configuration.assetWriterFactory
    inputPixelBufferAdaptorFactory = configuration.inputPixelBufferAdaptorFactory
    videoDimensionsConverter = configuration.videoDimensionsConverter
    deviceOrientationProvider = configuration.deviceOrientationProvider

    captureDevice = videoCaptureDeviceFactory(configuration.initialCameraName)
    // [Zelly patch] Flash starts off; auto flash turns zero-shutter-lag off.
    flashMode = .off

    capturePhotoOutput = AVCapturePhotoOutput()

    videoCaptureSession.automaticallyConfiguresApplicationAudioSession = false
    audioCaptureSession.automaticallyConfiguresApplicationAudioSession = false

    deviceOrientation = configuration.orientation

    let connection: AVCaptureConnection
    (captureVideoInput, captureVideoOutput, connection) = try DefaultCamera.createConnection(
      captureDevice: captureDevice,
      videoFormat: kCVPixelFormatType_32BGRA,
      captureDeviceInputFactory: configuration.captureDeviceInputFactory)

    super.init()

    captureVideoOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)

    videoCaptureSession.addInputWithNoConnections(captureVideoInput)
    videoCaptureSession.addOutputWithNoConnections(captureVideoOutput.avOutput)
    videoCaptureSession.addConnection(connection)

    if configuration.mediaSettings.previewDynamicRange == .hlg10 {
      DefaultCamera.disableDeferredStart(of: capturePhotoOutput.avOutput)
    }
    videoCaptureSession.addOutput(capturePhotoOutput.avOutput)

    if configuration.mediaSettings.framesPerSecond != nil {
      // The frame rate can be changed only on a locked for configuration device.
      try mediaSettingsAVWrapper.lockDevice(captureDevice)
      defer { mediaSettingsAVWrapper.unlockDevice(captureDevice) }

      mediaSettingsAVWrapper.beginConfiguration(for: videoCaptureSession)
      defer { mediaSettingsAVWrapper.commitConfiguration(for: videoCaptureSession) }

      let isHLGFormatApplied: Bool
      var isAspectRatioFormatApplied = false
      if let aspectRatio = mediaSettings.aspectRatio, applyAspectRatioFormat(aspectRatio) {
        isAspectRatioFormatApplied = true
        isHLGFormatApplied = previewDynamicRange == .hlg10
        // The frame rate search below can pick another format of the same size.
        aspectRatioFormats = []
      } else {
        try setCaptureSessionPreset(mediaSettings.resolutionPreset)
        isHLGFormatApplied = applyHLGFormat()
      }

      (captureDevice.flutterActiveFormat, framesPerSecond) = FormatUtils.findBestFormat(
        for: captureDevice,
        mediaSettings: mediaSettings,
        videoDimensionsConverter: videoDimensionsConverter,
        formatFilter: isHLGFormatApplied
          ? FormatUtils.isHLGCapable
          : (isAspectRatioFormatApplied ? { !FormatUtils.supportsHLGColorSpace($0) } : nil))
      if isHLGFormatApplied {
        FormatUtils.setHLGColorSpace(on: captureDevice)
      }

      if let framesPerSecond = framesPerSecond {
        // Set frame rate with 1/10 precision allowing non-integral values.
        let fpsNominator = floor(framesPerSecond * 10.0)
        let duration = CMTimeMake(value: 10, timescale: Int32(fpsNominator))

        mediaSettingsAVWrapper.setMinFrameDuration(duration, on: captureDevice)
        mediaSettingsAVWrapper.setMaxFrameDuration(duration, on: captureDevice)
      }
    } else if let aspectRatio = mediaSettings.aspectRatio, applyAspectRatioFormatLocked(aspectRatio)
    {
      // The format was chosen for the aspect ratio.
    } else {
      // If the frame rate is not important fall to a less restrictive
      // behavior (no configuration locking).
      try setCaptureSessionPreset(mediaSettings.resolutionPreset)
      applyRequestedHLGFormat()
    }

    // The offered pixel formats depend on the active format, which is final at this point.
    applyVideoSettings()
    updateOrientation()

    // Handle video and audio interruptions and errors. Interruption can happen for example by
    // an incoming call during video recording. Error can happen for example when recording starts
    // during an incoming call.
    // https://github.com/flutter/flutter/issues/151253
    for session in [videoCaptureSession, audioCaptureSession] {
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(captureSessionWasInterrupted),
        name: AVCaptureSession.wasInterruptedNotification,
        object: session)

      NotificationCenter.default.addObserver(
        self,
        selector: #selector(captureSessionRuntimeError),
        name: AVCaptureSession.runtimeErrorNotification,
        object: session)
    }
  }

  @objc private func captureSessionWasInterrupted(notification: NSNotification) {
    isRecordingDisconnected = true
  }

  @objc private func captureSessionRuntimeError(notification: NSNotification) {
    reportErrorMessage(
      "\(String(describing: notification.userInfo?[AVCaptureSessionErrorKey] as? Error))")
  }

  // Possible values for presets are hard-coded in FLT interface having
  // corresponding AVCaptureSessionPreset counterparts.
  // If _resolutionPreset is not supported by camera there is
  // fallback to lower resolution presets.
  // If none can be selected there is error condition.
  private func setCaptureSessionPreset(
    _ resolutionPreset: PlatformResolutionPreset
  ) throws {
    switch resolutionPreset {
    case .max:
      if let bestFormat = highestResolutionFormat(forCaptureDevice: captureDevice) {
        videoCaptureSession.sessionPreset = .inputPriority
        do {
          try captureDevice.lockForConfiguration()
          // Set the best device format found and finish the device configuration.
          captureDevice.flutterActiveFormat = bestFormat
          captureDevice.unlockForConfiguration()
          break
        }
      }
      fallthrough
    case .ultraHigh:
      if videoCaptureSession.canSetSessionPreset(.hd4K3840x2160) {
        videoCaptureSession.sessionPreset = .hd4K3840x2160
        break
      }
      if videoCaptureSession.canSetSessionPreset(.high) {
        videoCaptureSession.sessionPreset = .high
        break
      }
      fallthrough
    case .veryHigh:
      if videoCaptureSession.canSetSessionPreset(.hd1920x1080) {
        videoCaptureSession.sessionPreset = .hd1920x1080
        break
      }
      fallthrough
    case .high:
      if videoCaptureSession.canSetSessionPreset(.hd1280x720) {
        videoCaptureSession.sessionPreset = .hd1280x720
        break
      }
      fallthrough
    case .medium:
      if videoCaptureSession.canSetSessionPreset(.vga640x480) {
        videoCaptureSession.sessionPreset = .vga640x480
        break
      }
      fallthrough
    case .low:
      if videoCaptureSession.canSetSessionPreset(.cif352x288) {
        videoCaptureSession.sessionPreset = .cif352x288
        break
      }
      fallthrough
    default:
      if videoCaptureSession.canSetSessionPreset(.low) {
        videoCaptureSession.sessionPreset = .low
      } else {
        throw NSError(
          domain: NSCocoaErrorDomain,
          code: URLError.unknown.rawValue,
          userInfo: [
            NSLocalizedDescriptionKey: "No capture session available for current capture session."
          ])
      }
    }

    let size = videoDimensionsConverter(captureDevice.flutterActiveFormat)
    previewSize = CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
    audioCaptureSession.sessionPreset = videoCaptureSession.sessionPreset
  }

  /// Finds the highest available non-square resolution in terms of pixel count for the given device.
  /// Preferred are formats with the same subtype as current activeFormat.
  private func highestResolutionFormat(forCaptureDevice captureDevice: CaptureDevice)
    -> CaptureDeviceFormat?
  {
    let preferredSubType = CMFormatDescriptionGetMediaSubType(
      captureDevice.flutterActiveFormat.formatDescription)
    var bestFormat: CaptureDeviceFormat? = nil
    var maxPixelCount: UInt = 0
    var isBestSubTypePreferred = false

    // These formats are compressed and lossy, and unsupported by the Flutter Engine.
    let unsupportedSubTypes: [FourCharCode] = [
      1_651_798_066  // Hex for 'btp2', or kCVPixelFormatType_96VersatileBayerPacked12
    ]

    for format in captureDevice.flutterFormats {
      let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)

      // Skip formats that will crash the Flutter Engine
      if unsupportedSubTypes.contains(subType) {
        continue
      }

      let resolution = videoDimensionsConverter(format)
      let height = UInt(resolution.height)
      let width = UInt(resolution.width)

      // Guard against 1:1 resolutions provided by the iPhone 17 centre stage sensor.
      if height == width {
        continue
      }

      let pixelCount = height * width
      let isSubTypePreferred = subType == preferredSubType

      if pixelCount > maxPixelCount
        || (pixelCount == maxPixelCount && isSubTypePreferred && !isBestSubTypePreferred)
      {
        bestFormat = format
        maxPixelCount = pixelCount
        isBestSubTypePreferred = isSubTypePreferred
      }
    }
    return bestFormat
  }

  /// Locks the device and applies `applyAspectRatioFormat`. Returns false if the device cannot be
  /// locked or has no format with the aspect ratio.
  private func applyAspectRatioFormatLocked(_ aspectRatio: PlatformCameraAspectRatio) -> Bool {
    do {
      try captureDevice.lockForConfiguration()
      defer { captureDevice.unlockForConfiguration() }
      return applyAspectRatioFormat(aspectRatio)
    } catch {
      reportErrorMessage("Unable to lock the camera to choose its format: \(error)")
      return false
    }
  }

  /// Applies the best format for the aspect ratio and the resolution preset, as an HLG format if
  /// `hlg10` was requested and the device has one. The caller must have locked the device for
  /// configuration. Returns false, leaving the device untouched, when the device has no format with
  /// the aspect ratio.
  private func applyAspectRatioFormat(_ aspectRatio: PlatformCameraAspectRatio) -> Bool {
    func find(useHLG: Bool) -> [CaptureDeviceFormat] {
      return FormatUtils.findAspectRatioFormats(
        for: captureDevice, aspectRatio: aspectRatio, preset: mediaSettings.resolutionPreset,
        useHLG: useHLG, videoDimensionsConverter: videoDimensionsConverter)
    }
    var useHLG = mediaSettings.previewDynamicRange == .hlg10
    var formats = useHLG ? find(useHLG: true) : []
    if formats.isEmpty {
      useHLG = false
      formats = find(useHLG: false)
    }
    guard let format = formats.first else { return false }

    videoCaptureSession.sessionPreset = .inputPriority
    captureDevice.flutterActiveFormat = format
    if useHLG {
      videoCaptureSession.automaticallyConfiguresCaptureDeviceForWideColor = false
      FormatUtils.setHLGColorSpace(on: captureDevice)
      previewDynamicRange = .hlg10
    }
    aspectRatioFormats = formats
    let size = videoDimensionsConverter(format)
    previewSize = CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
    audioCaptureSession.sessionPreset = videoCaptureSession.sessionPreset
    return true
  }

  /// Switches to another format of `aspectRatioFormats` that supports zero-shutter-lag, if the
  /// active one does not. All of them have the same size and dynamic range.
  private func preferZeroShutterLagFormat() {
    guard aspectRatioFormats.count > 1, !capturePhotoOutput.flutterZeroShutterLagSupported,
      (try? captureDevice.lockForConfiguration()) != nil
    else {
      return
    }
    defer { captureDevice.unlockForConfiguration() }
    videoCaptureSession.beginConfiguration()
    defer { videoCaptureSession.commitConfiguration() }

    let current = captureDevice.flutterActiveFormat
    let colorSpace = captureDevice.activeColorSpace
    for format in aspectRatioFormats where format !== current {
      captureDevice.flutterActiveFormat = format
      if capturePhotoOutput.flutterZeroShutterLagSupported {
        captureDevice.activeColorSpace = colorSpace
        configureMaxPhotoDimensions()
        applyVideoSettings()
        return
      }
    }
    captureDevice.flutterActiveFormat = current
    captureDevice.activeColorSpace = colorSpace
  }

  /// Applies an HLG format for the resolution preset if `hlg10` was requested. The preview stays
  /// SDR if the device cannot be locked or has no suitable HLG format.
  private func applyRequestedHLGFormat() {
    guard mediaSettings.previewDynamicRange == .hlg10 else { return }
    do {
      try captureDevice.lockForConfiguration()
      defer { captureDevice.unlockForConfiguration() }
      _ = applyHLGFormat()
    } catch {
      reportErrorMessage("Unable to lock the camera for the HDR preview: \(error)")
    }
  }

  /// Switches the device to an HLG format that matches the active format's aspect ratio and size,
  /// sets the HLG color space, and stops the session from choosing the color space itself. The
  /// caller must have locked the device for configuration. Returns false and leaves the device
  /// untouched if the HLG range was not requested or no suitable format exists, in which case the
  /// preview stays SDR.
  private func applyHLGFormat() -> Bool {
    guard mediaSettings.previewDynamicRange == .hlg10,
      let format = FormatUtils.findHLGFormat(
        for: captureDevice,
        sessionPreset: videoCaptureSession.sessionPreset,
        reference: captureDevice.flutterActiveFormat,
        videoDimensionsConverter: videoDimensionsConverter)
    else {
      return false
    }

    videoCaptureSession.automaticallyConfiguresCaptureDeviceForWideColor = false
    videoCaptureSession.sessionPreset = .inputPriority
    captureDevice.flutterActiveFormat = format
    FormatUtils.setHLGColorSpace(on: captureDevice)
    previewDynamicRange = .hlg10

    let size = videoDimensionsConverter(format)
    previewSize = CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
    audioCaptureSession.sessionPreset = videoCaptureSession.sessionPreset
    return true
  }

  /// Sets `videoSettings` to the requested pixel format, or to the 10-bit format while an HLG
  /// format is active. Setting a format that `availableVideoPixelFormatTypes` does not list throws
  /// an exception, and that list changes with the active format, so it is read every time.
  private func applyVideoSettings() {
    guard
      let format = FormatUtils.resolveVideoPixelFormat(
        requested: requestedVideoFormat,
        available: captureVideoOutput.availableVideoPixelFormatTypes,
        hlgActive: previewDynamicRange == .hlg10)
    else {
      reportErrorMessage("The requested video pixel format is not supported by the active format.")
      return
    }
    captureVideoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
    appliedVideoFormat = format
  }

  func capturePreviewFrame(completion: @escaping (Data?) -> Void) {
    var frame: CVPixelBuffer?
    pixelBufferSynchronizationQueue.sync {
      frame = latestHDRFrame
    }
    guard let frame, previewDynamicRange == .hlg10 else {
      completion(nil)
      return
    }
    // Encoding runs off the capture session queue so frame delivery is not delayed.
    photoIOQueue.async {
      completion(DefaultCamera.makePreviewJPEG(from: frame))
    }
  }

  /// Encodes `pixelBuffer` as an sRGB JPEG whose short side is at most `shortSide` pixels.
  static func makePreviewJPEG(
    from pixelBuffer: CVPixelBuffer, shortSide: CGFloat = 360, quality: CGFloat = 0.8
  ) -> Data? {
    let image = CIImage(cvPixelBuffer: pixelBuffer)
    let extent = image.extent
    let scale = min(1, shortSide / min(extent.width, extent.height))
    let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return previewFrameContext.jpegRepresentation(
      of: scaled, colorSpace: colorSpace,
      options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality])
  }

  private static let previewFrameContext = CIContext()

  func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
    guard let session = videoCaptureSession as? AVCaptureSession,
      let port = captureVideoInput.ports.first(where: { $0.mediaType == .video })
    else {
      return
    }

    videoCaptureSession.beginConfiguration()
    // Removing the input of a camera switch already removed the old connection.
    if let oldConnection = hdrPreviewConnection, session.connections.contains(oldConnection) {
      session.removeConnection(oldConnection)
    }
    layer.setSessionWithNoConnection(session)
    let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
    connection.automaticallyAdjustsVideoMirroring = false
    connection.isVideoMirrored = captureDevice.position == .front
    connection.isEnabled = !isPreviewPaused
    if videoCaptureSession.canAddConnection(connection) {
      videoCaptureSession.addConnection(connection)
      hdrPreviewConnection = connection
    }
    videoCaptureSession.commitConfiguration()

    hdrPreviewLayer = layer
    updateOrientation()
  }

  func setUpCaptureSessionForAudioIfNeeded() {
    // Don't setup audio twice or we will lose the audio.
    guard mediaSettings.enableAudio && !isAudioSetup else { return }

    let audioDevice = audioCaptureDeviceFactory()
    do {
      // Create a device input with the device and add it to the session.
      // Setup the audio input.
      let audioInput = try captureDeviceInputFactory.deviceInput(with: audioDevice)

      // Setup the audio output.
      let audioOutput = AVCaptureAudioDataOutput()

      let block = {
        // Set up options implicit to AVAudioSessionCategoryPlayback to avoid conflicts with other
        // plugins like video_player.
        DefaultCamera.upgradeAudioSessionCategory(
          requestedCategory: .playAndRecord,
          options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay]
        )
      }

      if !Thread.isMainThread {
        DispatchQueue.main.sync(execute: block)
      } else {
        block()
      }

      if audioCaptureSession.canAddInput(audioInput) {
        audioCaptureSession.addInput(audioInput)

        if audioCaptureSession.canAddOutput(audioOutput) {
          audioCaptureSession.addOutput(audioOutput)
          audioOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)
          isAudioSetup = true
        } else {
          reportErrorMessage("Unable to add Audio input/output to session capture")
          isAudioSetup = false
        }
      }
    } catch let error as NSError {
      reportErrorMessage(error.description)
    }
  }

  // This function, although slightly modified, is also in video_player_avfoundation (in ObjC).
  // Both need to do the same thing and run on the same thread (for example main thread).
  // Configure application wide audio session manually to prevent overwriting flag
  // MixWithOthers by capture session.
  // Only change category if it is considered an upgrade which means it can only enable
  // ability to play in silent mode or ability to record audio but never disables it,
  // that could affect other plugins which depend on this global state. Only change
  // category or options if there is change to prevent unnecessary lags and silence.
  private static func upgradeAudioSessionCategory(
    requestedCategory: AVAudioSession.Category,
    options: AVAudioSession.CategoryOptions
  ) {
    let playCategories: Set<AVAudioSession.Category> = [.playback, .playAndRecord]
    let recordCategories: Set<AVAudioSession.Category> = [.record, .playAndRecord]
    let requiredCategories: Set<AVAudioSession.Category> = [
      requestedCategory, AVAudioSession.sharedInstance().category,
    ]

    let requiresPlay = !requiredCategories.isDisjoint(with: playCategories)
    let requiresRecord = !requiredCategories.isDisjoint(with: recordCategories)

    var finalCategory = requestedCategory
    if requiresPlay && requiresRecord {
      finalCategory = .playAndRecord
    } else if requiresPlay {
      finalCategory = .playback
    } else if requiresRecord {
      finalCategory = .record
    }

    let finalOptions = AVAudioSession.sharedInstance().categoryOptions.union(options)

    if finalCategory == AVAudioSession.sharedInstance().category
      && finalOptions == AVAudioSession.sharedInstance().categoryOptions
    {
      return
    }

    try? AVAudioSession.sharedInstance().setCategory(finalCategory, options: finalOptions)
  }

  func reportInitializationState() {
    // Get all the state on the current thread, not the main thread.
    let state = PlatformCameraState(
      previewSize: PlatformSize(
        // previewSize is set during init, so it will never be nil.
        width: previewSize!.width,
        height: previewSize!.height
      ),
      exposureMode: exposureMode,
      focusMode: focusMode,
      exposurePointSupported: captureDevice.isExposurePointOfInterestSupported,
      focusPointSupported: captureDevice.isFocusPointOfInterestSupported
    )

    ensureToRunOnMainQueue { [weak self] in
      self?.dartAPI?.initialized(initialState: state) { _ in
        // Ignore any errors, as this is just an event broadcast.
      }
    }
  }

  func receivedImageStreamData() {
    streamingPendingFramesCount -= 1
  }

  func start() {
    isPreviewFrameStartedReported = false
    configureMaxPhotoDimensions()

    videoCaptureSession.startRunning()
    audioCaptureSession.startRunning()
  }

  /// Configures `capturePhotoOutput` to allow capturing at the active format's highest supported
  /// resolution. Must be called whenever `captureDevice` changes, since the active format's
  /// supported dimensions can change with it.
  private func configureMaxPhotoDimensions() {
    if #available(iOS 16.0, *) {
      // If the active format reports no supported dimensions, `capturePhotoOutput` keeps
      // AVFoundation's own default rather than being left unconfigured.
      if let maxSupportedDimensions = captureDevice.flutterActiveFormat.supportedMaxPhotoDimensions
        .max(by: { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) })
      {
        capturePhotoOutput.maxPhotoDimensions = maxSupportedDimensions
      }
    } else {
      capturePhotoOutput.isHighResolutionCaptureEnabled = true
    }
  }

  func stop() {
    videoCaptureSession.stopRunning()
    audioCaptureSession.stopRunning()
  }

  func startVideoRecording(
    videoOutputPath: String?,
    completion: @escaping (Result<Void, any Error>) -> Void,
    messengerForStreaming messenger: FlutterBinaryMessenger?
  ) {
    guard !isRecording else {
      completion(
        .failure(
          PigeonError(
            code: "Error",
            message: "Video is already recording",
            details: nil)))
      return
    }

    if let messenger = messenger {
      startImageStream(with: messenger) { [weak self] error in
        self?.setUpVideoRecording(videoOutputPath: videoOutputPath, completion: completion)
      }
      return
    }

    setUpVideoRecording(videoOutputPath: videoOutputPath, completion: completion)
  }

  /// Main logic to setup the video recording.
  private func setUpVideoRecording(
    videoOutputPath: String?, completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    let path: String
    if let videoOutputPath = videoOutputPath {
      do {
        try validateOutputPath(videoOutputPath)
      } catch {
        completion(.failure(error))
        return
      }
      path = videoOutputPath
    } else {
      do {
        path = try getTemporaryFilePath(
          withExtension: "mp4",
          subfolder: "videos",
          prefix: "REC_")
      } catch let error as NSError {
        completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
        return
      }
    }
    videoRecordingPath = path

    guard setupWriter(forPath: path) else {
      completion(
        .failure(
          PigeonError(
            code: "IOError",
            message: "Setup Writer Failed",
            details: nil)))
      return
    }

    // startWriting should not be called in didOutputSampleBuffer where it can cause state
    // in which isRecording is true but videoWriter.status is .unknown
    // in stopVideoRecording if it is called after startVideoRecording but before
    // didOutputSampleBuffer had chance to call startWriting and lag at start of video
    // https://github.com/flutter/flutter/issues/132016
    // https://github.com/flutter/flutter/issues/151319
    guard let videoWriter = videoWriter, videoWriter.startWriting() else {
      completion(
        .failure(
          PigeonError(
            code: "IOError",
            message: "AVAssetWriter failed to start writing",
            details: videoWriter?.error?.localizedDescription)))
      return
    }
    isFirstVideoSample = true
    isRecording = true
    isRecordingPaused = false
    isRecordingDisconnected = false
    recordingTimeOffset = CMTime.zero
    outputForOffsetAdjusting = captureVideoOutput.avOutput
    lastAppendedVideoSampleTime = CMTime.negativeInfinity
    completion(.success(()))
  }

  private func validateOutputPath(_ path: String) throws {
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
      throw PigeonError(code: "IOError", message: "Path is a directory: \(path)", details: nil)
    }
    let parentPath = (path as NSString).deletingLastPathComponent
    if !parentPath.isEmpty && !FileManager.default.fileExists(atPath: parentPath) {
      throw PigeonError(
        code: "IOError", message: "Parent directory does not exist: \(parentPath)", details: nil)
    }

    let lowerPath = path.lowercased()
    let validExtensions = [".mp4"]
    if !validExtensions.contains(where: { lowerPath.hasSuffix($0) }) {
      throw PigeonError(
        code: "IOError",
        message: "Invalid video extension. Supported: \(validExtensions.joined(separator: ", "))",
        details: nil)
    }

    // AVAssetWriter will fail to initialize if a file already exists at the destination path.
    // Delete any existing file to ensure consistent behavior with Android (which overwrites
    // automatically) and prevent recording failures when reusing a custom path.
    if FileManager.default.fileExists(atPath: path) {
      try FileManager.default.removeItem(atPath: path)
    }
  }

  private func setupWriter(forPath path: String) -> Bool {
    setUpCaptureSessionForAudioIfNeeded()

    let videoWriter: AssetWriter

    do {
      videoWriter = try assetWriterFactory(URL(fileURLWithPath: path), .mp4)
      self.videoWriter = videoWriter
    } catch let error as NSError {
      reportErrorMessage(error.description)
      return false
    }

    var videoSettings = mediaSettingsAVWrapper.recommendedVideoSettingsForAssetWriter(
      withFileType:
        AVFileType.mp4,
      for: captureVideoOutput
    )

    if mediaSettings.videoBitrate != nil || framesPerSecond != nil {
      var compressionProperties: [String: Any] = [:]

      if let videoBitrate = mediaSettings.videoBitrate {
        compressionProperties[AVVideoAverageBitRateKey] = Int(videoBitrate)
      }

      if let framesPerSecond = framesPerSecond {
        compressionProperties[AVVideoExpectedSourceFrameRateKey] = framesPerSecond
      }

      videoSettings?[AVVideoCompressionPropertiesKey] = compressionProperties
    }

    let videoWriterInput = mediaSettingsAVWrapper.assetWriterVideoInput(
      withOutputSettings: videoSettings)
    self.videoWriterInput = videoWriterInput

    let sourcePixelBufferAttributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: videoFormat
    ]

    videoAdaptor = inputPixelBufferAdaptorFactory(videoWriterInput, sourcePixelBufferAttributes)

    videoWriterInput.expectsMediaDataInRealTime = true
    videoWriterInput.transform = recordingTransform()

    // Add the audio input
    if mediaSettings.enableAudio {
      var audioChannelLayout = AudioChannelLayout()
      audioChannelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono

      let audioChannelLayoutData = withUnsafeBytes(of: &audioChannelLayout) { Data($0) }

      var audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 44100.0,
        AVNumberOfChannelsKey: 1,
        AVChannelLayoutKey: audioChannelLayoutData,
      ]

      if let audioBitrate = mediaSettings.audioBitrate {
        audioSettings[AVEncoderBitRateKey] = Int(audioBitrate)
      }

      let newAudioWriterInput = mediaSettingsAVWrapper.assetWriterAudioInput(
        withOutputSettings: audioSettings)
      newAudioWriterInput.expectsMediaDataInRealTime = true
      mediaSettingsAVWrapper.addInput(newAudioWriterInput, to: videoWriter)
      self.audioWriterInput = newAudioWriterInput
    }

    if flashMode == .torch {
      try? captureDevice.lockForConfiguration()
      captureDevice.torchMode = .on
      captureDevice.unlockForConfiguration()
    }

    mediaSettingsAVWrapper.addInput(videoWriterInput, to: videoWriter)

    captureVideoOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)

    return true
  }

  func pauseVideoRecording() {
    isRecordingPaused = true
    isRecordingDisconnected = true
  }

  func resumeVideoRecording() {
    isRecordingPaused = false
  }

  func stopVideoRecording(completion: @escaping (Result<String, any Error>) -> Void) {
    guard isRecording else {
      let error = NSError(
        domain: NSCocoaErrorDomain,
        code: URLError.resourceUnavailable.rawValue,
        userInfo: [NSLocalizedDescriptionKey: "Video is not recording!"]
      )
      completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
      return
    }

    isRecording = false
    // Frames are no longer written, so the current orientation can be applied now. Do it here on
    // the capture session queue rather than in the `finishWriting` completion handler, which
    // AVAssetWriter calls on a queue of its own.
    updateOrientation()

    // When `isRecording` is true `startWriting` was already called so `videoWriter.status`
    // is always either `.writing` or `.failed` and `finishWriting` does not throw exceptions so
    // there is no need to check `videoWriter.status`
    videoWriter?.finishWriting { [weak self] in
      guard let strongSelf = self else { return }

      if strongSelf.videoWriter?.status == .completed {
        completion(.success(strongSelf.videoRecordingPath!))
        strongSelf.videoRecordingPath = nil
      } else {
        completion(
          .failure(
            PigeonError(
              code: "IOError",
              message: "AVAssetWriter could not finish writing!",
              details: nil)))
      }
    }
  }

  func captureToFile(completion: @escaping (Result<String, any Error>) -> Void) {
    var settings = AVCapturePhotoSettings()

    let fileExtension: String

    let isHEVCCodecAvailable = capturePhotoOutput.availablePhotoCodecTypes.contains(
      .hevc)

    if fileFormat == .heif, isHEVCCodecAvailable {
      settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
      fileExtension = "heif"
    } else {
      fileExtension = "jpg"
      if imageQuality < 100 {
        settings = AVCapturePhotoSettings(format: [
          AVVideoCodecKey: AVVideoCodecType.jpeg,
          AVVideoCompressionPropertiesKey: [
            AVVideoQualityKey: CGFloat(imageQuality) / 100.0
          ],
        ])
      }
    }

    // [Zelly patch] Every preset captures at the output's maximum photo size. Without this the
    // per-shot size defaults to the smallest supported one.
    if #available(iOS 16.0, *) {
      settings.maxPhotoDimensions = capturePhotoOutput.maxPhotoDimensions
    } else if mediaSettings.resolutionPreset == .max {
      settings.isHighResolutionPhotoEnabled = true
    }

    // [Zelly patch] `.balanced` is the prioritization that zero-shutter-lag speeds up.
    settings.photoQualityPrioritization = .balanced

    if flashMode != .torch {
      settings.flashMode = getAVCaptureFlashMode(for: flashMode)
    }

    let path: String
    do {
      path = try getTemporaryFilePath(
        withExtension: fileExtension,
        subfolder: "pictures",
        prefix: "CAP_")
    } catch let error as NSError {
      completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
      return
    }

    let savePhotoDelegate = SavePhotoDelegate(
      path: path,
      ioQueue: photoIOQueue,
      hdrFrame: gainMapPhotoEnabled && isGainMapPhotoSupported() ? latestGainMapFrame : nil,
      hdrFrameOrientation: previewFrameOrientationForCapture(),
      completionHandler: { [weak self] path, error in
        guard let strongSelf = self else { return }

        strongSelf.captureSessionQueue.async { [weak self] in
          self?.inProgressSavePhotoDelegates.removeValue(forKey: settings.uniqueID)
        }

        if let error = error {
          completion(.failure(DefaultCamera.pigeonErrorFromNSError(error as NSError)))
        } else {
          assert(path != nil, "Path must not be nil if no error.")
          completion(.success(path!))
        }
      }
    )

    assert(
      DispatchQueue.getSpecific(key: captureSessionQueueSpecificKey)
        == captureSessionQueueSpecificValue,
      "save photo delegate references must be updated on the capture session queue")
    inProgressSavePhotoDelegates[settings.uniqueID] = savePhotoDelegate
    updateOrientation(captureOrientation, forCaptureOutput: capturePhotoOutput)
    capturePhotoOutput.capturePhoto(with: settings, delegate: savePhotoDelegate)
  }

  private func getTemporaryFilePath(
    withExtension ext: String,
    subfolder: String,
    prefix: String
  ) throws -> String {
    let temporaryDirectory = FileManager.default.temporaryDirectory

    let fileDirectory = temporaryDirectory.appendingPathComponent("camera").appendingPathComponent(
      subfolder)
    let fileName = prefix + UUID().uuidString
    let file = fileDirectory.appendingPathComponent(fileName).appendingPathExtension(ext).path

    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: fileDirectory.path) {
      try fileManager.createDirectory(
        at: fileDirectory,
        withIntermediateDirectories: true,
        attributes: nil)
    }

    return file
  }

  private func updateOrientation() {
    guard !isRecording else { return }

    let orientation =
      (lockedCaptureOrientation != .unknown)
      ? lockedCaptureOrientation
      : deviceOrientation

    appliedCaptureOrientation = orientation
    updateOrientation(orientation, forCaptureOutput: capturePhotoOutput)
    updateOrientation(orientation, forCaptureOutput: captureVideoOutput)
    if let connection = hdrPreviewConnection {
      updateOrientation(orientation, of: connection)
    }
  }

  /// The orientation photos and videos are captured in: the locked capture orientation, or else
  /// the orientation the device is physically held in, which can differ from `deviceOrientation`
  /// when the interface does not rotate with the device.
  private var captureOrientation: UIDeviceOrientation {
    if lockedCaptureOrientation != .unknown {
      return lockedCaptureOrientation
    }
    let physicalOrientation = deviceOrientationProvider.orientation
    return physicalOrientation == .unknown ? deviceOrientation : physicalOrientation
  }

  /// The clockwise rotation, in degrees, that turns a video frame rotated for the preview into one
  /// upright in `captureOrientation`.
  private func rotationFromPreviewToCapture() -> CGFloat {
    let previewOrientation =
      (lockedCaptureOrientation != .unknown) ? lockedCaptureOrientation : deviceOrientation
    // Only the difference matters, so the camera's portrait angle cancels out and any value works.
    let isFrontFacing = captureDevice.position == .front
    var degrees =
      DefaultCamera.videoRotationAngle(
        forDeviceOrientation: captureOrientation, portraitAngle: 0, isFrontFacing: isFrontFacing)
      - DefaultCamera.videoRotationAngle(
        forDeviceOrientation: previewOrientation, portraitAngle: 0, isFrontFacing: isFrontFacing)
    if captureVideoOutput.connection(with: .video)?.isVideoMirrored == true {
      degrees = -degrees
    }
    return degrees
  }

  /// Recordings are written from the video data output, whose frames are rotated for the preview,
  /// so the track transform turns them the rest of the way to `captureOrientation`.
  private func recordingTransform() -> CGAffineTransform {
    return CGAffineTransform(rotationAngle: rotationFromPreviewToCapture() * .pi / 180)
  }

  /// The orientation that turns a preview frame upright in `captureOrientation`.
  private func previewFrameOrientationForCapture() -> CGImagePropertyOrientation {
    let degrees = Int(rotationFromPreviewToCapture().rounded())
    switch ((degrees % 360) + 360) % 360 {
    case 90: return .right
    case 180: return .down
    case 270: return .left
    default: return .up
    }
  }

  private func updateOrientation(
    _ orientation: UIDeviceOrientation, forCaptureOutput captureOutput: CaptureOutput
  ) {
    guard let connection = captureOutput.connection(with: .video) else { return }
    updateOrientation(orientation, of: connection)
  }

  private func updateOrientation(
    _ orientation: UIDeviceOrientation, of connection: CaptureConnection
  ) {
    if #available(iOS 17.0, *) {
      let angle = videoRotationAngle(forDeviceOrientation: orientation)
      if connection.isVideoRotationAngleSupported(angle) {
        connection.videoRotationAngle = angle
      }
    } else if connection.isVideoOrientationSupported {
      connection.videoOrientation = videoOrientation(forDeviceOrientation: orientation)
    }
  }

  /// Returns the `videoRotationAngle` that makes frames from the current camera upright for
  /// `deviceOrientation`, matching what the `AVCaptureVideoOrientation` mapping does.
  @available(iOS 17.0, *)
  private func videoRotationAngle(forDeviceOrientation deviceOrientation: UIDeviceOrientation)
    -> CGFloat
  {
    return DefaultCamera.videoRotationAngle(
      forDeviceOrientation: deviceOrientation,
      portraitAngle: portraitRotationAngle(),
      isFrontFacing: captureDevice.position == .front)
  }

  /// Returns the `videoRotationAngle` that makes frames upright for `deviceOrientation` on a camera
  /// that takes `portraitAngle` for portrait.
  ///
  /// The angle is relative to the camera's sensor, so the same orientation can take different
  /// angles on different cameras. Turning the device turns the angle one way on back cameras and
  /// the other way on front cameras.
  static func videoRotationAngle(
    forDeviceOrientation deviceOrientation: UIDeviceOrientation,
    portraitAngle: CGFloat,
    isFrontFacing: Bool
  ) -> CGFloat {
    let turnFromPortrait: CGFloat
    switch deviceOrientation {
    case .landscapeLeft:
      turnFromPortrait = -90
    case .landscapeRight:
      turnFromPortrait = 90
    case .portraitUpsideDown:
      turnFromPortrait = 180
    default:
      // Portrait, and orientations without a video equivalent.
      turnFromPortrait = 0
    }
    let angle = portraitAngle + (isFrontFacing ? -turnFromPortrait : turnFromPortrait)
    return normalizedRotationAngle(angle)
  }

  /// Returns the `videoRotationAngle` that makes frames from the current camera upright in
  /// portrait.
  ///
  /// AVFoundation sets up a new video data output connection to deliver frames in landscape, a
  /// quarter turn short of portrait. That takes 0 degrees on most cameras, but cameras with a
  /// differently mounted sensor need another angle (270 degrees on the iPhone 17 Pro front camera),
  /// so the angle is read from the connection before it is first rotated.
  @available(iOS 17.0, *)
  private func portraitRotationAngle() -> CGFloat {
    if let angle = portraitVideoRotationAngle {
      return angle
    }
    guard let connection = captureVideoOutput.connection(with: .video) else {
      return 90
    }
    let angle = DefaultCamera.portraitRotationAngle(
      forInitialAngle: connection.videoRotationAngle)
    portraitVideoRotationAngle = angle
    return angle
  }

  /// Rotates a new video connection of the current camera to the orientation last applied to the
  /// old one.
  ///
  /// The new camera can take a different angle for the same orientation, so the orientation is
  /// mapped again instead of copying the old connection's angle.
  @available(iOS 17.0, *)
  func rotateNewVideoConnection(_ connection: CaptureConnection) {
    portraitVideoRotationAngle = DefaultCamera.portraitRotationAngle(
      forInitialAngle: connection.videoRotationAngle)
    guard let orientation = appliedCaptureOrientation else { return }
    let angle = videoRotationAngle(forDeviceOrientation: orientation)
    if connection.isVideoRotationAngleSupported(angle) {
      connection.videoRotationAngle = angle
    }
  }

  /// Returns the portrait angle for a camera whose new video data output connection has
  /// `initialAngle`.
  static func portraitRotationAngle(forInitialAngle initialAngle: CGFloat) -> CGFloat {
    return normalizedRotationAngle(initialAngle + 90)
  }

  /// Returns `angle` in degrees, normalized to `0..<360`.
  private static func normalizedRotationAngle(_ angle: CGFloat) -> CGFloat {
    let remainder = angle.truncatingRemainder(dividingBy: 360)
    return remainder < 0 ? remainder + 360 : remainder
  }

  private func videoOrientation(forDeviceOrientation deviceOrientation: UIDeviceOrientation)
    -> AVCaptureVideoOrientation
  {
    switch deviceOrientation {
    case .portrait:
      return .portrait
    case .landscapeLeft:
      return .landscapeRight
    case .landscapeRight:
      return .landscapeLeft
    case .portraitUpsideDown:
      return .portraitUpsideDown
    default:
      return .portrait
    }
  }

  func lockCaptureOrientation(_ pigeonOrientation: PlatformDeviceOrientation) {
    let orientation = getUIDeviceOrientation(for: pigeonOrientation)
    if lockedCaptureOrientation != orientation {
      lockedCaptureOrientation = orientation
      updateOrientation()
    }
  }

  func unlockCaptureOrientation() {
    lockedCaptureOrientation = .unknown
    updateOrientation()
  }

  func setImageFileFormat(_ fileFormat: PlatformImageFileFormat) {
    self.fileFormat = fileFormat
  }

  func setJpegImageQuality(_ quality: Int64) {
    self.imageQuality = quality
  }

  /// Gain map photos need an HLG session: the gain map is taken from the photo when the device adds
  /// one, or made from the HLG video frame at the shutter otherwise (iOS 18 Core Image).
  func isGainMapPhotoSupported() -> Bool {
    guard #available(iOS 18.0, *) else { return false }
    return previewDynamicRange == .hlg10
  }

  func setGainMapPhotoEnabled(_ enabled: Bool) {
    gainMapPhotoEnabled = enabled
    if !enabled {
      latestGainMapFrame = nil
    }
  }

  func isZeroShutterLagSupported() -> Bool {
    return capturePhotoOutput.flutterZeroShutterLagSupported
  }

  /// Applies the requested zero-shutter-lag state to the photo output.
  ///
  /// Enabling is guarded on `flutterZeroShutterLagSupported`: setting
  /// `isZeroShutterLagEnabled` to `true` while unsupported throws
  /// `NSInvalidArgumentException`, and the platform interface documents this
  /// setting as best-effort. Changing the value requires a reconfiguration of
  /// the capture pipeline, so the update is wrapped in
  /// `beginConfiguration`/`commitConfiguration`.
  func setZeroShutterLagEnabled(_ enabled: Bool) {
    zeroShutterLagRequested = enabled
    if enabled {
      preferZeroShutterLagFormat()
    }
    applyZeroShutterLag(enabled)
  }

  private func applyZeroShutterLag(_ enabled: Bool) {
    if enabled && !capturePhotoOutput.flutterZeroShutterLagSupported {
      return
    }
    if capturePhotoOutput.flutterZeroShutterLagEnabled == enabled {
      return
    }
    videoCaptureSession.beginConfiguration()
    if enabled {
      capturePhotoOutput.flutterZeroShutterLagEnabled = true
      DefaultCamera.setResponsiveCapture(true, of: capturePhotoOutput.avOutput)
    } else {
      DefaultCamera.setResponsiveCapture(false, of: capturePhotoOutput.avOutput)
      capturePhotoOutput.flutterZeroShutterLagEnabled = false
    }
    videoCaptureSession.commitConfiguration()
  }

  /// [Zelly patch] Responsive capture and fast capture prioritization go with zero-shutter-lag.
  /// Fast capture requires responsive capture, and responsive capture requires zero-shutter-lag.
  private static func setResponsiveCapture(_ enabled: Bool, of output: AVCapturePhotoOutput) {
    guard #available(iOS 17.0, macOS 14.0, *) else { return }
    if enabled {
      if output.isResponsiveCaptureSupported {
        output.isResponsiveCaptureEnabled = true
      }
      if output.isFastCapturePrioritizationSupported {
        output.isFastCapturePrioritizationEnabled = true
      }
    } else {
      if output.isFastCapturePrioritizationEnabled {
        output.isFastCapturePrioritizationEnabled = false
      }
      if output.isResponsiveCaptureEnabled {
        output.isResponsiveCaptureEnabled = false
      }
    }
  }

  func setExposureMode(_ mode: PlatformExposureMode) {
    exposureMode = mode
    applyExposureMode()
  }

  private func applyExposureMode() {
    try? captureDevice.lockForConfiguration()
    switch exposureMode {
    case .locked:
      // AVCaptureExposureMode.autoExpose automatically adjusts the exposure one time, and then locks exposure for the device
      captureDevice.exposureMode = .autoExpose
    case .auto:
      if captureDevice.isExposureModeSupported(.continuousAutoExposure) {
        captureDevice.exposureMode = .continuousAutoExposure
      } else {
        captureDevice.exposureMode = .autoExpose
      }
    @unknown default:
      assertionFailure("Unknown exposure mode")
    }
    captureDevice.unlockForConfiguration()
  }

  func setExposureOffset(_ offset: Double) {
    try? captureDevice.lockForConfiguration()
    captureDevice.setExposureTargetBias(Float(offset), completionHandler: nil)
    captureDevice.unlockForConfiguration()
  }

  func setExposurePoint(
    _ point: PlatformPoint?, withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    guard captureDevice.isExposurePointOfInterestSupported else {
      completion(
        .failure(
          PigeonError(
            code: "setExposurePointFailed",
            message: "Device does not have exposure point capabilities",
            details: nil)))
      return
    }

    let orientation = deviceOrientation
    try? captureDevice.lockForConfiguration()
    // A nil point resets to the center.
    let exposurePoint = cgPoint(
      for: point ?? PlatformPoint(x: 0.5, y: 0.5), withOrientation: orientation)
    captureDevice.exposurePointOfInterest = exposurePoint
    captureDevice.unlockForConfiguration()
    // Retrigger auto exposure
    applyExposureMode()
    completion(.success(()))
  }

  func setFocusMode(_ mode: PlatformFocusMode) {
    focusMode = mode
    applyFocusMode()
  }

  func setFocusPoint(
    _ point: PlatformPoint?, completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    guard captureDevice.isFocusPointOfInterestSupported else {
      completion(
        .failure(
          PigeonError(
            code: "setFocusPointFailed",
            message: "Device does not have focus point capabilities",
            details: nil)))
      return
    }

    let orientation = deviceOrientation
    try? captureDevice.lockForConfiguration()
    // A nil point resets to the center.
    captureDevice.focusPointOfInterest =
      cgPoint(
        for: point ?? PlatformPoint(x: 0.5, y: 0.5),
        withOrientation: orientation)

    captureDevice.unlockForConfiguration()
    // Retrigger auto focus
    applyFocusMode()
    completion(.success(()))
  }

  private func applyFocusMode() {
    applyFocusMode(focusMode, onDevice: captureDevice)
  }

  private func applyFocusMode(
    _ focusMode: PlatformFocusMode, onDevice captureDevice: CaptureDevice
  ) {
    try? captureDevice.lockForConfiguration()
    switch focusMode {
    case .locked:
      // AVCaptureFocusMode.autoFocus automatically adjusts the focus one time, and then locks focus
      if captureDevice.isFocusModeSupported(.autoFocus) {
        captureDevice.focusMode = .autoFocus
      }
    case .auto:
      if captureDevice.isFocusModeSupported(.continuousAutoFocus) {
        captureDevice.focusMode = .continuousAutoFocus
      } else if captureDevice.isFocusModeSupported(.autoFocus) {
        captureDevice.focusMode = .autoFocus
      }
    @unknown default:
      assertionFailure("Unknown focus mode")
    }
    captureDevice.unlockForConfiguration()
  }

  private func cgPoint(
    for point: PlatformPoint, withOrientation orientation: UIDeviceOrientation
  )
    -> CGPoint
  {
    var x = point.x
    var y = point.y
    switch orientation {
    case .portrait:  // 90 ccw
      y = 1 - point.x
      x = point.y
    case .portraitUpsideDown:  // 90 cw
      x = 1 - point.y
      y = point.x
    case .landscapeRight:  // 180
      x = 1 - point.x
      y = 1 - point.y
    case .landscapeLeft:
      // No rotation required
      break
    default:
      // No rotation required
      break
    }
    return CGPoint(x: x, y: y)
  }

  func setZoomLevel(
    _ zoom: CGFloat, withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    if zoom < captureDevice.minAvailableVideoZoomFactor
      || zoom > captureDevice.maxAvailableVideoZoomFactor
    {
      completion(
        .failure(
          PigeonError(
            code: "ZOOM_ERROR",
            message:
              "Zoom level out of bounds (zoom level should be between \(captureDevice.minAvailableVideoZoomFactor) and \(captureDevice.maxAvailableVideoZoomFactor).",
            details: nil)))
      return
    }

    do {
      try captureDevice.lockForConfiguration()
    } catch let error as NSError {
      completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
      return
    }

    captureDevice.videoZoomFactor = zoom
    captureDevice.unlockForConfiguration()
    completion(.success(()))
  }

  func setVideoStabilizationMode(
    _ mode: PlatformVideoStabilizationMode,
    withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    let stabilizationMode = getAvCaptureVideoStabilizationMode(mode)

    guard captureDevice.isVideoStabilizationModeSupported(stabilizationMode) else {
      completion(
        .failure(
          PigeonError(
            code: "VIDEO_STABILIZATION_ERROR",
            message: "Unavailable video stabilization mode.",
            details: [
              "requested_mode": stabilizationMode.rawValue
            ]
          ))
      )
      return
    }
    if let connection = captureVideoOutput.connection(with: .video) {
      connection.preferredVideoStabilizationMode = stabilizationMode
    }
    completion(.success(()))
  }

  func isVideoStabilizationModeSupported(_ mode: PlatformVideoStabilizationMode) -> Bool {
    let stabilizationMode = getAvCaptureVideoStabilizationMode(mode)
    return captureDevice.isVideoStabilizationModeSupported(stabilizationMode)
  }

  func setFlashMode(
    _ mode: PlatformFlashMode,
    withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    switch mode {
    case .torch:
      guard captureDevice.hasTorch else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Device does not support torch mode",
              details: nil))
        )
        return
      }
      guard captureDevice.isTorchAvailable else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Torch mode is currently not available",
              details: nil)))
        return
      }
      if captureDevice.torchMode != .on {
        try? captureDevice.lockForConfiguration()
        captureDevice.torchMode = .on
        captureDevice.unlockForConfiguration()
      }
    case .off, .auto, .always:
      guard captureDevice.hasFlash else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Device does not have flash capabilities",
              details: nil)))
        return
      }
      let avFlashMode = getAVCaptureFlashMode(for: mode)
      guard capturePhotoOutput.supportedFlashModes.contains(avFlashMode)
      else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Device does not support this specific flash mode",
              details: nil)))
        return
      }
      if captureDevice.torchMode != .off {
        try? captureDevice.lockForConfiguration()
        captureDevice.torchMode = .off
        captureDevice.unlockForConfiguration()
      }
    @unknown default:
      assertionFailure("Unknown flash mode")
    }

    flashMode = mode
    completion(.success(()))
  }

  func pausePreview() {
    isPreviewPaused = true
    // The texture path stops at the next frame through `isPreviewPaused`; the preview layer draws
    // straight from the session, so its connection is disabled instead.
    hdrPreviewConnection?.isEnabled = false
  }

  func resumePreview() {
    isPreviewPaused = false
    hdrPreviewConnection?.isEnabled = true
  }

  func setDescriptionWhileRecording(
    _ cameraName: String, withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    guard isRecording else {
      completion(
        .failure(
          PigeonError(
            code: "setDescriptionWhileRecordingFailed",
            message: "Device was not recording",
            details: nil)))
      return
    }

    let newCaptureDevice = videoCaptureDeviceFactory(cameraName)
    // The writer keeps its format and size, so a camera whose format was chosen (HLG or an aspect
    // ratio) continues on a format of the same size and dynamic range. The range is fixed for the
    // life of the camera, so an HLG recording that cannot continue is refused before the session is
    // touched; otherwise the new camera keeps its default format, as without these settings.
    let isHLG = previewDynamicRange == .hlg10
    var newFormat: CaptureDeviceFormat?
    if isHLG || mediaSettings.aspectRatio != nil {
      let size = videoDimensionsConverter(captureDevice.flutterActiveFormat)
      newFormat = newCaptureDevice.flutterFormats.first {
        let candidate = videoDimensionsConverter($0)
        return candidate.width == size.width && candidate.height == size.height
          && (isHLG ? FormatUtils.isHLGCapable($0) : !FormatUtils.supportsHLGColorSpace($0))
      }
      if newFormat != nil, (try? newCaptureDevice.lockForConfiguration()) == nil {
        newFormat = nil
      }
      if isHLG && newFormat == nil {
        completion(
          .failure(
            PigeonError(
              code: "setDescriptionWhileRecordingFailed",
              message: "The camera cannot continue a recording with an HDR (hlg10) preview.",
              details: nil)))
        return
      }
    }
    defer {
      if newFormat != nil {
        newCaptureDevice.unlockForConfiguration()
      }
    }
    captureDevice = newCaptureDevice
    aspectRatioFormats = []

    let oldConnection = captureVideoOutput.connection(with: .video)

    // Stop video capture from the old output.
    captureVideoOutput.setSampleBufferDelegate(nil, queue: nil)

    // Remove the old video capture connections.
    videoCaptureSession.beginConfiguration()
    videoCaptureSession.removeInput(captureVideoInput)
    videoCaptureSession.removeOutput(captureVideoOutput.avOutput)

    let newConnection: AVCaptureConnection

    do {
      (captureVideoInput, captureVideoOutput, newConnection) = try DefaultCamera.createConnection(
        captureDevice: captureDevice,
        videoFormat: requestedVideoFormat,
        captureDeviceInputFactory: captureDeviceInputFactory)

      captureVideoOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)
    } catch {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to create video connection",
            details: nil)))
      return
    }

    // Keep the same orientation the old connections had.
    if #available(iOS 17.0, *) {
      rotateNewVideoConnection(newConnection)
    } else if let oldConnection = oldConnection, newConnection.isVideoOrientationSupported {
      newConnection.videoOrientation = oldConnection.videoOrientation
    }

    // Add the new connections to the session.
    if !videoCaptureSession.canAddInput(captureVideoInput) {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to switch video input",
            details: nil)))
    }

    // Do not use addInputWithNoConnections. The session still has the disconnected
    // capturePhotoOutput, and we need to reconnect it to the captureVideoInput.
    videoCaptureSession.addInput(captureVideoInput)

    if !videoCaptureSession.canAddOutput(captureVideoOutput.avOutput) {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to switch video output",
            details: nil)))
    }
    videoCaptureSession.addOutputWithNoConnections(captureVideoOutput.avOutput)

    if !videoCaptureSession.canAddConnection(newConnection) {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to switch video connection",
            details: nil)))
    }
    videoCaptureSession.addConnection(newConnection)
    if let newFormat {
      // The new device starts with its own default format.
      videoCaptureSession.sessionPreset = .inputPriority
      captureDevice.flutterActiveFormat = newFormat
      if isHLG {
        FormatUtils.setHLGColorSpace(on: captureDevice)
      }
    }
    videoCaptureSession.commitConfiguration()

    configureMaxPhotoDimensions()
    applyVideoSettings()
    if let layer = hdrPreviewLayer {
      attachPreviewLayer(layer)
    }

    // Reconfiguring the session silently resets `isZeroShutterLagEnabled`;
    // reapply the state the caller last requested.
    if let zeroShutterLagRequested = zeroShutterLagRequested {
      applyZeroShutterLag(zeroShutterLagRequested)
    }

    completion(.success(()))
  }

  func startImageStream(
    with messenger: any FlutterBinaryMessenger,
    completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    startImageStream(
      with: messenger,
      imageStreamHandler: DefaultImageStreamHandler(captureSessionQueue: captureSessionQueue),
      completion: completion
    )
  }

  func startImageStream(
    with messenger: FlutterBinaryMessenger,
    imageStreamHandler: ImageStreamHandler,
    completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    if isStreamingImages {
      reportErrorMessage("Images from camera are already streaming!")
      completion(.success(()))
      return
    }

    ensureToRunOnMainQueue { [weak self] in
      guard let self else {
        completion(.success(()))
        return
      }
      ImageDataStreamStreamHandler.register(with: messenger, streamHandler: imageStreamHandler)
      self.imageStreamHandler = imageStreamHandler
      self.captureSessionQueue.async { [weak self] in
        if let self {
          self.isStreamingImages = true
          self.streamingPendingFramesCount = 0
        }
        completion(.success(()))
      }
    }
  }

  func stopImageStream() {
    if isStreamingImages {
      isStreamingImages = false
      imageStreamHandler = nil
    } else {
      reportErrorMessage("Images from camera are not streaming!")
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    if output == captureVideoOutput.avOutput {
      if let newBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {

        if gainMapPhotoEnabled && isGainMapPhotoSupported() {
          latestGainMapFrame = newBuffer
        }
        // The HLG preview is rendered by the preview layer, not by the texture.
        if previewDynamicRange != .hlg10 {
          pixelBufferSynchronizationQueue.sync {
            latestPixelBuffer = newBuffer
          }
          onFrameAvailable?()
        } else {
          pixelBufferSynchronizationQueue.sync {
            latestHDRFrame = newBuffer
          }
        }

        if !isPreviewFrameStartedReported {
          isPreviewFrameStartedReported = true
          ensureToRunOnMainQueue { [weak self] in
            self?.dartAPI?.previewFrameStarted { _ in }
          }
        }
      }
    }

    guard CMSampleBufferDataIsReady(sampleBuffer) else {
      reportErrorMessage("sample buffer is not ready. Skipping sample")
      return
    }

    handleSampleBufferStreaming(sampleBuffer)

    if isRecording && !isRecordingPaused && videoCaptureSession.isRunning
      && audioCaptureSession.isRunning
    {
      if videoWriter?.status == .failed, let error = videoWriter?.error {
        reportErrorMessage("\(error)")
        return
      }

      // do not append sample buffer when readyForMoreMediaData is NO to avoid crash
      // https://github.com/flutter/flutter/issues/132073
      if output == captureVideoOutput.avOutput {
        if !(videoWriterInput?.isReadyForMoreMediaData ?? false) {
          return
        }
      } else {
        // ignore audio samples until the first video sample arrives to avoid black frames
        // https://github.com/flutter/flutter/issues/57831
        if isFirstVideoSample || !(audioWriterInput?.isReadyForMoreMediaData ?? false) {
          return
        }
        outputForOffsetAdjusting = output
      }

      let sampleTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

      if isFirstVideoSample {
        videoWriter?.startSession(atSourceTime: sampleTime)
        // fix sample times not being numeric when pause/resume happens before first sample buffer
        // arrives
        // https://github.com/flutter/flutter/issues/132014
        isRecordingDisconnected = false
        isFirstVideoSample = false
      }

      var currentSampleEndTime = sampleTime
      let duration = CMSampleBufferGetDuration(sampleBuffer)
      if CMTIME_IS_NUMERIC(duration) {
        currentSampleEndTime = CMTimeAdd(currentSampleEndTime, duration)
      }

      // Use a single time offset for both video and audio to avoid desync.
      // https://github.com/flutter/flutter/issues/149978
      if isRecordingDisconnected {
        if output == outputForOffsetAdjusting {
          let offset = CMTimeSubtract(currentSampleEndTime, lastSampleEndTime)
          recordingTimeOffset = CMTimeAdd(recordingTimeOffset, offset)
          lastSampleEndTime = currentSampleEndTime
          isRecordingDisconnected = false
        }
        return
      }

      if output == outputForOffsetAdjusting {
        lastSampleEndTime = currentSampleEndTime
      }

      if output == captureVideoOutput.avOutput {
        let nextBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        let nextSampleTime = CMTimeSubtract(sampleTime, recordingTimeOffset)
        if nextSampleTime > lastAppendedVideoSampleTime {
          let _ = videoAdaptor?.append(nextBuffer!, withPresentationTime: nextSampleTime)
          lastAppendedVideoSampleTime = nextSampleTime
        }
      } else {
        if recordingTimeOffset.value != 0 {
          if let adjustedSampleBuffer = copySampleBufferWithAdjustedTime(
            sampleBuffer,
            by: recordingTimeOffset)
          {
            newAudioSample(adjustedSampleBuffer)
          }
        } else {
          newAudioSample(sampleBuffer)
        }
      }
    }
  }

  private func handleSampleBufferStreaming(_ sampleBuffer: CMSampleBuffer) {
    guard isStreamingImages,
      let eventSink = imageStreamHandler?.eventSink,
      streamingPendingFramesCount < maxStreamingPendingFramesCount
    else {
      return
    }

    // Non-pixel buffer samples, such as audio samples, are ignored for streaming
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      return
    }

    streamingPendingFramesCount += 1

    // Must lock base address before accessing the pixel data
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)

    // An HDR session keeps running in 10 bits, and its frames are delivered in the requested
    // 8-bit format.
    if previewDynamicRange == .hlg10,
      let converted = hdrFrameConverter.convert(pixelBuffer, to: requestedVideoFormat)
    {
      let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
      let imageHeight = CVPixelBufferGetHeight(pixelBuffer)
      CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
      let imageBuffer = PlatformCameraImageData(
        formatCode: Int64(requestedVideoFormat),
        width: Int64(imageWidth),
        height: Int64(imageHeight),
        planes: converted.map {
          PlatformCameraImagePlane(
            bytes: FlutterStandardTypedData(bytes: $0.bytes),
            bytesPerRow: Int64($0.bytesPerRow),
            width: Int64($0.width),
            height: Int64($0.height))
        },
        lensAperture: Double(captureDevice.lensAperture),
        sensorExposureTimeNanoseconds: Int64(
          captureDevice.exposureDuration.seconds * 1_000_000_000),
        sensorSensitivity: Double(captureDevice.iso)
      )
      DispatchQueue.main.async {
        eventSink.success(imageBuffer)
      }
      return
    }

    let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
    let imageHeight = CVPixelBufferGetHeight(pixelBuffer)

    var planes: [PlatformCameraImagePlane] = []

    let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
    let planeCount = isPlanar ? CVPixelBufferGetPlaneCount(pixelBuffer) : 1

    for i in 0..<planeCount {
      let planeAddress: UnsafeMutableRawPointer?
      let bytesPerRow: Int
      let height: Int
      let width: Int

      if isPlanar {
        planeAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, i)
        bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, i)
        height = CVPixelBufferGetHeightOfPlane(pixelBuffer, i)
        width = CVPixelBufferGetWidthOfPlane(pixelBuffer, i)
      } else {
        planeAddress = CVPixelBufferGetBaseAddress(pixelBuffer)
        bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        height = CVPixelBufferGetHeight(pixelBuffer)
        width = CVPixelBufferGetWidth(pixelBuffer)
      }

      let length = bytesPerRow * height
      let bytes = Data(bytes: planeAddress!, count: length)

      let planeBuffer = PlatformCameraImagePlane(
        bytes: FlutterStandardTypedData(bytes: bytes),
        bytesPerRow: Int64(bytesPerRow),
        width: Int64(width),
        height: Int64(height)
      )
      planes.append(planeBuffer)
    }

    // Lock the base address before accessing pixel data, and unlock it afterwards.
    // Done accessing the `pixelBuffer` at this point.
    CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)

    let imageBuffer = PlatformCameraImageData(
      formatCode: Int64(videoFormat),
      width: Int64(imageWidth),
      height: Int64(imageHeight),
      planes: planes,
      lensAperture: Double(captureDevice.lensAperture),
      sensorExposureTimeNanoseconds: Int64(captureDevice.exposureDuration.seconds * 1_000_000_000),
      sensorSensitivity: Double(captureDevice.iso)
    )

    DispatchQueue.main.async {
      eventSink.success(imageBuffer)
    }
  }

  private func copySampleBufferWithAdjustedTime(_ sample: CMSampleBuffer, by offset: CMTime)
    -> CMSampleBuffer?
  {
    var count: CMItemCount = 0
    CMSampleBufferGetSampleTimingInfoArray(
      sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)

    let timingInfo = UnsafeMutablePointer<CMSampleTimingInfo>.allocate(capacity: Int(count))
    defer { timingInfo.deallocate() }

    CMSampleBufferGetSampleTimingInfoArray(
      sample, entryCount: count, arrayToFill: timingInfo, entriesNeededOut: &count)

    for i in 0..<count {
      timingInfo[Int(i)].decodeTimeStamp = CMTimeSubtract(
        timingInfo[Int(i)].decodeTimeStamp, offset)
      timingInfo[Int(i)].presentationTimeStamp = CMTimeSubtract(
        timingInfo[Int(i)].presentationTimeStamp, offset)
    }

    var adjustedSampleBuffer: CMSampleBuffer?
    CMSampleBufferCreateCopyWithNewTiming(
      allocator: nil,
      sampleBuffer: sample,
      sampleTimingEntryCount: count,
      sampleTimingArray: timingInfo,
      sampleBufferOut: &adjustedSampleBuffer)

    return adjustedSampleBuffer
  }

  private func newAudioSample(_ sampleBuffer: CMSampleBuffer) {
    guard videoWriter?.status == .writing else {
      if videoWriter?.status == .failed, let error = videoWriter?.error {
        reportErrorMessage("\(error)")
      }
      return
    }
    if !(audioWriterInput?.append(sampleBuffer) ?? false) {
      reportErrorMessage("Unable to write to audio input")
    }
  }

  func close() {
    stop()
    for input in videoCaptureSession.inputs {
      videoCaptureSession.removeInput(input)
    }
    for output in videoCaptureSession.outputs {
      videoCaptureSession.removeOutput(output)
    }
    for input in audioCaptureSession.inputs {
      audioCaptureSession.removeInput(input)
    }
    for output in audioCaptureSession.outputs {
      audioCaptureSession.removeOutput(output)
    }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    var pixelBuffer: CVPixelBuffer?
    pixelBufferSynchronizationQueue.sync {
      pixelBuffer = latestPixelBuffer
      latestPixelBuffer = nil
    }

    if let buffer = pixelBuffer {
      return Unmanaged.passRetained(buffer)
    } else {
      return nil
    }
  }

  /// Reports the given error message to the Dart side of the plugin.
  ///
  /// Can be called from any thread.
  private func reportErrorMessage(_ errorMessage: String) {
    ensureToRunOnMainQueue { [weak self] in
      self?.dartAPI?.error(message: errorMessage) { _ in
        // Ignore any errors, as this is just an event broadcast.
      }
    }
  }

}
