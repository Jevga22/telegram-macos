@testable import ClientApp
import ClientUploads
import Foundation
import ImageDecodeIsolated
import LoomCore
import PlatformServices
import Postbox
import SwiftSignalKit
import TelegramCore
import XCTest

final class ClientSendWindowTests: XCTestCase {
    private let mira = ClientSample.people[0].peer.id, tomas = ClientSample.people[1].peer.id

    private let gate = DispatchGroup()

    override func setUp() {
        let helpers = HeadlessIsolatedHelpers(), gate = gate
        helpers.handle(IsolatedHelper.imageDecode.name) { request, reply in
            guard request.operation == .photoEncode, let photo = EncodedPhoto(width: 1280, height: 720, jpeg: Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 0xFF, 0xD9])) else { return reply(.failure(.unsupportedInput)) }
            gate.notify(queue: .global()) { reply(.reply(photo.encode())) }
        }
        Platform.install(Platform.headless(isolatedHelpers: helpers))
    }

    override func tearDown() { Platform.install(Platform.headless()) }

    private func start() throws -> SampleApp {
        let sample = try SampleApp(self, opensSettings: false)
        try sample.settle("chats") { sample.chats.contains(self.mira) }
        try open(mira, sample)
        return sample
    }

    private func open(_ peer: PeerId, _ sample: SampleApp) throws {
        sample.app.main?.open(PeerAndThreadId(peerId: peer, threadId: nil))
        try sample.settle("the chat") { sample.history?.peerId == peer && sample.history?.isLoading == false && sample.shows("draft") }
    }

    private func file(_ name: String) -> URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../app/assets/sample/\(name)").standardized }

    private func drop(_ names: [String], _ sample: SampleApp) throws {
        XCTAssertEqual(sample.app.window?.emitted?("dropped", [.list(names.map { .string(file($0).path) })]), true)
        try ready(names, sample)
    }

    private func ready(_ names: [String], _ sample: SampleApp) throws {
        try sample.settle("the window") { self.names(sample) == names && self.session(sample)["isPreparing"] == false }
        sample.draw(3)
    }

    private func screen(_ sample: SampleApp) -> Screen? { sample.app.main?.sending?.screen }
    private func session(_ sample: SampleApp) -> [String: Value] { screen(sample)?.value("session").fields ?? [:] }
    private func rows(_ sample: SampleApp) -> [[String: Value]] { session(sample)["rows"]?.asList?.compactMap(\.fields) ?? [] }
    private func album(_ sample: SampleApp, _ index: Int = 0) -> Screen? { screen(sample)?.embedded?("previewSender.row:group_\(index)") }
    private func tiles(_ sample: SampleApp) -> [[String: Value]] { album(sample)?.value("geometry").fields?["tiles"]?.asList?.compactMap(\.fields) ?? [] }
    private func text(_ key: String, _ sample: SampleApp) -> String { sample.app.strings.localized(key) }
    private func menu(_ sample: SampleApp) -> [String] { sample.app.window?.value("menu").asList?.compactMap { $0.fields?["title"]?.asString } ?? [] }

    private func names(_ sample: SampleApp) -> [String] {
        let own = rows(sample).compactMap { $0["attachment"]?.fields?["fileName"]?.asString }
        return own.isEmpty ? rows(sample).indices.flatMap { album(sample, $0)?.value("geometry").fields?["tiles"]?.asList?.compactMap { $0.fields?["facts"]?.fields?["fileName"]?.asString } ?? [] } : own
    }

    private func pick(_ key: String, _ sample: SampleApp) throws {
        try sample.tap("actionsButton")
        try sample.settle("the menu") { !self.menu(sample).isEmpty }
        try sample.pick(text(key, sample))
    }

    private func write(_ text: String, _ sample: SampleApp) throws {
        try sample.settle("the caption field") { sample.app.main?.sending?.caption?.editing == true }
        sample.type(text)
        try sample.settle("the caption") { sample.app.main?.sending?.composer.input.string.hasSuffix(text) == true }
    }

    private func sent(_ count: Int, _ sample: SampleApp, _ peer: PeerId? = nil, isScheduled: Bool = false) throws -> [Message] {
        let peer = peer ?? mira, spaces = isScheduled ? [Namespaces.Message.ScheduledLocal] : [Namespaces.Message.Local]
        func found() -> [Message] {
            (first(sample.account.postbox.transaction { transaction in
                var found: [Message] = []
                for space in spaces { transaction.withAllMessages(peerId: peer, namespace: space) { found.append($0); return true } }
                return found
            }) ?? []).sorted { $0.id < $1.id }
        }
        try sample.settle("\(count) messages") { found().count == count }
        try sample.settle("the closed window") { sample.app.main?.sending == nil && sample.app.screens["modal"] == nil }
        return found()
    }

    func testPhotosGoAsAnAlbumWithTheCaption() throws {
        let sample = try start()
        try drop(["photo.jpg", "photo.png"], sample)
        XCTAssertEqual([session(sample)["mode"], session(sample)["isCollage"]], ["media", true])
        XCTAssertEqual(rows(sample).map { $0["album"] }, [true])
        XCTAssertEqual(tiles(sample).count, 2)
        XCTAssertEqual(sample.element("headerTitle")?.style.text, sample.app.strings.formatted("PeerMedia.Title.Search.Media_other", [2]))
        try write("Two lakes", sample)
        try sample.tap("sendButton")
        let messages = try sent(2, sample)
        XCTAssertEqual(messages.map(\.text), ["Two lakes", ""])
        XCTAssertTrue(messages.allSatisfy { $0.media.first is TelegramMediaImage })
        XCTAssertNotNil(messages[0].groupingKey)
        XCTAssertEqual(messages[0].groupingKey, messages[1].groupingKey)
    }

    func testPhotosGoAsFilesWhenAsked() throws {
        let sample = try start()
        try drop(["photo.jpg", "photo.png"], sample)
        try pick("PreviewSender.SendAsFile", sample)
        try sample.settle("the files") { self.session(sample)["mode"] == "file" && self.session(sample)["isPreparing"] == false }
        XCTAssertEqual(names(sample), ["photo.jpg", "photo.png"])
        XCTAssertEqual(rows(sample).map { $0["album"] }, [false, false])
        try sample.tap("sendButton")
        let files = try sent(2, sample).compactMap { $0.media.first as? TelegramMediaFile }
        XCTAssertEqual(files.map(\.fileName), ["photo.jpg", "photo.png"])
        XCTAssertEqual(files.map(\.size), try ["photo.jpg", "photo.png"].map { Int64(try Data(contentsOf: file($0)).count) })
    }

    func testAPhotoAmongDocumentsStaysADocument() throws {
        let sample = try start()
        try drop(["photo.jpg", "notes.txt"], sample)
        XCTAssertEqual([session(sample)["mode"], session(sample)["isCollage"], session(sample)["canMedia"], session(sample)["mediaOnlyOptions"]], ["file", true, true, false])
        try pick("PreviewSender.SendAsMedia", sample)
        try sample.settle("the photo") { self.session(sample)["mode"] == "media" && self.session(sample)["isPreparing"] == false }
        XCTAssertEqual(session(sample)["isCollage"], false)
        try write("See both", sample)
        try sample.tap("sendButton")
        let messages = try sent(3, sample)
        XCTAssertEqual(messages.map(\.text), ["See both", "", ""])
        XCTAssertTrue(messages[0].media.isEmpty && messages[1].media.first is TelegramMediaImage && messages[2].media.first is TelegramMediaFile)
        XCTAssertTrue(messages.allSatisfy { $0.groupingKey == nil })
    }

    func testElevenPhotosMakeTwoAlbums() throws {
        let sample = try start(), folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), names = (0 ..< 11).map { "photo\($0).jpg" }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in names { try FileManager.default.copyItem(at: file("photo.jpg"), to: folder.appendingPathComponent(name)) }
        XCTAssertEqual(sample.app.window?.emitted?("dropped", [.list((names + names).map { .string(folder.appendingPathComponent($0).path) })]), true)
        try ready(names, sample)
        XCTAssertEqual(rows(sample).count, 2)
        try sample.tap("sendButton")
        let groups = try sent(11, sample).map(\.groupingKey)
        XCTAssertNotNil(groups[0])
        XCTAssertEqual(groups, Array(repeating: groups[0], count: 10) + [groups[10]])
        XCTAssertNotNil(groups[10])
        XCTAssertNotEqual(groups[0], groups[10])
    }

    func testTheUnsentTextBecomesTheCaptionAndComesBack() throws {
        let sample = try start()
        try sample.tap("draft")
        sample.type("Look")
        try sample.settle("the text") { sample.app.window?.value("draft") == "Look" }
        try drop(["photo.jpg"], sample)
        XCTAssertEqual(sample.app.main?.sending?.composer.input.string, "Look")
        try sample.tap("closeButton")
        try sample.settle("the closed window") { sample.app.main?.sending == nil && sample.app.screens["modal"] == nil }
        XCTAssertEqual(sample.app.window?.value("draft"), "Look")
        try drop(["photo.jpg"], sample)
        try sample.settle("the caption field") { sample.app.main?.sending?.caption?.editing == true }
        sample.press("enter")
        XCTAssertEqual(try sent(1, sample).map(\.text), ["Look"])
        XCTAssertEqual(sample.app.window?.value("draft"), "")
    }

    func testAChangedCaptionIsNotLostByAccident() throws {
        let sample = try start()
        try drop(["notes.txt"], sample)
        try write("Read this", sample)
        try sample.tap("closeButton")
        try sample.settle("the question") { sample.dialog == self.text("MediaSender.DiscardChanges.Text", sample) }
        _ = sample.app.window?.emitted?("answered", ["cancel"])
        sample.draw(3)
        XCTAssertNotNil(sample.app.main?.sending)
        try sample.tap("closeButton")
        try sample.settle("the question") { !sample.dialog.isEmpty }
        _ = sample.app.window?.emitted?("answered", ["ok"])
        try sample.settle("the closed window") { sample.app.main?.sending == nil }
    }

    func testFilesAreAddedMovedAndRemoved() throws {
        let sample = try start()
        try drop(["photo.jpg", "photo.png"], sample)
        XCTAssertEqual(sample.app.window?.emitted?("dropped", [[.string(file("video.jpg").path)]]), true)
        try ready(["photo.jpg", "photo.png", "video.jpg"], sample)
        let keys = tiles(sample).compactMap { $0["key"] }
        XCTAssertEqual(album(sample)?.emitted?("albumMove", [keys[0], keys[2]]), true)
        try ready(["photo.png", "video.jpg", "photo.jpg"], sample)
        XCTAssertEqual(album(sample)?.emitted?("delete", [keys[1]]), true)
        try ready(["video.jpg", "photo.jpg"], sample)
        for key in [keys[0], keys[2]] { screen(sample)?.send("delete", [key]) }
        try sample.settle("the closed window") { sample.app.main?.sending == nil && sample.app.screens["modal"] == nil }
        XCTAssertEqual(sample.app.main?.attachments.items(PeerAndThreadId(peerId: mira, threadId: nil)).count, 0)
    }

    func testAPhotoCanBeHiddenAndTheCaptionPutAboveIt() throws {
        let sample = try start()
        try drop(["photo.jpg", "photo.png"], sample)
        screen(sample)?.send("attachmentPicked", [tiles(sample)[1]["key"] ?? .null])
        try pick("PreviewSender.MoveTextUp", sample)
        try write("Above", sample)
        try sample.tap("sendButton")
        let messages = try sent(2, sample)
        XCTAssertEqual(messages.map { $0.attributes.contains { $0 is MediaSpoilerMessageAttribute } }, [false, true])
        XCTAssertTrue(messages.allSatisfy { $0.attributes.contains { $0 is InvertMediaMessageAttribute } })
    }

    func testALongCaptionIsNotSent() throws {
        let sample = try start(), limit = Int(EngineConfiguration.UserLimits.defaultValue.maxCaptionLength)
        try drop(["photo.jpg"], sample)
        try write(String(repeating: "a", count: limit + 1), sample)
        try sample.tap("sendButton")
        try sample.settle("the warning") { !sample.dialog.isEmpty }
        XCTAssertNotNil(sample.app.main?.sending)
    }

    func testTheMenusOfferOnlyWhatWorks() throws {
        let sample = try start()
        try drop(["photo.jpg", "photo.png"], sample)
        try sample.tap("actionsButton")
        try sample.settle("the menu") { !self.menu(sample).isEmpty }
        XCTAssertEqual(menu(sample), ["PreviewSender.SendAsMedia", "PreviewSender.SendAsFile", "PreviewSender.Grouped", "PreviewSender.Ungrouped", "PreviewSender.SpoilerTooltip.Enable", "PreviewSender.MoveTextUp"].map { text($0, sample) })
        try sample.pick(text("PreviewSender.Ungrouped", sample))
        try sample.settle("two photos") { self.rows(sample).count == 2 }
        XCTAssertEqual(sample.app.main?.pages.account.preferences.snapshot.separatesMedia, true)
        try sample.tap("closeButton")
        try sample.settle("the closed window") { sample.app.main?.sending == nil }
        try drop(["photo.jpg", "photo.png"], sample)
        XCTAssertEqual(session(sample)["isCollage"], false)
    }

    func testPhotosAreSentLater() throws {
        let sample = try start()
        try drop(["photo.jpg", "photo.png"], sample)
        try sample.tap("sendButton", button: 1)
        try sample.settle("the menu") { !self.menu(sample).isEmpty }
        try sample.pick(text("Chat.Send.ScheduledMessage", sample))
        try sample.settle("the time") { sample.app.screens["modal"]?.value("sendTitle").asString?.isEmpty == false }
        XCTAssertNotNil(sample.app.main?.sending)
        XCTAssertEqual(sample.app.screens["modal"]?.send("primary"), true)
        XCTAssertEqual(try sent(2, sample, isScheduled: true).count, 2)
        XCTAssertEqual(sample.history?.isScheduled, true)
    }

    func testAFileDroppedBesideTheTimeIsNotSent() throws {
        let sample = try start()
        try drop(["photo.jpg"], sample)
        try sample.tap("sendButton", button: 1)
        try sample.settle("the menu") { !self.menu(sample).isEmpty }
        try sample.pick(text("Chat.Send.ScheduledMessage", sample))
        try sample.settle("the time") { sample.app.screens["modal"]?.value("sendTitle").asString?.isEmpty == false }
        XCTAssertEqual(sample.app.window?.emitted?("dropped", [[.string(file("notes.txt").path)]]), true)
        sample.draw(3)
        XCTAssertEqual(names(sample), ["photo.jpg"])
    }

    func testEnterWaitsForThePhoto() throws {
        let sample = try start()
        gate.enter()
        XCTAssertEqual(sample.app.window?.emitted?("dropped", [[.string(file("photo.jpg").path)]]), true)
        try write("Soon", sample)
        sample.press("enter")
        sample.draw(5)
        XCTAssertNotNil(sample.app.main?.sending)
        gate.leave()
        XCTAssertEqual(try sent(1, sample).map(\.text), ["Soon"])
    }

    func testTheCaptionOfARemovedFileReturnsToTheChat() throws {
        let sample = try start()
        try drop(["notes.txt"], sample)
        try write("Read this", sample)
        screen(sample)?.send("delete", [rows(sample)[0]["key"] ?? .null])
        try sample.settle("the closed window") { sample.app.main?.sending == nil && sample.app.screens["modal"] == nil }
        XCTAssertEqual(sample.app.window?.value("draft"), "Read this")
    }

    func testAnotherWindowTakesItsPlace() throws {
        let sample = try start()
        try drop(["notes.txt"], sample)
        sample.app.main?.pages.show("settings.about")
        sample.draw(3)
        XCTAssertNil(sample.app.main?.sending)
        sample.app.main?.pages.closeModal()
        try drop(["photo.jpg"], sample)
        XCTAssertEqual(names(sample), ["photo.jpg"])
    }

    func testTheTextOfAStickerGoesBeforeIt() throws {
        let sample = try start()
        sample.app.main?.attachments.chosen?([file("sticker.webp")], PeerAndThreadId(peerId: mira, threadId: nil), false)
        try ready(["sticker.webp"], sample)
        try write("Hello", sample)
        try sample.tap("sendButton")
        let messages = try sent(2, sample)
        XCTAssertEqual(messages.map(\.text), ["Hello", ""])
        XCTAssertEqual(messages.map(\.media.count), [0, 1])
    }

    func testADraftFromAnotherDeviceWaits() throws {
        let sample = try start(), peer = mira
        try drop(["photo.jpg"], sample)
        let stored = ClientDraftSync.encode(ClientStoredDraft(text: "Later", entities: [], reply: nil), timestamp: 1)
        let state = OpaqueChatInterfaceState(opaqueData: nil, historyScrollMessageIndex: nil, mediaDraftState: nil, synchronizeableInputState: stored)
        let writing = TelegramEngine(account: sample.account).peers.setOpaqueChatInterfaceState(peerId: peer, threadId: nil, state: state).start()
        defer { writing.dispose() }
        sample.draw(5)
        XCTAssertEqual(sample.app.window?.value("draft"), "")
        try sample.tap("sendButton")
        XCTAssertEqual(try sent(1, sample).map(\.text), [""])
        try sample.settle("the draft") { sample.app.window?.value("draft") == "Later" }
    }

    func testLeavingTheChatDropsTheFiles() throws {
        let sample = try start()
        try drop(["photo.jpg"], sample)
        try open(tomas, sample)
        XCTAssertNil(sample.app.main?.sending)
        XCTAssertNil(sample.app.screens["modal"])
        XCTAssertEqual(sample.app.main?.attachments.items(PeerAndThreadId(peerId: mira, threadId: nil)).count, 0)
        try drop(["notes.txt"], sample)
        try sample.tap("sendButton")
        XCTAssertEqual(try sent(1, sample, tomas).compactMap { ($0.media.first as? TelegramMediaFile)?.fileName }, ["notes.txt"])
    }

    func testTheWindowGrowsWithItsContent() throws {
        let sample = try start()
        func height() -> Int { sample.app.window?.value("modal").fields?["height"]?.asInt ?? 0 }
        try drop(["notes.txt"], sample)
        let low = height()
        XCTAssertLessThan(low, 200)
        XCTAssertEqual(sample.app.window?.emitted?("dropped", [[.string(file("photo.jpg").path)]]), true)
        try ready(["notes.txt", "photo.jpg"], sample)
        sample.draw(5)
        XCTAssertGreaterThan(height(), low + 40)
    }
}
