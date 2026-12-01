import CloudKit
import Foundation
import SwiftData
import Testing
@testable import Stirling_Money

/// Merging same-named categories, and what happens to the data when the iCloud account changes.
@MainActor
struct AccountAndMergeTests {
    // MARK: Merging categories

    @Test func mergesSameNamedCategoriesIntoTheOldest() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let book = Book(name: "Home")
        context.insert(book)
        let checking = Account(name: "Checking")
        context.insert(checking)
        checking.book = book

        // Two devices each made "Groceries"; this device's is newer.
        let older = Stirling_Money.Category(name: "Groceries")
        older.createdAt = day(2026, 1, 1)
        let newer = Stirling_Money.Category(name: " groceries ")
        newer.createdAt = day(2026, 2, 1)
        for category in [older, newer] {
            context.insert(category)
            category.book = book
        }
        let fromOlder = Ledger.addTransaction(.withdrawal, amount: 10, to: checking, payee: "A", category: older, in: context)
        let fromNewer = Ledger.addTransaction(.withdrawal, amount: 20, to: checking, payee: "B", category: newer, in: context)
        let budget = Budget(name: "Food", amount: 300)
        context.insert(budget)
        budget.book = book
        budget.category = newer
        var draft = RecurringDraft(account: checking, now: day(2026, 11, 1), calendar: utc)
        draft.payee = "Market"
        draft.amountText = "40"
        draft.category = newer
        let rule = try #require(draft.save(in: context, now: day(2026, 11, 1), calendar: utc))
        try context.save()

        #expect(try CategoryMerger.mergeDuplicates(in: context) == 1)
        try context.save()

        #expect(try context.fetchCount(FetchDescriptor<Stirling_Money.Category>()) == 1)
        #expect(fromOlder.category === older && fromNewer.category === older)
        #expect(budget.category === older, "the budget moves instead of being deleted with its category")
        #expect(rule.category === older)
    }

    @Test func booksKeepTheirOwnCategoriesOfTheSameName() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        for name in ["Home", "Personal"] {
            let book = Book(name: name)
            context.insert(book)
            _ = try Ledger.category(named: "Food", book: book, in: context)
        }
        #expect(try CategoryMerger.mergeDuplicates(in: context) == 0)
    }

    @Test func viewOnlyBooksAreLeftToTheirOwner() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let book = Book(name: "Parents")
        book.canEdit = false
        context.insert(book)
        for _ in 0 ..< 2 {
            let category = Stirling_Money.Category(name: "Gifts")
            context.insert(category)
            category.book = book
        }
        #expect(try CategoryMerger.mergeDuplicates(in: context) == 0)
    }

    @Test func everyDevicePicksTheSameKeeper() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let book = Book(name: "Home")
        context.insert(book)
        // Same time, same spelling: the syncID decides.
        let second = Stirling_Money.Category(name: "Food")
        second.syncID = "b"
        let first = Stirling_Money.Category(name: "Food")
        first.syncID = "a"
        for category in [second, first] {
            category.createdAt = day(2026, 1, 1)
            context.insert(category)
            category.book = book
        }
        try CategoryMerger.mergeDuplicates(in: context)
        try context.save()
        #expect(try context.fetch(FetchDescriptor<Stirling_Money.Category>()).map(\.syncID) == ["a"])
    }

    @Test func aFormHoldingAMergedCategorySavesTheSurvivor() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let book = Book(name: "Home")
        context.insert(book)
        let checking = Account(name: "Checking")
        context.insert(checking)
        checking.book = book
        let mine = try #require(try Ledger.category(named: "AAA", book: book, in: context))
        try context.save()

        // The form picks this device's new "AAA"…
        var draft = TransactionDraft(account: checking)
        draft.amountText = "1.50"
        draft.payee = "Test Sim"
        draft.category = mine

        // …while another device's older "AAA" arrives and the merge removes this one.
        let theirs = Stirling_Money.Category(name: "AAA")
        theirs.createdAt = mine.createdAt.addingTimeInterval(-60)
        context.insert(theirs)
        theirs.book = book
        try CategoryMerger.mergeDuplicates(in: context)
        try context.save()

        let saved = try #require(Ledger.save(draft, in: checking, context: context))
        #expect(saved.category === theirs, "not the deleted category, and not none")

        var budget = BudgetDraft()
        budget.name = "AAA"
        budget.amountText = "10"
        budget.category = mine
        #expect(budget.save(book: book, in: context)?.category === theirs)
    }

    @Test func twoDevicesMakingTheSameCategoryEndWithOne() throws {
        let server = FakeServer()
        let phone = try Device()
        let mac = try Device()
        let book = Book(name: "Home")
        phone.context.insert(book)
        let checking = Account(name: "Checking", initialBalance: 100)
        phone.context.insert(checking)
        checking.book = book
        try phone.context.save()
        try phone.send(to: server)
        try mac.fetch(from: server)

        // Each device makes "Food" before hearing from the other, with a purchase in it.
        for device in [phone, mac] {
            let account = try #require(try device.accounts().first)
            let food = try Ledger.category(named: "Food", book: account.book, in: device.context)
            Ledger.addTransaction(.withdrawal, amount: 5, to: account, payee: "Grocer", category: food, in: device.context)
            try device.context.save()
        }
        try phone.send(to: server)
        try mac.send(to: server)
        try phone.fetch(from: server)
        try mac.fetch(from: server)
        // The merges go up and come back.
        try phone.send(to: server)
        try mac.send(to: server)
        try phone.fetch(from: server)
        try mac.fetch(from: server)

        #expect(server.records(ofType: Stirling_Money.Category.recordType).count == 1)
        for device in [phone, mac] {
            let categories = try device.context.fetch(FetchDescriptor<Stirling_Money.Category>())
            #expect(categories.count == 1)
            #expect(categories.first?.transactions?.count == 2, "both purchases end up in the kept Food")
        }
    }

    // MARK: A device's first sync

    @Test func aNewDevicesEmptyBookGoesWhenICloudHasTheUsersBooks() throws {
        let server = FakeServer()
        let phone = try Device()
        let home = Book(name: "Home")
        phone.context.insert(home)
        try phone.context.save()
        try phone.send(to: server)

        // A fresh install: "My Book" made at launch, then the first download brings "Home".
        let newDevice = try Device()
        let placeholder = try Books.prepare(in: newDevice.context)
        _ = try newDevice.processor.localChanges()
        try newDevice.fetch(from: server)

        #expect(try newDevice.processor.removeEmptyPlaceholderBooks() == 1)
        #expect(try newDevice.context.fetch(FetchDescriptor<Book>()).map(\.name) == ["Home"])
        #expect(try newDevice.processor.unsentChanges().isEmpty, "Home is already in iCloud")
        #expect(try newDevice.processor.localChanges().isEmpty, "the placeholder was never sent, so nothing to delete")
        _ = placeholder
    }

    @Test func aBookWithSomethingInItIsKept() throws {
        let server = FakeServer()
        let phone = try Device()
        phone.context.insert(Book(name: "Home"))
        try phone.context.save()
        try phone.send(to: server)

        let newDevice = try Device()
        let mine = try Books.prepare(in: newDevice.context)
        let wallet = Account(name: "Wallet")
        newDevice.context.insert(wallet)
        wallet.book = mine
        try newDevice.context.save()
        try newDevice.fetch(from: server)

        #expect(try newDevice.processor.removeEmptyPlaceholderBooks() == 0)
        let unsent = try newDevice.processor.unsentChanges()
        #expect(unsent.contains(.saveZone(mine.zoneID)))
        #expect(unsent.contains(.saveRecord(CKRecord.ID(recordName: wallet.syncID, zoneID: mine.zoneID))))
    }

    @Test func withNothingInICloudTheFirstBookStays() throws {
        let device = try Device()
        let mine = try Books.prepare(in: device.context)
        #expect(try device.processor.removeEmptyPlaceholderBooks() == 0)
        #expect(try device.processor.unsentChanges().contains(.saveZone(mine.zoneID)))
    }

    // MARK: Refused saves

    @Test func aRecordTheServerRefusedIsSentAgain() throws {
        let server = FakeServer()
        let mac = try Device()
        let book = Book(name: "Home")
        mac.context.insert(book)
        let checking = Account(name: "Checking")
        mac.context.insert(checking)
        checking.book = book
        try mac.context.save()
        try mac.send(to: server)

        // Production refused the save (a field missing from its schema): the engine drops it from its queue.
        let rent = Ledger.addTransaction(.withdrawal, amount: 900, to: checking, payee: "Rent", in: mac.context)
        try mac.context.save()
        let rentID = CKRecord.ID(recordName: rent.syncID, zoneID: book.zoneID)
        #expect(try mac.processor.localChanges() == [.saveRecord(rentID)])
        let refused = try #require(try mac.processor.record(for: rentID))
        #expect(try mac.processor.didFail(refused, error: CKError(.invalidArguments)).isEmpty)

        // Once the schema is fixed, launch or Sync Now queues it again.
        #expect(try mac.processor.unsentChanges(includingSharedBooks: true) == [.saveRecord(rentID)])
        mac.queue([.saveRecord(rentID)])
        try mac.send(to: server)
        #expect(server.records[rentID] != nil)
        #expect(try mac.processor.unsentChanges(includingSharedBooks: true).isEmpty)
    }

    @Test func recordsMadeInAnEditableSharedBookAreResentButNotItsZone() throws {
        let device = try Device()
        let ownersZone = CKRecordZone.ID(zoneName: Book.zonePrefix + "household", ownerName: "_owner")
        try device.processor.applyFetched([CKShare(recordZoneID: ownersZone)], deletions: [])
        let book = try #require(try device.context.fetch(FetchDescriptor<Book>()).first)
        let wallet = Account(name: "Wallet")
        device.context.insert(wallet)
        wallet.book = book
        try device.context.save()
        _ = try device.processor.localChanges()

        #expect(try device.processor.unsentChanges().isEmpty, "a first sync uploads only the user's own books")
        #expect(try device.processor.unsentChanges(includingSharedBooks: true)
            == [.saveRecord(CKRecord.ID(recordName: wallet.syncID, zoneID: ownersZone))])

        book.canEdit = false
        try device.context.save()
        #expect(try device.processor.unsentChanges(includingSharedBooks: true).isEmpty, "CloudKit would refuse them")
    }

    // MARK: Account changes

    @Test func signingOutRemovesOnlyBooksOthersShared() throws {
        let device = try Device()
        let own = Book(name: "Personal")
        device.context.insert(own)
        try device.context.save()
        let ownersZone = CKRecordZone.ID(zoneName: Book.zonePrefix + "household", ownerName: "_owner")
        try device.processor.applyFetched([CKShare(recordZoneID: ownersZone)], deletions: [])
        _ = try device.processor.localChanges()

        try device.processor.removeSharedBooks()
        #expect(try device.context.fetch(FetchDescriptor<Book>()).map(\.name) == ["Personal"])
        #expect(try device.processor.localChanges().isEmpty, "removing them here isn't leaving")
    }

    @Test func aNewAccountStartsFromNoSyncState() throws {
        let server = FakeServer()
        let device = try Device()
        let book = Book(name: "Personal")
        device.context.insert(book)
        let checking = Account(name: "Checking")
        device.context.insert(checking)
        checking.book = book
        try device.context.save()
        try device.send(to: server)
        #expect(checking.ckSystemFields != nil && book.ckSystemFields != nil)

        try device.processor.forgetSyncState()
        #expect(checking.ckSystemFields == nil && checking.ckSyncedValues == nil)
        #expect(book.ckSystemFields == nil)
        #expect(try device.processor.localChanges().isEmpty, "forgetting isn't a change to send")
        // Uploading to the new account then sends everything as new records.
        #expect(try device.processor.allChanges().contains(.saveZone(book.zoneID)))
    }

    @Test func removingOwnBooksSendsNothing() throws {
        let device = try Device()
        let book = Book(name: "Personal")
        device.context.insert(book)
        try device.context.save()
        _ = try device.processor.localChanges()

        try device.processor.removeOwnBooks()
        #expect(try device.context.fetchCount(FetchDescriptor<Book>()) == 0)
        #expect(try device.processor.localChanges().isEmpty, "they stay in the old account's iCloud")
    }
}
