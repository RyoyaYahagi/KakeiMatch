import Foundation
import Testing
@testable import KakeiMatch

/// P0-4: 変更前のデータが1世代だけだと、復元を2回すると最初のデータが画面から戻せなくなる。
/// 復元のたびに押し出された世代を `older` に残し、どの世代も端末に残って戻せることを固定する。
@MainActor struct BackupGenerationTests {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 店名は英字を使わない。`saveManual` は Actual 同様に取込名を整形し、英冠詞の `a` は小文字のまま残すため、
    /// `…A店` は `…a店` で保存されて期待値と食い違う（B・C は大文字のまま残るので A だけが落ちる）。
    private func seed(_ store: KMSQLiteStore, payee: String, amountYen: Int) async throws {
        try await store.saveAccount(.init(id: "gen-cash", name: "合成現金", accountType: .cash))
        try await store.saveCategory(.init(id: "gen-food", name: "食費"))
        _ = try await store.saveManual(.init(kind: .expense, amountYen: amountYen, date: KMDate("2026-10-14"),
            payeeName: payee, categoryId: "gen-food", accountId: "gen-cash", memo: nil, importedId: "gen-\(payee)"))
    }

    private func payees(_ store: KMSQLiteStore) async throws -> Set<String> {
        Set(try await store.transactions(matching: .init(limit: nil)).compactMap(\.payeeName))
    }

    private func backup(in directory: URL, name: String, payee: String) async throws -> URL {
        let source = try KMSQLiteStore(directory: directory.appendingPathComponent(name))
        try await seed(source, payee: payee, amountYen: 100)
        return try await source.exportNativeBackup()
    }

    private func profileDirectories(_ directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter(\.hasDirectoryPath).map(\.lastPathComponent))
    }

    @Test func secondRestoreKeepsTheFirstHouseholdReachableAndOnDisk() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await backup(in: directory, name: "src-b", payee: "合成世代乙店")
        let second = try await backup(in: directory, name: "src-c", payee: "合成世代丙店")
        let targetDirectory = directory.appendingPathComponent("target")
        let target = try KMSQLiteStore(directory: targetDirectory)
        try await seed(target, payee: "合成世代甲店", amountYen: 100)
        let a = try target.profile().current

        try await target.importBackup(from: first)
        let b = try target.profile().current
        #expect(try target.profile().previous == a && target.profile().older == nil)
        #expect(!target.hasOlderProfile)

        try await target.importBackup(from: second)
        let pointer = try target.profile()
        // 以前は previous が B に上書きされ、A はどこからも指されなくなっていた。
        #expect(pointer.previous == b)
        #expect(pointer.older == [a])
        #expect(target.hasPreviousProfile && target.hasOlderProfile)
        #expect(try await payees(target) == ["合成世代丙店"])
        #expect(try profileDirectories(targetDirectory).isSuperset(of: [a, b, pointer.current].map(\.uuidString)))
    }

    @Test func everyRetainedGenerationCanBeVisitedWithoutDeletingAny() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await backup(in: directory, name: "src-b", payee: "合成世代乙店")
        let second = try await backup(in: directory, name: "src-c", payee: "合成世代丙店")
        let targetDirectory = directory.appendingPathComponent("target")
        let target = try KMSQLiteStore(directory: targetDirectory)
        try await seed(target, payee: "合成世代甲店", amountYen: 100)
        try await target.importBackup(from: first)
        try await target.importBackup(from: second)
        let directoriesBefore = try profileDirectories(targetDirectory)

        try await target.returnToPreviousProfile()
        #expect(try await payees(target) == ["合成世代乙店"])
        try await target.returnToOlderProfile()
        #expect(try await payees(target) == ["合成世代甲店"])
        // 戻すたびに、離れたデータは previous か older に入り、どれも消えない。
        let pointer = try target.profile()
        #expect(Set([pointer.current, pointer.previous].compactMap { $0 } + (pointer.older ?? [])).count == 3)
        try await target.returnToPreviousProfile()
        #expect(try await payees(target).count == 1)
        #expect(try profileDirectories(targetDirectory) == directoriesBefore)
    }

    @Test func returningToAnOlderGenerationWithNothingOlderIsRefused() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try KMSQLiteStore(directory: directory.appendingPathComponent("target"))
        try await seed(target, payee: "合成世代甲店", amountYen: 100)
        let pointerBefore = try target.profile()

        await #expect(throws: (any Error).self) { try await target.returnToOlderProfile() }
        #expect(try target.profile().current == pointerBefore.current)
        #expect(try await payees(target) == ["合成世代甲店"])
    }

    @Test func failedRestoreLeavesEveryRetainedGenerationUntouched() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await backup(in: directory, name: "src-b", payee: "合成世代乙店")
        let second = try await backup(in: directory, name: "src-c", payee: "合成世代丙店")
        let target = try KMSQLiteStore(directory: directory.appendingPathComponent("target"))
        try await seed(target, payee: "合成世代甲店", amountYen: 100)
        try await target.importBackup(from: first)
        try await target.importBackup(from: second)
        let before = try target.profile()

        var damaged = try Data(contentsOf: first)
        let sqlite = try #require(damaged.range(of: Data("SQLite format 3".utf8)))
        damaged[sqlite.lowerBound + 40] ^= 1
        let damagedURL = directory.appendingPathComponent("damaged.kmib")
        try damaged.write(to: damagedURL)
        let restored = await KMBackupModel().restore(from: damagedURL, repositories: KMRepositories(persistent: target), confirmed: true)

        #expect(!restored)
        let after = try target.profile()
        #expect(after.current == before.current && after.previous == before.previous && after.older == before.older)
    }

    @Test func pointerWrittenByAnEarlierBuildStillDecodes() throws {
        let current = UUID(), previous = UUID()
        let json = Data(#"{"current":"\#(current.uuidString)","previous":"\#(previous.uuidString)"}"#.utf8)
        let pointer = try KMJSON.decoder().decode(KMSQLiteStore.ProfilePointer.self, from: json)
        #expect(pointer.current == current && pointer.previous == previous && pointer.older == nil)
    }

    @Test func modelOffersTheOlderGenerationOnlyAfterTheSecondRestore() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await backup(in: directory, name: "src-b", payee: "合成世代乙店")
        let second = try await backup(in: directory, name: "src-c", payee: "合成世代丙店")
        let target = try KMSQLiteStore(directory: directory.appendingPathComponent("target"))
        try await seed(target, payee: "合成世代甲店", amountYen: 100)
        let repositories = KMRepositories(persistent: target)
        let model = KMBackupModel()
        await model.load(repositories)
        #expect(!model.canRestorePrevious && !model.canRestoreOlder)

        #expect(await model.restore(from: first, repositories: repositories, confirmed: true))
        #expect(model.canRestorePrevious && !model.canRestoreOlder)
        #expect(await model.restore(from: second, repositories: repositories, confirmed: true))
        #expect(model.canRestorePrevious && model.canRestoreOlder)

        #expect(await model.restoreOlder(repositories))
        #expect(model.previousStatus == KMBackupPresentation.olderRestored)
        #expect(try await payees(target) == ["合成世代甲店"])
        // 戻した後も、今離れたデータへ「変更前のデータに戻す」で行き来できる。
        #expect(model.canRestorePrevious)
    }

    @Test func restoreWithoutOlderGenerationReportsFailureAndChangesNothing() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try KMSQLiteStore(directory: directory.appendingPathComponent("target"))
        try await seed(target, payee: "合成世代甲店", amountYen: 100)
        let repositories = KMRepositories(persistent: target)
        let model = KMBackupModel()

        #expect(await !model.restoreOlder(repositories))
        #expect(model.previousStatus != nil && model.previousStatus != KMBackupPresentation.olderRestored)
        #expect(try await payees(target) == ["合成世代甲店"])
    }

    @Test func restoreConfirmationSaysWhereTheCurrentDataGoesWhenAPreviousOneExists() {
        #expect(KMBackupPresentation.restoreConfirm(hasPreviousProfile: false) == KMBackupPresentation.restoreConfirm)
        let message = KMBackupPresentation.restoreConfirm(hasPreviousProfile: true)
        #expect(message != KMBackupPresentation.restoreConfirm)
        // 今のデータ、今の「変更前」、それぞれの行き先が読み取れること。
        #expect(message.contains("変更前のデータ") && message.contains("さらに前のデータ"))
    }

    @Test func fourAndFiveGenerationsAreAllReachableWithoutDeletingAny() async throws {
        let labels = ["合成世代甲店", "合成世代乙店", "合成世代丙店", "合成世代丁店", "合成世代戊店"]
        for count in [4, 5] {
            let directory = try temporary()
            defer { try? FileManager.default.removeItem(at: directory) }
            let targetDirectory = directory.appendingPathComponent("target")
            let target = try KMSQLiteStore(directory: targetDirectory)
            try await seed(target, payee: labels[0], amountYen: 100)
            var expectedIDs: Set<UUID> = [try target.profile().current]

            for index in 1..<count {
                let archive = try await backup(in: directory, name: "src-\(count)-\(index)", payee: labels[index])
                try await target.importBackup(from: archive)
                expectedIDs.insert(try target.profile().current)
            }
            let directoriesBefore = try profileDirectories(targetDirectory)
            #expect(expectedIDs.count == count)

            var visited: Set<String> = [try await payees(target).first ?? ""]
            for _ in 0..<count {
                try await target.returnToOlderProfile()
                let payee = try #require(try await payees(target).first)
                visited.insert(payee)
                let pointer = try target.profile()
                let retained = Set([pointer.current, pointer.previous].compactMap { $0 } + (pointer.older ?? []))
                #expect(retained == expectedIDs)
            }
            #expect(visited == Set(labels.prefix(count)))
            #expect(try profileDirectories(targetDirectory) == directoriesBefore)
        }
    }

    @Test func generationListIncludesTimestampsAndCountsAndDirectSwitchKeepsAllGenerations() async throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try KMSQLiteStore(directory: directory.appendingPathComponent("target"))
        try await seed(target, payee: "合成世代甲店", amountYen: 100)
        let genA = try target.profile().current

        let second = try await backup(in: directory, name: "src-b", payee: "合成世代乙店")
        let third = try await backup(in: directory, name: "src-c", payee: "合成世代丙店")
        try await target.importBackup(from: second)
        try await target.importBackup(from: third)

        let model = KMBackupModel()
        let repos = KMRepositories(persistent: target)
        await model.load(repos)
        #expect(model.generations.count == 3)
        #expect(model.switchableGenerations.count == 2)
        let targetA = try #require(model.switchableGenerations.first { $0.id == genA })
        #expect(targetA.transactionCount == 1)
        #expect(targetA.lastUpdatedAt != nil)
        let confirmText = KMBackupPresentation.switchConfirm(to: targetA)
        #expect(confirmText.contains(KMBackupPresentation.generationTimestampText(targetA.lastUpdatedAt)))
        #expect(confirmText.contains("取引 1件"))

        #expect(await model.switchGeneration(id: genA, repositories: repos))
        #expect(try await payees(target) == ["合成世代甲店"])
        #expect(model.generations.count == 3)
        #expect(model.switchableGenerations.count == 2)
    }
}
