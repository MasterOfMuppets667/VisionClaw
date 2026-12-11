/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// HomeScreenView.swift
//
// Welcome screen that guides users through the DAT SDK registration process.
// This view is displayed when the app is not yet registered.
//

import MWDATCore
import SwiftUI

struct HomeScreenView: View {
  @ObservedObject var viewModel: WearablesViewModel
  @State private var showSettings = false

  var body: some View {
    ZStack {
      Color.white.edgesIgnoringSafeArea(.all)

      VStack(spacing: 12) {
        HStack {
          Spacer()
          Button {
            showSettings = true
          } label: {
            Image(systemName: "gearshape")
              .resizable()
              .aspectRatio(contentMode: .fit)
              .foregroundColor(.black)
              .frame(width: 24, height: 24)
          }
        }

        Spacer()

        Image(.cameraAccessIcon)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(width: 56)

        DiagnosticsPanel(registrationState: "\(viewModel.registrationState)", deviceCount: viewModel.devices.count)

        Spacer()

        VStack(spacing: 20) {
          Text("You'll be redirected to the Meta AI app to confirm your connection.")
            .font(.system(size: 14))
            .foregroundColor(.gray)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)

          CustomButton(
            title: viewModel.registrationState == .registering ? "Connecting..." : "Connect my glasses",
            style: .primary,
            isDisabled: viewModel.registrationState == .registering
          ) {
            viewModel.connectGlasses()
          }

          CustomButton(
            title: "Use iPhone camera instead",
            style: .secondary,
            isDisabled: false
          ) {
            SettingsManager.shared.captureSource = .iPhoneCamera
          }
        }
      }
      .padding(.all, 24)
    }
    .sheet(isPresented: $showSettings) {
      SettingsView()
    }
  }

}

struct HomeTipItemView: View {
  let resource: ImageResource
  let title: String
  let text: String

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(resource)
        .resizable()
        .renderingMode(.template)
        .foregroundColor(.black)
        .aspectRatio(contentMode: .fit)
        .frame(width: 24)
        .padding(.leading, 4)
        .padding(.top, 4)

      VStack(alignment: .leading, spacing: 6) {
        Text(title)
          .font(.system(size: 18, weight: .semibold))
          .foregroundColor(.black)

        Text(text)
          .font(.system(size: 15))
          .foregroundColor(.gray)
      }
      Spacer()
    }
  }
}

/// Connection diagnostics: identity facts plus a live log, selectable and copyable.
struct DiagnosticsPanel: View {
  let registrationState: String
  let deviceCount: Int
  @ObservedObject private var log = DiagLog.shared
  @State private var copied = false

  private var fullText: String {
    "Registration: \(registrationState) | devices: \(deviceCount)\n"
      + DiagLog.identityReport + "\n--- log ---\n" + log.lines.joined(separator: "\n")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Diagnostyka").font(.system(size: 15, weight: .semibold)).foregroundColor(.black)
        Spacer()
        Button(copied ? "Skopiowano" : "Kopiuj") {
          UIPasteboard.general.string = fullText
          copied = true
        }
        .font(.system(size: 14, weight: .semibold))
      }
      ScrollView {
        Text(fullText)
          .font(.system(size: 11, design: .monospaced))
          .foregroundColor(.black)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxHeight: 260)
    }
    .padding(10)
    .background(Color(white: 0.94))
    .cornerRadius(10)
  }
}
