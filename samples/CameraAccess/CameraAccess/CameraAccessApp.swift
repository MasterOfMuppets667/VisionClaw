/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// CameraAccessApp.swift
//
// VisionClaw is a vision assistant first: the app opens looking at the world
// through the phone camera with voice already listening. Glasses are a capture
// source chosen in Settings, not a decision the user has to make at launch --
// the connect/registration flow appears only when that source is selected.
//

import Foundation
import MWDATCore
import SwiftUI

#if false // MockDevice off: its API changed in DAT 0.8+, not needed for real glasses
import MWDATMockDevice
#endif

@main
struct CameraAccessApp: App {
  /// nil when the Wearables SDK could not start (no hardware, e.g. the
  /// simulator). Accessing `Wearables.shared` after a failed `configure()`
  /// traps, so nothing glasses-related may be built in that case. The camera
  /// experience does not depend on it.
  private let wearables: WearablesInterface?

  init() {
    var available: WearablesInterface?
    do {
      try Wearables.configure()
      available = Wearables.shared
    } catch {
      NSLog("[CameraAccess] Wearables SDK unavailable: \(error)")
    }
    self.wearables = available
  }

  var body: some Scene {
    WindowGroup {
      VisionRootView(wearables: wearables)
    }
  }
}

/// Camera-first root. The stream view is always the front door; what varies
/// with the Wearables SDK is only whether the glasses affordances exist.
struct VisionRootView: View {
  let wearables: WearablesInterface?
  /// `-openSettings` presents Settings at launch, so screens can be captured
  /// on a simulator with no GUI to tap through.
  @State private var showSettings = ProcessInfo.processInfo.arguments.contains("-openSettings")

  var body: some View {
    Group {
      if let wearables {
        GlassesCapableRootView(wearables: wearables)
      } else {
        StreamSessionView(wearables: nil, wearablesVM: nil)
      }
    }
    .sheet(isPresented: $showSettings) { SettingsView() }
  }
}

/// The full app when the glasses SDK is present: the same camera-first stream
/// view, plus the registration overlay and mock-device debug menu that only
/// make sense with the SDK available.
private struct GlassesCapableRootView: View {
  let wearables: WearablesInterface
  @StateObject private var viewModel: WearablesViewModel

  #if false // MockDevice off: its API changed in DAT 0.8+, not needed for real glasses
  // Debug menu for simulating device connections during development
  @StateObject private var debugMenuViewModel = DebugMenuViewModel(mockDeviceKit: MockDeviceKit.shared)
  #endif

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self._viewModel = StateObject(wrappedValue: WearablesViewModel(wearables: wearables))
  }

  var body: some View {
    StreamSessionView(wearables: wearables, wearablesVM: viewModel)
      // Meta AI redirects back here to finish connecting the glasses. The handler
      // sits on a real, always-mounted view: on the old invisible EmptyView the
      // callback could be lost, the grant never completed, and "Connect my
      // glasses" looped back to Meta AI forever.
      .onOpenURL { url in
        NSLog("[CameraAccess] onOpenURL: %@", url.absoluteString)
        guard
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
        else { return }
        Task { @MainActor in
          do {
            let handled = try await Wearables.shared.handleUrl(url) { request in
              // Registration started from the Meta AI app: accept it.
              Task {
                do {
                  try await request.continueRegistration()
                  NSLog("[CameraAccess] Meta AI registration request continued")
                } catch {
                  NSLog("[CameraAccess] continueRegistration failed: %@", String(describing: error))
                }
              }
            }
            NSLog("[CameraAccess] handleUrl handled=%@", handled ? "true" : "false")
          } catch {
            NSLog("[CameraAccess] handleUrl failed: %@", String(describing: error))
            viewModel.showError("Connecting to the glasses failed: \(String(describing: error))")
          }
        }
      }
      // Show error alerts for view model failures
      .alert("Error", isPresented: $viewModel.showError) {
        Button("OK") { viewModel.dismissError() }
      } message: {
        Text(viewModel.errorMessage)
      }
      #if false // MockDevice off: its API changed in DAT 0.8+, not needed for real glasses
      .sheet(isPresented: $debugMenuViewModel.showDebugMenu) {
        MockDeviceKitView(viewModel: debugMenuViewModel.mockDeviceKitViewModel)
      }
      .overlay {
        DebugMenuView(debugMenuViewModel: debugMenuViewModel)
      }
      #endif

  }
}
