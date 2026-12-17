import SwiftUI

struct InteractivePermissionView: View {
    let prompt: InteractivePermissionPrompt
    let onDecision: (InteractivePermissionDecision) -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Label(prompt.target.title, systemImage: "lock.shield")
                    .font(.title3.weight(.semibold))

                Text("“\(prompt.blockTitle)” is requesting access.")
                    .foregroundStyle(Pen.inkPrimary)

                Text(prompt.target.reason)
                    .foregroundStyle(Pen.inkFaded)

                permissionDisclosure

                Spacer()

                VStack(spacing: 10) {
                    Button("Allow Once") {
                        onDecision(.allowOnce)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Button("Always Allow for This Block") {
                        onDecision(.alwaysAllow)
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                    Button("Don’t Allow", role: .cancel) {
                        onDecision(.deny)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(24)
            .navigationTitle("Block Permission")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.hidden)
        .interactiveDismissDisabled()
    }

    @ViewBuilder
    private var permissionDisclosure: some View {
        switch prompt.target {
        case .capability:
            Text("This permission applies only to this block. It cannot read your notes, Penpal credentials, or another block’s storage. If you also allow the block to connect to a website, it may share information this permission provides with that site.")
                .font(.footnote)
                .foregroundStyle(Pen.inkFaded)
        case .domain(let host, _):
            Text("This lets this block connect to \(host). The site may receive information the block sends to it and handles that information under its own privacy practices. It cannot read your notes, Penpal credentials, or another block’s storage.")
                .font(.footnote)
                .foregroundStyle(Pen.inkFaded)
        }
    }
}
