/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// WearablesViewModel.swift
//
// Primary view model for the CameraAccess app that manages DAT SDK integration.
// Demonstrates how to listen to device availability changes using the DAT SDK's
// device stream functionality and handle permission requests.
//

import MWDATCore
import SwiftUI

#if false // MockDevice off: its API changed in DAT 0.8+, not needed for real glasses
import MWDATMockDevice
#endif

@MainActor
class WearablesViewModel: ObservableObject {
  @Published var devices: [DeviceIdentifier]
  @Published var hasMockDevice: Bool
  @Published var registrationState: RegistrationState
  @Published var showGettingStartedSheet: Bool = false
  @Published var showError: Bool = false
  @Published var errorMessage: String = ""

  private var registrationTask: Task<Void, Never>?
  private var deviceStreamTask: Task<Void, Never>?
  private var setupDeviceStreamTask: Task<Void, Never>?
  private let wearables: WearablesInterface
  private var compatibilityListenerTokens: [DeviceIdentifier: AnyListenerToken] = [:]

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self.devices = wearables.devices
    self.hasMockDevice = false
    self.registrationState = wearables.registrationState

    // Set up device stream immediately to handle MockDevice events
    setupDeviceStreamTask = Task {
      await setupDeviceStream()
    }

    DiagLog.log("Start: registration=\(wearables.registrationState), devices=\(wearables.devices.count)")
    registrationTask = Task {
      for await registrationState in wearables.registrationStateStream() {
        DiagLog.log("Registration state -> \(registrationState)")
        let previousState = self.registrationState
        self.registrationState = registrationState
        if self.showGettingStartedSheet == false && registrationState == .registered && previousState == .registering {
          self.showGettingStartedSheet = true
        }
      }
    }
  }

  deinit {
    registrationTask?.cancel()
    deviceStreamTask?.cancel()
    setupDeviceStreamTask?.cancel()
  }

  private func setupDeviceStream() async {
    if let task = deviceStreamTask, !task.isCancelled {
      task.cancel()
    }

    deviceStreamTask = Task {
      for await devices in wearables.devicesStream() {
        DiagLog.log("Devices: \(devices.count)")
        self.devices = devices
        #if false // MockDevice off: its API changed in DAT 0.8+, not needed for real glasses
        self.hasMockDevice = !MockDeviceKit.shared.pairedDevices.isEmpty
        #endif
        // Monitor compatibility for each device
        monitorDeviceCompatibility(devices: devices)
      }
    }
  }

  private func monitorDeviceCompatibility(devices: [DeviceIdentifier]) {
    // Remove listeners for devices that are no longer present
    let deviceSet = Set(devices)
    compatibilityListenerTokens = compatibilityListenerTokens.filter { deviceSet.contains($0.key) }

    // Add listeners for new devices
    for deviceId in devices {
      guard compatibilityListenerTokens[deviceId] == nil else { continue }
      guard let device = wearables.deviceForIdentifier(deviceId) else { continue }

      // Capture device name before the closure to avoid Sendable issues
      let deviceName = device.nameOrId()
      let token = device.addCompatibilityListener { [weak self] compatibility in
        guard let self else { return }
        DiagLog.log("\(deviceName) compatibility: \(compatibility)")
        if compatibility == .deviceUpdateRequired {
          Task { @MainActor in
            self.showError("Device '\(deviceName)' requires an update to work with this app")
          }
        } else if compatibility == .sdkUpdateRequired {
          Task { @MainActor in
            self.showError("'\(deviceName)' needs a newer version of this app (Meta Wearables SDK too old).")
          }
        }
      }
      compatibilityListenerTokens[deviceId] = token
    }
  }

  func connectGlasses() {
    guard registrationState != .registering else { return }
    DiagLog.log("Connect tapped (state \(registrationState))")
    Task { @MainActor in
      do {
        try await wearables.startRegistration()
        DiagLog.log("startRegistration returned OK")
      } catch {
        DiagLog.log("startRegistration error: \(String(describing: error))")
        showError(String(describing: error))
      }
    }
  }

  func disconnectGlasses() {
    Task { @MainActor in
      do {
        try await wearables.startUnregistration()
      } catch let error as UnregistrationError {
        showError(error.description)
      } catch {
        showError(error.localizedDescription)
      }
    }
  }

  func showError(_ error: String) {
    errorMessage = error
    showError = true
  }

  func dismissError() {
    showError = false
  }
}

// MARK: - On-screen diagnostics (connection debugging without Xcode)

/// Collects the connection steps so they can be read on the "Connect my
/// glasses" screen and copied, since a sideloaded build has no console.
@MainActor
final class DiagLog: ObservableObject {
  static let shared = DiagLog()
  @Published private(set) var lines: [String] = []
  private let formatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
  }()

  func add(_ message: String) {
    NSLog("[Diag] %@", message)
    lines.append("\(formatter.string(from: Date())) \(message)")
    if lines.count > 60 { lines.removeFirst(lines.count - 60) }
  }

  /// Safe from any thread.
  nonisolated static func log(_ message: String) {
    Task { @MainActor in DiagLog.shared.add(message) }
  }

  /// Bundle and signing facts that decide whether Meta AI's grant matches this app.
  static var identityReport: String {
    let info = Bundle.main.infoDictionary ?? [:]
    let mwdat = info["MWDAT"] as? [String: Any] ?? [:]
    var out: [String] = []
    out.append("Bundle ID: \(Bundle.main.bundleIdentifier ?? "?")")
    out.append("App version: \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))")
    out.append("MWDAT TeamID: '\(mwdat["TeamID"] ?? "")'")
    out.append("MWDAT MetaAppID: '\(mwdat["MetaAppID"] ?? "")'")
    out.append("MWDAT ClientToken set: \(((mwdat["ClientToken"] as? String) ?? "").isEmpty ? "no" : "yes")")
    out.append("MWDAT AppLinkURLScheme: '\(mwdat["AppLinkURLScheme"] ?? "")'")
    if let types = info["CFBundleURLTypes"] as? [[String: Any]] {
      let schemes = types.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
      out.append("URL schemes: \(schemes.joined(separator: ", "))")
    }
    out.append(contentsOf: provisioningFacts())
    return out.joined(separator: "\n")
  }

  private static func provisioningFacts() -> [String] {
    guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
          let data = FileManager.default.contents(atPath: path),
          let text = String(data: data, encoding: .isoLatin1)
    else { return ["Profile: none found"] }
    func value(after key: String) -> String {
      guard let k = text.range(of: "<key>\(key)</key>") else { return "?" }
      let rest = text[k.upperBound...]
      guard let a = rest.range(of: "<string>"), let b = rest.range(of: "</string>", range: a.upperBound..<rest.endIndex)
      else { return "?" }
      return String(rest[a.upperBound..<b.lowerBound])
    }
    return [
      "Signing team: \(value(after: "TeamIdentifier"))",
      "Profile app id: \(value(after: "application-identifier"))",
    ]
  }
}
