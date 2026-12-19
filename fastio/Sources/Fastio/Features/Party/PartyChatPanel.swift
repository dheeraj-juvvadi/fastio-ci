import SwiftUI

struct PartyChatPanel: View {
    @ObservedObject var chat: PartyChatStore
    let connected: Bool
    let liveConnected: Bool
    @FocusState private var composing: Bool
    @State private var followsNewest = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                RowHeader(title: "Room chat", note: chat.unread > 0 ? "\(chat.unread) unread" : nil)
                Spacer()
                PillButton(title: chat.open ? "Close chat" : "Open chat", icon: "bubble.left", height: 32) {
                    chat.setOpen(!chat.open)
                }
            }
            if chat.open {
                if chat.rows.isEmpty && chat.loading { FLoader(label: "Loading chat") }
                else if chat.rows.isEmpty && chat.error == nil {
                    Text("No messages yet.").jbs(14).foregroundStyle(Theme.ink2)
                } else if !chat.rows.isEmpty { transcript }
                if let error = chat.error {
                    HStack {
                        Text(error).jbs(13).foregroundStyle(Theme.ink2)
                        PillButton(title: "Refresh chat", height: 28) { chat.requestHistory() }
                            .disabled(!connected || chat.loading)
                    }
                }
                HStack(alignment: .center, spacing: 12) {
                    TextField("Message the room", text: $chat.draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($composing)
                        .onSubmit { send() }
                    if chat.draft.utf16.count > 450 {
                        Text("\(chat.draft.utf16.count)/500").font(FFont.caption).monospacedDigit()
                            .foregroundStyle(chat.draft.utf16.count > 500 ? Theme.warn : Theme.ink2)
                    }
                    PillButton(title: "Send", icon: "arrow.up", height: 32, isOn: true) { send() }
                        .disabled(!connected || PartyChatStore.body(chat.draft) == nil)
                }
            }
        }
        .onDisappear { chat.setOpen(false) }
        .task(id: chat.open && connected && !liveConnected) {
            guard chat.open, connected, !liveConnected else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                chat.requestHistory()
            }
        }
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(chat.rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(row.mine ? "You" : (row.name.isEmpty ? "Member" : row.name))
                                    .jbs(13, .semibold)
                                if row.timestamp > 0 {
                                    Text(Date(timeIntervalSince1970: Double(row.timestamp) / 1_000),
                                         format: .dateTime.hour().minute()).font(FFont.caption).foregroundStyle(Theme.ink3)
                                }
                                if row.delivery == .sending { Text("Sending…").font(FFont.caption).foregroundStyle(Theme.ink3) }
                            }
                            Text(verbatim: row.body).font(FFont.body).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            if row.delivery == .failed {
                                HStack {
                                    Text("Couldn’t send").font(FFont.caption).foregroundStyle(Theme.warn)
                                    Button("Retry") { Task { await chat.retry(row.id) } }.disabled(!connected)
                                    Button("Dismiss") { chat.discard(row.id) }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(row.id)
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }.padding(14)
            }
            .frame(height: min(CGFloat(chat.rows.count) * 60 + 34, 280))
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 12))
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - 30
            } action: { _, nearBottom in followsNewest = nearBottom }
            .onAppear { reader.scrollTo("chat-bottom", anchor: .bottom) }
            .onChange(of: chat.rows.last?.id) { _, _ in
                if followsNewest || chat.rows.last?.mine == true { reader.scrollTo("chat-bottom", anchor: .bottom) }
            }
        }
    }

    private func send() {
        guard connected, PartyChatStore.body(chat.draft) != nil else { return }
        Task { await chat.sendDraft() }
    }
}
