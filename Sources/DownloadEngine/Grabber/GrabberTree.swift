import Foundation

/// A folder tree of addresses (site, then folders, then the file or page), for the grabber's Folders and Site Map views.
public struct GrabberTreeNode: Identifiable, Hashable, Sendable {
    /// The folder's path ("example.com/docs/"), or the item's id for a leaf.
    public var id: String
    public var name: String
    /// The file's or page's id, for a leaf.
    public var itemID: String?
    /// Nil for a leaf, so an outline shows no disclosure triangle.
    public var children: [GrabberTreeNode]?
    /// Every item id under this node (itself, for a leaf).
    public var itemIDs: [String]
}

public enum GrabberTree {
    /// Builds the tree: one top node per site, folders in path order, folders before items, each sorted by name.
    public static func build(_ items: [(id: String, url: URL)]) -> [GrabberTreeNode] {
        let root = Folder(path: "", name: "")
        for item in items {
            var host = item.url.host ?? "?"
            if let port = item.url.port { host += ":\(port)" }
            var parts = item.url.path.split(separator: "/", omittingEmptySubsequences: true).map { String($0).removingPercentEncoding ?? String($0) }
            var leaf: String
            if item.url.hasDirectoryPath || parts.isEmpty {
                leaf = "/"
            } else {
                leaf = parts.removeLast()
            }
            if let query = item.url.query, !query.isEmpty { leaf += "?" + (query.removingPercentEncoding ?? query) }
            var folder = root.child(host)
            for part in parts { folder = folder.child(part) }
            folder.items.append((item.id, leaf))
        }
        return root.nodes()
    }

    private final class Folder {
        let path: String
        let name: String
        var folders: [String: Folder] = [:]
        var items: [(id: String, name: String)] = []
        init(path: String, name: String) { self.path = path; self.name = name }

        func child(_ name: String) -> Folder {
            if let f = folders[name] { return f }
            let f = Folder(path: path + name + "/", name: name)
            folders[name] = f
            return f
        }

        func nodes() -> [GrabberTreeNode] {
            let subfolders = folders.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { f -> GrabberTreeNode in
                let children = f.nodes()
                return GrabberTreeNode(id: f.path, name: f.name, itemID: nil, children: children, itemIDs: children.flatMap(\.itemIDs))
            }
            let leaves = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map {
                GrabberTreeNode(id: $0.id, name: $0.name, itemID: $0.id, children: nil, itemIDs: [$0.id])
            }
            return subfolders + leaves
        }
    }
}
