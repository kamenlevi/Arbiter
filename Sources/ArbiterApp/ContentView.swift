import ArbiterKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var newGameName = ""

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            if model.selectedSession != nil {
                HSplitView {
                    QAColumn()
                        .frame(minWidth: 380)
                    PDFPane()
                        .frame(minWidth: 360)
                }
            } else {
                emptyState
            }
        }
        .navigationTitle(model.selectedSession?.game.displayName ?? "Arbiter")
        .onAppear { model.reloadSessions() }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        if url.pathExtension.lowercased() == "pdf" {
                            model.attachPDF(at: url)
                        } else {
                            model.attachPhotos(at: [url])
                        }
                    }
                }
            }
            return true
        }
    }

    var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: Binding(
                get: { model.selectedSessionID },
                set: { model.select($0) }
            )) {
                Section("Games") {
                    ForEach(model.sessions, id: \.id) { session in
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(session.game.name).lineLimit(1)
                                Text(session.pdfPaths.isEmpty ? "no rulebook" : "rulebook ready")
                                    .font(.caption2)
                                    .foregroundStyle(session.pdfPaths.isEmpty ? .orange : .secondary)
                            }
                        } icon: {
                            Image(systemName: "dice")
                        }
                        .tag(session.id)
                    }
                }
            }

            Divider()

            let suggestions = model.suggestions(for: newGameName)
            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(suggestions) { game in
                        Button {
                            model.createSession(from: game)
                            newGameName = ""
                        } label: {
                            HStack {
                                Text(game.displayName)
                                    .lineLimit(1)
                                Spacer()
                                Text("#\(game.rank)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                    }
                }
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.35))
            }

            HStack(spacing: 6) {
                TextField("New game…", text: $newGameName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(startNewGame)
                if model.isCreatingSession || model.isFetchingRulebook {
                    ProgressView().controlSize(.small)
                } else {
                    Button(action: startNewGame) {
                        Image(systemName: "plus.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .disabled(newGameName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(8)
        }
    }

    func startNewGame() {
        // Enter picks the top suggestion (it carries the right BGG id + year);
        // free-typed names still work for games not in the catalog.
        if let top = model.suggestions(for: newGameName).first {
            model.createSession(from: top)
        } else {
            model.createSession(named: newGameName)
        }
        newGameName = ""
    }

    var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "books.vertical")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Start a session for the game you're playing.")
                .foregroundStyle(.secondary)
            Text("Type its name in the sidebar — Arbiter finds and indexes the official rulebook.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Q&A column

struct QAColumn: View {
    @EnvironmentObject var model: AppModel
    @State private var question = ""

    var body: some View {
        VStack(spacing: 0) {
            if let banner = model.errorBanner {
                Text(banner)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(.red.opacity(0.8))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if model.selectedQA.isEmpty {
                            statusHeader
                        }
                        ForEach(model.selectedQA) { item in
                            QACard(item: item)
                                .id(item.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: model.selectedQA.count) {
                    if let last = model.selectedQA.last?.id {
                        withAnimation { proxy.scrollTo(last, anchor: .top) }
                    }
                }
            }

            Divider()
            HStack(spacing: 8) {
                TextField("Ask a rules question…", text: $question, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .onSubmit(submit)
                Button(action: submit) {
                    Image(systemName: "paperplane.fill")
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(10)
        }
    }

    var statusHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let session = model.selectedSession {
                if session.pdfPaths.isEmpty {
                    Label("No rulebook yet", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Button("Find rulebook online") { model.fetchRulebookForSelectedSession() }
                        .disabled(model.isFetchingRulebook)
                } else {
                    Label("Rulebook indexed — ask away", systemImage: "checkmark.seal")
                        .foregroundStyle(.green)
                }
            }
            ForEach(Array(model.progressLog.suffix(6).enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func submit() {
        model.ask(question)
        question = ""
    }
}

// MARK: - Ruling cards

struct QACard: View {
    @EnvironmentObject var model: AppModel
    let item: QAItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.question)
                .font(.headline)

            if item.isRunning && item.ruling == nil && item.teaching == nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Consulting the rulebook…").foregroundStyle(.secondary)
                }
            }
            if let teaching = item.teaching {
                TeachingView(outcome: teaching)
            }
            if let ruling = item.ruling {
                RulingView(ruling: ruling, communityFallbackRunning: item.isRunning && item.forumRuling == nil)
            }
            if let forumRuling = item.forumRuling {
                RulingView(ruling: forumRuling, communityFallbackRunning: false)
            }
            if let errorMessage = item.errorMessage {
                Label(errorMessage, systemImage: "bolt.trianglebadge.exclamationmark")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct TeachingView: View {
    @EnvironmentObject var model: AppModel
    let outcome: Oracle.TeachOutcome

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(outcome.usedFullRulebook ? "Explained from the full rulebook" : "Explained from the most relevant sections",
                  systemImage: "book.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.blue)

            // Render per-line so markdown headings/lists read decently.
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(outcome.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                    let string = String(line)
                    if string.hasPrefix("#") {
                        Text(string.drop(while: { $0 == "#" || $0 == " " }))
                            .font(string.hasPrefix("##") ? .headline : .title3.weight(.semibold))
                            .padding(.top, 6)
                    } else if let attributed = try? AttributedString(markdown: string) {
                        Text(attributed)
                    } else {
                        Text(string)
                    }
                }
            }
            .textSelection(.enabled)

            if !outcome.citedPages.isEmpty {
                HStack(spacing: 6) {
                    Text("Pages:").font(.caption).foregroundStyle(.secondary)
                    ForEach(outcome.citedPages, id: \.self) { page in
                        Button("p. \(page)") {
                            model.show(source: RulingSource(kind: .rulebook, reference: "", page: page, quote: "", verified: false))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
        }
    }
}

struct RulingView: View {
    @EnvironmentObject var model: AppModel
    let ruling: Ruling
    var communityFallbackRunning: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            verdictBadge

            if let answer = ruling.answer, !answer.isEmpty {
                Text(answer)
                    .textSelection(.enabled)
            } else if ruling.verdict == .notFound {
                Text("No verified answer found. Don't take my word for anything here.")
                    .foregroundStyle(.secondary)
                if communityFallbackRunning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking BGG community forums…").foregroundStyle(.secondary)
                    }
                }
            }

            ForEach(Array(ruling.sources.enumerated()), id: \.offset) { _, source in
                SourceRow(source: source)
            }

            if let notes = ruling.notes, !notes.isEmpty {
                Text(notes).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var verdictBadge: some View {
        let (text, color, icon): (String, Color, String) = switch ruling.verdict {
        case .foundInRulebook: ("From the rulebook", .green, "checkmark.seal.fill")
        case .foundInForums: ("Community answer — not official", .orange, "person.2.fill")
        case .conflicting: ("Conflicting rules found", .yellow, "exclamationmark.triangle.fill")
        case .notFound: ("Not found", .red, "xmark.seal.fill")
        }
        return Label(text, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
    }
}

struct SourceRow: View {
    @EnvironmentObject var model: AppModel
    let source: RulingSource

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: source.kind == .rulebook ? "book.closed" : "bubble.left.and.bubble.right")
                    .foregroundStyle(.secondary)
                if source.kind == .rulebook {
                    Button {
                        model.show(source: source)
                    } label: {
                        Text(source.page.map { "Page \($0)" } ?? source.reference)
                            .underline()
                    }
                    .buttonStyle(.plain)
                    .help("Show this page with the quote highlighted")
                } else if let url = URL(string: source.reference) {
                    Link((source.author.map { "\($0) — " } ?? "") + "open thread", destination: url)
                        .font(.callout)
                }
                if source.isVisual == true {
                    Text("visual — check the page")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                } else if source.verified {
                    Text("verified")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.green.opacity(0.18), in: Capsule())
                        .foregroundStyle(.green)
                }
            }
            Text("“\(source.quote)”")
                .font(.callout.italic())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.leading, 2)
    }
}
