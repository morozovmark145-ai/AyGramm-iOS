import Foundation
import UIKit
import SwiftSignalKit
import TelegramCore
import AccountContext

// Запуск AyGramm после входа в аккаунт:
// 1. проверка бана в канале @augrammipa (на телефоне, ничего не отправляется);
// 2. один раз — согласие на подписку с описанием, что увидит автор;
// 3. подсказка о новом плагине из каталога.
func ayGrammAccountReady(context: AccountContext, presentAlert: @escaping (UIAlertController) -> Void) {
    AyGrammCrashLog.install()
    // Автоответ слушает новые сообщения аккаунта, бомбы срабатывают после перезапуска, озвучка подключается к меню «Отправить».
    AyGrammAutoReply.attach(account: context.account)
    AyGrammBomb.resume(account: context.account)
    // Общий реестр украшений и значков, объявления и отключение старых версий.
    AyGrammRegistry.refresh(force: true)
    AyGrammVersionGuard.start(context: context, presentAlert: presentAlert)
    ayGrammInstallActions()
    let engine = context.engine
    let _ = (AyGrammCommunity.refreshBanState(engine: engine, accountPeerId: context.account.peerId)
    |> deliverOnMainQueue).start(next: { banned in
        if banned {
            let alert = UIAlertController(title: "AyGramm", message: "Автор AyGramm заблокировал этот аккаунт в канале @\(AyGrammCommunity.channelUsername). Режим призрака, удалённые сообщения и плагины выключены.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
            presentAlert(alert)
            return
        }
        if !UserDefaults.standard.bool(forKey: "AyGrammConsentShown") {
            UserDefaults.standard.set(true, forKey: "AyGrammConsentShown")
            AyGrammWhatsNew.markSeen()
            let alert = UIAlertController(title: "Добро пожаловать в AyGramm", message: AyGrammCommunity.consentText, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Подписаться", style: .default, handler: { _ in
                let _ = AyGrammCommunity.join(engine: engine).start()
            }))
            alert.addAction(UIAlertAction(title: "Не сейчас", style: .cancel, handler: nil))
            presentAlert(alert)
            return
        }
        if AyGrammWhatsNew.shouldShow() {
            let alert = UIAlertController(title: "Что нового в AyGramm 0.\(AyGrammSettings.currentVersion)", message: AyGrammWhatsNew.text, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
            presentAlert(alert)
            return
        }
        let _ = (AyGrammCommunity.latestRelease()
        |> deliverOnMainQueue).start(next: { release in
            let skipped = UserDefaults.standard.integer(forKey: "AyGrammSkippedVersion")
            if let release = release, release.version > AyGrammSettings.currentVersion, release.version != skipped {
                let alert = UIAlertController(title: "Вышла AyGramm 0.\(release.version)", message: "У вас версия 0.\(AyGrammSettings.currentVersion). Новый файл лежит на GitHub и в канале @\(AyGrammCommunity.channelUsername).", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Скачать", style: .default, handler: { _ in
                    context.sharedContext.applicationBindings.openUrl(release.url)
                }))
                alert.addAction(UIAlertAction(title: "Не сейчас", style: .cancel, handler: { _ in
                    UserDefaults.standard.set(release.version, forKey: "AyGrammSkippedVersion")
                }))
                presentAlert(alert)
                return
            }
            let _ = (AyGrammPlugins.catalog()
            |> deliverOnMainQueue).start(next: { catalog in
                let unseen = AyGrammPlugins.unseen(in: catalog)
                guard let plugin = unseen.first else {
                    return
                }
                AyGrammPlugins.markSeen(unseen.map { $0.id })
                let alert = UIAlertController(title: "Новый плагин: \(plugin.name)", message: plugin.description + "\n\nВключить: Настройки → AyGramm → Плагины.", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
                presentAlert(alert)
            })
        })
    })
}

// Объявления и отключение старых версий по настройке в описании канала AyGramm (её пишет админ-панель).
// Раз в 15 минут AyGramm читает настройку. Объявление «Скоро обновление» показывается раз в 15 минут.
// Если эту версию отключили, 5 часов напоминание приходит каждые 10 минут, потом AyGramm просит обновиться
// и закрывается. Владелец канала под отключение не попадает, чтобы не потерять доступ к админ-панели.
final class AyGrammVersionGuard {
    static var timer: Foundation.Timer?
    static var config: AyGrammRemoteConfigValue?
    static var isAdmin = false
    static var lastFetch: Double = 0
    static var lastAnnounce: Double = 0
    static var lastReminder: Double = 0
    static weak var shownAlert: UIAlertController?

    static func start(context: AccountContext, presentAlert: @escaping (UIAlertController) -> Void) {
        let _ = (AyGrammCommunity.ownParticipant(engine: context.engine, accountPeerId: context.account.peerId)
        |> deliverOnMainQueue).start(next: { participant in
            AyGrammVersionGuard.isAdmin = AyGrammCommunity.isAdmin(participant)
        })
        timer?.invalidate()
        let created = Foundation.Timer(timeInterval: 60.0, repeats: true, block: { _ in
            AyGrammVersionGuard.tick(context: context, presentAlert: presentAlert)
        })
        RunLoop.main.add(created, forMode: .common)
        timer = created
        tick(context: context, presentAlert: presentAlert)
    }

    static func tick(context: AccountContext, presentAlert: @escaping (UIAlertController) -> Void) {
        let now = Date().timeIntervalSince1970
        if now - lastFetch >= 15.0 * 60.0 {
            lastFetch = now
            let _ = (AyGrammRemoteConfig.fetch(engine: context.engine)
            |> deliverOnMainQueue).start(next: { value in
                if let value = value {
                    AyGrammVersionGuard.config = value
                    AyGrammVersionGuard.evaluate(context: context, presentAlert: presentAlert)
                }
            })
        }
        evaluate(context: context, presentAlert: presentAlert)
    }

    static func evaluate(context: AccountContext, presentAlert: @escaping (UIAlertController) -> Void) {
        guard let config = config, UIApplication.shared.applicationState == .active, !isAdmin else {
            return
        }
        if let shown = shownAlert, shown.presentingViewController != nil {
            return
        }
        let now = Date().timeIntervalSince1970
        let version = AyGrammSettings.currentVersion
        let disabled = config.disabledUpTo > 0 && version <= config.disabledUpTo && config.disabledAt > 0
        if disabled {
            let deadline = Double(config.disabledAt) + Double(AyGrammRemoteConfig.graceSeconds)
            if now >= deadline {
                let alert = UIAlertController(title: "Версия AyGramm 0.\(version) отключена", message: "Автор отключил эту версию. Установите новую AyGramm: файл есть на GitHub и в канале @\(AyGrammCommunity.channelUsername).", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Скачать и закрыть", style: .default, handler: { _ in
                    AyGrammVersionGuard.openDownload(context: context, thenExit: true)
                }))
                shownAlert = alert
                presentAlert(alert)
                return
            }
            if now - lastReminder >= 10.0 * 60.0 {
                lastReminder = now
                let minutes = Int((deadline - now) / 60.0)
                let left = minutes >= 60 ? "\(minutes / 60) ч \(minutes % 60) мин" : "\(max(1, minutes)) мин"
                let alert = UIAlertController(title: "Обновите AyGramm", message: "Версия 0.\(version) перестанет работать через \(left). Новая версия есть на GitHub и в канале @\(AyGrammCommunity.channelUsername).", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Скачать", style: .default, handler: { _ in
                    AyGrammVersionGuard.openDownload(context: context, thenExit: false)
                }))
                alert.addAction(UIAlertAction(title: "Позже", style: .cancel, handler: nil))
                shownAlert = alert
                presentAlert(alert)
            }
            return
        }
        if config.announce && now - lastAnnounce >= 15.0 * 60.0 {
            lastAnnounce = now
            let alert = UIAlertController(title: "Скоро обновление AyGramm", message: "Автор готовит новую версию. Когда она выйдет, файл появится на GitHub и в канале @\(AyGrammCommunity.channelUsername).", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
            shownAlert = alert
            presentAlert(alert)
        }
    }

    static func openDownload(context: AccountContext, thenExit: Bool) {
        let _ = (AyGrammCommunity.latestRelease()
        |> deliverOnMainQueue).start(next: { release in
            context.sharedContext.applicationBindings.openUrl(release?.url ?? "https://t.me/\(AyGrammCommunity.channelUsername)")
            if thenExit {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: {
                    exit(0)
                })
            }
        })
    }
}
