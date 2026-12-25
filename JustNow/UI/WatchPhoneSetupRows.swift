//
//  WatchPhoneSetupRows.swift
//  JustNow
//

import AppKit
import SwiftUI

/// Form rows that connect a phone to Watch: the generated ntfy topic to
/// subscribe to and a test alert. Shared by the first-launch window and
/// Settings.
struct WatchPhoneSetupRows: View {
    private enum TestAlert: Equatable {
        case notSent, sending, sent, failed
    }

    @AppStorage(WatchSettings.Key.ntfyTopic) private var topic = ""
    @State private var testAlert: TestAlert = .notSent

    var body: some View {
        Group {
            LabeledContent("ntfy topic") {
                HStack(spacing: 8) {
                    Text(topic)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(topic, forType: .string)
                    }
                    // Otherwise the row's label names the button "ntfy topic".
                    .accessibilityLabel("Copy topic")
                }
            }

            Text("Install the ntfy app on your phone and subscribe to this topic on \(serverName). Anyone who knows the topic can read your alerts, so keep it private.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Send Test Alert") {
                    sendTestAlert()
                }
                .disabled(testAlert == .sending || topic.isEmpty)

                switch testAlert {
                case .notSent, .sending:
                    EmptyView()
                case .sent:
                    Text("Sent. Check your phone.")
                        .foregroundStyle(.secondary)
                case .failed:
                    Text("Could not reach \(serverName).")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            WatchSettings.ensureNtfyTopics()
        }
    }

    private var serverName: String {
        let server = WatchSettings.load().ntfyServer
        return server.host() ?? server.absoluteString
    }

    private func sendTestAlert() {
        let settings = WatchSettings.load()
        guard let topic = settings.ntfyTopic else { return }
        testAlert = .sending
        Task {
            do {
                try await NtfyAlertChannel(server: settings.ntfyServer, topic: topic).send(
                    WatchAlert(
                        title: "JustNow can reach this phone",
                        message: "Approval prompts on your Mac will show up here.",
                        imagePNG: nil,
                        actions: []
                    )
                )
                testAlert = .sent
            } catch {
                testAlert = .failed
            }
        }
    }
}
