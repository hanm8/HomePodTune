// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Charts
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the window must not leave the app silently processing audio.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct HomePodTuneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var controller = Controller()

    var body: some Scene {
        Window("HomePod Tune", id: "main") {
            ContentView().environmentObject(controller)
        }
        .windowResizability(.contentSize)
    }
}

struct ContentView: View {
    @EnvironmentObject var c: Controller

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let error = c.error {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            chart
            controls
        }
        .padding(20)
        .frame(width: 720)
        .fixedSize()
    }

    private var statusText: String {
        if !c.running { return "Stopped" }
        if c.refDb < -70 { return "Waiting for audio — play something" }
        if !c.locked { return "Listening — finding the HomePods in the mic signal…" }
        return String(format: "Locked · delay %.0f ms · match %.0f", c.delayMs, c.confidence)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(statusText).font(.headline)
                Text("Output: \(c.outputName)   ·   Mic: \(c.micName)")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button(c.running ? "Stop" : "Start") { c.running ? c.stop() : c.start() }
                .keyboardShortcut(.defaultAction)
        }
    }

    private var chart: some View {
        Chart {
            // Bars span each band's real width: 1/6 octave below 280 Hz, 1/3 octave above.
            ForEach(c.bands) { b in
                RectangleMark(xStart: .value("Hz", b.lo * 1.02), xEnd: .value("Hz", b.hi / 1.02),
                              yStart: .value("dB", 0), yEnd: .value("dB", b.gain))
                    .foregroundStyle(by: .value("Series", "Correction applied"))
            }
            ForEach(c.bands) { b in
                if let d = b.deviation {
                    LineMark(x: .value("Hz", b.hz), y: .value("dB", d))
                        .foregroundStyle(by: .value("Series", "Room response, uncorrected"))
                    PointMark(x: .value("Hz", b.hz), y: .value("dB", d))
                        .foregroundStyle(by: .value("Series", "Room response, uncorrected"))
                        .symbolSize(14)
                }
            }
            ForEach(c.bands) { b in
                if let a = b.after {
                    LineMark(x: .value("Hz", b.hz), y: .value("dB", a))
                        .foregroundStyle(by: .value("Series", "After correction (measured)"))
                }
            }
            ForEach(c.bands) { b in
                if let t = b.target {
                    LineMark(x: .value("Hz", b.hz), y: .value("dB", t))
                        .foregroundStyle(by: .value("Series", "Target"))
                        .lineStyle(.init(lineWidth: 1.5, dash: [5, 4]))
                }
            }
            RuleMark(y: .value("dB", 0)).foregroundStyle(.secondary.opacity(0.5)).lineStyle(.init(lineWidth: 1))
        }
        .chartForegroundStyleScale(["Correction applied": Color.accentColor.opacity(0.55),
                                    "Room response, uncorrected": Color.orange,
                                    "After correction (measured)": Color.green,
                                    "Target": Color.primary.opacity(0.7)])
        .chartXScale(domain: 35...9500, type: .log)
        .chartYScale(domain: -18...18)
        .chartXAxis {
            AxisMarks(values: [50, 100, 200, 500, 1000, 2000, 5000]) { v in
                AxisGridLine()
                AxisValueLabel {
                    if let hz = v.as(Double.self) { Text(hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))") }
                }
            }
        }
        .chartYAxisLabel("dB")
        .chartXAxisLabel("Hz")
        .frame(height: 280)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 18) {
                Toggle("Correction", isOn: $c.enabled).toggleStyle(.switch)
                Picker("Tone", selection: $c.dialogueMode) {
                    ForEach(DialogueMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Auto shapes the tone to what is playing: clearer speech for talk, a little vocal presence for songs, a little low-end weight for drum- and bass-led music, nothing for other music. Dialogue forces speech clarity on.")
                Toggle("Voice focus", isOn: $c.voiceFocus)
                    .toggleStyle(.switch)
                    .disabled(!c.voiceFocusAvailable || c.dialogueMode == .off)
                    .help("Uses the Mac's voice-isolation model to turn the background down while someone speaks (Auto: only during speech; Dialogue: always). Adds \(Int(c.voiceLatencyMs.rounded())) ms of delay only while speech is being focused, eased in and out over about 3 seconds; music plays with no added delay.")
                Text("Playing: \(c.content)").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            }
            HStack(spacing: 18) {
                Picker("Target", selection: $c.voicing) {
                    ForEach(Voicing.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("How much bass the target has over the midrange: Warm +7 dB, Neutral +5 dB, Bright +3 dB below 80 Hz.")
                HStack {
                    Text("Strength").fixedSize()
                    Slider(value: $c.strength, in: 0...1).frame(width: 80)
                    Text("\(Int(c.strength * 100))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
                Picker("Mic", selection: $c.selectedMic) {
                    ForEach(c.mics) { Text($0.name).tag($0.id) }
                }
                .frame(maxWidth: 170)
                Spacer()
                Button("Reset") { c.resetMeasurement() }
            }
        }
    }
}
