import Foundation

enum Storage {
    static var folder: URL {
        // Video lưu ở Desktop/Hang Studio (chị chọn 25/12)
        let u = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hang Studio", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static var snapshots: URL {
        let u = folder.appendingPathComponent("Anh chup", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f.string(from: Date())
    }

    static func newVideoURL() -> URL { uniquify(folder.appendingPathComponent(stamp() + ".mp4")) }
    static func newSnapshotURL() -> URL { uniquify(snapshots.appendingPathComponent(stamp() + ".png")) }

    private static func uniquify(_ url: URL) -> URL {
        var u = url
        var i = 2
        while FileManager.default.fileExists(atPath: u.path) {
            u = url.deletingLastPathComponent()
                .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-\(i)")
                .appendingPathExtension(url.pathExtension)
            i += 1
        }
        return u
    }

    static func videos() -> [URL] {
        let keys: [URLResourceKey] = [.creationDateKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        return items.filter { $0.pathExtension.lowercased() == "mp4" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return da > db
            }
    }
}

/// Nhật ký chẩn đoán: ~/Library/Logs/HangStudio.log
enum Log {
    private static let q = DispatchQueue(label: "hang.log")
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/HangStudio.log")
    static func write(_ s: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard))  \(s)\n"
        q.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
            } else {
                try? line.data(using: .utf8)!.write(to: url)
            }
        }
    }
}
