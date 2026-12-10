#if KM_PERSONAL
import Testing
@testable import KakeiMatch

struct MuseExportBackupNoticeTests {
    @Test func noticeSaysExportCannotRestoreAndMentionsOriginalPhotos() {
        let notice = KMMuseExportPresentation.backupNotice
        #expect(notice.contains("バックアップ復元には使えません"))
        #expect(notice.contains("原本写真"))
        #expect(notice.contains("バックアップと復元"))
    }
}
#endif
