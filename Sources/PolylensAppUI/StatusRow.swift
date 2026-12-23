import SwiftUI

/// A single status line: a hierarchical SF Symbol tinted to convey state, a
/// title, and an optional detail sub-line. Shared by the macOS home window and
/// the iOS Home surface so both platforms present readiness the same way.
struct StatusRow: View {
    let systemImage: String
    let tint: Color
    let title: String
    let detail: String?

    init(systemImage: String, tint: Color, title: String, detail: String? = nil) {
        self.systemImage = systemImage
        self.tint = tint
        self.title = title
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .frame(minWidth: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
