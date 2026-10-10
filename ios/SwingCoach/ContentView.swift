import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var ble = DotBluetoothManager()
    @ObservedObject private var ballCam = BallCam.shared

    var body: some View {
        WebContainer(ble: ble)
            .ignoresSafeArea()
            // the ball camera's setup: tap the ball, tap the target (BallCam.swift)
            .fullScreenCover(isPresented: $ballCam.showSetup) { BallCamSheet() }
            .onAppear {
                // A golf session shouldn't die because the screen dimmed.
                UIApplication.shared.isIdleTimerDisabled = true
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
            }
    }
}
