import TVServices

/// tvOS Top Shelf: continue-watching items published by the app into
/// the shared App Group container (see TopShelfShared). Selecting an
/// item deep-links into Wamda at that title's detail page.
///
/// Signing caveat: App Groups must survive Signulous re-signing for
/// the extension to see the app's data. If the group container is
/// unavailable, loadItems() returns [] and the Top Shelf is empty —
/// the app itself is unaffected. See SPEC.md.
@objc(TopShelfProvider)
final class TopShelfProvider: TVTopShelfContentProvider {

    override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        let items = TopShelfShared.loadItems()
        guard !items.isEmpty else { return nil }

        let shelfItems: [TVTopShelfSectionedItem] = items.compactMap {
            item in
            guard let url = item.deepLinkURL else { return nil }
            let shelfItem = TVTopShelfSectionedItem(identifier: item.id)
            shelfItem.title = item.name
            shelfItem.imageShape = .poster
            if let poster = item.poster,
               let imageURL = URL(string: poster) {
                shelfItem.setImageURL(imageURL, for: .screenScale1x)
                shelfItem.setImageURL(imageURL, for: .screenScale2x)
            }
            shelfItem.displayAction = TVTopShelfAction(url: url)
            shelfItem.playAction = TVTopShelfAction(url: url)
            return shelfItem
        }
        guard !shelfItems.isEmpty else { return nil }

        let section = TVTopShelfItemCollection(items: shelfItems)
        section.title = "أكمل المشاهدة"
        return TVTopShelfSectionedContent(sections: [section])
    }
}
