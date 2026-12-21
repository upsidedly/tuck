/// Accessibility identifiers are optional and may be shared by sibling items.
/// Keep the first cache key compatible with existing single-icon snapshots.
public enum MenuItemIdentity {
    public static func keys(owner: String, identifiers: [String]) -> [String] {
        var used = Set<String>()
        return identifiers.enumerated().map { index, identifier in
            let base = owner + "|" + (identifier.isEmpty ? "item-\(index)" : identifier)
            var key = base
            var suffix = 1
            while !used.insert(key).inserted {
                key = "\(base)|\(suffix)"
                suffix += 1
            }
            return key
        }
    }

    public static func selection(keys: [String], labels: [String], key: String?, label: String?) -> Int? {
        guard !keys.isEmpty, keys.count == labels.count else { return nil }
        if let label {
            let matches = labels.indices.filter { labels[$0] == label }
            if matches.count == 1 { return matches.first }
        }
        if let key, let index = keys.firstIndex(of: key) { return index }
        return keys.count == 1 || key == nil ? 0 : nil
    }
}
