import Foundation
import Postbox
import SwiftSignalKit

// Обновление iGram: одноразовые сообщения, общий реестр украшений и значков, крафт украшений
// и управление версиями из админ-панели.

// MARK: - Одноразовые сообщения

// Текст уходит в коде с меткой «👁 AyGramm». AyGramm получателя показывает его и через 30 секунд
// после первого показа удаляет сообщение у обоих. Обычный Telegram видит только метку и код.
// Это кодирование, а не шифр: для тайны есть «Шифровка».
public enum AyGrammOnce {
    static let prefix = "👁 AyGramm: "
    static let hint = "одноразовое сообщение, откройте в AyGramm"
    static let seenKey = "AyGrammOnceSeen"
    public static let lifetime: Double = 30.0
    static let lock = NSLock()
    static var scheduled = Set<MessageId>()

    public static func isOnceText(_ text: String) -> Bool {
        return text.hasPrefix(prefix)
    }

    public static func encode(_ text: String) -> String {
        return prefix + Data(text.utf8).base64EncodedString() + "\n" + hint
    }

    public static func decode(_ text: String) -> String? {
        guard text.hasPrefix(prefix) else {
            return nil
        }
        let body = String(text.dropFirst(prefix.count))
        let code = body.components(separatedBy: "\n").first ?? ""
        guard let data = Data(base64Encoded: code), let plain = String(data: data, encoding: .utf8) else {
            return nil
        }
        return plain
    }

    // Текст для пузыря. Входящее одноразовое после первого показа удаляется у обоих через 30 секунд.
    public static func displayText(_ text: String, messageId: MessageId, incoming: Bool, account: Account) -> String? {
        guard let plain = decode(text) else {
            return nil
        }
        if incoming && messageId.namespace == Namespaces.Message.Cloud {
            scheduleDeletion(messageId: messageId, account: account)
            return "👁 " + plain + "\n\n⏳ Исчезнет через 30 секунд после открытия."
        }
        return "👁 " + plain
    }

    static func scheduleDeletion(messageId: MessageId, account: Account) {
        lock.lock()
        if scheduled.contains(messageId) {
            lock.unlock()
            return
        }
        scheduled.insert(messageId)
        lock.unlock()
        let key = "\(messageId.peerId.toInt64()):\(messageId.id)"
        var seen = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        let firstSeen = seen[key] ?? now
        seen[key] = firstSeen
        UserDefaults.standard.set(seen, forKey: seenKey)
        let delay = max(1.0, firstSeen + lifetime - now)
        Queue.mainQueue().after(delay, {
            let _ = TelegramEngine(account: account).messages.deleteMessagesInteractively(messageIds: [messageId], type: .forEveryone).start(completed: {
                var current = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: Double] ?? [:]
                current.removeValue(forKey: key)
                UserDefaults.standard.set(current, forKey: seenKey)
            })
        })
    }
}

// MARK: - Общий реестр iGram

// Файл registry.json в репозитории AyGramm на GitHub: украшения и значки пользователей, которые сами
// прислали автору свой код (Настройки → AyGramm → Профиль и украшения → «Код для общего профиля»).
// Клиенты файл только читают. Записывает его автор, поэтому без согласия человека в реестр ничего не попадает.
struct AyGrammRegistryUser: Codable {
    var badge: String? = nil
    var status: String? = nil
    var decorations: [ProfileGiftsContext.State.StarGift]? = nil
}

// Своя кастомизация профиля: значок и статус. Хранятся на телефоне, в реестр попадают только
// через «Код для общего профиля», который пользователь сам отправляет автору.
public enum AyGrammProfile {
    static let badgeKey = "AyGrammMyBadge"
    static let statusKey = "AyGrammMyStatus"

    public static var badge: String? {
        get {
            return clean(UserDefaults.standard.string(forKey: badgeKey), limit: 24)
        }
        set {
            UserDefaults.standard.set(clean(newValue, limit: 24), forKey: badgeKey)
        }
    }

    public static var status: String? {
        get {
            return clean(UserDefaults.standard.string(forKey: statusKey), limit: 80)
        }
        set {
            UserDefaults.standard.set(clean(newValue, limit: 80), forKey: statusKey)
        }
    }

    static func clean(_ value: String?, limit: Int) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return String(value.prefix(limit))
    }
}

struct AyGrammRegistryFile: Codable {
    var users: [String: AyGrammRegistryUser]
}

public enum AyGrammRegistry {
    static let url = URL(string: "https://raw.githubusercontent.com/morozovmark145-ai/AyGramm-iOS/master/aygramm/registry.json")
    static let cacheKey = "AyGrammRegistryCache"
    static let lock = NSLock()
    static var cachedUsers: [String: AyGrammRegistryUser]?
    static var lastFetch: Double = 0

    static var users: [String: AyGrammRegistryUser] {
        lock.lock()
        defer {
            lock.unlock()
        }
        if let cachedUsers = cachedUsers {
            return cachedUsers
        }
        var loaded: [String: AyGrammRegistryUser] = [:]
        if let data = UserDefaults.standard.data(forKey: cacheKey), let file = try? JSONDecoder().decode(AyGrammRegistryFile.self, from: data) {
            loaded = file.users
        }
        cachedUsers = loaded
        return loaded
    }

    // Загрузка не чаще раза в 30 минут. После загрузки профили перерисовывают подарки.
    public static func refresh(force: Bool = false) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        if !force && now - lastFetch < 1800.0 {
            lock.unlock()
            return
        }
        lastFetch = now
        lock.unlock()
        guard let url = url else {
            return
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20.0
        URLSession.shared.dataTask(with: request, completionHandler: { data, _, _ in
            guard let data = data, let file = try? JSONDecoder().decode(AyGrammRegistryFile.self, from: data) else {
                return
            }
            UserDefaults.standard.set(data, forKey: cacheKey)
            lock.lock()
            cachedUsers = file.users
            lock.unlock()
            Queue.mainQueue().async {
                AyGrammDecorations.notifyUpdated()
            }
        }).resume()
    }

    static func user(_ peerId: PeerId) -> AyGrammRegistryUser? {
        return users["\(peerId.id._internalGetInt64Value())"]
    }

    public static func badge(_ peerId: PeerId) -> String? {
        guard let badge = user(peerId)?.badge, !badge.isEmpty else {
            return nil
        }
        return badge
    }

    public static func hasDecorations(_ peerId: PeerId) -> Bool {
        return !(user(peerId)?.decorations ?? []).isEmpty
    }

    // Украшения человека из реестра: с лентой AyGramm и строкой «Украшение AyGramm», как свои.
    static func decorations(_ peerId: PeerId) -> [ProfileGiftsContext.State.StarGift] {
        return (user(peerId)?.decorations ?? []).map { gift in
            return AyGrammDecorations.wrap(gift.gift, number: gift.number, date: gift.date, reference: nil, savedToProfile: true)
        }
    }

    // Строки кастомизации для профиля из реестра: значок и статус. Видят все пользователи AyGramm.
    public static func profileRows(_ peerId: PeerId) -> [(Int32, String, String)] {
        guard let user = user(peerId) else {
            return []
        }
        var rows: [(Int32, String, String)] = []
        if let badge = user.badge, !badge.isEmpty {
            rows.append((3104, "Значок AyGramm", badge))
        }
        if let status = user.status, !status.isEmpty {
            rows.append((3105, "Статус AyGramm", status))
        }
        return rows
    }

    // Код для автора: значок, статус и свои видимые украшения в JSON и base64. Автор добавляет его в registry.json.
    public static func exportCode(userId: Int64) -> String? {
        let hidden = AyGrammDecorations.hiddenKeys
        let visible = AyGrammDecorations.gifts().filter { !hidden.contains(AyGrammDecorations.key($0)) }
        let file = AyGrammRegistryFile(users: ["\(userId)": AyGrammRegistryUser(badge: AyGrammProfile.badge, status: AyGrammProfile.status, decorations: visible)])
        guard let data = try? JSONEncoder().encode(file) else {
            return nil
        }
        return "IGRAM1:" + data.base64EncodedString()
    }
}

// Чужой профиль: украшения из реестра стоят перед настоящими подарками.
func ayGrammWithRemoteDecorations(_ state: ProfileGiftsContext.State, peerId: PeerId) -> ProfileGiftsContext.State {
    AyGrammRegistry.refresh()
    let remote = AyGrammRegistry.decorations(peerId)
    if remote.isEmpty {
        return state
    }
    var state = state
    state.gifts = remote + state.gifts
    state.filteredGifts = remote + state.filteredGifts
    state.count = (state.count ?? 0) + Int32(remote.count)
    return state
}

// MARK: - Крафт украшений

extension AyGrammDecorations {
    // Три обычных украшения сверху списка превращаются в один NFT: модель, узор и фон выпадают случайно
    // из вариантов Telegram для первого из трёх подарков. Результат: текст для окна.
    public static func craft(engine: TelegramEngine) -> Signal<String, NoError> {
        let list = gifts()
        var chosen: [ProfileGiftsContext.State.StarGift] = []
        for gift in list {
            if case .generic = gift.gift {
                chosen.append(gift)
            }
            if chosen.count == 3 {
                break
            }
        }
        guard chosen.count == 3, case let .generic(base) = chosen[0].gift else {
            return .single("Для крафта нужно 3 обычных украшения, сейчас \(chosen.count). Добавьте их в «Настроить украшения».")
        }
        return engine.payments.starGiftUpgradePreview(giftId: base.id)
        |> take(1)
        |> map { preview -> String in
            guard let preview = preview else {
                return "Telegram не дал вариантов улучшения для «\(base.title ?? "подарка")». Попробуйте позже."
            }
            let keys = Set(chosen.map { key($0) })
            var current = gifts()
            current.removeAll(where: { keys.contains(key($0)) })
            save(current)
            add(base)
            if upgrade(index: 0, attributes: preview.attributes) {
                return "Готово: 3 украшения превратились в NFT «\(base.title ?? "Подарок")». Он первый в профиле."
            }
            return "Не удалось собрать NFT. Украшение «\(base.title ?? "Подарок")» осталось обычным."
        }
    }
}

// MARK: - Управление версиями

// Настройки версий лежат строкой в описании канала AyGramm, её пишет админ-панель владельца канала:
// «#igram a=1 off=36 t=1764800000». a=1: объявление «Скоро обновление» каждые 15 минут.
// off: версии до 0.off включительно отключаются через 5 часов после t, до этого напоминание каждые 10 минут.
public struct AyGrammRemoteConfigValue: Equatable {
    public var announce: Bool
    public var disabledUpTo: Int
    public var disabledAt: Int32
    public var admin: String

    public init(announce: Bool, disabledUpTo: Int, disabledAt: Int32, admin: String = "") {
        self.announce = announce
        self.disabledUpTo = disabledUpTo
        self.disabledAt = disabledAt
        self.admin = admin
    }
}

public enum AyGrammRemoteConfig {
    static let marker = "#igram"
    public static let graceSeconds: Int32 = 5 * 3600

    public static func parse(_ about: String?) -> AyGrammRemoteConfigValue {
        var value = AyGrammRemoteConfigValue(announce: false, disabledUpTo: 0, disabledAt: 0)
        guard let about = about else {
            return value
        }
        for line in about.components(separatedBy: "\n") where line.hasPrefix(marker) {
            for part in line.split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count != 2 {
                    continue
                }
                switch pair[0] {
                case "a":
                    value.announce = pair[1] == "1"
                case "off":
                    value.disabledUpTo = Int(pair[1]) ?? 0
                case "t":
                    value.disabledAt = Int32(pair[1]) ?? 0
                case "adm":
                    value.admin = pair[1]
                default:
                    break
                }
            }
        }
        return value
    }

    public static func render(_ about: String?, _ value: AyGrammRemoteConfigValue) -> String {
        var lines = (about ?? "").components(separatedBy: "\n").filter { !$0.hasPrefix(marker) }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        if value.announce || value.disabledUpTo > 0 || !value.admin.isEmpty {
            var line = "\(marker) a=\(value.announce ? 1 : 0) off=\(value.disabledUpTo) t=\(value.disabledAt)"
            if !value.admin.isEmpty {
                line += " adm=\(value.admin)"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    // Описание канала с сервера вместе с ID канала.
    static func fetchAbout(engine: TelegramEngine) -> Signal<(EnginePeer.Id, String?)?, NoError> {
        return AyGrammCommunity.channel(engine: engine)
        |> mapToSignal { peer -> Signal<(EnginePeer.Id, String?)?, NoError> in
            guard let peer = peer else {
                return .single(nil)
            }
            let updated: Signal<Void, NoError> = engine.peers.fetchAndUpdateCachedPeerData(peerId: peer.id)
            |> map { _ -> Void in
                return Void()
            }
            |> then(Signal<Void, NoError>.single(Void()))
            |> take(1)
            return updated
            |> mapToSignal { _ -> Signal<(EnginePeer.Id, String?)?, NoError> in
                return engine.data.get(TelegramEngine.EngineData.Item.Peer.AboutText(id: peer.id))
                |> map { about -> (EnginePeer.Id, String?)? in
                    if case let .known(value) = about {
                        return (peer.id, value)
                    }
                    return (peer.id, nil)
                }
            }
        }
    }

    public static func fetch(engine: TelegramEngine) -> Signal<AyGrammRemoteConfigValue?, NoError> {
        return fetchAbout(engine: engine)
        |> map { result -> AyGrammRemoteConfigValue? in
            guard let result = result else {
                return nil
            }
            return parse(result.1)
        }
    }

    // Админ-панель: меняет настройки и записывает их в описание канала. true: сервер принял.
    public static func publish(engine: TelegramEngine, update: @escaping (inout AyGrammRemoteConfigValue) -> Void) -> Signal<Bool, NoError> {
        return fetchAbout(engine: engine)
        |> take(1)
        |> mapToSignal { result -> Signal<Bool, NoError> in
            guard let result = result else {
                return .single(false)
            }
            var value = parse(result.1)
            update(&value)
            let text = render(result.1, value)
            return engine.peers.updatePeerDescription(peerId: result.0, description: text)
            |> map { _ -> Bool in
                return true
            }
            |> `catch` { _ -> Signal<Bool, NoError> in
                return .single(false)
            }
            |> then(Signal<Bool, NoError>.single(true))
            |> take(1)
        }
    }
}
