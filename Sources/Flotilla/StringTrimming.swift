import Foundation

/// Shared text-normalization used everywhere the app treats a blank string as "absent": label
/// resolution (LabelResolver), lane metadata (MetadataStore), and cell rendering (GridCellView).
/// One definition so the trimming set + empty→nil rule can never drift between call sites.
extension String {
    /// Trimmed of surrounding whitespace/newlines; `nil` if the result is empty.
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension Optional where Wrapped == String {
    /// Trimmed of surrounding whitespace/newlines; `nil` if the value is nil or empty after trimming.
    var trimmedNonEmpty: String? { self?.trimmedNonEmpty }
}
