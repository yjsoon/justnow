//
//  ModeChooserView.swift
//  JustNow
//

import SwiftUI

/// First launch: pick Rewind, Watch or Both, then connect a phone when the
/// choice includes Watch. Nothing is captured or requested until this is done.
struct ModeChooserView: View {
    let onDone: (AppMode) -> Void

    @State private var mode: AppMode = .rewind
    @State private var isConnectingPhone = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isConnectingPhone {
                phoneStep
            } else {
                modeStep
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    @ViewBuilder
    private var modeStep: some View {
        Text("What should JustNow do?")
            .font(.title2.bold())

        VStack(spacing: 8) {
            ForEach(AppMode.allCases) { option in
                modeButton(option)
            }
        }

        Text("You can change this later in Settings.")
            .font(.callout)
            .foregroundStyle(.secondary)

        HStack {
            Spacer()
            Button(mode.watchesPrompts ? "Continue" : "Done") {
                if mode.watchesPrompts {
                    isConnectingPhone = true
                } else {
                    onDone(mode)
                }
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder
    private var phoneStep: some View {
        Text("Get alerts on your phone")
            .font(.title2.bold())

        Form {
            WatchPhoneSetupRows()
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        // Line the grouped box up with the heading and buttons.
        .padding(.horizontal, -20)
        .padding(.vertical, -12)

        Text("This stays in Settings, so you can also connect your phone later.")
            .font(.callout)
            .foregroundStyle(.secondary)

        HStack {
            Button("Back") {
                isConnectingPhone = false
            }
            Spacer()
            Button("Done") {
                onDone(mode)
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private func modeButton(_ option: AppMode) -> some View {
        let isSelected = option == mode
        return Button {
            mode = option
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.title)
                        .font(.headline)
                    Text(option.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    ModeChooserView(onDone: { _ in })
}
