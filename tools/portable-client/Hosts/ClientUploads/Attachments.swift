import Foundation
import ImageDecodeIsolated
import PlatformServices
import Postbox
import SwiftSignalKit
import TelegramCore

public final class Attachments {
    public enum Refusal: Error, Equatable {
        case noPicker
        case unreadable(String)
        case tooLarge(Int64)
        case failed(String)
    }

    public struct Item {
        public let id: Int64
        public let name: String
        public fileprivate(set) var isPicture: Bool
        public fileprivate(set) var ready: Attachment?
        public let source: URL
        fileprivate var copy: Int64

        public var mimeType: String { Attachment.mimeType(name) }
    }

    public struct Part: Equatable {
        public let range: Range<Int>
        public let hasCaption: Bool

        public init(_ range: Range<Int>, hasCaption: Bool) { (self.range, self.hasCaption) = (range, hasCaption) }
    }

    public var chosen: (([URL], PeerAndThreadId, Bool) -> Void)?
    public var changed: ((PeerAndThreadId) -> Void)?
    public var refused: ((Refusal, PeerAndThreadId) -> Void)?
    public var maximumBytes: Int64 = 4000 << 19
    public var maximumEdge = 1280
    private let maker: AttachmentMaker
    private let panels: () -> PlatformFilePanels
    private let queue = DispatchQueue(label: "org.telegram.client.uploads")
    private var items: [PeerAndThreadId: [Item]] = [:]
    private var panel: PlatformPanel?
    private var isChoosing = false

    public init(_ box: MediaBox, photos: ImageDecodeIsolatedClient = ImageDecodeIsolatedClient(), panels: @escaping @autoclosure () -> PlatformFilePanels = Platform.current.filePanels) {
        let folder = URL(fileURLWithPath: box.basePath, isDirectory: true).appendingPathComponent("outgoing", isDirectory: true)
        maker = AttachmentMaker(box: box, photos: photos, folder: folder)
        self.panels = panels
        queue.async { try? FileManager.default.removeItem(at: folder) }
    }

    public static func isPicture(_ file: URL) -> Bool { AttachmentMaker.isPicture(file) }

    public func items(_ place: PeerAndThreadId) -> [Item] { items[place] ?? [] }

    public func choose(for place: PeerAndThreadId, asPhotos: Bool) {
        guard !isChoosing else { return }
        isChoosing = true
        let request = PlatformOpenPanelRequest(allowsMultipleSelection: true, allowedContentTypeIdentifiers: asPhotos ? ["public.image"] : nil)
        panel = panels().open(request, host: .floating) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                (self.panel, self.isChoosing) = (nil, false)
                switch result {
                case let .chosen(files): self.chosen?(files, place, asPhotos)
                case .cancelled: break
                case .failed: self.refused?(.noPicker, place)
                }
            }
        }
    }

    public func add(_ files: [URL], to place: PeerAndThreadId, asPhotos: Bool) {
        for file in files {
            let id = Int64.random(in: 1 ... .max), item = Item(id: id, name: file.lastPathComponent, isPicture: AttachmentMaker.isPicture(file), ready: nil, source: file, copy: id)
            items[place, default: []].append(item)
            make(item, for: place, asPhoto: asPhotos)
        }
        changed?(place)
    }

    public func remake(_ place: PeerAndThreadId, asPhotos: Bool) {
        for (index, var item) in items(place).enumerated() where item.isPicture {
            item.ready.map(discard)
            (item.ready, item.copy) = (nil, Int64.random(in: 1 ... .max))
            items[place]?[index] = item
            make(item, for: place, asPhoto: asPhotos)
        }
        changed?(place)
    }

    public func move(_ place: PeerAndThreadId, from: Int, to: Int) {
        guard var moved = items[place], moved.indices.contains(from), moved.indices.contains(to), from != to else { return }
        moved.insert(moved.remove(at: from), at: to)
        items[place] = moved
        changed?(place)
    }

    private func make(_ item: Item, for place: PeerAndThreadId, asPhoto: Bool) {
        queue.async { [weak self, maker, maximumBytes, maximumEdge] in
            let result = maker.make(item.source, id: item.copy, asPhoto: asPhoto, edge: maximumEdge, limit: maximumBytes)
            DispatchQueue.main.async { self?.finish(item, place, asPhoto, result) }
        }
    }

    private func finish(_ item: Item, _ place: PeerAndThreadId, _ asPhoto: Bool, _ result: Result<Attachment, Refusal>) {
        guard let index = items[place]?.firstIndex(where: { $0.copy == item.copy }) else {
            if case let .success(made) = result { discard(made) }
            return
        }
        switch result {
        case let .success(made):
            items[place]?[index].ready = made
            if asPhoto, made.photo == nil { items[place]?[index].isPicture = false }
        case let .failure(reason):
            items[place]?.remove(at: index)
            refused?(reason, place)
        }
        changed?(place)
    }

    public func remove(_ id: Int64, from place: PeerAndThreadId) {
        guard let index = items[place]?.firstIndex(where: { $0.id == id }), let item = items[place]?.remove(at: index) else { return }
        item.ready.map(discard)
        changed?(place)
    }

    public func clear(_ peer: PeerId) { items.keys.filter { $0.peerId == peer }.forEach(clear) }

    public func clear(_ place: PeerAndThreadId) {
        guard let dropped = items.removeValue(forKey: place) else { return }
        dropped.compactMap(\.ready).forEach(discard)
        changed?(place)
    }

    public func file(_ made: Attachment) -> URL { maker.copy(made.id) }

    public func forget(_ media: [Media]) {
        let sent = media.compactMap { ($0 as? TelegramMediaFile)?.resource ?? ($0 as? TelegramMediaImage)?.representations.last?.resource }.filter { $0 is LocalFileMediaResource }
        if !sent.isEmpty { let _ = maker.box.removeCachedResources(sent.map(\.id), force: true).start() }
    }

    private func discard(_ made: Attachment) {
        queue.async { [maker] in try? FileManager.default.removeItem(at: maker.copy(made.id)) }
    }

    public func take(_ place: PeerAndThreadId) -> [Attachment]? {
        let held = items(place), ready = held.compactMap(\.ready)
        guard ready.count == held.count else { return nil }
        for made in ready { maker.box.moveResourceData(made.resource.id, fromTempPath: maker.copy(made.id).path) }
        items[place] = nil
        changed?(place)
        return ready
    }

    public static func messages(_ attachments: [Attachment], in parts: [Part], grouped: Bool, caption: String, entities: [MessageTextEntity] = [], captionAbove: Bool = false, hidden: Set<Int64> = [],
                                threadId: Int64?, reply: MessageId?) -> [EnqueueMessage] {
        let subject = reply.map { EngineMessageReplySubject(messageId: $0, quote: nil, innerSubject: nil) }
        return parts.flatMap { part -> [EnqueueMessage] in
            let group = grouped ? Int64.random(in: 1 ... .max) : nil
            let captioned = part.hasCaption ? part.range.first { attachments[$0].photo != nil } ?? part.range.last : nil
            return part.range.map { index in
                let made = attachments[index]
                var attributes: [MessageAttribute] = index == captioned && !entities.isEmpty ? [TextEntitiesMessageAttribute(entities: entities)] : []
                if hidden.contains(made.id), made.photo != nil { attributes.append(MediaSpoilerMessageAttribute()) }
                if captionAbove { attributes.append(InvertMediaMessageAttribute()) }
                return .message(text: index == captioned ? caption : "", attributes: attributes, inlineStickers: [:], mediaReference: .standalone(media: made.media), threadId: threadId,
                                replyToMessageId: subject, replyToStoryId: nil, localGroupingKey: group, correlationId: nil, bubbleUpEmojiOrStickersets: [])
            }
        }
    }
}
