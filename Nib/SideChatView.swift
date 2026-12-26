import SwiftUI

/// The side chat of a tab: questions about its conversation, answered beside it (SideQuestion).
@MainActor
final class SideChat: ObservableObject {
    private weak var chat: ChatModel?
    let page = ChatPage.make()
    @Published private(set) var isOpen = false
    /// The answer the next question is about.
    @Published var about: String?
    @Published var text = ""
    @Published private(set) var busy = false
    /// Counts up to give the field the keyboard.
    @Published private(set) var focusRequests = 0

    private var items: [ChatItem] = []
    private var session: String?
    private var run: SideRun?
    private var turn = 0
    private var drawing = false

    init(chat: ChatModel) {
        self.chat = chat
        page.onMessage = { [weak chat] type, body in chat?.receive(type, body) }
        page.onFocus = { [weak chat] in chat?.session?.view.onFocusChange?($0) }
    }

    func open(about answer: String?) {
        // Another session in this tab (/clear, /resume): what was asked beside the last one goes.
        if let id = chat?.session?.agentSession?.id, id != session { stop(); items = []; session = id; draw() }
        about = answer
        isOpen = true
        focusRequests += 1
    }

    func close() {
        stop()
        isOpen = false
        about = nil
        chat?.textView.focus()
    }

    var canAsk: Bool { !busy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func ask() {
        guard canAsk, let chat, let tab = chat.session, let session else { return }
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines), usage = UsageStore.shared.sessions[tab.id]
        let prompt = SideQuestion.prompt(question, about: about, before: items.filter { $0.kind == .prompt || $0.kind == .answer })
        turn += 1
        let turn = turn, now = Date().timeIntervalSince1970
        items.append(ChatItem(id: "q\(turn)", kind: .prompt, text: question, at: now))
        text = ""
        about = nil
        busy = true
        draw()
        run = SideQuestion.command(session: session, model: usage?.modelID, effort: usage?.effort).flatMap { command in
            SideRun(command: command, prompt: prompt, directory: chat.directory) { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.take(event, turn) } }
            }
        }
        if run == nil { take(.ended(error: ""), turn) }
    }

    func stop() {
        guard busy else { return }
        run?.stop()
        turn += 1
        items.append(ChatItem(id: "s\(turn)", kind: .interrupted, text: ""))
        finish()
    }

    private func finish() {
        run = nil
        busy = false
        draw()
    }

    private func take(_ event: SideQuestion.Event, _ turn: Int) {
        guard turn == self.turn, busy else { return }
        switch event {
        case .begins:
            // What it says after reading a file goes on in the same answer.
            if let last = items.indices.last, items[last].kind == .answer { items[last].text += "\n\n" }
        case .text(let piece):
            if let last = items.indices.last, items[last].kind == .answer { items[last].text += piece }
            else { items.append(ChatItem(id: "a\(turn)", kind: .answer, text: piece, at: Date().timeIntervalSince1970)) }
            drawSoon()
        case .ended(let error):
            if let error { items.append(ChatItem(id: "e\(turn)", kind: .output, text: error.isEmpty ? String(localized: "Claude Code did not answer.") : error)) }
            NibApp.log("side ended \(error ?? "ok"): \(items.last?.text.prefix(200) ?? "")")
            finish()
        }
    }

    /// The answer comes in small pieces: drawn at most every 80 ms.
    private func drawSoon() {
        guard !drawing else { return }
        drawing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.drawing = false
            self?.draw()
        }
    }

    private func draw() {
        // From the last question on; what is before it stays as drawn.
        let from = max(0, items.lastIndex { $0.kind == .prompt } ?? 0)
        page.send("chat.set(from, tail, [], false); chat.status(busy)", ["from": from, "tail": items[from...].map(\.json), "busy": busy])
    }
}

struct SideChatView: View {
    @ObservedObject var side: SideChat
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            HStack {
                Text("Side Chat").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { side.close() } label: { Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help("Close").accessibilityLabel(Text("Close"))
            }
            .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 8)
            Hosted(view: side.page)
            VStack(alignment: .leading, spacing: 8) {
                if let about = side.about {
                    HStack(spacing: 6) {
                        Image(systemName: "text.quote")
                        Text(verbatim: AgentDetail.plain(about) ?? about).lineLimit(1)
                        Spacer(minLength: 4)
                        Button { side.about = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Remove").accessibilityLabel(Text("Remove"))
                    }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.06)))
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Ask about this conversation", text: $side.text, axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...8).font(.system(size: 13)).focused($focused)
                        .onSubmit { side.ask(); focused = true }
                        .padding(.vertical, 5).padding(.leading, 5)
                    if side.busy {
                        RoundButton(symbol: "stop.fill", help: "Stop", filled: true) { side.stop() }
                    } else {
                        RoundButton(symbol: "arrow.up", help: "Send", filled: true) { side.ask() }.disabled(!side.canAsk)
                    }
                }
            }
            .padding(9)
            .background(shape.fill(Color(nsColor: .textBackgroundColor)).overlay(shape.fill(Color.primary.opacity(0.07))))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.13)))
            .padding(.horizontal, 12).padding(.bottom, 12)
        }
        .onExitCommand { side.close() }
        .onAppear { focused = true }
        .onChange(of: side.focusRequests) { focused = true }
    }
}
