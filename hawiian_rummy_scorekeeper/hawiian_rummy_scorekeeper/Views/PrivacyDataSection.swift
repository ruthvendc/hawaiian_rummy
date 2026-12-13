import CloudKit
import CoreTransferable
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PrivacyDataSection: View {
    @Environment(\.modelContext) private var context
    @Environment(\.personalDeletionIssue) private var personalSyncIssue
    let groups: GroupsModel?

    @State private var showingPolicy = false
    @State private var showingReview = false
    @State private var isExporting = false
    @State private var exportTask: Task<Void, Never>?
    @State private var document: ExportDocument?
    @State private var preparedExport: AppDataExport?
    @State private var exportSession: UUID?
    @State private var filename = ""
    @State private var reviewIssue: String?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Privacy & Data")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Button { showingPolicy = true } label: {
                Label("Privacy Policy", systemImage: "hand.raised")
            }
            Button(action: prepareExport) {
                Label("Export My Data", systemImage: "square.and.arrow.up")
            }
            .disabled(showingReview || exportTask != nil || isExporting)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color.grammySecondaryButtonSurface, in: RoundedRectangle(cornerRadius: 18))
        .sheet(isPresented: $showingPolicy) { PrivacyPolicySheet() }
        .sheet(isPresented: $showingReview, onDismiss: finishReview) { exportReview }
        .fileExporter(isPresented: $isExporting, item: document, contentTypes: [.json],
                      defaultFilename: filename, onCompletion: { result in
            clearExport()
            if case .failure = result {
                issue = "The file could not be saved. Check iCloud access and try again, or choose another location."
            }
        }, onCancellation: {
            clearExport()
        })
        .alert("Couldn’t Export Data", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK", role: .cancel) { issue = nil }
        } message: {
            Text(issue ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
            if showingReview || isExporting || document != nil {
                clearExport()
                let message = "Your iCloud account changed. Start the export again."
                if showingReview { reviewIssue = message }
                else { issue = message }
            }
        }
        .onDisappear { clearExport() }
    }

    private var exportReview: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let reviewIssue {
                        Text(reviewIssue)
                    } else if let export = preparedExport {
                        if export.groups.isIncomplete || export.personal.syncNotice != nil {
                            Text("Some Data Is Unavailable")
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                        }
                        Text(export.personal.completeness)
                        if let notice = export.personal.syncNotice { Text(notice) }
                        ForEach(export.groups.notices, id: \.self) { Text($0) }
                        Button(export.groups.isIncomplete || export.personal.syncNotice != nil
                               ? "Save Available Data" : "Save Export") {
                            do {
                                try prepareFile(export)
                                showingReview = false
                            } catch {
                                reviewIssue = "Your data could not be prepared. Try again."
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        ProgressView("Preparing your export…")
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .background(Color.softPurpleBackground)
            .navigationTitle("Export My Data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingReview = false }
                }
            }
        }
    }

    private func prepareExport() {
        guard exportTask == nil, !showingReview, !isExporting else { return }
        issue = nil
        reviewIssue = nil
        showingReview = true
        let session = groups?.accountGeneration
        exportSession = session
        exportTask = Task {
            defer { exportTask = nil }
            do {
                let groupData = try await groups?.exportData() ?? .unavailable
                try Task.checkCancellation()
                guard groups?.accountGeneration == session else { throw GroupRepositoryError.accountChanged }
                let now = Date()
                let personal = try AppDataExport.Personal(context: context, syncNotice: personalSyncIssue)
                preparedExport = AppDataExport(exportedAt: now, personal: personal, groups: groupData)
            } catch is CancellationError {
                return
            } catch GroupRepositoryError.accountChanged {
                reviewIssue = "Your iCloud account changed. Start the export again."
            } catch {
                reviewIssue = "Your data could not be prepared. Try again."
            }
        }
    }

    private func prepareFile(_ export: AppDataExport) throws {
        let session = exportSession
        let scopes = Set(export.groups.confirmed.map(\.scope))
        document = try ExportDocument(data: export.json(), verify: { [weak groups] in
            // The picker can remain open while iCloud access changes. Recheck before supplying bytes.
            guard groups?.accountGeneration == session else { throw GroupRepositoryError.accountChanged }
            if !scopes.isEmpty {
                guard let groups, let session else { throw GroupRepositoryError.accountChanged }
                try await groups.recheckExportAccess(scopes, session: session)
            }
        })
        let date = Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash)
        filename = "HawaiianRummy-Data-\(export.exportedAt.formatted(date))"
    }

    private func finishReview() {
        preparedExport = nil
        reviewIssue = nil
        if document != nil { isExporting = true }
        else { clearExport() }
    }

    private func clearExport() {
        exportTask?.cancel()
        isExporting = false
        document = nil
        preparedExport = nil
        exportSession = nil
        filename = ""
        reviewIssue = nil
        issue = nil
    }
}

private nonisolated struct ExportDocument: Transferable {
    let data: Data
    let verify: @MainActor @Sendable () async throws -> Void

    static var transferRepresentation: some TransferRepresentation {
        // The system saves directly to the chosen destination. The app creates no temporary file.
        DataRepresentation(exportedContentType: .json) {
            try await $0.verify()
            try Task.checkCancellation()
            return $0.data
        }
    }
}

private struct PrivacyPolicySheet: View {
    @Environment(\.dismiss) private var dismiss
    private let onlinePolicy = URL(string: "https://github.com/ruthvendc/hawaiian_rummy/blob/main/hawiian_rummy_scorekeeper/privacy/PRIVACY.md")

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let url = Bundle.main.url(forResource: "PRIVACY", withExtension: "md"),
                       let markdown = try? String(contentsOf: url, encoding: .utf8) {
                        let paragraphs = markdown.components(separatedBy: "\n\n")
                        ForEach(paragraphs.indices, id: \.self) { index in
                            let paragraph = paragraphs[index].trimmingCharacters(in: .whitespacesAndNewlines)
                            if paragraph.hasPrefix("# ") {
                                Text(String(paragraph.dropFirst(2)))
                                    .font(.title2.bold())
                                    .accessibilityAddTraits(.isHeader)
                            } else if paragraph.hasPrefix("## ") {
                                Text(String(paragraph.dropFirst(3)))
                                    .font(.headline)
                                    .accessibilityAddTraits(.isHeader)
                            } else if paragraph == "---" {
                                Divider()
                            } else if paragraph.hasPrefix("- ") {
                                let items = paragraph.split(separator: "\n")
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(items.indices, id: \.self) { index in
                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                            Text("•").accessibilityHidden(true)
                                            policyText(String(items[index].dropFirst(2)))
                                        }
                                    }
                                }
                            } else if !paragraph.isEmpty {
                                policyText(paragraph)
                            }
                        }
                    } else {
                        Text("The offline privacy policy is unavailable.")
                    }
                    if let onlinePolicy {
                        Link("View Privacy Policy Online", destination: onlinePolicy)
                            .font(.footnote)
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .background(Color.softPurpleBackground)
            .navigationTitle("Privacy Policy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func policyText(_ markdown: String) -> some View {
        Text((try? AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        ))) ?? AttributedString(markdown))
        .textSelection(.enabled)
    }
}
