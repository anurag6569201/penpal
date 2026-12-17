//
//  AIConsentView.swift
//  penpal
//
//  App Store Guideline 5.1.1(i) & 5.1.2(i) — explicit disclosure and user
//  permission before sending handwritten prompts, photos, or voice transcripts
//  to a third-party AI service (Google Gemini via Penpal's server).
//
//  Also houses the in-app Privacy & AI Data reference sheet and AI issue
//  reporting sheet surfaced from Penpal Settings.
//

import SwiftUI
import UIKit

// MARK: - Just-in-time Third-Party AI Consent Sheet

struct AIConsentView: View {
    var onAllow: () -> Void
    var onDecline: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(spacing: 12) {
                        PenBrandMark(size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Before Penpal uses Cloud AI")
                                .font(.system(.title3, design: .serif, weight: .semibold))
                                .foregroundStyle(Pen.inkPrimary)
                            Text("Your notebook stays on this device. Dictation and Cloud AI process only what you choose to use.")
                                .font(Pen.caption)
                                .foregroundStyle(Pen.inkFaded)
                        }
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        disclosureRow(
                            icon: "pencil.and.outline",
                            title: "What is sent",
                            detail: "Only the specific handwritten prompt, cropped problem, selected photo, or dictated text you submit — plus recent conversation context for follow-ups. Penpal does not upload your whole notebook."
                        )
                        Divider().overlay(Pen.rule)
                        disclosureRow(
                            icon: "cloud",
                            title: "Who processes it",
                            detail: "The submitted content goes over HTTPS through Penpal's server to Google Gemini. A signed, pseudonymous Apple app transaction is sent to Penpal's server for app verification and usage limits; it is not sent to Gemini."
                        )
                        Divider().overlay(Pen.rule)
                        disclosureRow(
                            icon: "waveform",
                            title: "Voice dictation",
                            detail: "Apple Speech transcribes your audio. Audio stays on-device when the selected language supports it; otherwise Apple may process it over the network. If you then submit the transcript to Cloud AI, Penpal sends the text, not the audio."
                        )
                        Divider().overlay(Pen.rule)
                        disclosureRow(
                            icon: "lock.shield",
                            title: "Your privacy & control",
                            detail: "No account is required and Penpal does not use your data for ad tracking. Turn off Cloud AI anytime in Settings — on-device \"=\" math and handwriting always work offline."
                        )
                    }
                    .padding(18)
                    .paperCard()

                    VStack(spacing: 10) {
                        Button("Allow Cloud AI & Continue", action: onAllow)
                            .buttonStyle(PenPrimaryButtonStyle())

                        Button("Stay Offline (On-Device Only)", action: onDecline)
                            .buttonStyle(PenQuietButtonStyle())
                    }
                    .padding(.top, 4)
                }
                .padding(22)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .background(Pen.paper.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not Now", action: onDecline)
                        .foregroundStyle(Pen.inkFaded)
                }
            }
        }
        .tint(Pen.inkAccent)
    }

    private func disclosureRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(Pen.inkAccent)
                .frame(width: 24, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Pen.inkPrimary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Pen.inkFaded)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Privacy & AI Data Info Sheet (accessible from Settings)

struct PenpalPrivacyInfoView: View {
    @ObservedObject var settings: HandwritingSettings
    @Environment(\.dismiss) private var dismiss
    var onStatus: (String) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    infoRow(
                        icon: "ipad",
                        title: "Stored locally on your device",
                        detail: "Your notes, ink strokes, folders, trained handwriting profiles, and study schedule live on this device. You can export or restore a portable `.penpalbackup` file anytime."
                    )
                    infoRow(
                        icon: "equal.circle",
                        title: "On-device tools",
                        detail: "Instant \"=\" arithmetic, hand-drawn graphing, smart shapes, handwriting OCR, and ink search run locally without leaving your device."
                    )
                } header: {
                    Text("On-Device")
                }

                Section {
                    infoRow(
                        icon: "sparkles",
                        title: "Third-party AI processing (Google Gemini)",
                        detail: "When Penpal Cloud Brain is enabled and approved, only the specific prompt, boxed ink image, photo, or dictated text you submit (with recent conversation turns) is sent over HTTPS via Penpal's server to Google Gemini."
                    )
                    infoRow(
                        icon: "hand.raised",
                        title: "No tracking or ads",
                        detail: "Penpal does not track you across apps or websites. A signed, pseudonymous app transaction identifies your download to Penpal's server for usage limits and credit purchases. It is not sent to Gemini; Penpal does not receive your Apple Account email or payment details."
                    )
                    infoRow(
                        icon: "waveform",
                        title: "Voice dictation",
                        detail: "Apple Speech transcribes dictated audio. Audio remains on-device when supported for the selected language; otherwise Apple may process it over the network. Penpal sends only the resulting text to Cloud AI if you submit it."
                    )
                } header: {
                    Text("Cloud AI & Third Parties")
                }

                Section {
                    LabeledContent("Cloud AI consent") {
                        Text(settings.aiCloudConsentGranted ? "Allowed" : "Not granted")
                            .foregroundStyle(settings.aiCloudConsentGranted ? Pen.inkPositive : Pen.inkFaded)
                    }
                    if settings.aiCloudConsentGranted {
                        Button("Revoke Cloud AI Consent", role: .destructive) {
                            settings.revokeCloudAIConsent()
                            onStatus("Cloud AI consent revoked — Penpal is now offline only.")
                        }
                    }
                } header: {
                    Text("Your Choice")
                } footer: {
                    Text("Revoking consent immediately turns off Penpal Cloud Brain and stops all cloud AI requests until you approve again.")
                }

                if let privacyURL = PenpalLegalLinks.privacyPolicyURL {
                    Section {
                        Link("Read the full Privacy Policy", destination: privacyURL)
                    }
                }

                Section {
                    if let deletionURL = PenpalLegalLinks.supportURL(
                        subject: "Penpal cloud data deletion request",
                        body: "App transaction ID: \(UserDefaults.standard.string(forKey: "penpal.storekit.appTransactionID") ?? "unavailable")"
                    ) {
                        Link("Request Cloud Data Deletion", destination: deletionURL)
                    }
                } header: {
                    Text("Delete Cloud Records")
                } footer: {
                    Text("Email support to request deletion of Penpal's server usage records. Notes on your device and Apple purchase records are separate.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Pen.paper.ignoresSafeArea())
            .tint(Pen.inkAccent)
            .navigationTitle("Privacy & AI Data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func infoRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(Pen.inkAccent)
                .frame(width: 22)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Pen.inkPrimary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Pen.inkFaded)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - AI Output Issue Reporting Sheet (Guideline 1.2)

struct PenpalReportIssueView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var category: Category = .inaccurate
    @State private var details = ""
    var onSubmitted: (String) -> Void

    enum Category: String, CaseIterable, Identifiable {
        case inaccurate = "Wrong math or inaccurate answer"
        case inappropriate = "Inappropriate or unsafe AI output"
        case interactive = "Broken interactive block"
        case other = "Other feedback"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("What happened?") {
                    Picker("Issue type", selection: $category) {
                        ForEach(Category.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    TextField("Optional details (no personal info needed)", text: $details, axis: .vertical)
                        .lineLimit(3...6)
                }

                Section {
                    if let reportURL = PenpalLegalLinks.supportURL(
                        subject: "Penpal AI issue report", body: buildReportText()
                    ) {
                        Link(destination: reportURL) {
                            Label("Email Report to Support", systemImage: "envelope")
                        }
                    }
                    Button {
                        UIPasteboard.general.string = buildReportText()
                        dismiss()
                        onSubmitted("Report copied to clipboard.")
                    } label: {
                        Label("Copy Report Summary", systemImage: "doc.on.doc")
                    }
                } footer: {
                    Text("You can also reset the current AI conversation in Settings → Behavior at any time, or undo any AI reply with a two-finger tap.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Pen.paper.ignoresSafeArea())
            .tint(Pen.inkAccent)
            .navigationTitle("Report AI Output")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func buildReportText() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        let note = details.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = [
            "Penpal AI Issue Report",
            "Version: \(version) (\(build))",
            "Category: \(category.rawValue)",
        ]
        if !note.isEmpty {
            lines.append("Details: \(note)")
        }
        return lines.joined(separator: "\n")
    }
}
