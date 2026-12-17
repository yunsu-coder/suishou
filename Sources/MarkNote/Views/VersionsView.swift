import SwiftUI

/// 历史版本 Sheet —— 保存时自动快照（最多 10 份）
struct VersionsView: View {
    @Environment(NotesStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let noteID: String

    @State private var versions: [NotesStore.VersionInfo] = []
    @State private var expanded: String? // 展开预览的版本 ts
    @State private var versionNotes: [String: Note] = [:]
    @State private var restoreFailed = false
    @State private var restoreTarget: NotesStore.VersionInfo?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if restoreFailed {
                Text(_LL("恢复失败，请检查文件是否存在、目录是否可写。", "Restore failed. Check the file and folder permissions."))
                    .foregroundStyle(.red).padding(8)
            }
            if versions.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    ThemeIcon(name: "clock.arrow.circlepath", fallback: "clock.arrow.circlepath", size: 16)
                        .font(.system(size: 30))
                        .foregroundStyle(.tertiary)
                    Text(_LL("暂无历史版本", "No versions yet"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(_LL("每次保存前会自动快照当前内容，最多保留 10 份", "Before each save, the current content is auto-snapshotted (up to 10 copies kept)"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            } else {
                List {
                    ForEach(versions) { v in
                        versionRow(v)
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 560, height: 460)
        .onAppear { reload() }
        .confirmationDialog(
            _LL("恢复该版本？", "Restore this version?"),
            isPresented: .init(get: { restoreTarget != nil }, set: { if !$0 { restoreTarget = nil } }),
            presenting: restoreTarget
        ) { target in
            Button(_LL("恢复", "Restore"), role: .destructive) {
                if store.restoreVersion(noteID, target.ts) { dismiss() }
                else { restoreFailed = true; reload() }
            }
            Button(_LL("取消", "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(_LL("当前内容将被该版本替换（当前内容会先行保存为最新快照）", "Current content will be replaced by this version (current content is saved as the newest snapshot first)"))
        }
    }

    private var header: some View {
        HStack {
            Text(_LL("历史版本", "History"))
                .font(.headline)
            Spacer()
            Button(_LL("关闭", "Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func reload() {
        versions = store.listVersions(noteID)
        versionNotes = [:]
    }

    @ViewBuilder
    private func versionRow(_ v: NotesStore.VersionInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    expanded = expanded == v.ts ? nil : v.ts
                    if versionNotes[v.ts] == nil {
                        versionNotes[v.ts] = store.versionNote(noteID, v.ts)
                    }
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(timeText(v.updated))
                            .font(.callout.weight(.medium))
                        Text(relativeTime(v.updated))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Text(fmtSize(v.size))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Image(systemName: expanded == v.ts ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())

            if expanded == v.ts, let note = versionNotes[v.ts] {
                Divider()
                ScrollView {
                    Text(note.content)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 170)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                .padding(.vertical, 8)
                HStack {
                    Button(_LL("恢复此版本", "Restore this Version")) { restoreTarget = v }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func timestamp(_ raw: String) -> Date? {
        if let ms = Int64(raw) { return Date(timeIntervalSince1970: Double(ms) / 1000) }
        return ISO8601DateFormatter().date(from: raw)
    }

    private func relativeTime(_ raw: String) -> String {
        guard let d = timestamp(raw) else { return "" }
        return RelativeDateTimeFormatter().localizedString(for: d, relativeTo: Date())
    }

    private func timeText(_ raw: String) -> String {
        timestamp(raw)?.formatted(date: .abbreviated, time: .standard) ?? raw
    }

    private func fmtSize(_ size: Int) -> String {
        if size < 1024 { return "\(size)B" }
        if size < 1024 * 1024 { return String(format: "%.1fK", Double(size) / 1024) }
        return String(format: "%.1fM", Double(size) / 1024 / 1024)
    }
}
