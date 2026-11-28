import Foundation
import Testing
@testable import KakeiMatchCore

struct ReconciliationHistoryGroupsTests {
    /// 履歴の1行。`statement` が nil のときは、明細が見つからない判断を表す。
    private struct Row: Equatable {
        var id: String
        var statement: KMStatementTransaction?
    }
    private func statement(_ id: String, _ date: String, _ provider: KMStatementProvider) -> KMStatementTransaction {
        .init(id: id, importId: "import", provider: provider, kind: .purchase, usedDate: KMDate(rawValue: date),
              merchant: "合成食堂", amountYen: 880, sourceFingerprint: id, duplicateOrdinal: 0)
    }
    private func row(_ id: String, _ date: String, _ provider: KMStatementProvider) -> Row {
        Row(id: id, statement: statement(id, date, provider))
    }
    /// 2か月（2026年11月・10月）× 2枚のカード（PayPayカード・楽天カード）。各一覧の順（一致は利用日の新しい順など）を
    /// そのまま保ったものとして、月もカードも入り混じる並びにしてある。
    private var twoMonthsTwoCards: [Row] {
        [
            row("nov-rakuten-1", "2026-11-20", .rakutenCard),
            row("nov-paypay-1", "2026-11-18", .paypayCard),
            row("oct-rakuten-1", "2026-10-30", .rakutenCard),
            row("nov-paypay-2", "2026-11-02", .paypayCard),
            row("oct-paypay-1", "2026-10-12", .paypayCard),
            row("oct-rakuten-2", "2026-10-01", .rakutenCard),
        ]
    }
    private func make(_ rows: [Row], by grouping: KMReconciliationHistoryGrouping) -> [KMReconciliationHistoryGroup<Row>] {
        KMReconciliationHistoryGroups.make(rows, statement: { $0.statement }, by: grouping)
    }

    @Test func monthAxisOrdersNewestMonthFirstAndKeepsInputOrderInsideGroups() {
        let groups = make(twoMonthsTwoCards, by: .month)
        #expect(groups.map(\.id) == ["month.2026-11", "month.2026-10"])
        #expect(groups.map(\.title) == ["2026年11月", "2026年10月"])
        #expect(groups[0].items.map(\.id) == ["nov-rakuten-1", "nov-paypay-1", "nov-paypay-2"])
        #expect(groups[1].items.map(\.id) == ["oct-rakuten-1", "oct-paypay-1", "oct-rakuten-2"])
    }

    @Test func providerAxisFollowsCardOrderAndKeepsInputOrderInsideGroups() {
        let groups = make(twoMonthsTwoCards, by: .provider)
        // PayPayカード → 楽天カード（入力で先に出るのは楽天カードだが、並びはカードの順で決まる）。
        #expect(groups.map(\.id) == ["provider.paypay_card", "provider.rakuten_card"])
        #expect(groups.map(\.title) == ["PayPayカード", "楽天カード"])
        #expect(groups[0].items.map(\.id) == ["nov-paypay-1", "nov-paypay-2", "oct-paypay-1"])
        #expect(groups[1].items.map(\.id) == ["nov-rakuten-1", "oct-rakuten-1", "oct-rakuten-2"])
    }

    @Test func providerOrderPutsPayPayBalanceLast() {
        let rows = [
            row("pay", "2026-10-01", .paypay), row("aeon", "2026-10-01", .aeonCard), row("rakuten", "2026-10-01", .rakutenCard),
            row("smbc", "2026-10-01", .smbcCard), row("card", "2026-10-01", .paypayCard),
        ]
        let groups = make(rows, by: .provider)
        #expect(groups.map(\.id) == ["provider.paypay_card", "provider.smbc_card", "provider.rakuten_card", "provider.aeon_card", "provider.paypay"])
        #expect(groups.map(\.title) == ["PayPayカード", "三井住友カード", "楽天カード", "イオンカード", "PayPay"])
        // どのカードも並びに入る（新しいカードを足したとき、黙って消えない）。
        #expect(Set(KMReconciliationHistoryGroups.providerOrder) == Set(KMStatementProvider.allCases))
    }

    @Test func monthAxisSortsAcrossYearAndTwoDigitMonthBoundaries() {
        let rows = [
            row("old", "2025-12-31", .paypayCard), row("sep", "2026-09-30", .paypayCard),
            row("jan", "2026-01-01", .paypayCard), row("oct", "2026-10-01", .paypayCard),
        ]
        #expect(make(rows, by: .month).map(\.title) == ["2026年10月", "2026年9月", "2026年1月", "2025年12月"])
    }

    @Test func itemsWithoutAStatementAreDropped() {
        let rows = [row("a", "2026-11-01", .paypayCard), Row(id: "missing", statement: nil), row("b", "2026-10-01", .paypayCard)]
        for grouping in KMReconciliationHistoryGrouping.allCases {
            let groups = make(rows, by: grouping)
            #expect(groups.flatMap(\.items).map(\.id).sorted() == ["a", "b"])
        }
        #expect(make([Row(id: "missing", statement: nil)], by: .month).isEmpty)
        #expect(make([], by: .provider).isEmpty)
    }

    @Test func singleGroupStaysOneGroupSoTheViewShowsNoGroupHeader() {
        let sameMonthSameCard = [row("a", "2026-10-09", .paypayCard), row("b", "2026-10-01", .paypayCard)]
        for grouping in KMReconciliationHistoryGrouping.allCases {
            let groups = make(sameMonthSameCard, by: grouping)
            #expect(groups.count == 1)
            #expect(groups[0].items.map(\.id) == ["a", "b"])
        }
        // 月は1つでもカードが2枚なら、カードの軸だけ2グループになる。
        let oneMonthTwoCards = [row("a", "2026-10-09", .paypayCard), row("b", "2026-10-01", .rakutenCard)]
        #expect(make(oneMonthTwoCards, by: .month).count == 1)
        #expect(make(oneMonthTwoCards, by: .provider).count == 2)
    }

    @Test func groupIdMatchesTheGroupsThatContainTheStatement() {
        let target = statement("oct-rakuten-1", "2026-10-30", .rakutenCard)
        #expect(KMReconciliationHistoryGroups.groupId(for: target, by: .month) == "month.2026-10")
        #expect(KMReconciliationHistoryGroups.groupId(for: target, by: .provider) == "provider.rakuten_card")
        for grouping in KMReconciliationHistoryGrouping.allCases {
            let id = KMReconciliationHistoryGroups.groupId(for: target, by: grouping)
            let containing = make(twoMonthsTwoCards, by: grouping).first { $0.items.contains { $0.id == "oct-rakuten-1" } }
            #expect(containing?.id == id)
        }
    }

    @Test func headerLabelsShowTheCountAndReadAloudWithoutTheDot() {
        let group = make(twoMonthsTwoCards, by: .month)[0]
        #expect(group.headerLabel == "2026年11月 · 3件")
        #expect(group.accessibilityLabel == "2026年11月、3件")
    }

    @Test func axisLabelsAndStoredValuesAreStable() {
        #expect(KMReconciliationHistoryGrouping.month.label == "月ごと")
        #expect(KMReconciliationHistoryGrouping.provider.label == "カードごと")
        // 端末に保存する値。変えると、保存済みの選択を読めなくなる。
        #expect(KMReconciliationHistoryGrouping.month.rawValue == "month")
        #expect(KMReconciliationHistoryGrouping.provider.rawValue == "provider")
        #expect(KMReconciliationHistoryGrouping(rawValue: "unknown") == nil)
    }
}
