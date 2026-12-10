#if KM_PERSONAL
import Testing
@testable import KakeiMatch

struct MuseExportYearLabelTests {
    /// A year is not an amount: Text interpolation of an Int would show "2,026年".
    @Test func yearLabelHasNoGroupingSeparator() {
        #expect(KMMuseExportPresentation.yearLabel(2026) == "2026年")
        #expect(KMMuseExportPresentation.yearLabel(1999) == "1999年")
    }
}
#endif
