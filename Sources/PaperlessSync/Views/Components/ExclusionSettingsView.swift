// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Settings pane for exclusions: the live editor plus a button to try changes on a draft first.
struct ExclusionSettingsView: View {
    var settings: SyncSettings
    @State private var showTester = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ExclusionEditor(editor: settings)
            HStack {
                Spacer()
                Button("Test Exclusions…") { showTester = true }
            }
        }
        .sheet(isPresented: $showTester) {
            ExclusionTestSheet(settings: settings)
        }
    }
}
