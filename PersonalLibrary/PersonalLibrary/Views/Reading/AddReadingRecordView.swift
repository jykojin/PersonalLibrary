import SwiftUI
import SwiftData

struct AddReadingRecordView: View {
    let session: BookDetailSession
    private var book: Book { session.book }
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var startPage: String = ""
    @State private var endPage: String = ""
    @State private var durationMinutes: String = ""
    @State private var note: String = ""
    @State private var date = Date()
    @State private var saveError: String?
    @State private var didSave = false

    var body: some View {
        NavigationStack {
            Form {
                Section("阅读页码") {
                    TextField("起始页", text: $startPage)
                        .keyboardType(.numberPad)
                    TextField("结束页", text: $endPage)
                        .keyboardType(.numberPad)
                }

                Section("阅读时间") {
                    DatePicker("日期", selection: $date, displayedComponents: .date)
                    TextField("阅读时长（分钟）", text: $durationMinutes)
                        .keyboardType(.numberPad)
                }

                Section("笔记（可选）") {
                    TextEditor(text: $note)
                        .frame(minHeight: 80)
                }
            }
            .navigationTitle("记录阅读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveRecord() }
                        .disabled(entry?.isValid(totalPages: book.totalPages) != true || didSave)
                }
            }
            .alert("阅读记录保存失败", isPresented: Binding(
                get: { saveError != nil }, set: { if !$0 { saveError = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
            .onAppear {
                if startPage.isEmpty { startPage = "\(book.currentPage)" }
            }
        }
    }

    private var entry: ReadingRecordEntry? {
        guard let start = Int(startPage), let end = Int(endPage),
              let minutes = durationMinutes.isEmpty ? 0 : Int(durationMinutes) else { return nil }
        return ReadingRecordEntry(date: date, startPage: start, endPage: end,
                                  durationMinutes: minutes, note: note.isEmpty ? nil : note)
    }

    private func saveRecord() {
        guard !didSave, let entry else { return }
        do {
            try session.save(record: entry, in: modelContext.container)
        } catch {
            saveError = error.localizedDescription
            return
        }
        didSave = true
        dismiss()
    }
}
