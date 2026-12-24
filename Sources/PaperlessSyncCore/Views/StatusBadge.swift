// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct StatusBadge: View {
    let status: String

    var body: some View {
        Text(label)
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.1))
            .foregroundColor(color)
            .cornerRadius(4)
    }

    /// Raw status values are snake_case; `capitalized` alone renders
    /// `awaiting_confirmation` as "Awaiting_confirmation".
    var label: String {
        switch status {
        case QueueStatus.awaitingConfirmation.rawValue: return "Awaiting Confirmation"
        default: return status.capitalized
        }
    }

    var color: Color {
        switch status {
        case "done": return .green
        case "processing": return .blue
        case "failed": return .red
        case "skipped": return .purple
        case QueueStatus.awaitingConfirmation.rawValue: return .teal
        default: return .orange
        }
    }
}
