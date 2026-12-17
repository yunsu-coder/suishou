import SwiftUI

struct TemplatePickerView: View {
    let templates: [NoteTemplate]
    let create: (NoteTemplate, TemplateContext, String?) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var filename = ""
    @State private var selection: String?
    @State private var failed = false
    private let date = Date()

    private var results: [NoteTemplate] {
        let term = query.trimmed
        return templates.filter { template in
            term.isEmpty || [template.displayName, template.displayDesc, template.category]
                .contains { $0.localizedStandardContains(term) }
        }
    }

    private var selected: NoteTemplate? {
        results.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(_L("从模板新建", "New from Template")).font(.title3.weight(.semibold))
                Spacer()
                Button(_L("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            HSplitView {
                VStack(spacing: 10) {
                    TextField(_L("搜索模板", "Search Templates"), text: $query)
                        .textFieldStyle(.roundedBorder)
                    if results.isEmpty {
                        ContentUnavailableView(_L("没有匹配的模板", "No Matching Templates"),
                                               systemImage: "magnifyingglass")
                    } else {
                        List(selection: $selection) {
                            ForEach(results) { template in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(template.displayName).font(.callout.weight(.semibold))
                                    Text(template.category).font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4)
                                .tag(template.id)
                            }
                        }
                        .listStyle(.inset)
                    }
                }
                .padding(12)
                .frame(minWidth: 200, idealWidth: 220)

                if let selected {
                    detail(selected)
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Spacer().frame(minWidth: 340)
                }
            }
        }
        .frame(width: 680, height: 465)
        .onChange(of: results.map(\.id), initial: true) { _, ids in
            if !ids.contains(selection ?? "") { selection = ids.first }
        }
        .onChange(of: selection) { _, _ in
            failed = false
            filename = ""
        }
    }

    private func detail(_ template: NoteTemplate) -> some View {
        let folder = (template.folder ?? "").trimmed
        let suppliedName = filename.trimmed.isEmpty ? "" : NotesStore.noteStem(filename)
        let context = TemplateContext(title: suppliedName.isEmpty ? template.displayName : suppliedName,
                                      folder: folder.isEmpty ? nil : folder, now: date)
        let defaultName = NoteTemplateEngine.fileName(template, context: context)
        let file = (suppliedName.isEmpty ? defaultName : suppliedName) + ".md"
        let preview = NoteTemplateEngine.expand(template, context: context)
        return VStack(alignment: .leading, spacing: 12) {
            Text(template.displayName).font(.headline)
            if !template.displayDesc.isEmpty {
                Text(template.displayDesc).font(.callout).foregroundStyle(.secondary)
            }
            TextField(_L("文件名（可选）", "File Name (Optional)"), text: $filename)
                .textFieldStyle(.roundedBorder)
            Label(folder.isEmpty ? file : folder + "/" + file, systemImage: "doc.text")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            ScrollView {
                Text(verbatim: preview.text)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                if failed {
                    Text(_L("创建失败，请检查原笔记保存状态或目标目录。", "Creation failed. Check the current note and destination."))
                        .font(.caption).foregroundStyle(.red)
                } else if preview.hasFields {
                    Text(_L("Tab / ⇧Tab 切换填写项", "Tab / Shift-Tab moves between fields"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(_L("创建笔记", "Create Note")) {
                    if create(template, context, suppliedName.isEmpty ? nil : suppliedName) { dismiss() }
                    else { failed = true }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
    }
}
