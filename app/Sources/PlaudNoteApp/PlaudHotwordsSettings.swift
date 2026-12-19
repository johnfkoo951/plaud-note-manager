import SwiftUI

/// Settings › Plaud 전사 사전: Plaud 4.0's transcription vocabulary (Hotwords)
/// and the names Plaud suggests for speakers. Plaud uses the vocabulary when
/// it transcribes, and a correction pair (misheard → right) rewrites its own
/// transcripts. The glossary note feeds it with one previewed click.
struct PlaudHotwordsSettings: View {
    @ObservedObject var store: FileStore

    @State private var items: [PlaudHotword]?
    @State private var newWord = ""
    @State private var newMisheard = ""
    @State private var preview: HotwordSyncPreview?
    @State private var busy = false
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            glossaryBlock
            addRow
            list
            Divider().padding(.vertical, 2)
            speakerNames
        }
        .task { await reload() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let items {
                let corrections = items.reduce(0) { $0 + $1.correctionCount }
                Text("Plaud에 \(items.count)개 · 교정 \(corrections)회 적용")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
                Text("Plaud 전사 사전을 읽는 중…").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Button {
                Task { await reload() }
            } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .disabled(busy)
                .help("다시 읽기")
        }
    }

    /// Glossary → Plaud, always previewed before anything is sent.
    @ViewBuilder private var glossaryBlock: some View {
        HStack(spacing: 8) {
            Button("용어집에서 가져오기…") {
                Task {
                    busy = true
                    preview = await store.hotwordsFromGlossary(apply: false)
                    busy = false
                    if preview == nil { note = "용어집과 비교하지 못했습니다." }
                }
            }
            .disabled(busy)
            .help("용어집 노트의 확정 항목(검토 대기 제외) 중 Plaud에 없는 표기를 보여 줍니다. 보내기 전에는 아무것도 바꾸지 않습니다.")
            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        if let preview {
            VStack(alignment: .leading, spacing: 6) {
                if preview.status != "ok" {
                    Text(preview.detail ?? preview.status)
                        .font(.caption).foregroundStyle(.orange)
                } else if preview.toAdd.isEmpty {
                    Text("용어집 확정 항목이 모두 Plaud에 있습니다 (\(preview.matched.count)개 일치).")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Plaud에 없는 \(preview.toAdd.count)개 — 표기, 오류 → 표기 교정, 두 글자 이상 호칭")
                        .font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(preview.toAdd, id: \.self) { cand in
                                Text("+ \(cand.display)")
                                    .font(AppUI.bodyFont)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 140)
                    HStack {
                        Button("\(preview.toAdd.count)개 Plaud에 보내기") { sendGlossary() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(busy)
                        Button("닫기") { self.preview = nil }
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
        }
    }

    private var addRow: some View {
        HStack(spacing: 6) {
            IMETextField("바른 표기", text: $newWord)
                .frame(width: 160)
            Image(systemName: "arrow.left").font(.caption).foregroundStyle(.tertiary)
            IMETextField("잘못 들린 표기 (선택)", text: $newMisheard)
                .frame(width: 160)
            Button("추가") { addOne() }
                .disabled(busy || newWord.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    @ViewBuilder private var list: some View {
        if let items, !items.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        HStack(spacing: 6) {
                            Text(item.display).font(AppUI.bodyFont).textSelection(.enabled)
                            if item.correctionCount > 0 {
                                Text("교정 \(item.correctionCount)")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                remove(item)
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .disabled(busy)
                                .help("Plaud 전사 사전에서 빼기")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
        }
    }

    /// Names Plaud keeps from earlier speaker renames (its suggestion list).
    @ViewBuilder private var speakerNames: some View {
        Text("Plaud 화자 이름 제안 \(store.plaudSpeakerNames.count)개")
            .font(.caption).foregroundStyle(.secondary)
        if !store.plaudSpeakerNames.isEmpty {
            FlowNames(names: store.plaudSpeakerNames) { name in
                Task { await store.deletePlaudSpeakerName(name) }
            }
        }
        Text("화자 이름을 바꾸면 새 이름이 여기에 들어가고, 이름 바꾸기 창의 ▾ 메뉴에 나옵니다.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: actions

    private func reload() async {
        busy = true
        items = await store.loadHotwords() ?? items ?? []
        await store.loadPlaudSpeakerNames()
        busy = false
    }

    private func addOne() {
        IMETextField.finishEditing()
        let word = newWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        Task {
            busy = true
            if await store.addHotword(word, misheard: newMisheard) {
                newWord = ""
                newMisheard = ""
                note = "추가했습니다: \(word)"
            }
            busy = false
            await reload()
        }
    }

    private func remove(_ item: PlaudHotword) {
        Task {
            busy = true
            if await store.deleteHotwords([item.id]) { note = "뺐습니다: \(item.display)" }
            busy = false
            await reload()
        }
    }

    private func sendGlossary() {
        Task {
            busy = true
            let result = await store.hotwordsFromGlossary(apply: true)
            busy = false
            if let result, result.status == "ok" {
                note = "용어집에서 \(result.added ?? 0)개를 보냈습니다."
                preview = nil
            }
            await reload()
        }
    }
}

/// Wrapping name chips with a remove button each.
private struct FlowNames: View {
    let names: [String]
    let remove: (String) -> Void

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 6, alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                ForEach(names, id: \.self) { name in
                    HStack(spacing: 4) {
                        Text(name).font(.caption).lineLimit(1)
                        Button { remove(name) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Plaud 이름 제안에서 빼기")
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                }
            }
        }
        .frame(maxHeight: 110)
    }
}
