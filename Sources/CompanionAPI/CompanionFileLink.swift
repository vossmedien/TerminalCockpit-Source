import Foundation

public enum CompanionFileLink {
    /// Decode once and reject parent traversal before any filesystem lookup. Web links stay external.
    public static func path(of link: String) -> String? {
        guard let parts = URLComponents(string: link),
              parts.scheme == nil || parts.scheme?.lowercased() == "file",
              parts.host == nil || parts.host == "" || parts.host == "localhost",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil,
              let path = parts.percentEncodedPath.removingPercentEncoding, !path.isEmpty,
              !path.contains("\\"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !path.split(separator: "/").contains("..") else { return nil }
        return path
    }

    public static func isLocal(_ url: URL) -> Bool {
        url.scheme == nil || url.scheme?.lowercased() == "file"
    }

    public static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "log", "csv", "tsv", "json", "yaml", "yml", "toml", "xml",
        "swift", "c", "cpp", "h", "m", "mm", "js", "ts", "css", "py", "sh",
    ]
    public static let allowedExtensions = textExtensions.union([
        "pdf", "png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "rtf", "zip",
    ])
}
