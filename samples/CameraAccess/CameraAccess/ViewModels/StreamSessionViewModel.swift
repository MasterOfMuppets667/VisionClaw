/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// StreamSessionViewModel.swift
//
// Core view model demonstrating video streaming from Meta wearable devices using the DAT SDK.
// This class showcases the key streaming patterns: device selection, session management,
// video frame handling, photo capture, and error handling.
//

import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import MWDATCamera
import MWDATCore
import SwiftUI
import VideoToolbox

enum StreamingStatus {
  case streaming
  case waiting
  case stopped
}

enum StreamingMode {
  case glasses
  case iPhone
}

@MainActor
class StreamSessionViewModel: ObservableObject {
  @Published var currentVideoFrame: UIImage?
  @Published var hasReceivedFirstFrame: Bool = false
  @Published var streamingStatus: StreamingStatus = .stopped
  @Published var showError: Bool = false
  @Published var errorMessage: String = ""
  @Published var hasActiveDevice: Bool = false
  @Published var streamingMode: StreamingMode = .glasses
  @Published var selectedResolution: StreamingResolution = .high

  var isStreaming: Bool {
    streamingStatus != .stopped
  }

  var resolutionLabel: String {
    switch selectedResolution {
    case .low: return "360x640"
    case .medium: return "504x896"
    case .high: return "720x1280"
    @unknown default: return "Unknown"
    }
  }

  // Photo capture properties
  @Published var capturedPhoto: UIImage?
  @Published var showPhotoPreview: Bool = false

  // Gemini Live integration
  var geminiSessionVM: GeminiSessionViewModel?

  // DAT 1.x model: a DeviceSession is the connection to the glasses; a Camera is
  // added to it once the session reaches `.started`, and the Camera's `stream`
  // carries the video. Both are nil when not streaming (and always nil when the
  // Wearables SDK is unavailable); the iPhone camera path never touches them.
  private var deviceSession: DeviceSession?
  private var camera: Camera?
  /// Set when the user asked to stream; the session state observer starts the
  /// camera as soon as the session reaches `.started`.
  private var wantsStream: Bool = false
  private var sessionStateListenerToken: AnyListenerToken?
  private var sessionErrorListenerToken: AnyListenerToken?
  // Listener tokens are used to manage DAT SDK event subscriptions
  private var stateListenerToken: AnyListenerToken?
  private var videoFrameListenerToken: AnyListenerToken?
  private var errorListenerToken: AnyListenerToken?
  private var photoDataListenerToken: AnyListenerToken?
  private let wearables: WearablesInterface?
  private let deviceSelector: AutoDeviceSelector?
  private var deviceMonitorTask: Task<Void, Never>?
  private var iPhoneCameraManager: IPhoneCameraManager?

  /// Non-nil in iPhone mode: lets the view draw an AVCaptureVideoPreviewLayer
  /// off the live session instead of upscaling the converted frames.
  var iPhoneCaptureSession: AVCaptureSession? { iPhoneCameraManager?.session }

  /// Shown while pinching, and reset when the camera stops.
  @Published var iPhoneZoom: CGFloat = 1
  /// Zoom when the current pinch began; a magnification gesture reports scale
  /// relative to its own start, not to the last committed value.
  private var zoomAtGestureStart: CGFloat = 1

  var maxIPhoneZoom: CGFloat { iPhoneCameraManager?.maxAvailableZoom ?? 1 }

  func beginIPhoneZoomGesture() {
    zoomAtGestureStart = iPhoneZoom
  }

  func updateIPhoneZoom(scale: CGFloat) {
    guard let camera = iPhoneCameraManager else { return }
    let target = min(max(zoomAtGestureStart * scale, 1), camera.maxAvailableZoom)
    iPhoneZoom = target
    camera.setZoom(target)
  }

  // CPU-based CIContext for rendering decoded pixel buffers in background
  private let cpuCIContext = CIContext(options: [.useSoftwareRenderer: true])
  // VideoDecoder for decompressing HEVC/H.264 frames in background
  private let videoDecoder = VideoDecoder()
  private var backgroundFrameCount = 0
  private var diagFrameCount = 0
  private var diagNilImages = 0
  private var bgDiagLogged = false

  init(wearables: WearablesInterface?) {
    self.wearables = wearables

    if let wearables {
      // Let the SDK auto-select from available devices
      let selector = AutoDeviceSelector(wearables: wearables)
      self.deviceSelector = selector

      // Monitor device availability
      deviceMonitorTask = Task { @MainActor in
        for await device in selector.activeDeviceStream() {
          self.hasActiveDevice = device != nil
          DiagLog.log("Active device: \(device ?? "none")")
        }
      }
    } else {
      self.deviceSelector = nil
    }

    setupVideoDecoder()
  }

  private func setupVideoDecoder() {
    videoDecoder.setFrameCallback { [weak self] decodedFrame in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let pixelBuffer = decodedFrame.pixelBuffer
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if let cgImage = self.cpuCIContext.createCGImage(ciImage, from: rect) {
          let image = UIImage(cgImage: cgImage)
          self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
          if self.backgroundFrameCount <= 5 || self.backgroundFrameCount % 120 == 0 {
            NSLog("[Stream] Background frame #%d decoded and forwarded (%dx%d)",
                  self.backgroundFrameCount, width, height)
          }
        }
      }
    }
  }

  /// Store the resolution for the next stream. In DAT 1.x the configuration is
  /// applied when the camera is added, so this only takes effect when not streaming.
  func updateResolution(_ resolution: StreamingResolution) {
    guard !isStreaming else { return }
    selectedResolution = resolution
    NSLog("[Stream] Resolution changed to %@", resolutionLabel)
  }

  /// 720x1280 rather than 360x640: at the low tier printed text is a few pixels
  /// tall before JPEG halves it again. 15 fps (legal rungs: 2, 7, 15, 24, 30)
  /// leaves more of the Bluetooth budget per frame, and a vision model reading
  /// stills wants sharper frames, not more of them.
  private func streamConfig() -> StreamConfiguration {
    StreamConfiguration(videoCodec: .raw, resolution: selectedResolution, frameRate: 15)
  }

  private func attachListeners(to streamSession: MWDATCamera.Stream) {
    // Subscribe to session state changes using the DAT SDK listener pattern
    stateListenerToken = streamSession.statePublisher.listen { [weak self] state in
      DiagLog.log("Stream state: \(state)")
      Task { @MainActor [weak self] in
        self?.updateStatusFromState(state)
      }
    }

    // Subscribe to video frames from the device camera
    // This callback fires whether the app is in the foreground or background,
    // enabling continuous streaming even when the screen is locked.
    videoFrameListenerToken = streamSession.videoFramePublisher.listen { [weak self] videoFrame in
      Task { @MainActor [weak self] in
        guard let self else { return }

        let isInBackground = UIApplication.shared.applicationState == .background

        self.diagFrameCount += 1
        if self.diagFrameCount == 1 || self.diagFrameCount % 150 == 0 {
          DiagLog.log("Video frame #\(self.diagFrameCount) received (background: \(isInBackground))")
        }
        if !isInBackground {
          self.backgroundFrameCount = 0
          self.bgDiagLogged = false
          let madeImage = videoFrame.makeUIImage()
          if madeImage == nil, self.diagNilImages < 3 {
            self.diagNilImages += 1
            let hasData = CMSampleBufferGetDataBuffer(videoFrame.sampleBuffer) != nil
            DiagLog.log("Frame could not be turned into an image (compressed data: \(hasData))")
          }
          if let image = madeImage {
            self.currentVideoFrame = image
            if !self.hasReceivedFirstFrame {
              self.hasReceivedFirstFrame = true
            }
            self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
          }
        } else {
          // In background: makeUIImage() uses VideoToolbox GPU rendering which iOS suspends.
          // Instead, use our VideoDecoder (VTDecompressionSession) to decode compressed
          // frames into pixel buffers, then convert via CPU CIContext.
          self.backgroundFrameCount += 1

          let sampleBuffer = videoFrame.sampleBuffer
          let hasCompressedData = CMSampleBufferGetDataBuffer(sampleBuffer) != nil

          if hasCompressedData {
            // Compressed frame (HEVC/H.264) - decode via VTDecompressionSession
            do {
              try self.videoDecoder.decode(sampleBuffer)
            } catch {
              if self.backgroundFrameCount <= 5 || self.backgroundFrameCount % 120 == 0 {
                NSLog("[Stream] Background frame #%d decode error: %@",
                      self.backgroundFrameCount, String(describing: error))
              }
            }
          } else if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            // Raw pixel buffer - convert directly via CPU CIContext
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            if let cgImage = self.cpuCIContext.createCGImage(ciImage, from: rect) {
              let image = UIImage(cgImage: cgImage)
              self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
            }
            self.videoDecoder.invalidateSession()
          }
        }
      }
    }

    // Subscribe to streaming errors
    errorListenerToken = streamSession.errorPublisher.listen { [weak self] error in
      DiagLog.log("Stream error: \(String(describing: error))")
      Task { @MainActor [weak self] in
        guard let self else { return }
        // Suppress device-not-found errors when user hasn't started streaming yet
        if self.streamingStatus == .stopped {
          if case .deviceNotConnected = error { return }
          if case .deviceNotFound = error { return }
        }
        let newErrorMessage = formatStreamingError(error)
        if newErrorMessage != self.errorMessage {
          showError(newErrorMessage)
        }
      }
    }

    // A stream that has not been started yet reports .stopped. Taking that as
    // "streaming ended" closed StreamView for a moment, and its onDisappear hung
    // up the voice call that had just begun (Start had to be tapped twice).
    if streamSession.state != .stopped {
      updateStatusFromState(streamSession.state)
    }

    // Subscribe to photo capture events
    photoDataListenerToken = streamSession.photoDataPublisher.listen { [weak self] photoData in
      Task { @MainActor [weak self] in
        guard let self else { return }
        guard let uiImage = UIImage(data: photoData.data) else { return }
        // An agent-initiated capture is answering a question, not something the
        // user asked to see -- deliver it and stay out of the way.
        if let waiting = self.pendingStillContinuation {
          self.pendingStillContinuation = nil
          waiting.resume(returning: uiImage)
          return
        }
        self.capturedPhoto = uiImage
        self.showPhotoPreview = true
      }
    }
  }

  func handleStartStreaming() async {
    guard let wearables else {
      showError("The glasses SDK is not available on this device.")
      return
    }
    let permission = Permission.camera
    DiagLog.log("Start streaming tapped")
    do {
      let status = try await wearables.checkPermissionStatus(permission)
      DiagLog.log("Camera permission: \(status)")
      if status == .granted {
        await startSession()
        return
      }
      let requestStatus = try await wearables.requestPermission(permission)
      DiagLog.log("Camera permission after request: \(requestStatus)")
      if requestStatus == .granted {
        await startSession()
        return
      }
      showError("Permission denied")
    } catch {
      DiagLog.log("Permission error: \(String(describing: error))")
      showError("Permission error: \(String(describing: error))")
    }
  }

  func startSession() async {
    guard let wearables, let deviceSelector else { return }
    wantsStream = true
    if let session = deviceSession {
      if session.state == .started, camera == nil { beginStream() }
      return
    }
    streamingStatus = .waiting
    do {
      let session = try wearables.createSession(deviceSelector: deviceSelector)
      DiagLog.log("Device session created for \(session.deviceId)")
      deviceSession = session
      observeSession(session)
      try session.start()
      DiagLog.log("Device session start() OK, state \(session.state)")
    } catch {
      DiagLog.log("Device session failed: \(String(describing: error))")
      wantsStream = false
      deviceSession = nil
      streamingStatus = .stopped
      showError(formatSessionError(error))
    }
  }

  private func observeSession(_ session: DeviceSession) {
    sessionStateListenerToken = session.statePublisher.listen { [weak self] state in
      Task { @MainActor [weak self] in
        self?.handleSessionState(state)
      }
    }
    sessionErrorListenerToken = session.errorPublisher.listen { [weak self] error in
      Task { @MainActor [weak self] in
        guard let self else { return }
        DiagLog.log("Device session error: \(String(describing: error))")
        self.showError(self.formatSessionError(error))
      }
    }
  }

  private func handleSessionState(_ state: DeviceSessionState) {
    DiagLog.log("Device session state: \(state)")
    switch state {
    case .started:
      if wantsStream, camera == nil { beginStream() }
    case .stopped:
      tearDownGlassesStream()
    case .idle, .starting, .paused, .stopping:
      if wantsStream { streamingStatus = .waiting }
    @unknown default:
      break
    }
  }

  /// Adds a camera to the started session, wires its stream and starts it.
  private func beginStream() {
    guard let session = deviceSession, session.state == .started else { return }
    do {
      let config = streamConfig()
      guard let newCamera = try session.addCamera(config: config) else {
        DiagLog.log("addCamera returned nil")
        showError("The glasses did not provide a camera.")
        return
      }
      camera = newCamera
      attachListeners(to: newCamera.stream)
      DiagLog.log("Camera added (\(config.resolution), \(config.frameRate) fps, \(config.videoCodec))")
      // Meta's DAT rule: the glasses HFP microphone must be configured and its
      // route settled BEFORE the camera stream starts. Starting the stream while
      // the voice session was switching audio to the glasses stopped the stream
      // within a second (waitingForDevice -> starting -> stopping, no error).
      Task { @MainActor [weak self] in
        await self?.prepareGlassesAudioRoute()
        await self?.waitForVoiceAudio()
        guard let self, self.camera === newCamera, self.wantsStream else { return }
        newCamera.stream.start()
        DiagLog.log("stream.start() after audio route")
      }
    } catch {
      DiagLog.log("addCamera failed: \(String(describing: error))")
      showError(formatSessionError(error))
    }
  }

  /// Configures the audio session exactly as the voice session will (so its own
  /// setup changes nothing), selects the glasses HFP mic and lets the route settle.
  private func prepareGlassesAudioRoute() async {
    let session = AVAudioSession.sharedInstance()
    do {
      if SettingsManager.shared.speakerOutputEnabled {
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
      } else {
        try session.setCategory(.playAndRecord, mode: .videoChat,
                                options: [.allowBluetoothHFP, .mixWithOthers, .defaultToSpeaker])
      }
      try session.setPreferredSampleRate(GeminiConfig.inputAudioSampleRate)
      try session.setPreferredIOBufferDuration(0.064)
      try session.setActive(true)
    } catch {
      DiagLog.log("Audio pre-config failed: \(error.localizedDescription)")
    }
    guard let hfp = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) else {
      DiagLog.log("No glasses HFP mic available; starting stream without it")
      return
    }
    if !session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) {
      try? session.setPreferredInput(hfp)
      try? await Task.sleep(nanoseconds: 1_500_000_000)
    }
    let routed = session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
    DiagLog.log("Glasses HFP mic routed: \(routed)")
  }

  /// When voice is on, waits (up to 8 s) for its mic capture to come up, so the
  /// camera stream starts after every audio change rather than during one.
  private func waitForVoiceAudio() async {
    guard GeminiConfig.isConfigured, let gemini = geminiSessionVM else { return }
    for _ in 0..<80 {
      if gemini.audioCaptureRunning { break }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    DiagLog.log("Voice audio ready: \(gemini.audioCaptureRunning)")
  }

  private func tearDownGlassesStream() {
    stateListenerToken = nil
    videoFrameListenerToken = nil
    errorListenerToken = nil
    photoDataListenerToken = nil
    sessionStateListenerToken = nil
    sessionErrorListenerToken = nil
    camera = nil
    deviceSession = nil
    wantsStream = false
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
    streamingStatus = .stopped
  }

  private func showError(_ message: String) {
    errorMessage = message
    showError = true
  }

  func stopSession() async {
    if streamingMode == .iPhone {
      stopIPhoneSession()
      return
    }
    wantsStream = false
    camera?.stream.stop()
    camera?.stop()
    deviceSession?.stop()
    tearDownGlassesStream()
  }

  // MARK: - iPhone Camera Mode

  func handleStartIPhone() async {
    let granted = await IPhoneCameraManager.requestPermission()
    if granted {
      startIPhoneSession()
    } else {
      showError("Camera permission denied. Please grant access in Settings.")
    }
  }

  private func startIPhoneSession() {
    streamingMode = .iPhone
    let camera = IPhoneCameraManager()
    camera.onFrameCaptured = { [weak self] image in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.currentVideoFrame = image
        if !self.hasReceivedFirstFrame {
          self.hasReceivedFirstFrame = true
        }
        self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
      }
    }
    camera.start()
    iPhoneCameraManager = camera
    streamingStatus = .streaming
    NSLog("[Stream] iPhone camera mode started")
  }

  private func stopIPhoneSession() {
    iPhoneCameraManager?.stop()
    iPhoneCameraManager = nil
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
    streamingStatus = .stopped
    streamingMode = .glasses
    NSLog("[Stream] iPhone camera mode stopped")
  }

  func dismissError() {
    showError = false
    errorMessage = ""
  }

  func capturePhoto() {
    camera?.stream.capturePhoto(format: .jpeg)
  }

  private var pendingStillContinuation: CheckedContinuation<UIImage?, Never>?

  /// Full-resolution still for the model to read, rather than a downscaled
  /// stream frame. Returns nil if the capture fails or the glasses never answer;
  /// a hung continuation would leave a tool call outstanding forever.
  func captureStillForAgent(timeout: TimeInterval = 6) async -> UIImage? {
    // Phone mode: the converted frame is already 1920x1080 off the same sensor
    // the preview shows, so it is the sharp still -- no photo round-trip needed.
    if streamingMode == .iPhone { return currentVideoFrame }
    guard let streamSession = camera?.stream else { return nil }
    if pendingStillContinuation != nil { return nil }

    let image = await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
      pendingStillContinuation = cont
      guard streamSession.capturePhoto(format: .jpeg) else {
        pendingStillContinuation = nil
        cont.resume(returning: nil)
        return
      }
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        if let stale = self.pendingStillContinuation {
          self.pendingStillContinuation = nil
          stale.resume(returning: nil)
        }
      }
    }
    return image
  }

  func dismissPhotoPreview() {
    showPhotoPreview = false
    capturedPhoto = nil
  }

  private func updateStatusFromState(_ state: StreamState) {
    switch state {
    case .stopped:
      currentVideoFrame = nil
      streamingStatus = .stopped
    case .waitingForDevice, .starting, .stopping, .paused:
      streamingStatus = .waiting
    case .streaming:
      streamingStatus = .streaming
    @unknown default:
      streamingStatus = .waiting
    }
  }

  private func formatStreamingError(_ error: StreamError) -> String {
    switch error {
    case .internalError:
      return "An internal error occurred. Please try again."
    case .deviceNotFound:
      return "Device not found. Please ensure your device is connected."
    case .deviceNotConnected:
      return "Device not connected. Please check your connection and try again."
    case .timeout:
      return "The operation timed out. Please try again."
    case .videoStreamingError:
      return "Video streaming failed. Please try again."
    case .audioStreamingError:
      return "Audio streaming failed. Please try again."
    case .permissionDenied:
      return "Camera permission denied. Please grant permission in Settings."
    case .hingesClosed:
      return "The hinges on the glasses were closed. Please open the hinges and try again."
    case .thermalHot:
      return "The glasses are too hot to stream. Let them cool down and try again."
    case .batteryLow:
      return "The glasses battery is too low to stream. Please charge them."
    case .peakPowerLimit:
      return "The glasses hit their power limit. Please try again in a moment."
    case .photoCaptureFailed:
      return "Taking a photo failed. Please try again."
    @unknown default:
      return "An unknown streaming error occurred."
    }
  }

  private func formatSessionError(_ error: Error) -> String {
    guard let error = error as? DeviceSessionError else {
      return "Glasses error: \(String(describing: error))"
    }
    switch error {
    case .notRegistered:
      return "The app is not connected to Meta AI yet. Tap Connect my glasses first."
    case .insufficientSDKVersion:
      return "This app is too old for your glasses. It needs a newer Meta Wearables SDK."
    case .datAppOnTheGlassesUpdateRequired:
      return "The glasses need an update. Update them in the Meta AI app and try again."
    case .noEligibleDevice:
      return "No glasses found. Make sure they are on, unfolded and connected to Meta AI."
    case .thermalCritical, .thermalEmergency:
      return "The glasses are too hot. Let them cool down and try again."
    case .batteryCritical:
      return "The glasses battery is too low. Please charge them."
    default:
      return "Glasses error: \(error.description)"
    }
  }
}
