import SwiftUI

struct ImportView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var server = UploadServer()

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Add a Book").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
                    Text("Upload over Wi-Fi — no website or hosting needed")
                        .font(.system(size: 26)).foregroundStyle(.secondary)
                }

                HStack(alignment: .top, spacing: 56) {
                    VStack(alignment: .leading, spacing: 18) {
                        step("1", "On a computer or phone on the same Wi-Fi, open the address (or scan the code).")
                        step("2", "Pick your readalong.json and the .wav / sync .json files it references (and a cover).")
                        step("3", "Upload — the book appears here automatically.")

                        if let url = server.urlString {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("OPEN ON YOUR DEVICE").font(.system(size: 18, weight: .bold)).tracking(1.5)
                                    .foregroundStyle(.secondary)
                                Text(url)
                                    .font(.system(size: 38, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Brand.accent)
                            }
                            .padding(.top, 8)
                        }

                        Label(server.status, systemImage: server.importedBook != nil
                              ? "checkmark.circle.fill" : "wifi")
                            .font(.system(size: 22))
                            .foregroundStyle(server.importedBook != nil ? Brand.accent : .secondary)
                            .padding(.top, 4)

                        if !server.receivedFiles.isEmpty {
                            Text("Received: " + server.receivedFiles.joined(separator: ", "))
                                .font(.system(size: 20)).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                    if let url = server.urlString, let qr = QRImage.make(url) {
                        qr.resizable().frame(width: 320, height: 320)
                            .padding(22).background(.white).clipShape(.rect(cornerRadius: 26))
                            .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
                    }
                }

                Spacer()
                HStack(spacing: 18) {
                    Button(server.importedBook != nil ? "Done" : "Close") { dismiss() }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            .padding(70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear { server.start() }
        .onDisappear { server.stop() }
        .onChange(of: server.importedBook) { _, book in if book != nil { store.reload() } }
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(n).font(.system(size: 22, weight: .bold)).foregroundStyle(Brand.onAccent)
                .frame(width: 38, height: 38).background(Brand.accent, in: .circle)
            Text(text).font(.system(size: 23)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 620, alignment: .leading)
        }
    }
}
