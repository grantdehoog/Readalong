import SwiftUI

// MARK: - Legal documents (Terms of Service + Privacy Policy)

/// Which legal document a `LegalView` should show. Drives the title and body so a single
/// scrollable layout serves both — opened from Settings as a sheet, dismissed with Back.
enum LegalDoc: String, Identifiable {
    case terms, privacy
    var id: String { rawValue }

    // Titles/subtitles are UI chrome and localize via the catalog. (The section bodies below are
    // the long legal prose, which stays English — see the note on `LegalCopy`.)
    var title: String {
        switch self {
        case .terms:   return String(localized: "Terms of Service")
        case .privacy: return String(localized: "Privacy Policy")
        }
    }

    var subtitle: String {
        switch self {
        case .terms:   return String(localized: "Bring your own books — read responsibly")
        case .privacy: return String(localized: "Your data stays yours")
        }
    }

    /// Section blocks (heading + body) rendered top-to-bottom inside the scroll panel.
    var sections: [LegalSection] {
        switch self {
        case .terms:   return LegalCopy.terms
        case .privacy: return LegalCopy.privacy
        }
    }
}

struct LegalSection: Identifiable {
    let heading: String
    let body: String
    var id: String { heading }
}

// MARK: - View

/// A scrollable legal document in the app's glass aesthetic. On tvOS the remote cannot scroll a
/// text-only `ScrollView`, and a single focusable scroll region competes with the Done button for
/// focus (so the page never moves — you can't read past the first screen). Instead each section is
/// its OWN focusable card: pressing up/down moves focus card-to-card and the focus engine
/// auto-scrolls to keep the focused one on screen — the reliable tvOS pattern for long reading
/// content. Back dismisses (matching the other sheets).
struct LegalView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let doc: LegalDoc
    @FocusState private var focusedSection: Int?

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(doc.title).font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
                    Text(doc.subtitle).font(.system(size: 26)).foregroundStyle(.secondary)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(Array(doc.sections.enumerated()), id: \.offset) { i, section in
                            LegalSectionCard(section: section)
                                .focusable()
                                .focused($focusedSection, equals: i)
                        }
                        // Footer as a final focusable card so you can scroll all the way to it.
                        LegalSectionCard(section: LegalSection(heading: "", body: LegalCopy.footer),
                                         muted: true)
                            .focusable()
                            .focused($focusedSection, equals: doc.sections.count)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(scheme.panelFill, in: .rect(cornerRadius: 32))
                .overlay(RoundedRectangle(cornerRadius: 32).strokeBorder(scheme.hairline, lineWidth: 1))

                HStack(spacing: 16) {
                    Text("Swipe up/down to read · press Menu to close")
                        .font(.system(size: 20)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            .padding(70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onExitCommand { dismiss() }         // Back closes the sheet
        // Land focus in the document body (not the Done button) so up/down scrolls immediately.
        .onAppear { DispatchQueue.main.async { focusedSection = 0 } }
    }
}

/// One legal section as a focusable card. tvOS auto-scrolls to keep the focused card visible, so
/// stacking these in a `ScrollView` gives reliable remote scrolling through a long document. The
/// card shows a subtle accent fill/border when focused so you can see where you are.
private struct LegalSectionCard: View {
    @Environment(\.isFocused) private var focused
    @Environment(\.colorScheme) private var scheme
    let section: LegalSection
    var muted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !section.heading.isEmpty {
                Text(section.heading)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(Brand.accent)
            }
            Text(section.body)
                .font(.system(size: muted ? 21 : 25))
                .foregroundStyle(muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(focused ? Brand.accent.opacity(scheme.isDark ? 0.16 : 0.12) : Color.clear,
                    in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18)
            .strokeBorder(focused ? Brand.accent : .clear, lineWidth: 3))
        .animation(.easeOut(duration: 0.15), value: focused)
    }
}

// MARK: - Copy

/// All legal prose kept in one place. Plain `String`s on purpose — a later pass adds the
/// EN/ES/ZH String Catalog; this stays English-only for now.
///
/// IMPORTANT: this is the IN-APP copy of the documents. The same full text is mirrored in
/// `docs/legal/TERMS.md` and `docs/legal/PRIVACY.md` (the canonical source outside the app);
/// keep the two in sync when either changes.
private enum LegalCopy {
    /// Shown once, after the last section of either document.
    static let footer =
        "Readalong is open-source software, provided as a labor of love. These documents are a template for the open-source project, not legal advice — if you operate or distribute a copy of Readalong, have a qualified attorney review and adapt them before you publish or ship. Questions, takedown requests, and abuse reports: see the Contact section above, or open an issue on the project's source repository."

    // MARK: Terms of Service

    static let terms: [LegalSection] = [
        .init(heading: "Template notice — not legal advice",
              body: "This Terms of Service is a template provided for the open-source Readalong project. It is NOT legal advice and does not create an attorney–client relationship. It is offered as a starting point only. If you operate, host, distribute, or ship Readalong (or a fork of it), you are responsible for having a qualified attorney review and adapt these terms for your jurisdiction and circumstances before you make them public. Last updated: June 18, 2026."),
        .init(heading: "1. Acceptance of these terms",
              body: "By installing or using the Readalong application (the “App”), you agree to these Terms of Service (the “Terms”). If you do not agree, do not install or use the App. If you use the App on behalf of an organization (for example a school or library), you represent that you are authorized to accept these Terms on that organization's behalf."),
        .init(heading: "2. Eligibility and age",
              body: "The App is intended for a general audience and is designed to be safe for use by children, including children with dyslexia and other reading differences. It collects no personal information and shows no advertising. If you are a minor, a parent or legal guardian should review these Terms and supervise your use. In a school, library, or other institutional setting, an authorized adult (such as a teacher, administrator, or guardian) should review these Terms and the Privacy Policy and provide any consent required by their institution or by applicable law before a child uses the App."),
        .init(heading: "3. License to use the open-source software",
              body: "Readalong is open-source software. Your rights to use, copy, modify, and distribute the source code are governed by the open-source license included with the project's source code, and nothing in these Terms limits the rights that license grants you. These Terms govern your use of the App as distributed to you. The App is provided to you free of charge and “as is.” The author(s) and contributors are volunteers and are under no obligation to provide updates, maintenance, or support."),
        .init(heading: "4. Acceptable use and your content (Bring Your Own Books)",
              body: "Readalong is a Bring-Your-Own-Books reader: it ships with no copyrighted catalog, and you supply the books yourself by importing read-along packages. You may import and use ONLY content that you own, that you have a valid license or permission to use, or that is in the public domain. You may NOT use the App to import, store, reproduce, perform, or distribute any pirated, unlawful, infringing, or otherwise unauthorized material. You are solely and entirely responsible for every book you import and for ensuring you hold all necessary rights to its text, audio, artwork, and any voice you use. You must not use the App to violate the intellectual-property, privacy, publicity, or other rights of any person, or to create or distribute unlawful, harmful, harassing, or deceptive content (including, for example, audio that impersonates a real person without their consent)."),
        .init(heading: "5. Abuse reports and takedowns",
              body: "Because the App stores content locally on your own device and the project operates no content servers, the author(s) generally cannot access, monitor, or remove the content you import. If you believe content you encountered through a copy of the App or its ecosystem infringes your rights, or if you wish to report misuse, contact the operator of that copy (or the project maintainers) using the Contact section below so the report can be addressed by the responsible party. Operators who distribute the App should provide and honor a working takedown and abuse-reporting path."),
        .init(heading: "6. Bring your own API key and third-party services",
              body: "Producing a read-along package (turning a book's text into synced narration) is performed OUTSIDE the App by tools you run yourself, using artificial-intelligence services you choose and configure with YOUR OWN account and API key — for example Alibaba Cloud Model Studio (DashScope). When you use such a service, your text, any reference voice you provide, and related data are sent to and processed by that provider under your account, and your use is governed entirely by that provider's own terms, pricing, and privacy and data policies. Readalong does not supply, resell, proxy, or control that service; does not receive or store a copy of what you send to it; and is not responsible for it. Any fees, charges, usage limits, or data practices of that provider are solely between you and the provider, and any costs you incur there are yours."),
        .init(heading: "7. No warranty",
              body: "THE APP IS PROVIDED “AS IS” AND “AS AVAILABLE,” WITHOUT WARRANTY OF ANY KIND, WHETHER EXPRESS, IMPLIED, OR STATUTORY, INCLUDING WITHOUT LIMITATION THE IMPLIED WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE, TITLE, AND NON-INFRINGEMENT. The author(s) do not warrant that the App will be uninterrupted, error-free, secure, or that it will meet your requirements, and do not warrant any results obtained from its use. You use the App at your own risk. Some jurisdictions do not allow the exclusion of certain warranties, so some of the above may not apply to you."),
        .init(heading: "8. Limitation of liability",
              body: "TO THE MAXIMUM EXTENT PERMITTED BY APPLICABLE LAW, IN NO EVENT WILL THE AUTHOR(S) OR CONTRIBUTORS BE LIABLE FOR ANY INDIRECT, INCIDENTAL, SPECIAL, CONSEQUENTIAL, EXEMPLARY, OR PUNITIVE DAMAGES, OR FOR ANY LOSS OF DATA, PROFITS, REVENUE, GOODWILL, OR CONTENT, ARISING OUT OF OR RELATING TO YOUR USE OF (OR INABILITY TO USE) THE APP, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGES. TO THE MAXIMUM EXTENT PERMITTED BY LAW, THE TOTAL AGGREGATE LIABILITY OF THE AUTHOR(S) FOR ALL CLAIMS RELATING TO THE APP WILL NOT EXCEED ZERO DOLLARS (US$0), REFLECTING THAT THE APP IS PROVIDED FREE OF CHARGE. Some jurisdictions do not allow certain limitations of liability, so some of the above may not apply to you."),
        .init(heading: "9. Indemnification",
              body: "To the maximum extent permitted by applicable law, you agree to indemnify, defend, and hold harmless the author(s) and contributors from and against any claims, liabilities, damages, losses, and expenses (including reasonable legal fees) arising out of or related to (a) the content you import or create, (b) your use or misuse of the App, (c) your use of any third-party AI service or API key, or (d) your violation of these Terms or of any law or the rights of any third party."),
        .init(heading: "10. Termination",
              body: "You may stop using the App at any time by deleting it from your device, which also removes the content and data stored on that device by the App. These Terms remain in effect while you use the App; the provisions that by their nature should survive termination (including ownership, disclaimers, limitation of liability, and indemnification) will survive."),
        .init(heading: "11. Governing law",
              body: "These Terms are governed by the laws of [Your jurisdiction], without regard to its conflict-of-laws rules, and you and the operator submit to the exclusive jurisdiction of the courts located in [Your jurisdiction] for any dispute arising out of or relating to these Terms, except where applicable law gives you a non-waivable right to bring proceedings elsewhere. An operator publishing the App must replace “[Your jurisdiction]” with the appropriate governing law and venue on the advice of counsel."),
        .init(heading: "12. Changes to these terms",
              body: "These Terms may be updated from time to time. When they change, the “Last updated” date above will be revised, and the current version will be the one included with the App. Your continued use of the App after an update takes effect means you accept the revised Terms; if you do not agree, stop using the App."),
        .init(heading: "13. Contact",
              body: "Questions about these Terms, takedown requests, and abuse reports should be directed to the operator that distributed your copy of the App, or to the project maintainers via the source repository's issue tracker. An operator publishing the App should insert a monitored contact address here: [contact email]."),
    ]

    // MARK: Privacy Policy

    static let privacy: [LegalSection] = [
        .init(heading: "Template notice — not legal advice",
              body: "This Privacy Policy is a template provided for the open-source Readalong project. It is NOT legal advice. It describes how the App is designed to handle data, but if you operate, host, distribute, or ship Readalong (or a fork of it), you are responsible for having a qualified attorney review and adapt this policy for your jurisdiction and circumstances — and for confirming it remains accurate for your build — before you make it public. Last updated: June 18, 2026."),
        .init(heading: "The short version",
              body: "Readalong is local-first and privacy-first. We operate no servers that receive your data, and the App collects no personal information about you. There are no analytics, no third-party trackers, no advertising, and no SDKs that phone home. Your reading progress, bookmarks, and settings live on your own device, and only ever leave it through services you control (your own iCloud account, or AI tools you run yourself with your own API key). We never sell or share your data, because we never receive it."),
        .init(heading: "Information we collect",
              body: "On our side: essentially nothing. The App has no account or sign-in, no server-side profile, and no telemetry. The App stores the following only on your device: your per-book listening position, your bookmarks, your app settings (such as appearance, reading size, reading font, interface language, and skip intervals), the read-along book packages you import (their text, audio, and cover art), and any custom cover artwork you add. The App does not collect your name, email, contacts, precise location, advertising identifiers, or browsing history, and it does not access the camera or microphone."),
        .init(heading: "How your data is stored and where it goes",
              body: "Your progress, bookmarks, and settings are saved in the App's local storage on your device. Imported books are saved to the App's local storage as well. This information stays on your device unless you use one of the optional features described below. The App does not transmit your reading data to the author(s) or to any analytics or advertising service."),
        .init(heading: "Optional iCloud sync and backup",
              body: "If iCloud is enabled on your device, the App can (a) mirror your listening progress and bookmarks through Apple's iCloud key-value storage so your place follows you across your own devices, and (b) save a backup of your progress, bookmarks, and settings to your own iCloud Drive so you can restore it on another device signed in to the same Apple ID. This data travels through and is stored in Apple's iCloud under YOUR account, governed by Apple's terms and privacy policy — never through any server operated by the project, and we never see it. If iCloud is turned off or unavailable, these features simply do nothing and your data stays on the device. You can also create and restore a backup entirely on-device without iCloud."),
        .init(heading: "Adding books over your local network",
              body: "To make it easy to add a book, the App can run a temporary web server on your local network so a computer or phone on the SAME Wi-Fi can send book files directly to your device. Those files travel only between your devices on your own network; they are not uploaded to the project or to any third party. The local server runs only while you are using the import screen."),
        .init(heading: "AI generation happens under your own provider account",
              body: "Generating a read-along package (turning text into synced narration) is done outside the App by tools you run yourself, using an AI service you choose and configure with your own account and API key — for example Alibaba Cloud Model Studio (DashScope). When you do this, the book's text and any reference voice you provide are sent to and processed by that provider under your account and key, governed by that provider's privacy policy and data practices. The App does not perform that processing, does not receive or retain a copy of what you send, and is not a party to it. Note that such a provider may process your data on servers outside your country (for example, an international endpoint hosted in Singapore); review the provider's policies for details."),
        .init(heading: "Children's privacy (COPPA / FERPA-aware)",
              body: "Readalong is designed to be safe for children, including children with dyslexia and other reading differences, and is suitable for use at home and in schools. Consistent with this goal, the App does NOT knowingly collect any personal information from anyone, including children under 13; it does not track behavior, build profiles, serve advertising, or include third-party analytics, advertising, or social SDKs. Because the App stores data only on the device and we operate no servers, we do not receive personal information from children or anyone else. Schools and parents: the App does not require an account or any personal information to use; an authorized adult should still review this policy and provide any consent required by their institution or by applicable law (such as COPPA in the United States, FERPA for education records, or similar laws elsewhere) before a child uses the App, and should supervise the import of books. If you believe a child has provided personal information through a copy of the App in a way that requires action, contact the operator using the Contact section below."),
        .init(heading: "No analytics, trackers, advertising, or sale of data",
              body: "The App contains no third-party analytics, advertising, attribution, or social-media SDKs, and no embedded trackers. We do not build a profile of you or your reading. We do not sell, rent, trade, or share your personal information with anyone, and we have no servers that receive your reading data — there is nothing for us to sell or share."),
        .init(heading: "Data retention and how to delete your data",
              body: "Your data is retained on your device until you delete it. You are in control: you can remove an imported book from within the App (Settings › Storage) to delete its files from the device; you can delete bookmarks from within the App (Settings › Bookmarks); and you can delete the App itself, which removes the content and local data it stored on that device. If you used iCloud sync or an iCloud backup, you can additionally remove that copy from your iCloud storage (for example, by deleting the App's data in your device's iCloud settings or by removing the backup file from iCloud Drive). Data you sent to a third-party AI provider is subject to that provider's own retention and deletion policies, which you control through your account with them."),
        .init(heading: "Security",
              body: "Because your data stays on your device (and, if you choose, in your own iCloud and with providers you control), its security depends primarily on the security of your device and those accounts. The App relies on the operating system's protections for app data and on the security of Apple's iCloud for any data you sync there. No method of electronic storage or transmission is completely secure; while the App is designed to minimize the data at risk by keeping it local and collecting nothing centrally, we cannot guarantee absolute security."),
        .init(heading: "International processing",
              body: "The App itself does not transfer your data internationally, because it has no servers. However, if you enable iCloud, Apple may store and process your data in data centers in various countries under Apple's policies; and if you use a third-party AI provider, that provider may process your text and voice data on servers outside your country (for example, an international DashScope endpoint hosted in Singapore). Those transfers are governed by the respective providers' policies and your agreements with them."),
        .init(heading: "Your rights",
              body: "Depending on where you live, you may have rights regarding personal information, such as the rights to access, correct, delete, or restrict its processing, or to object to it. Because the App does not collect or hold your personal information on any server we operate, the most direct way to exercise these rights over App data is to view and delete it on your device as described above. For data held by Apple (iCloud) or by a third-party AI provider, please exercise your rights directly through your account with those companies. If you have questions, contact the operator using the Contact section below."),
        .init(heading: "Changes to this policy",
              body: "This Privacy Policy may be updated from time to time. When it changes, the “Last updated” date above will be revised, and the current version will be the one included with the App. Material changes that affect how data is handled should be communicated by an operator in a reasonable manner."),
        .init(heading: "Contact",
              body: "Questions or requests about privacy should be directed to the operator that distributed your copy of the App, or to the project maintainers via the source repository's issue tracker. An operator publishing the App should insert a monitored contact address here: [contact email]."),
    ]
}
