// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct HelpButton: View {
    let text: String
    @State private var showPopover = false
    
    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            Image(systemName: "info.circle")
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Help")
        .popover(isPresented: $showPopover) {
            Text(text)
                .padding()
                .frame(width: 250)
        }
    }
}
