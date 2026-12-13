import Foundation
import StremioKit

/// Told when a download is queued and when its file is ready. The app asks for notification permission on the first queue,
/// and posts the finished download later, including from a background session.
public protocol DownloadNotifications: Sendable {
    func prepareForFirstDownload() async
    func noteFinishedDownload(id: UUID, title: String) async
}

public enum DownloadFinishCopy {
    /// The name shown on the finished-download notification. A missing title still has a short label.
    public static func title(of request: StreamRequest) -> String {
        let name = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Download" : name
    }
}
