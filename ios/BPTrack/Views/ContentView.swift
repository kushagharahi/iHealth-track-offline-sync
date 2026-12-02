import SwiftUI

struct ContentView: View {
    @ObservedObject var coordinator: SyncCoordinator
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    statusCard
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                if let error = coordinator.healthAuthError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if let latest = coordinator.history.first {
                    Section("Latest Reading") {
                        latestReadingCard(latest)
                    }
                }

                Section {
                    if coordinator.history.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("No Synced Readings Yet")
                                .font(.headline)
                            Text("Press the 'M' button on your iHealth Track cuff to wake Bluetooth—readings sync automatically into Apple Health.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    } else {
                        ForEach(coordinator.history) { reading in
                            readingRow(reading)
                        }
                    }
                } header: {
                    HStack {
                        Text("Synced to Apple Health")
                        Spacer()
                        if !coordinator.history.isEmpty {
                            Text("\(coordinator.history.count) total")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("BP Track")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("Settings & Logs")
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsSheetView(coordinator: coordinator)
            }
            .task {
                coordinator.onAppAppear()
            }
        }
    }

    // MARK: - Subviews

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.16))
                        .frame(width: 42, height: 42)
                    if coordinator.syncState.isBusy {
                        ProgressView()
                            .tint(statusColor)
                    } else {
                        Image(systemName: statusIcon)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(statusColor)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(coordinator.pairedUUID != nil ? "KN-550BT Paired" : "KN-550BT Setup")
                            .font(.headline)
                        if coordinator.pairedUUID != nil {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }
                    Text(coordinator.syncState.statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            if let summary = coordinator.lastSummary {
                Divider()
                HStack(spacing: 12) {
                    Label("\(summary.newlySavedCount) saved", systemImage: "heart.fill")
                        .foregroundStyle(.pink)
                    if summary.skippedDuplicateCount > 0 {
                        Text("• \(summary.skippedDuplicateCount) dup skipped")
                            .foregroundStyle(.secondary)
                    }
                    if summary.skippedDefaultDateCount > 0 {
                        Text("• \(summary.skippedDefaultDateCount) bad date skipped")
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Text(summary.date, style: .relative)
                        .foregroundStyle(.tertiary)
                }
                .font(.caption)
            }

            Button {
                coordinator.syncNow()
            } label: {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text(coordinator.syncState.isBusy ? "Syncing…" : "Sync Cuff Now")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.pink)
            .disabled(coordinator.syncState.isBusy)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func latestReadingCard(_ reading: BloodPressureReading) -> some View {
        let category = BPCategory.classify(systolic: reading.systolic, diastolic: reading.diastolic)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(reading.systolic)/\(reading.diastolic)")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                Text("mmHg")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Spacer()

                Text(category.label)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(category.color.opacity(0.16), in: Capsule())
                    .foregroundStyle(category.color)
            }

            HStack(spacing: 16) {
                Label("\(reading.heartRate) bpm", systemImage: "heart.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.pink)

                if reading.arrhythmia {
                    Label("Irregular Rhythm", systemImage: "waveform.path.ecg")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }

                Spacer()

                Text(reading.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func readingRow(_ reading: BloodPressureReading) -> some View {
        let category = BPCategory.classify(systolic: reading.systolic, diastolic: reading.diastolic)
        return HStack(spacing: 12) {
            Circle()
                .fill(category.color)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("\(reading.systolic)/\(reading.diastolic) mmHg")
                        .font(.body.weight(.semibold))
                    Text("• \(reading.heartRate) bpm")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Text(reading.timestamp.formatted(date: .abbreviated, time: .standard))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if reading.arrhythmia {
                        Text("Arrhythmia")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }

                    if reading.bodyMovement {
                        Text("Movement")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch coordinator.syncState {
        case .bluetoothUnavailable, .failed:
            return .red
        case .completed:
            return .green
        case .waitingForCuff(let uuid):
            return uuid != nil ? .blue : .orange
        default:
            return .pink
        }
    }

    private var statusIcon: String {
        switch coordinator.syncState {
        case .bluetoothUnavailable, .failed:
            return "exclamationmark.triangle.fill"
        case .completed:
            return "checkmark.circle.fill"
        case .waitingForCuff(let uuid):
            return uuid != nil ? "antenna.radiowaves.left.and.right" : "dot.radiowaves.left.and.right"
        default:
            return "bolt.horizontal.fill"
        }
    }
}

// MARK: - AHA Blood Pressure Category Helper

private enum BPCategory {
    case normal
    case elevated
    case stage1
    case stage2
    case crisis

    static func classify(systolic: Int, diastolic: Int) -> BPCategory {
        if systolic > 180 || diastolic > 120 { return .crisis }
        if systolic >= 140 || diastolic >= 90 { return .stage2 }
        if systolic >= 130 || diastolic >= 80 { return .stage1 }
        if systolic >= 120 && diastolic < 80 { return .elevated }
        return .normal
    }

    var label: String {
        switch self {
        case .normal: return "Normal"
        case .elevated: return "Elevated"
        case .stage1: return "Stage 1"
        case .stage2: return "Stage 2"
        case .crisis: return "Hypertensive Crisis"
        }
    }

    var color: Color {
        switch self {
        case .normal: return .green
        case .elevated: return .yellow
        case .stage1: return .orange
        case .stage2: return .red
        case .crisis: return .purple
        }
    }
}

// MARK: - Settings & BLE Console Sheet

struct SettingsSheetView: View {
    @ObservedObject var coordinator: SyncCoordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Apple Health Options") {
                    Toggle("Log Skipped Heartbeat Symptom on Arrhythmia", isOn: $coordinator.logArrhythmiaSymptom)
                    Toggle("Lock Screen Notification on Background Sync", isOn: $coordinator.notifyOnSync)
                }

                Section {
                    if let uuid = coordinator.pairedUUID {
                        LabeledContent("Cuff UUID") {
                            Text(uuid.prefix(8) + "…")
                                .font(.system(.footnote, design: .monospaced))
                        }
                        Button(role: .destructive) {
                            coordinator.forgetPairedCuff()
                        } label: {
                            Label("Forget Paired Cuff & Re-Pair", systemImage: "trash")
                        }
                    } else {
                        Text("No cuff paired yet. Wake your KN-550BT with the 'M' button to pair automatically.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Bluetooth Pairing")
                } footer: {
                    Text("Readings with factory-reset dates (≤2024 or uncalibrated clock bit) and readings already in Apple Health are skipped automatically.")
                }

                Section {
                    if coordinator.debugLogs.isEmpty {
                        Text("No BLE events yet.")
                            .foregroundStyle(.secondary)
                            .font(.footnote)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(coordinator.debugLogs.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 11, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .frame(maxHeight: 240)

                        Button("Clear Log") {
                            coordinator.clearDebugLogs()
                        }
                        .font(.footnote)
                    }
                } header: {
                    Text("BLE Protocol Log")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
