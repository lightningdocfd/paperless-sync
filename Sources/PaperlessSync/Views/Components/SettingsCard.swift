// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Wraps a Settings detail page's cards in a growable, scrollable container. A grouped `Form`
/// caps its rows near 704pt on macOS (see `SettingsDetailWidthTests`); a `ScrollView` + `VStack`
/// grows with its frame. `SettingsCard` reproduces the grouped-`Form` look (header label,
/// rounded background, hairline dividers, footer caption) on top of it.
struct SettingsPage<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                content
            }
            .padding(20)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
            // A bare `Toggle` defaults to `.checkbox` on macOS outside of a `List`/`Form`, but
            // `.formStyle(.grouped)` gave every Toggle on these pages `.switch` rendering — that
            // is how "Enable Notifications", "Start at Login", "Skip Duplicates", etc. always
            // looked. Losing the Form lost that default too: every plain Toggle on every one of
            // these six pages silently reverted to a checkbox. Restoring the `.switch` style here
            // (rather than on each Toggle) applies it via the environment exactly the way Form
            // did, and still yields to the explicit `.toggleStyle(.button)` header-disclosure
            // toggles in ConnectionSettingsView, since a modifier applied directly to a view
            // always beats an inherited environment default. See ToggleStyleRegressionTests.
            //
            // The grouped Form also rendered every switch at roughly 34x15pt; outside Form a bare
            // `.switch`-style Toggle renders at its full ~54x24pt size instead. `SettingsSwitchToggleStyle`
            // (below) applies `.controlSize(.mini)` *inside* its own `makeBody`, scoped to just the
            // switch control itself, so it reproduces the Form measurement without leaking
            // `.controlSize` into the row's sibling controls (a `HelpButton`, a `TextField`, …)
            // the way applying `.controlSize(.mini)` here at the environment level would. See
            // ToggleStyleRegressionTests.testSwitchControlSizeMatchesFormMeasurement.
            .toggleStyle(SettingsSwitchToggleStyle())
        }
    }
}

/// One card, standing in for a `Form` `Section`: an optional header `Label`, a rounded-rectangle
/// box whose direct children are separated by hairline `Divider`s the same way
/// `.formStyle(.grouped)` separates a `Section`'s direct children, and an optional footer caption
/// below the box.
struct SettingsCard<Header: View, Content: View, Footer: View>: View {
    private let header: Header
    private let content: Content
    private let footer: Footer

    init(
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.header = header()
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)

            _VariadicView.Tree(SettingsCardRowLayout()) {
                content
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
            )

            footer
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

extension SettingsCard where Footer == EmptyView {
    init(@ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.init(header: header, content: content, footer: { EmptyView() })
    }
}

extension SettingsCard where Header == EmptyView, Footer == EmptyView {
    init(@ViewBuilder content: () -> Content) {
        self.init(header: { EmptyView() }, content: content, footer: { EmptyView() })
    }
}

/// A single settings row with a leading label and a trailing control, reproducing the
/// label-left/control-right layout a grouped `Form` gives bare `Toggle`, `Picker`, `Stepper`
/// and labeled text fields (see `RowLayoutRegressionTests`). Outside a `Form` those controls
/// collapse to their bare defaults, so `SettingsRow` lays out a fixed leading `Text`, a
/// `Spacer()` and the control with its built-in label hidden (kept only for
/// `.accessibilityLabel`).
struct SettingsRow<Control: View>: View {
    private let label: String
    private let control: Control

    init(_ label: String, @ViewBuilder control: () -> Control) {
        self.label = label
        self.control = control()
    }

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            control
                .labelsHidden()
                .accessibilityLabel(Text(label))
        }
    }
}

/// Inserts a hairline `Divider` between each direct child of `SettingsCard`'s content closure,
/// mirroring how `Form`/`.formStyle(.grouped)` separates the direct children of a `Section`.
/// `_VariadicView` is the same primitive SwiftUI itself uses to implement that row separation —
/// it flattens `TupleView`s and `if`/`else` branches into individually addressable children, so
/// a conditional row (e.g. `if settings.enableCertificatePinning { pinnedFingerprintField }`)
/// gets its own divider exactly when it is shown, just as it did inside a real `Form` `Section`.
private struct SettingsCardRowLayout: _VariadicView_UnaryViewRoot {
    @ViewBuilder
    func body(children: _VariadicView.Children) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { child in
                child
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                if child.id != children.last?.id {
                    Divider()
                        .padding(.leading, 14)
                }
            }
        }
    }
}

/// Reproduces the ~34x15pt switch size a bare `Toggle` rendered inside a real grouped `Form`
/// (see `SettingsPage`'s `.toggleStyle` doc comment). `.controlSize(.mini)` is applied here,
/// inside the style's own `makeBody`, rather than as an environment modifier further up the
/// view tree — that keeps the size change scoped to the switch control itself and out of the
/// environment a row's other children (a `HelpButton`, a numeric `TextField`, a `Picker`) would
/// otherwise inherit it from.
struct SettingsSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .controlSize(.mini)
    }
}
