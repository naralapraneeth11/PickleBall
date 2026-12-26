//
//  WatchDiagnosticsView.swift
//  PickleBall
//
//  Settings › Apple Watch diagnostics: the pilot's numbers for this iPhone
//  and the paired Watch, what needs reporting, and a report to share.
//  Nothing in it identifies anyone (see PilotDiagnostics).
//

import SwiftUI
import CourtKit

struct WatchDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    private let diagnostics = PilotDiagnostics.shared
    @State private var confirmReset = false

    var body: some View {
        List {
            let findings = (diagnostics.phone?.findings ?? []) + (diagnostics.watch?.findings ?? [])
            Section {
                Group {
                    if findings.isEmpty {
                        Label("Nothing to report", systemImage: "checkmark.circle")
                            .foregroundStyle(DS.Palette.win)
                    } else {
                        ForEach(findings, id: \.self) { finding in
                            Label(finding, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(DS.Palette.warning)
                        }
                    }
                }
                .courtRows()
            } footer: {
                Text("If anything shows here after a match, share the report with the PickleBall team.")
            }

            device(String(localized: "iPhone"), diagnostics.phone, received: nil)
            device(String(localized: "Apple Watch"), diagnostics.watch, received: diagnostics.watchReceivedAt)

            let cloud = diagnostics.cloud
            Section("Cloud") {
                Group {
                    LabeledContent("Backed up", value: "\(cloud.backedUp)")
                    LabeledContent("Not backed up yet", value: "\(cloud.pending)")
                    LabeledContent("Different result on server", value: "\(cloud.conflicts)")
                }
                .courtRows()
            }

            Section {
                Group {
                    ShareLink(item: diagnostics.report) {
                        Label("Share report", systemImage: "square.and.arrow.up")
                    }
                    Button("Reset iPhone counters", role: .destructive) { confirmReset = true }
                }
                .courtRows()
            } footer: {
                Text("The report has counts, timings and short codes for matches. No names, scores, health data or account details. Reset the Watch’s counters on the Watch: Workout settings › Reset diagnostics.")
            }
        }
        .courtList()
        .navigationTitle("Apple Watch diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .task { await diagnostics.refresh() }
        .refreshable { await diagnostics.refresh() }
        .confirmationDialog("Reset the iPhone’s counters?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { Task { await diagnostics.resetPhone() } }
        } message: {
            Text("Starts the totals again, for a new pilot session. Matches aren’t affected.")
        }
    }

    @ViewBuilder
    private func device(_ title: String, _ snapshot: DiagnosticsSnapshot?, received: Date?) -> some View {
        Section {
            Group {
                if let snapshot {
                    let latency = snapshot.counters.commitLatency
                    LabeledContent("Saves", value: "\(snapshot.counters.commits)")
                    LabeledContent("Save time (p50 / p95)", value: "\(milliseconds(latency.percentile(50))) / \(milliseconds(latency.percentile(95)))")
                    LabeledContent("Waiting for the other device", value: "\(snapshot.pendingOperations)")
                    if let age = snapshot.oldestPendingAge {
                        LabeledContent("Longest wait", value: Duration.seconds(age).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
                    }
                    LabeledContent("Duplicates ignored", value: "\(snapshot.counters.duplicates)")
                    LabeledContent("Conflicts refused", value: "\(snapshot.counters.conflicts)")
                    LabeledContent("Gaps filled", value: "\(snapshot.counters.gapRequests)")
                    if snapshot.counters.workoutsSaved + snapshot.counters.workoutSaveFailures + snapshot.counters.workoutsInterrupted > 0 {
                        LabeledContent("Workouts saved / failed", value: "\(snapshot.counters.workoutsSaved) / \(snapshot.counters.workoutSaveFailures)")
                    }
                } else {
                    Text(LocalizedStringKey(received == nil && title == String(localized: "Apple Watch")
                         ? "No report from the Watch yet. Open PickleBall on the Watch, then pull to refresh."
                         : "Not available."))
                        .foregroundStyle(.secondary)
                }
            }
            .courtRows()
        } header: {
            Text(title)
        } footer: {
            if let snapshot {
                Text("Since \(snapshot.counters.since.formatted(date: .abbreviated, time: .shortened)) · \(snapshot.appVersion)"
                     + (received.map { " · received \($0.formatted(.relative(presentation: .named)))" } ?? ""))
            }
        }
    }

    private func milliseconds(_ value: Double?) -> String {
        value.map { String(format: "%.1f ms", $0) } ?? "–"
    }
}
