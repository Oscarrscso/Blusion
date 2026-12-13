import Features
import UserNotifications

/// Local notifications for finished downloads. Permission is requested from the first queued download, not at launch.
final class DownloadNotificationCenter: DownloadNotifications, @unchecked Sendable {
    func prepareForFirstDownload() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func noteFinishedDownload(id: UUID, title: String) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.userInfo = ["download": id.uuidString]
        let request = UNNotificationRequest(identifier: "download-\(id.uuidString)", content: content, trigger: nil)
        try? await center.add(request)
    }
}
