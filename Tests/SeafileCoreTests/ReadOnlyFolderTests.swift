import Foundation
import Testing
@testable import SeafileCore

struct ReadOnlyFolderTests {
    actor Listing: HTTPTransport {
        var calls = 0
        var stock = false
        func omitUUID() { stock = true }
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            if let response = pong(request) { return response }
            #expect(request.method == "GET")
            calls += 1
            if request.url.query?.contains("Existing") == true {
                return HTTPResponse(status: 200, body: Data(#"{"dirent_list":[]}"#.utf8))
            }
            if stock {
                return HTTPResponse(status: 200, body: Data(#"{"dirent_list":[{"name":"Existing","type":"dir","id":"0000000000000000000000000000000000000000"}]}"#.utf8))
            }
            try await Task.sleep(for: .milliseconds(50))
            return HTTPResponse(status: 200, body: Data(#"{"dirent_list":[{"name":"Existing","type":"dir","id":"0000000000000000000000000000000000000000","dir_uuid":"11111111-2222-4333-8444-555555555555"}]}"#.utf8))
        }
    }

    let folder = LifecycleFixTests.record("/Existing", dir: true)
    let listing = Listing()

    func engine() async throws -> SyncEngine {
        let store = try StateStore(path: nil)
        try await store.saveLibraries([Library(id: repo, name: "Lib", type: "repo", permission: "r", encrypted: false)])
        try await store.save(upserts: [folder], deletes: [])
        let client = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: listing),
                                   transport: listing, accountToken: "x", retry: fast)
        return try await SyncEngine(client: client, store: store, deviceName: "Test")
    }

    func create(_ e: SyncEngine, _ template: String, importing: Bool = true) async throws -> ProviderItem {
        try await e.create(in: .library(repo), name: "Existing", isDirectory: true, stagedFile: nil,
                           mtime: nil, template: template, systemPackage: false, mayAlreadyExist: importing)
    }

    @Test func ordinaryCreateCannotClaimAnUnownedFolder() async throws {
        let e = try await engine()
        await #expect(throws: EngineError.self) { _ = try await create(e, "ordinary", importing: false) }
        #expect(await listing.calls == 0)
    }

    @Test func competingImportsShareOnlyTheListing() async throws {
        let e = try await engine()
        async let one = try? create(e, "one")
        async let two = try? create(e, "two")
        let results = await [one, two].compactMap { $0?.id }
        #expect(results == [folder.id])
        #expect(await listing.calls == 1)
    }

    @Test func replayRechecksServerWithoutImportFlag() async throws {
        let e = try await engine()
        let uuid = ServerFileID("11111111-2222-4333-8444-555555555555")!
        try await e.store.setServerIDs([(folder.id, repo, uuid)])
        let first = try await create(e, "first")
        #expect(first.id == folder.id && first.readOnly)
        let replay = try await create(e, "first", importing: false)
        #expect(replay.id == first.id)
        #expect(await listing.calls == 2)
        #expect(await e.recordedOwner(of: folder.id) == Owner(template: "first", kind: .adopted))
        await #expect(throws: EngineError.self) { _ = try await create(e, folder.id.raw) }
        await #expect(throws: EngineError.self) { _ = try await create(e, "other") }
        #expect(await listing.calls == 2)
    }

    @Test func stockListingOnlySufficesWithoutAKnownUUID() async throws {
        let e = try await engine()
        await listing.omitUUID()
        let first = try await create(e, "first")
        #expect(first.id == folder.id)
        let uuid = ServerFileID("11111111-2222-4333-8444-555555555555")!
        try await e.store.setServerIDs([(folder.id, repo, uuid)])
        await #expect(throws: EngineError.self) { _ = try await create(e, "first") }
    }

    @Test func replacedDirectoryIsNotAdopted() async throws {
        let e = try await engine()
        try await e.store.setServerIDs([(folder.id, repo, ServerFileID("aaaaaaaa-2222-4333-8444-555555555555")!)])
        await #expect(throws: EngineError.self) { _ = try await create(e, "first") }
        #expect(await e.recordedOwner(of: folder.id) == nil)
    }
}
