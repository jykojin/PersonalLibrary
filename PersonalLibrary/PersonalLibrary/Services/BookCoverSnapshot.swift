import SwiftData
import SwiftUI

/// 列表、详情和编辑页使用同一份书目封面来源。
struct BookCoverSnapshot: Hashable, Sendable {
    let id: PersistentIdentifier
    let title: String
    let author: String
    let isbn: String?
    let doubanURL: String?
    let coverImageURL: String?
    let data: Data?
    let isArchived: Bool

    init(_ book: Book) {
        id = book.persistentModelID
        title = book.title
        author = book.author
        isbn = book.isbn
        doubanURL = book.doubanURL
        coverImageURL = book.coverImageURL
        data = book.coverImageData
        isArchived = book.isArchived
    }

    @MainActor
    static func read(for book: Book) async -> Self? {
        guard !book.isDeleted else { return nil }
        guard !book.hasChanges, let container = book.modelContext?.container else {
            return Self(book)
        }
        let id = book.persistentModelID
        return await Task.detached(priority: .utility) {
            let context = ModelContext(container)
            var request = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
            request.fetchLimit = 1
            return (try? context.fetch(request).first).map(Self.init)
        }.value
    }

    var hasLocalCover: Bool {
        data.map(CoverImageProcessor.isUsableStoredCover) ?? false
    }

    var identity: BookDraft.Identity {
        BookDraft.Identity(title: title, author: author, isbn: isbn ?? "")
    }

    var image: UIImage? {
        if let cached = CoverImageCache.shared.image(for: id, version: self) { return cached }
        guard hasLocalCover, let data else { return nil }
        return UIImage(data: data)
    }

    var displayData: Data? {
        if hasLocalCover { return data }
        return CoverImageCache.shared.image(for: id, version: self)?.jpegData(compressionQuality: 0.85)
    }

    func cache(_ image: UIImage) { CoverImageCache.shared.set(image, for: id, version: self) }

    @MainActor
    func download(for book: Book, matching requested: BookDraft.Identity? = nil,
                  using service: CoverFetchService = .shared) async -> Data? {
        await lookupCover(for: book, matching: requested, using: service).imageData
    }

    @MainActor
    func lookupCover(for book: Book, matching requested: BookDraft.Identity? = nil,
                     using service: CoverFetchService = .shared) async -> CatalogCoverLookupResult {
        guard !isArchived, !Task.isCancelled, await Self.read(for: book) == self else { return .cancelled }
        let target = requested ?? identity
        let useStoredLinks = target == identity
        let result = await EnrichmentRequestEligibility.$current.withValue({ @MainActor in
            await Self.read(for: book) == self
        }) {
            await service.lookupCover(
                coverImageURL: useStoredLinks ? coverImageURL : nil, isbn: target.isbn,
                doubanURL: useStoredLinks ? doubanURL : nil, title: target.title, author: target.author
            )
        }
        guard !Task.isCancelled, await Self.read(for: book) == self, !Task.isCancelled else { return .cancelled }
        return result
    }
}

extension View {
    func onBookCoverChange(_ book: Book, perform action: @escaping () -> Void) -> some View {
        modifier(BookCoverChanges(book: book, action: action))
    }
}

private struct BookCoverChanges: ViewModifier {
    let book: Book
    let action: () -> Void
    @State private var previous: BookCoverSnapshot?
    @State private var saveRevision = 0

    func body(content: Content) -> some View {
        let current = BookCoverSnapshot(book)
        let id = current.id
        let saves = NotificationCenter.default.publisher(for: ModelContext.didSave)
            .filter { notification in
                let info = notification.userInfo ?? [:]
                if info[ModelContext.NotificationKey.invalidatedAllIdentifiers.rawValue] as? Bool == true { return true }
                let keys: [ModelContext.NotificationKey] = [.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers]
                return keys.contains { (info[$0.rawValue] as? [PersistentIdentifier])?.contains(id) == true }
            }
            .map { _ in () }
            .receive(on: RunLoop.main)
        return content
            .onAppear { previous = current }
            .onChange(of: current) { _, snapshot in notifyIfChanged(snapshot) }
            .onReceive(saves) { saveRevision += 1 }
            .task(id: saveRevision) {
                guard saveRevision > 0 else { return }
                let snapshot = await BookCoverSnapshot.read(for: book)
                if !Task.isCancelled { notifyIfChanged(snapshot) }
            }
    }

    private func notifyIfChanged(_ snapshot: BookCoverSnapshot?) {
        guard snapshot != previous else { return }
        previous = snapshot
        action()
    }
}
