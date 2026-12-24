import AlbumGeometry
import CLoomHost
import ClientUploads
import Foundation
import LoomCore
import LoomTelegramAPI
import Postbox
import TelegramCore

final class ClientSendWindow {
    struct Chat {
        let place: PeerAndThreadId
        let title: String
        let isSelf: Bool
        let isScheduled: Bool
        let isSlow: Bool
        let isSeen: Bool
        let groupsMedia: Bool
    }

    struct Delivery {
        let files: [Attachment]
        let parts: [Attachments.Part]
        let isAlbum: Bool
        let text: ClientFormattedText
        let hasCaption: Bool
        let captionAbove: Bool
        let hidden: Set<Int64>

        var count: Int { (isAlbum ? parts.count : files.count) + (hasComment ? 1 : 0) }
        var hasComment: Bool { !hasCaption && !text.text.isEmpty }
    }

    private enum Mode: String { case media, file }

    static let document = "media.preview_sender"
    private static let rules = "media.preview_presentation", album = "media.preview_album", tile = "chat.media.preview", caption = "client.caption"
    private static let field = "caption", captionSource = "previewSender.caption", rows = ["previewSender.row:", "previewSender.photo:"], picture = "client-sent:"
    private static let offered: Set<String> = ["media", "file", "grouped", "ungrouped", "spoiler", "sort", "silent", "schedule", "online"]
    private static let width: CGFloat = 320, albumSize = 10

    private let pages: ClientPages
    private let media: ClientMedia
    private let attachments: Attachments
    private let chat: Chat
    private let initial: Updated_ChatTextInputState
    private let refusal: (Delivery, ClientSendTime) -> String?
    private let deliver: (Delivery, ClientSendTime) -> Void
    private let emptied: (Updated_ChatTextInputState) -> Void
    private(set) var screen: Screen?
    private(set) var caption: Screen?
    private var rules: Screen?
    private var albums: [String: Screen] = [:]
    private var tiles: [String: Screen] = [:]
    private var grids: [String: ChatAlbumGrid] = [:]
    private var painted: [String: Value] = [:]
    private var emit: ((Value) -> Void)?
    private var mode = Mode.file
    private var isGrouped = false
    private var isAbove = false
    private var isSent = false
    private var isFocused = false
    private var hidden = Set<Int64>()
    private var waiting: (() -> Void)?
    private var composerHeight = 40.0
    private var windowHeight = 0.0
    private(set) lazy var composer = ClientComposer(write: { [weak self] in self?.caption?.write($0, to: Self.field) }, changed: { [weak self] in self?.publish() })

    init(_ pages: ClientPages, media: ClientMedia, attachments: Attachments, chat: Chat, text: Updated_ChatTextInputState, refusal: @escaping (Delivery, ClientSendTime) -> String?, deliver: @escaping (Delivery, ClientSendTime) -> Void, emptied: @escaping (Updated_ChatTextInputState) -> Void) {
        (self.pages, self.media, self.attachments, self.chat, initial, self.refusal, self.deliver, self.emptied) = (pages, media, attachments, chat, text, refusal, deliver, emptied)
    }

    private var items: [Attachments.Item] { attachments.items(chat.place) }
    private var hasPhotos: Bool { items.contains(where: \.isPicture) }
    private var onlyPhotos: Bool { !items.isEmpty && items.allSatisfy(\.isPicture) }

    private var hasSticker: Bool { items.first.map { $0.mimeType == "image/webp" && !isVisual($0) } == true }

    private var canCollage: Bool {
        let types = items.map(\.mimeType), music = types.filter { $0.hasPrefix("audio/") }.count
        return !types.isEmpty && !types.contains("image/webp") && (music == 0 || music == types.count)
    }

    func open(_ files: [URL], asPhotos: Bool, closed: @escaping () -> Void) -> Bool {
        rules = pages.make(Self.rules)
        guard rules != nil, let caption = part(Self.caption), let made = pages.make(Self.document, extend: { [weak self] in self?.install($0) }) else { return false }
        (self.caption, screen) = (caption, made)
        caption.editors[Self.field] = composer
        caption.emitted = { [weak self, weak made] name, _ in
            if name == "submit" { made?.send("returnPressed") }
            if name == "typing" { self?.publish() }
            return true
        }
        caption.settled = { [weak self] in self?.measureCaption() ?? false }
        composer.show(initial)
        caption.show([Self.field: .string(initial.string)])
        made.embedded = { [weak self] in self?.nested($0) }
        add(files, asPhotos: asPhotos && files.allSatisfy(Attachments.isPicture))
        let start = decide("initialMode", .bool(asPhotos), .bool(onlyPhotos), .bool(canCollage), .bool(chat.groupsMedia), .bool(chat.isSlow), .int(items.count)).fields
        mode = start?["mode"]?.asString.flatMap(Mode.init) ?? .file
        isGrouped = start?["grouped"] == true
        if mode == .file, asPhotos, onlyPhotos { attachments.remake(chat.place, asPhotos: false) }
        pages.show(made, size: CGSize(width: Self.width, height: 300), hasHeader: false, cancelled: closed) { _ in closed() }
        let settled = made.settled
        made.settled = { [weak self] in
            self?.fit()
            return settled?() ?? false
        }
        return true
    }

    func close() { pages.dismiss(screen) }

    func add(_ files: [URL]) { add(files, asPhotos: mode == .media) }

    private func add(_ files: [URL], asPhotos: Bool) {
        waiting = nil
        var known = Set(items.map(\.source))
        attachments.add(files.filter { known.insert($0).inserted }, to: chat.place, asPhotos: asPhotos)
        reconcile()
    }

    func changed() {
        isFocused = false
        if mode == .media, !hasPhotos, !items.isEmpty { mode = .file }
        reconcile()
        hidden.formIntersection(items.map(\.id))
        publish()
        if items.isEmpty, !isSent, !composer.input.string.isEmpty { emptied(composer.input) }
        if let waiting, items.allSatisfy({ $0.ready != nil }) {
            self.waiting = nil
            waiting()
        }
    }

    private func reconcile() {
        if isGrouped { isGrouped = decide("reconcileCollage", .string(mode.rawValue), .bool(canCollage), .bool(onlyPhotos)) == true }
    }

    private func decide(_ name: String, _ arguments: Value...) -> Value {
        rules?.send(name, arguments)
        return rules?.value("decision") ?? .null
    }

    private func install(_ libraries: LoomLibraries) {
        func text(_ arguments: [Value], _ index: Int = 0) -> String { arguments.indices.contains(index) ? arguments[index].asString ?? "" : "" }
        libraries.implementSource("messages.attachmentDraft") { [weak self] _, _, emit in
            self?.emit = emit
            self?.publish()
            return { self?.emit = nil }
        }
        libraries.implementAction("messages.prepareAttachments") { [weak self] arguments, call in
            guard let self, items.contains(where: { $0.ready == nil }) else { return call.send(text(arguments), ["ready", ""]) }
            waiting = { call.send(text(arguments), ["resend", ""]) }
        }
        libraries.implementAction("messages.sendAttachments") { [weak self] arguments, call in
            guard let self else { return }
            let event = text(arguments), isSilent = arguments.count > 1 && arguments[1].isTruthy, spoiler = arguments.count > 3 && arguments[3] != .null ? arguments[3].isTruthy : nil
            switch text(arguments, 2) {
            case "pick": pages.schedule(chat.place.peerId, isSeen: chat.isSeen, isAbove: true) { [weak self] in self?.send(event, $0.silenced(isSilent), spoiler, call) }
            case "online": send(event, .online, spoiler, call)
            default: send(event, isSilent ? .silent : .now, spoiler, call)
            }
        }
        libraries.implementAction("ui.menu") { [weak self] arguments, call in
            guard let self, arguments.count > 1, let items = arguments[1].asList else { return }
            choose(ClientMenus.kept(items, Self.offered.union(self.items.map { String($0.id) }))) { call.send(text(arguments), [$0]) }
        }
        libraries.implementAction("ui.choose") { [weak self] arguments, call in
            self?.pages.ask(ClientDialog(title: text(arguments, 3), text: text(arguments, 1), ok: text(arguments, 2))) { if $0 == "ok" { call.send(text(arguments), [1]) } }
        }
        libraries.implementAction("ui.tooltip") { [weak self] arguments, _ in self?.pages.ask(ClientDialog(text: text(arguments, 1), single: true)) }
        LoomAttachmentCommand.install(libraries, height: { [weak self] in .double(self?.height($0, Double($1)) ?? 0) }, perform: { [weak self] in self?.perform($0, $1) })
    }

    private func choose(_ items: [Value], _ done: @escaping (Value) -> Void) {
        pages.choose(items) { [weak self] in
            done($0)
            self?.isFocused = false
        }
    }

    private func perform(_ command: LoomAttachmentCommand, _ call: LoomCall) {
        func index(_ key: String) -> Int? { items.firstIndex { String($0.id) == key } }
        switch command {
        case .setAttachmentMode, .groupAttachments, .setAttachmentSpoiler, .positionCaption, .moveAttachment, .reorderAttachments, .deleteAttachment: waiting = nil
        default: break
        }
        switch command {
        case let .setCaptionPlaceholder(text): caption?.show(["placeholder": .string(text)])
        case let .setAttachmentMode(name): if let next = Mode(rawValue: name), next != mode {
            mode = next
            attachments.remake(chat.place, asPhotos: next == .media)
        }
        case let .groupAttachments(grouped):
            isGrouped = grouped
            changed()
        case let .setAttachmentSpoiler(key, isHidden):
            let ids = key.map { key in items.filter { String($0.id) == key }.map(\.id) } ?? items.map(\.id)
            if isHidden { hidden.formUnion(ids) } else { hidden.subtract(ids) }
            publish()
        case let .positionCaption(above):
            isAbove = above
            publish()
        case .chooseAttachments: attachments.choose(for: chat.place, asPhotos: mode == .media)
        case let .addDroppedFiles(paths): add(paths.map { URL(fileURLWithPath: $0) })
        case let .moveAttachment(from, to): if let from = index(from), let to = index(to) { attachments.move(chat.place, from: from, to: to) }
        case let .reorderAttachments(from, to): attachments.move(chat.place, from: from, to: to)
        case let .deleteAttachment(key): if let index = index(key) { attachments.remove(items[index].id, from: chat.place) }
        case let .openSendMenu(event, _, entries, _, _): choose(ClientMenus.kept(entries, Self.offered)) { call.send(event, [$0]) }
        case let .captionReturn(event): call.send(event, ["enter"])
        case .closeSentDraft: close()
        case let .confirmDraftDiscard(event, title, text, ok): pages.ask(ClientDialog(title: title, text: text, ok: ok, destructive: true)) { if $0 == "ok" { call.send(event, []) } }
        case let .shakeCaption(isAll): caption?.focus(on: Self.field, selectAll: isAll)
        case .openCaptionLimitPremium: pages.unavailable()
        default: break
        }
    }

    private func send(_ event: String, _ time: ClientSendTime, _ asSpoiler: Bool?, _ call: LoomCall) {
        let items = items, ready = items.compactMap(\.ready), first = ready.firstIndex { $0.photo != nil }
        let plan = decide("delivery", .string(mode.rawValue), .bool(isGrouped), .int(ready.count), first.map(Value.int) ?? .null, false, .bool(isAbove))
        guard !isSent, !ready.isEmpty, ready.count == items.count, let delivery = LoomAttachmentDelivery(plan, count: ready.count) else { return call.send(event, ["sourceInvalid", ""]) }
        let spoilers = mode == .media ? zip(items, ready).filter { asSpoiler ?? hidden.contains($0.0.id) }.map(\.1.id) : [], hasCaption = ready.count == 1 ? !hasSticker : isGrouped
        let made = Delivery(files: ready, parts: delivery.parts.map { Attachments.Part($0.range, hasCaption: hasCaption && $0.caption) }, isAlbum: delivery.album, text: composer.input.formatted, hasCaption: hasCaption,
                            captionAbove: delivery.leading, hidden: Set(spoilers))
        if let refusal = refusal(made, time) { return call.send(event, ["permissionError", .string(refusal)]) }
        isSent = true
        guard attachments.take(chat.place) != nil else { return isSent = false }
        deliver(made, time)
        call.send(event, ["sent", ""])
    }

    private static func size(_ photo: PixelDimensions?, _ side: Double) -> CGSize {
        guard let photo else { return CGSize(width: side, height: side) }
        let width = Double(max(1, photo.width)), height = Double(max(1, photo.height)), scale = min(1, side / width, side / height)
        let enlarged = width * scale < 100 && height * scale < 100 ? min(200 / width, 200 / height) : scale
        return CGSize(width: max(100, (width * enlarged).rounded(.up)), height: max(46, (height * enlarged).rounded(.up)))
    }

    private func height(_ key: String, _ width: Double) -> Double {
        guard let item = items.first(where: { String($0.id) == key }) else { return 0 }
        return isVisual(item) ? Double(Self.size(item.ready?.photo, width).height) : item.isPicture ? 70 : 40
    }

    private func isVisual(_ item: Attachments.Item) -> Bool { mode == .media && item.isPicture }

    private func facts(_ item: Attachments.Item, maxHeight: Value = .null) -> Value {
        let photo = isVisual(item) ? item.ready?.photo : nil
        return ["kind": isVisual(item) ? "visual" : "file", "width": .double(Double(Self.width)), "pixelWidth": photo.map { .int(Int($0.width)) } ?? .null, "pixelHeight": photo.map { .int(Int($0.height)) } ?? .null,
                "maxHeight": maxHeight, "interactive": .bool(isVisual(item)), "probablySticker": false, "sticker": false, "image": false, "video": false, "videoFile": false, "voice": false, "music": false,
                "fileName": .string(item.name), "documentBytes": .null, "preview": .null, "deletable": true]
    }

    private func publish() {
        guard !isSent, let screen else { return }
        windowHeight = Double(pages.windowHeight)
        let rows = layOut()
        guard let emit else { return }
        let items = items, length = composer.input.formatted.text.utf16.count, first = items.first
        let spoilers: [Value] = mode == .media ? items.filter { $0.ready?.photo != nil }.map { ["id": .string(String($0.id)), "spoiler": .bool(hidden.contains($0.id))] } : []
        emit(["ready": true, "isAppFile": false, "acceptsMoreMedia": true, "mode": .string(mode.rawValue), "isCollage": .bool(isGrouped), "captionAbove": .bool(isAbove), "payAmount": .null,
              "canMedia": .bool(hasPhotos), "mediaOnlyOptions": .bool(onlyPhotos), "urlsCanCollage": .bool(canCollage), "spoilerAttachments": .list(chat.place.peerId.namespace == Namespaces.Peer.SecretChat ? [] : spoilers),
              "totalCount": .int(items.count), "mediaCount": .int(items.count), "firstCanHaveCaption": .bool(!hasSticker), "firstIsVideo": false, "firstHasVideoCover": false, "firstIsImage": .bool(first.map(isVisual) == true),
              "chatComposer": true, "hasPeer": true, "isSecretChat": .bool(chat.place.peerId.namespace == Namespaces.Peer.SecretChat), "isChannel": .bool(chat.place.peerId.namespace == Namespaces.Peer.CloudChannel),
              "isUserPeer": .bool(chat.place.peerId.namespace == Namespaces.Peer.CloudUser), "paidMediaAllowed": false, "isPreparing": .bool(items.contains { $0.ready == nil }), "canCancelRender": false,
              "pendingRenderSend": false, "captionLength": .int(length), "captionDirty": .bool(composer.input.formatted != initial.formatted), "composerHeight": .double(composerHeight), "hasEmojiPicker": false,
              "peerTitle": .string(chat.title), "paidMessageStarsPerItem": 0, "effectOrigin": false, "effectId": "", "sendMode": chat.isScheduled ? "scheduled" : "normal", "slowModeLocked": false,
              "slowModeActive": .bool(chat.isSlow), "isNormalState": true, "isSelfChat": .bool(chat.isSelf), "canScheduleWhenOnline": .bool(chat.isSeen), "historyOrThread": true, "rows": .list(rows), "empty": .bool(items.isEmpty)])
        loom_host_redraw()
    }

    private func layOut() -> [Value] {
        let items = items, plan = decide("planRows", .string(mode.rawValue), .bool(isGrouped), .int(items.count), .int(items.count), .double(windowHeight), .double(composerHeight), false).fields
        let stride = max(1, plan?["stride"]?.asInt ?? 1), limit = plan?["maxHeight"] ?? .null
        var rows: [Value] = [], sizes: [String: CGSize] = [:]
        grids = [:]
        if plan?["kind"] == "album" {
            for (index, start) in Swift.stride(from: 0, to: items.count, by: stride).enumerated() {
                let part = Array(items[start ..< min(items.count, start + stride)]), key = "group_\(index)"
                let grid = ChatAlbumGrid(sizes: part.map { Self.size($0.ready?.photo, 320) }, maxSize: CGSize(width: Self.width, height: Self.width), spacing: 4, preview: true, scale: CGFloat(Screen.scale))
                grids[key] = grid
                show(part, in: grid, key)
                for (item, cell) in zip(part, grid.cells) { sizes[String(item.id)] = cell.layoutFrame.size }
                rows.append(["id": .string(key), "key": .string(key), "height": .double(Double(grid.size.height)), "album": true, "canHaveCaption": false, "attachment": .null])
            }
        } else {
            for item in items {
                let key = String(item.id), width = isVisual(item) ? 300.0 : 280, height = height(key, isVisual(item) ? width : 240), most = limit.asDouble ?? 0
                sizes[key] = CGSize(width: width, height: most > 0 && height > most ? most - 12 : height)
                rows.append(["id": .string(key), "key": .string(key), "height": .null, "album": false, "canHaveCaption": .bool(isVisual(item) || item.mimeType != "image/webp"), "attachment": facts(item, maxHeight: limit)])
            }
        }
        albums = albums.filter { grids[$0.key] != nil }
        tiles = tiles.filter { sizes[$0.key] != nil }
        painted = painted.filter { sizes[$0.key] != nil }
        for item in items { if let size = sizes[String(item.id)] { paint(item, size) } }
        return rows
    }

    private func show(_ items: [Attachments.Item], in grid: ChatAlbumGrid, _ key: String) {
        guard let album = albums[key] ?? part(Self.album) else { return }
        if albums[key] == nil {
            albums[key] = album
            album.embedded = { [weak self] in self?.nested($0) }
            album.emitted = { [weak self] name, arguments in self?.screen?.send(name, arguments) ?? false }
            album.settled = { [weak self, weak album] in
                if let album { self?.follow(album, key) }
                return false
            }
        }
        let tiles = zip(items, grid.cells).map { item, cell -> Value in
            let frame = cell.layoutFrame
            return ["key": .string(String(item.id)), "facts": facts(item), "x": .double(Double(frame.minX)), "y": .double(Double(frame.minY)), "w": .double(Double(frame.width)), "h": .double(Double(frame.height))]
        }
        album.send("configure", [["tiles": .list(tiles), "width": .double(Double(Self.width)), "height": .double(Double(grid.size.height) + 12), "albumWidth": .double(Double(grid.size.width)), "amount": .null]])
    }

    private func follow(_ album: Screen, _ key: String) {
        guard let start = Int(key.dropFirst("group_".count)), let grid = grids[key] else { return }
        let dragged = album.value("dragIndex").asInt, frame = album.value("dragFrame").fields
        for (index, (item, cell)) in zip(items.dropFirst(start * Self.albumSize), grid.cells).enumerated() {
            let moving = index == dragged ? frame.flatMap { frame in frame["w"]?.asDouble.flatMap { width in frame["h"]?.asDouble.map { CGSize(width: width, height: $0) } } } : nil
            paint(item, moving ?? cell.layoutFrame.size)
        }
    }

    private func part(_ name: String) -> Screen? {
        let made = pages.make(name)
        made?.paintsBackground = false
        return made
    }

    private func nested(_ name: String) -> Screen? {
        if name == Self.captionSource { return caption }
        guard let prefix = Self.rows.first(where: name.hasPrefix) else { return nil }
        let key = String(name.dropFirst(prefix.count))
        return albums[key] ?? tiles[key]
    }

    private func paint(_ item: Attachments.Item, _ size: CGSize) {
        let key = String(item.id)
        guard let tile = tiles[key] ?? part(Self.tile) else { return }
        if tiles[key] == nil {
            tiles[key] = tile
            tile.draw { [weak self] in self?.draw($0, $1, $2) ?? false }
        }
        let shown = isVisual(item) ? picture(item, size) : file(item, size)
        guard painted[key] != shown else { return }
        painted[key] = shown
        tile.show(["media": shown])
    }

    private func picture(_ item: Attachments.Item, _ size: CGSize) -> Value {
        let width = Value.double(Double(size.width)), height = Value.double(Double(size.height)), isHidden = hidden.contains(item.id)
        let look = isHidden ? "soft" : isGrouped ? "filled" : "fitted"
        var cell: [String: Value] = ["k": .string(String(item.id)), "img": .string("\(Self.picture)\(look):\(item.id):\(item.ready?.id ?? 0)"), "x": 0, "y": 0, "w": width, "h": height, "ix": 0, "iy": 0, "iw": width, "ih": height,
                                     "pc": false, "ps": "", "pp": 0, "sp": .bool(isHidden)]
        for corner in ["tl", "tr", "bl", "br"] { cell[corner] = 5 }
        return ["kind": "visual", "w": width, "h": height, "a": [["photo": true]], "amount": .null, "b": ["cells": [.record(LoomRecord(cell))]]]
    }

    private func file(_ item: Attachments.Item, _ size: CGSize) -> Value {
        ["kind": "file", "w": .double(Double(size.width)), "h": .double(Double(size.height)), "bg": "accent", "fg": "#ffffff", "cut": false, "tc": "text", "gc": "secondary", "tr": 5, "duration": 0,
         "size": .int(Int(item.ready?.bytes ?? 0)), "a": [["name": .string(item.name)]], "name": .string(item.name), "icon": "client.file",
         "thumb": .string(item.isPicture ? "\(Self.picture)filled:\(item.id):\(item.ready?.id ?? 0)" : "")]
    }

    private func draw(_ name: String, _ canvas: Canvas, _ rect: CGRect) -> Bool {
        guard name.hasPrefix(Self.picture) else { return false }
        let parts = name.dropFirst(Self.picture.count).split(separator: ":")
        guard parts.count == 3, let made = items.first(where: { String($0.id) == parts[1] })?.ready else {
            canvas.fill(rect, Ink(0.5, 0.5, 0.5, 0.25))
            return true
        }
        func paint(_ image: ClientImage?, isWhole: Bool) -> Bool {
            guard let image, image.size.width > 0, image.size.height > 0 else { return false }
            let ratio = (rect.width / image.size.width, rect.height / image.size.height), scale = isWhole ? min(ratio.0, ratio.1) : max(ratio.0, ratio.1)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale), picture = CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
            image.draw(canvas, isWhole ? picture : rect, picture: picture)
            return true
        }
        let file = attachments.file(made), isSoft = parts[0] != "filled" && paint(media.picture(file, edge: 24), isWhole: false)
        if parts[0] != "soft", !paint(media.picture(file), isWhole: parts[0] == "fitted"), !isSoft { canvas.fill(rect, Ink(0.5, 0.5, 0.5, 0.25)) }
        return true
    }

    private func measureCaption() -> Bool {
        guard let body = caption?.element(withId: "body") else { return false }
        if let height = decide("measureCaption", .double(Double(body.frame.height)), .double(composerHeight)).asDouble {
            composerHeight = height
            publish()
        }
        return false
    }

    private func fit() {
        guard let screen else { return }
        if !isFocused { isFocused = caption?.focus(on: Self.field) == true }
        if abs(windowHeight - Double(pages.windowHeight)) > 0.5 { publish() }
        guard let scroll = screen.element(withId: "mediaScroll"), scroll.frame.height > 0 else { return }
        pages.resize(screen, CGSize(width: Self.width, height: (scroll.contentSize.height + screen.size.height - scroll.frame.height).rounded(.up)))
    }
}
