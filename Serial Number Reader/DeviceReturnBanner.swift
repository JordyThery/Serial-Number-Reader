import SwiftUI

/// Above the device details: each device the app is waiting for after
/// Restart or Enter DFU, by name, with how long the app waits and Stop
/// Waiting; then how the wait ended: green closes by itself after a few
/// seconds, orange and red stay until dismissed. The rest of the app stays
/// usable meanwhile.
struct DeviceReturnBanner: View {
    let actions: DeviceActionController

    var body: some View {
        ForEach(actions.returnWaits) { wait in
            DeviceReturnRow(wait: wait, actions: actions)
        }
    }
}

private struct DeviceReturnRow: View {
    let wait: DeviceActionController.ReturnWait
    let actions: DeviceActionController

    /// Either holds a green result open (`DeviceActionController.holdWait`).
    @State private var isHovered = false
    @FocusState private var dismissFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            // The title says the same in words.
            icon.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                if let detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        // A result says what to do next: never cut off.
                        .lineLimit(wait.state == .waiting ? 3 : nil)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            if wait.state == .waiting {
                ProgressView().controlSize(.small)
                Button("Stop Waiting") { actions.stopWaiting(wait.id) }
                    .help("Stop watching for this device; the command was already sent")
            } else {
                Button("Dismiss") { actions.dismissWait(wait.id) }
                    .focused($dismissFocused)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .padding([.horizontal, .top], 12)
        // A green result closes by itself after a few seconds, not while the
        // pointer is on it or its Dismiss button has keyboard focus.
        .onHover { isHovered = $0 }
        .onChange(of: isHovered || dismissFocused) { _, held in actions.holdWait(wait.id, held) }
        .accessibilityElement(children: .contain)
        // The wait can last minutes: VoiceOver hears how it ended.
        .onChange(of: wait.state) { old, new in
            guard old == .waiting, new != .waiting else { return }
            AccessibilityNotification.Announcement([title, detail].compactMap { $0 }.joined(separator: ". ")).post()
        }
    }

    private var title: String {
        switch wait.state {
        case .waiting: wait.waitingText
        case .back: "\(wait.target.name) \(wait.expectation.arrivedText)"
        case .notConfirmed: "\(wait.target.name): not confirmed"
        case .failed: "\(wait.target.name) \(wait.expectation.missedText)"
        }
    }

    private var detail: String? {
        switch wait.state {
        case .waiting: "Other devices can be used meanwhile."
        case .back: nil
        case .notConfirmed(let text), .failed(let text): text
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch wait.state {
        case .waiting:
            Image(systemName: "hourglass").foregroundStyle(.blue)
        case .back:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .notConfirmed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}
