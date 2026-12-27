import AppKit
import CloudtrayKit
import StorageKit
import SwiftUI
import UniformTypeIdentifiers

/// The items of a folder as icons, like Finder's icon view. `NSCollectionView` keeps only visible items alive, and the
/// owner drives it with the same `ObjectTableActions` as the list and the columns.
struct ObjectGrid: NSViewRepresentable {
    let rows: [ListingRow]
    /// Changes whenever `rows` change (unique across listings, see `ListingRevision`).
    let revision: Int
    let selection: Set<String>
    let actions: ObjectTableActions

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 112, height: 112)
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 10
        layout.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)

        let grid = ObjectGridView()
        grid.coordinator = context.coordinator
        grid.collectionViewLayout = layout
        grid.backgroundColors = [.clear]
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.register(ObjectGridItem.self, forItemWithIdentifier: ObjectGridItem.identifier)
        grid.dataSource = context.coordinator
        grid.delegate = context.coordinator
        grid.registerForDraggedTypes(DropContent.pasteboardTypes)
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.setDraggingSourceOperationMask([.copy, .move], forLocal: true)

        let scrollView = NSScrollView()
        scrollView.documentView = grid
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        context.coordinator.grid = grid
        context.coordinator.observeScrolling(scrollView)
        context.coordinator.reload()
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.parent
        coordinator.parent = self
        if previous.revision != revision {
            coordinator.reload()
        } else if previous.selection != selection {
            coordinator.applySelection()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var parent: ObjectGrid
        weak var grid: ObjectGridView?
        private var lastNearEndRequest = -1

        init(_ parent: ObjectGrid) {
            self.parent = parent
        }

        func row(at path: IndexPath?) -> ListingRow? {
            path.flatMap { parent.rows.indices.contains($0.item) ? parent.rows[$0.item] : nil }
        }

        private func rows(at paths: Set<IndexPath>) -> [ListingRow] { paths.sorted().compactMap { row(at: $0) } }

        var selectedRows: [ListingRow] { rows(at: grid?.selectionIndexPaths ?? []) }

        // MARK: Data

        func reload() {
            grid?.reloadData()
            lastNearEndRequest = -1
            applySelection()
        }

        /// Setting `selectionIndexPaths` does not call the delegate, so nothing is reported back as a user's choice.
        func applySelection() {
            guard let grid else { return }
            let paths = parent.selection.isEmpty ? [] : Set(parent.rows.indices.filter { parent.selection.contains(parent.rows[$0].id) }
                .map { IndexPath(item: $0, section: 0) })
            guard paths != grid.selectionIndexPaths else { return }
            grid.selectionIndexPaths = paths
            if let first = paths.min() { grid.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge) }
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { parent.rows.count }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: ObjectGridItem.identifier, for: indexPath)
            if let row = row(at: indexPath) { (item as? ObjectGridItem)?.show(row) }
            return item
        }

        // MARK: Selection and paging

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { reportSelection() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { reportSelection() }

        private func reportSelection() { parent.actions.selectionChanged(Set(selectedRows.map(\.id))) }

        func observeScrolling(_ scrollView: NSScrollView) {
            scrollView.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged(_:)), name: NSView.boundsDidChangeNotification,
                                                   object: scrollView.contentView)
        }

        @objc private func boundsChanged(_ notification: Notification) {
            guard let grid, !parent.rows.isEmpty, parent.rows.count != lastNearEndRequest,
                  grid.visibleRect.maxY >= grid.bounds.maxY - 2 * grid.visibleRect.height else { return }
            lastNearEndRequest = parent.rows.count
            parent.actions.nearEnd()
        }

        // MARK: Drag and drop

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
            row(at: indexPath).flatMap { parent.actions.dragWriter($0) }
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                            forItemsAt indexPaths: Set<IndexPath>) {
            parent.actions.dragBegan(rows(at: indexPaths))
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                            dragOperation operation: NSDragOperation) {
            DropContent.dragged = nil
        }

        /// The folder under the pointer. Found by position: AppKit proposes gaps between items, and items here have no order to drop into.
        private func folder(under info: any NSDraggingInfo) -> (path: IndexPath, key: String)? {
            guard let grid, let path = grid.indexPathForItem(at: grid.convert(info.draggingLocation, from: nil)),
                  let row = row(at: path), row.isFolder else { return nil }
            return (path, row.key)
        }

        func collectionView(_ collectionView: NSCollectionView, validateDrop info: any NSDraggingInfo,
                            proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            guard let content = DropContent(info.draggingPasteboard) else { return [] }
            let folder = folder(under: info)
            if let folder {
                proposedIndexPath.pointee = folder.path as NSIndexPath
                dropOperation.pointee = .on
            } else {
                proposedIndexPath.pointee = NSIndexPath(forItem: parent.rows.count, inSection: 0)
                dropOperation.pointee = .before
            }
            return parent.actions.dropOperation(content, folder?.key, info.wantsCopy)
        }

        func collectionView(_ collectionView: NSCollectionView, acceptDrop info: any NSDraggingInfo, indexPath: IndexPath,
                            dropOperation: NSCollectionView.DropOperation) -> Bool {
            guard let content = DropContent(info.draggingPasteboard) else { return false }
            parent.actions.drop(content, folder(under: info)?.key, info.wantsCopy)
            return true
        }
    }
}

final class ObjectGridView: NSCollectionView {
    weak var coordinator: ObjectGrid.Coordinator?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 2,
              let row = coordinator?.row(at: indexPathForItem(at: convert(event.locationInWindow, from: nil))) else { return }
        coordinator?.parent.actions.open(row)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let coordinator else { return nil }
        let path = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        guard let clicked = coordinator.row(at: path), let path else { return coordinator.parent.actions.menu([]) }
        return coordinator.parent.actions.menu(selectionIndexPaths.contains(path) ? coordinator.selectedRows : [clicked])
    }

    override func keyDown(with event: NSEvent) {
        guard let coordinator, let first = coordinator.selectedRows.first else { return super.keyDown(with: event) }
        let actions = coordinator.parent.actions
        switch event.keyCode {
        case 36, 76: actions.open(first) // Return, Enter
        case 49: if !first.isFolder { actions.quickLook(first) } // Space
        case 51 where event.modifierFlags.contains(.command), 117: actions.delete(coordinator.selectedRows) // ⌘⌫, forward delete
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) {
        let keys = coordinator?.selectedRows.map(\.key) ?? []
        if !keys.isEmpty { Pasteboard.copy(keys.joined(separator: "\n")) }
    }
}

/// One icon with its name below. The system's own icons for the file type are used, so files look as they do in Finder.
private final class ObjectGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("object")

    override func loadView() {
        let image = NSImageView()
        image.imageScaling = .scaleProportionallyUpOrDown
        image.unregisterDraggedTypes() // drops belong to the grid
        let field = NSTextField(wrappingLabelWithString: "")
        field.isSelectable = false
        field.font = .systemFont(ofSize: 12)
        field.alignment = .center
        field.maximumNumberOfLines = 2
        field.lineBreakMode = .byCharWrapping
        field.cell?.truncatesLastVisibleLine = true
        view = GridCell()
        for subview in [image, field] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            image.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            image.widthAnchor.constraint(equalToConstant: 64),
            image.heightAnchor.constraint(equalToConstant: 64),
            field.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 4),
            field.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            field.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
        ])
        imageView = image
        textField = field
    }

    func show(_ row: ListingRow) {
        let type = row.isFolder ? UTType.folder : ObjectPath.fileExtension(of: row.key).flatMap { UTType(filenameExtension: $0) } ?? .data
        imageView?.image = NSWorkspace.shared.icon(for: type)
        textField?.stringValue = row.name
        view.toolTip = row.isFolder ? row.name : "\(row.name)\n\(SizeFormat.bytes(row.size))"
        view.setAccessibilityLabel(row.name)
    }

    override var isSelected: Bool { didSet { updateHighlight() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { updateHighlight() } }

    private func updateHighlight() {
        let on = highlightState == .forSelection || highlightState == .asDropTarget || (isSelected && highlightState != .forDeselection)
        (view as? GridCell)?.isHighlighted = on
    }
}

private final class GridCell: NSView {
    var isHighlighted = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard isHighlighted else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}
