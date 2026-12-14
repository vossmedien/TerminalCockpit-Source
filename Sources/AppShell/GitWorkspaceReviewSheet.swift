import CockpitInboxFeature
import DesignSystem
import ProjectFeature
import SwiftUI

/// The sheet consumes feature state; ownership/admission and import use existing app actions.
struct GitWorkspaceReviewSheet<Comment: View>: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var controller: GitWorkspaceReviewController
    let canWrite: Bool
    let ownerDescription: (String) -> String?
    let importWorktree: ((GitWorktreeDescriptor) -> Void)?
    /// The review comment entry for the selected file; it keeps its draft when the sheet closes.
    @ViewBuilder let comment: (String?) -> Comment
    /// Picks a diff line (index in the shown diff) for a line note; `pickedLine` is highlighted.
    var pickedLine: Int?
    var pickLine: (Int) -> Void = { _ in }
    @State private var selectedPath: String?
    @State private var confirmsIntegration = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: CockpitSpacing.small) {
                Text("Arbeitsbäume und Review").font(.cockpitSignal(.title2))
                Spacer()
                Button("Aktualisieren") { Task { await controller.loadWorktrees() } }
                    .disabled(controller.isMutating || controller.isLoading)
                Button("Schließen") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(controller.isMutating)
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            selectors
            if let review = controller.review {
                GitWorkspaceReviewSummary(review: review, preview: controller.preview)
                diffBrowser(review)
                comment(selectedPath)
            } else if controller.isLoading {
                ProgressView("Arbeitsstand prüfen …").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CockpitSignalEmptyState(
                    String(localized: "Review nicht verfügbar", bundle: .main), systemImage: "arrow.triangle.branch",
                )
            }
            footer
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 640, idealWidth: 960, minHeight: 480, idealHeight: 720)
        .task { await controller.loadWorktrees() }
        .onChange(of: controller.sourcePath) { refreshReview() }
        .onChange(of: controller.targetPath) { refreshReview() }
        .onChange(of: selectedPath) { Task { await controller.loadDiff(path: selectedPath) } }
        .confirmationDialog(
            "Geprüfte Commits in den Zielbranch integrieren?", isPresented: $confirmsIntegration,
            titleVisibility: .visible,
        ) {
            Button("Jetzt integrieren") { Task { await controller.integrate() } }
        } message: {
            if let review = controller.review {
                Text("\(review.source.branch ?? review.source.head) → \(review.target.branch ?? review.target.head)")
            }
        }
    }

    private var selectors: some View {
        HStack(alignment: .top, spacing: 24) {
            checkoutPicker("Quelle", selection: $controller.sourcePath)
            checkoutPicker("Ziel", selection: $controller.targetPath)
        }
        .disabled(controller.isMutating || controller.isLoading)
    }

    private func checkoutPicker(_ title: String, selection: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(title, selection: selection) {
                ForEach(controller.worktrees.filter { !$0.isBare && $0.prunableReason == nil }) { item in
                    Text("\(item.branch ?? "Detached HEAD") · \(item.directory.lastPathComponent)")
                        .tag(item.directory.path)
                }
            }
            Text(selection.wrappedValue).font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
            if let owner = ownerDescription(selection.wrappedValue) {
                Text(owner).font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if let locked = controller.worktrees.first(where: { $0.id == selection.wrappedValue })?.lockedReason {
                Label(locked.isEmpty ? "Arbeitsbaum gesperrt" : locked, systemImage: "lock")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diffBrowser(_ review: GitWorkspaceReview) -> some View {
        HSplitView {
            List(selection: $selectedPath) {
                ForEach(
                    Array(Set(review.committedPaths + review.sourceUncommittedPaths)).sorted(),
                    id: \.self,
                ) { path in
                    Text(path).tag(path).lineLimit(2)
                }
            }
            .scrollContentBackground(.hidden)
            .frame(minWidth: 200, idealWidth: 270)
            ScrollView([.horizontal, .vertical]) {
                diffLines
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(12)
            }
            .background(CockpitSignal.surface)
            .frame(minWidth: 360, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var diffLines: some View {
        if let diff = controller.diff {
            let lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines.indices, id: \.self) { index in
                    Text(lines[index].isEmpty ? " " : String(lines[index]))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(pickedLine == index ? CockpitSignal.info.opacity(0.25) : .clear)
                        .contentShape(Rectangle())
                        .onTapGesture { pickLine(index) }
                }
            }
        } else {
            Text("Datei für den tatsächlichen Git-Diff auswählen.")
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = controller.notice {
                Text(notice).font(.callout).textSelection(.enabled)
            }
            HStack(spacing: CockpitSpacing.small) {
                if let action = importWorktree,
                   let source = controller.worktrees.first(where: { $0.id == controller.sourcePath }) {
                    Button("Quelle in Session übernehmen …") { action(source) }
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                        .disabled(!canWrite || controller.isMutating || controller.isLoading)
                }
                Spacer()
                Button("In Ziel integrieren …") { confirmsIntegration = true }
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(!canWrite || !controller.canIntegrate)
            }
            Text(
                """
                Integration übernimmt geprüfte Commits. Laufende oder fremd belegte Ziele \
                werden vor der Aktion erneut geprüft.
                """,
            )
            .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
    }

    private func refreshReview() {
        guard !controller.isLoading, !controller.isMutating else { return }
        selectedPath = nil
        Task { await controller.refresh() }
    }
}
