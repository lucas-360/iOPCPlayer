//
//  PerformanceTestView.swift
//  OPC_player
//
//  Measures OPC UA service-call latency: reads a node N times and reports
//  min / max / average / throughput, similar to the performance plugins of
//  other OPC UA clients.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Charts

struct PerformanceTestView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss

    @State private var nodeId: String = "i=2258"   // Server_ServerStatus_CurrentTime
    @State private var iterations: Int = 100
    @State private var running = false
    @State private var samples: [Double] = []       // per-read latency in ms
    @State private var errorText: String?

    private var minMs: Double { samples.min() ?? 0 }
    private var maxMs: Double { samples.max() ?? 0 }
    private var avgMs: Double { samples.isEmpty ? 0 : samples.reduce(0, +) / Double(samples.count) }
    private var opsPerSec: Double { avgMs > 0 ? 1000.0 / avgMs : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "speedometer").foregroundStyle(.tint)
                Text("Performance Test").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            Form {
                LabeledContent("NodeId") {
                    TextField("NodeId", text: $nodeId, prompt: Text(verbatim: "ns=2;s=…"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                LabeledContent("Iterations") {
                    Stepper(value: $iterations, in: 10...5000, step: 10) {
                        Text("\(iterations)").monospacedDigit()
                    }
                    .accessibilityLabel(Text("Iterations"))
                    .accessibilityValue(Text(verbatim: "\(iterations)"))
                }
                HStack {
                    Spacer()
                    Button(running ? "Running…" : "Run Read Benchmark") {
                        Task { await run() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(running || nodeId.isEmpty || !viewModel.isConnected)
                }
            }
            .formStyle(.grouped)

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
            }

            if !samples.isEmpty {
                HStack(spacing: 16) {
                    stat("Min", milliseconds(minMs), .green)
                    stat("Avg", milliseconds(avgMs), .blue)
                    stat("Max", milliseconds(maxMs), .orange)
                    stat("Throughput", String(localized: "\(opsPerSec.formatted(.number.precision(.fractionLength(0)))) /s"), .purple)
                    stat("Reads", samples.count.formatted(), .secondary)
                }

                Chart {
                    ForEach(Array(samples.enumerated()), id: \.offset) { i, ms in
                        LineMark(x: .value("Read", i), y: .value("ms", ms))
                            .foregroundStyle(Color.accentColor.gradient)
                    }
                    RuleMark(y: .value("Avg", avgMs))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .foregroundStyle(.secondary)
                }
                .frame(height: 180)
            }

            Spacer()
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 520)
    }

    private func stat(_ title: LocalizedStringKey, _ value: String, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.headline.monospacedDigit()).foregroundStyle(color)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: value))
    }

    /// Locale-aware latency, e.g. "1,25 ms" in German.
    private func milliseconds(_ value: Double) -> String {
        String(localized: "\(value.formatted(.number.precision(.fractionLength(2)))) ms")
    }

    private func run() async {
        guard let parsed = OPCUANodeId.parse(nodeId) else {
            errorText = String(localized: "Invalid NodeId"); return
        }
        running = true
        errorText = nil
        samples = []
        var collected: [Double] = []
        collected.reserveCapacity(iterations)
        do {
            for _ in 0..<iterations {
                let start = DispatchTime.now()
                _ = try await viewModel.opcuaService.readValue(of: parsed)
                let end = DispatchTime.now()
                collected.append(Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000.0)
            }
            samples = collected
        } catch {
            errorText = error.localizedDescription
            samples = collected
        }
        running = false
    }
}
