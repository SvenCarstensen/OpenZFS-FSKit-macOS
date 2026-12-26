// SPDX-License-Identifier: CDDL-1.0
import AppKit
import Darwin
import Foundation
import SwiftUI

@main
struct OpenZFSMenu {
    @MainActor static func main() {
        umask(0o077)
        let arguments = Array(CommandLine.arguments.dropFirst())
        if !arguments.isEmpty, arguments != ["--login-menu"], arguments[0].hasPrefix("--") {
            do {
                switch arguments.first {
                case "--action": try Request.run(Array(arguments.dropFirst()))
                case "--mount-session": try Request.runManualMount(Array(arguments.dropFirst()))
                case "--boot-mount": try BootPlan.run(Array(arguments.dropFirst()))
                case "--access-ready" where arguments.count == 1:
                    try Tools.installed.verify()
                    guard AccessPlan.ready else { throw PoolFailure(AccessPlan.unavailable) }
                case "--enable-access" where arguments.count == 1: try AccessPlan.enable()
                case "--list-registered-pools" where arguments.count == 1:
                    try Tools.installed.verify()
                    let directory: [String]
                    do { directory = try FileManager.default.contentsOfDirectory(atPath: Catalog.base.path) }
                    catch CocoaError.fileReadNoSuchFile { directory = [] }
                    let names = directory
                        .filter { name in
                            guard nameOK(name) else { return false }
                            let path = Catalog.base.appendingPathComponent(name).appendingPathComponent("pool.json")
                            return (try? Catalog.read(path, as: PoolRecord.self).checked(name)) != nil
                        }.sorted()
                    FileHandle.standardOutput.write(try JSONEncoder().encode(names) + Data([10]))
                case "--enable-boot" where arguments.count == 2 && nameOK(arguments[1]):
                    try Tools.installed.verify()
                    try BootPlan(Tools.installed.record(arguments[1])).enable()
                default: throw PoolFailure("OpenZFS – arguments")
                }
                exit(0)
            } catch {
                try? FileHandle.standardError.write(contentsOf: Data(("✗ " + error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
        let app = NSApplication.shared
        let controller = MenuController()
        app.setActivationPolicy(.accessory)
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}

private final class DetailsWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

@MainActor
final class MenuController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var jobs: [ObjectIdentifier: @MainActor () async throws -> Void] = [:]
    private var performingJob = false
    private var catalog: Catalog?
    private var failure: String?
    private var refreshing = false
    private var refreshQueued = false
    private var renamingPool = false
    private var writingVolumeName = false
    private var lastScan = Date.distantPast
    private var accessNeedsUpdate = false
    private var detailsWindow: NSWindow?
    private var creationWindow: NSWindow?
    private var creationRecovery = [String: PoolRecord]()
    private var selectedPool: String?
    private var sidebarVolume: (mount: Mounted, label: String?)?
    private var bootSetup = false
    private var archiveInProgress: ArchiveAction?
    private var restoreStartup: (target: String, guid: String, since: Date)?
    private var cancelTitle: String { word("Abbrechen","Cancel","Annuler","Cancelar") }
    private var nextTitle: String { word("Weiter","Continue","Continuer","Continuar") }
    private var warning: Bool {
        failure != nil || catalog?.rows.contains(where: \.warning) == true || catalog?.pending.isEmpty == false ||
            catalog?.createRecoveries.isEmpty == false || !creationRecovery.isEmpty
    }

    private var pendingCreations: [PoolRecord] {
        let saved = catalog?.createRecoveries ?? []
        let unsaved = creationRecovery.values.filter { record in
            !saved.contains { $0.pool.caseInsensitiveCompare(record.pool) == .orderedSame }
        }
        return (saved + unsaved).sorted { $0.pool < $1.pool }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.autosaveName = "OpenZFS FSKit"
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(volumeRenamed(_:)),
            name: NSWorkspace.didRenameVolumeNotification, object: nil)
        draw()
        refresh()
        if AccessPlan.enrolled {
            Task {
                accessNeedsUpdate = await Task.detached(priority: .utility) {
                    if AccessPlan.ready {
                        try? AccessPlan.refreshStartupAgents()
                        return false
                    }
                    return true
                }.value
            }
        }
        Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    @objc nonisolated private func volumeRenamed(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    private func draw() {
        guard let button = item.button else { return }
        let label = warning ? word("OpenZFS – Prüfung erforderlich", "OpenZFS – check required",
                                   "OpenZFS – vérification nécessaire", "OpenZFS – revisar") : "OpenZFS FSKit"
        let busy = catalog?.rows.contains(where: { $0.activity?.active == true }) ?? false
        let symbol = busy ? "arrow.triangle.2.circlepath" : "externaldrive.connected.to.line.below"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ??
            NSImage(systemSymbolName: "externaldrive", accessibilityDescription: label)
        button.imagePosition = warning ? .imageLeading : .imageOnly
        button.attributedTitle = NSAttributedString(string: warning ? " ●" : "", attributes: [
            .foregroundColor: NSColor.systemRed, .font: NSFont.systemFont(ofSize: 13, weight: .bold)])
        button.toolTip = ([label] + (catalog?.rows.map { "\($0.pool) · \($0.status)" } ?? [])).joined(separator:"\n")
        button.setAccessibilityLabel(label)
    }

    private func refresh() {
        guard !refreshing else { refreshQueued = true; return }
        refreshing = true
        Task {
            defer {
                refreshing = false
                draw()
                if refreshQueued { refreshQueued = false; refresh() }
            }
            do {
                let (snapshot, sidebar) = try await Task.detached(priority: .utility) {
                    let snapshot = try Catalog.scan()
                    let sidebar = snapshot.rows.compactMap(\.availableMount).first.map { ($0, try? $0.displayName()) }
                    return (snapshot, sidebar)
                }.value
                catalog = snapshot
                lastScan = Date()
                updateSidebar(sidebar)
                failure = nil
            } catch { failure = error.localizedDescription }
            if let pool = selectedPool, detailsWindow?.isVisible == true, !renamingPool {
                if let moved = catalog?.rows.first(where: { $0.pendingRename?.original.pool == pool }) {
                    selectedPool = moved.pool
                }
                updateDetails(selectedPool ?? pool)
            }
            if failure == nil, !bootSetup, !performingJob, let catalog { checkRenameOffers(catalog) }
        }
    }

    private func updateSidebar(_ current: (Mounted, String?)?) {
        guard !writingVolumeName else { return }
        guard let (mounted, label) = current else { sidebarVolume = nil; return }
        let previous = sidebarVolume
        let sameMount = previous?.mount.id == mounted.id && previous?.mount.pool == mounted.pool
        sidebarVolume = (mounted, label ?? (sameMount ? previous?.label : nil))
        let renamed = sameMount && (previous?.mount.path != mounted.path ||
            (label != nil && previous?.label != label))
        // Establish the original Finder title even if the menu launches
        // after a mount. At login, give Finder time to finish starting.
        let loginMount = !sameMount && CommandLine.arguments.contains("--login-menu")
        guard renamed || !sameMount else { return }
        Task.detached(priority: .utility) {
            if loginMount { try? await Task.sleep(for: .seconds(4)) }
            let tools = Tools.installed
            if (try? tools.verify()) != nil { tools.refreshFinder(mounted) }
        }
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ text: String, _ symbol: String? = nil, enabled: Bool = true,
                     job: (@MainActor () async throws -> Void)? = nil) -> NSMenuItem {
        let entry = NSMenuItem(title: text, action: job == nil ? nil : #selector(performJob(_:)), keyEquivalent: "")
        entry.target = self
        entry.isEnabled = enabled && job != nil && !performingJob
        if let symbol { entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        if let job { jobs[ObjectIdentifier(entry)] = job }
        menu.addItem(entry)
        return entry
    }

    @objc private func performJob(_ sender: NSMenuItem) {
        guard !performingJob, let job = jobs[ObjectIdentifier(sender)] else { return }
        performingJob = true
        NSApp.activate()
        Task {
            defer { performingJob = false; refresh() }
            do { try await job() }
            catch { show("OpenZFS FSKit",error.localizedDescription) }
        }
    }

    private func show(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle:"OK")
        alert.runModal()
    }

    private func reveal(_ volume: Mounted) async throws {
        let tools = Tools.installed
        _ = try await Task.detached(priority: .userInitiated) {
            try tools.verify()
        }.value
        tools.refreshFinder(volume)
        guard try Mounted.all().contains(volume),
              NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: volume.path) else {
            throw PoolFailure(word("Volume nicht verfügbar.", "Volume unavailable.",
                                   "Volume indisponible.", "Volumen no disponible."))
        }
    }

    private func updateDetails(_ pool: String) {
        guard failure == nil, let row = catalog?.rows.first(where: { $0.pool == pool }),
              let record = row.record ?? row.pendingRename?.original else {
            detailsWindow?.close()
            selectedPool = nil
            show(pool, failure ?? word("Pool nicht mehr registriert.", "Pool no longer registered.",
                                        "Le pool n’est plus enregistré.", "El pool ya no está registrado."))
            return
        }
        let view = PoolDetails(row: row, record: record, pending: catalog?.pending[pool],
                               refreshed: lastScan, openFinder: { [weak self] in
            guard let self, let volume = row.availableMount, !self.performingJob else { return }
            self.performingJob = true
            Task {
                defer { self.performingJob = false }
                do { try await self.reveal(volume) }
                catch { self.show(pool, error.localizedDescription) }
            }
        }, close: { [weak self] in self?.detailsWindow?.close() })
        if pool == selectedPool, let window = detailsWindow, window.isVisible,
           let controller = window.contentViewController as? NSHostingController<PoolDetails> {
            controller.rootView = view
            return
        }
        let controller = NSHostingController(rootView: view)
        let window = DetailsWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.title = word("Pooldetails", "Pool details", "Détails du pool", "Detalles del pool")
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 570, height: 610))
        window.center()
        detailsWindow?.close()
        selectedPool = pool
        detailsWindow = window
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        jobs.removeAll()
        menu.removeAllItems()
        menu.addItem(.sectionHeader(title: "OpenZFS FSKit"))
        if let failure {
            add(menu, failure, "exclamationmark.triangle")
        } else if let catalog {
            if catalog.rows.isEmpty {
                add(menu, word("Keine Pools registriert","No registered pools","Aucun pool enregistré","No hay pools registrados"))
            }
            for row in catalog.rows {
                let pending = catalog.pending[row.pool]
                let icon = row.warning || pending != nil ? "exclamationmark.triangle.fill" :
                    (row.mount == nil ? "externaldrive" : "externaldrive.fill")
                let title = pending != nil && row.activity?.active != true ?
                    word("Austausch offen", "Replacement pending", "Remplacement en attente", "Sustitución pendiente") : row.status
                let child = NSMenu()
                child.autoenablesItems = false
                let entry = add(menu, "\(row.pool)   ·   \(title)", icon)
                entry.submenu = child
                entry.isEnabled = true
                populate(child,row,pending)
            }
            for record in pendingCreations {
                let conflict = catalog.rows.contains {
                    $0.pool.caseInsensitiveCompare(record.pool) == .orderedSame &&
                        ($0.mount != nil || $0.pendingRename != nil || $0.record != record)
                }
                add(menu, word("\(record.pool) registrieren…", "Register \(record.pool)…",
                               "Enregistrer \(record.pool)…", "Registrar \(record.pool)…"),
                    "exclamationmark.triangle", enabled: !conflict && !bootSetup) { [weak self] in
                    try await self?.recoverCreatedPool(record)
                }
            }
        } else {
            add(menu, word("Laufwerke werden geprüft …","Checking drives…","Vérification des disques…","Comprobando discos…"))
        }
        menu.addItem(.separator())
        if !AccessPlan.enrolled || accessNeedsUpdate {
            add(menu, accessTitle, "key", enabled: !bootSetup) { [weak self] in
                try await self?.configureAccess()
            }
        }
        add(menu,word("Pool anlegen…","Create pool…","Créer un pool…","Crear pool…"),"plus.circle") { [weak self] in
            try self?.create()
        }
        add(menu,word("Pool übernehmen…","Register existing pool…","Enregistrer un pool…","Registrar pool existente…"),
            "square.and.arrow.down") { [weak self] in try await self?.registerPool() }
        populateArchiveMenu()
        add(menu,word("Aktualisieren","Refresh","Actualiser","Actualizar"),"arrow.clockwise") { [weak self] in self?.refresh() }
        menu.addItem(.separator())
        add(menu,word("OpenZFS öffnen…","Open OpenZFS…","Ouvrir OpenZFS…","Abrir OpenZFS…"),"macwindow") { [weak self] in
            try await self?.openHost()
        }
        add(menu,word("Menü beenden","Quit menu","Quitter le menu","Salir del menú"),"power") {
            NSApp.terminate(nil)
        }
    }

    private func populateArchiveMenu() {
        let archives = NSMenu()
        archives.autoenablesItems = false
        let entry = add(menu, archiveInProgress?.progressTitle ?? ArchiveAction.menuTitle, "archivebox")
        entry.submenu = archives
        entry.isEnabled = true
        add(archives, ArchiveAction.create.title + "…", "archivebox") { [weak self] in
            try await self?.runArchive(.create)
        }
        add(archives, ArchiveAction.restore.title + "…", "arrow.uturn.backward") { [weak self] in
            try await self?.runArchive(.restore)
        }
        add(archives, CopyAssessmentView.title + "…", "doc.text.magnifyingglass") { [weak self] in
            guard let source = CopyAssessmentView.selectFolder() else { return }
            let data = try await Task.detached(priority: .userInitiated) {
                let tools = Tools.installed
                try tools.verify()
                return try tools.runGUICLI(["--gui", "archive", "check-source", source.path])
            }.value
            let report = try JSONDecoder().decode(CopyAssessmentView.self, from: data)
            self?.show(CopyAssessmentView.title, source.path + "\n\n" + report.description)
        }
        archives.addItem(.separator())
        add(archives, ArchiveAction.metadataTitle + "…", "info.circle") { [weak self] in
            self?.show(ArchiveAction.metadataTitle, ArchiveAction.metadataDetail)
        }
    }

    private func runArchive(_ action: ArchiveAction) async throws {
        let mounts = catalog?.rows.compactMap(\.availableMount).filter { action == .restore || !$0.readOnly } ?? []
        let pool = mounts.count == 1 ? URL(fileURLWithPath: mounts[0].path, isDirectory: true) : nil
        guard let paths = action.selectPaths(pool: pool) else { return }
        archiveInProgress = action
        defer { archiveInProgress = nil }
        let result = try await Task.detached(priority: .userInitiated) {
            let tools = Tools.installed
            try tools.verify()
            return try ArchiveAction.receipt(tools.runGUICLI(action.arguments(source: paths.source,
                                                                             destination: paths.destination)))
        }.value
        show(action.successTitle, [paths.destination.path, result.notice].compactMap { $0 }.joined(separator: "\n\n"))
    }

    private func openHost() async throws {
        let tools = try await Task.detached(priority: .userInitiated) {
            let tools = Tools.installed
            try tools.verify()
            return tools
        }.value
        let workspace = NSWorkspace.shared
        let host = workspace.runningApplications.first {
            !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().path == tools.host.path
        }
        // Check the mount table again when the action is invoked. The menu
        // snapshot can predate a mount or an operation in progress.
        let mounts = try? Mounted.all()
        let busy = catalog == nil || failure != nil || catalog?.rows.contains(where: {
            $0.activity?.active == true ||
            (try? Catalog.read(Catalog.statusFile($0.pool), as: Activity.self))?.active == true
        }) == true
        switch HostAction.choose(running: host != nil, mounted: mounts.map { !$0.isEmpty }, busy: busy) {
        case .activate:
            // Opening the URL of an already running host can cause PlugInKit
            // to terminate the very extension that services its volumes.
            if let host {
                NSApp.yieldActivation(to: host)
                if host.activate(from: .current, options: [.activateAllWindows]) { return }
            }
        case .launch:
            let config = NSWorkspace.OpenConfiguration()
            config.allowsRunningApplicationSubstitution = false
            workspace.openApplication(at: tools.host, configuration: config, completionHandler: nil)
            return
        case .overview:
            break
        }
        let volumes = (mounts ?? []).map { "\($0.pool)   ·   \($0.path)" }
        let hint = word("Verwalte deine Pools über das Menüleistensymbol. Das App-Fenster kannst du nach dem Auswerfen öffnen.",
                        "Manage pools from the menu bar. You can open the app window after ejecting the volumes.",
                        "Gérez les pools depuis la barre des menus. Vous pourrez ouvrir la fenêtre après l’éjection des volumes.",
                        "Gestiona los pools desde la barra de menús. Podrás abrir la ventana tras expulsar los volúmenes.")
        show("OpenZFS FSKit", (volumes + [hint]).joined(separator: "\n\n"))
    }

    private var accessTitle: String {
        if AccessPlan.enrolled {
            return word("Poolzugriff aktualisieren…", "Update pool access…", "Mettre à jour l’accès aux pools…",
                        "Actualizar el acceso a los pools…")
        }
        return word("Poolzugriff einrichten…", "Set up pool access…", "Configurer l’accès aux pools…",
                    "Configurar el acceso a los pools…")
    }

    private func configureAccess() async throws {
        let detail = AccessPlan.enrolled ? word(
            "Bestätige die Aktualisierung des Systemdienstes mit einem Administratorkonto.",
            "Approve the system service update with an administrator account.",
            "Autorisez la mise à jour du service système avec un compte administrateur.",
            "Autoriza la actualización del servicio del sistema con una cuenta de administrador.") : word(
            "Bestätige die Einrichtung einmal mit einem Administratorkonto. Danach kann dieses Benutzerkonto OpenZFS-Pools auf geeigneten externen Partitionen ohne erneute Adminfreigabe verwalten.",
            "Approve setup once with an administrator account. This user account can then manage OpenZFS pools on eligible external partitions without another administrator approval.",
            "Validez la configuration une fois avec un compte administrateur. Ce compte utilisateur pourra ensuite gérer les pools OpenZFS sur les partitions externes admissibles sans nouvelle autorisation.",
            "Aprueba la configuración una vez con una cuenta de administrador. Después, esta cuenta de usuario podrá administrar los pools OpenZFS en particiones externas compatibles sin otra autorización.")
        guard confirm(accessTitle, detail) else { return }
        bootSetup = true
        let progress = progressWindow(accessTitle, text: word(
            "Poolzugriff wird eingerichtet…", "Setting up pool access…",
            "Configuration de l’accès aux pools…", "Configurando el acceso a los pools…"))
        defer { progress.close(); bootSetup = false; refresh() }
        try await Task.detached(priority: .userInitiated) { try AccessPlan.enable() }.value
        accessNeedsUpdate = false
    }

    private func startup(_ record: PoolRecord, disable: Bool = false) {
        guard disable || AccessPlan.enrolled else {
            show(record.pool, AccessPlan.unavailable)
            return
        }
        let prompt = NSAlert()
        prompt.messageText = record.pool
        prompt.informativeText = disable ? word(
            "Beim nächsten Systemstart bleibt dieser Pool getrennt. Die Daten bleiben erhalten.",
            "This pool will stay disconnected on the next boot. Its data will be preserved.",
            "Ce pool restera déconnecté au prochain démarrage. Ses données seront conservées.",
            "El pool seguirá desconectado en el próximo arranque. Sus datos se conservarán.") : word(
            "Der Pool wird jetzt und bei jedem Systemstart im Hintergrund verbunden. Falls nötig, wird es bei der Anmeldung erneut versucht.",
            "The pool connects in the background now and at startup, with a second attempt at login if needed.",
            "Le pool sera connecté en arrière-plan maintenant et au démarrage. Si nécessaire, un nouvel essai aura lieu à l’ouverture de session.",
            "El pool se conectará en segundo plano ahora y al iniciar el sistema. Si es necesario, se intentará de nuevo al iniciar sesión.")
        prompt.addButton(withTitle: disable ? word("Deaktivieren", "Disable", "Désactiver", "Desactivar") :
                             word("Einrichten", "Set up", "Configurer", "Configurar"))
        prompt.addButton(withTitle: cancelTitle)
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        bootSetup = true
        Task {
            defer { bootSetup = false; refresh() }
            let progress = progressWindow(record.pool, text: disable ? word(
                "Autostart wird deaktiviert…", "Disabling automatic startup…",
                "Désactivation du démarrage automatique…", "Desactivando el inicio automático…") : word(
                "Autostart wird eingerichtet…", "Setting up automatic startup…",
                "Configuration du démarrage automatique…", "Configurando el inicio automático…"))
            do {
                defer { progress.close() }
                try await Task.detached(priority: .userInitiated) {
                    let plan = BootPlan(record)
                    if disable { try plan.disable() } else { try plan.enable() }
                }.value
            } catch { show(record.pool, error.localizedDescription) }
        }
    }

    private func mount(_ record: PoolRecord, usingStartup configured: Bool) async throws {
        let progress = progressWindow(record.pool, text: word("Pool wird verbunden…", "Connecting the pool…",
                                      "Connexion du pool…", "Conectando el pool…"))
        if configured {
            defer { progress.close() }
            try await Task.detached(priority: .userInitiated) { try BootPlan(record).reconnect() }.value
            return
        }
        let outcome: MountStartup
        let worker: ManualMount
        do {
            defer { progress.close() }
            worker = try await Task.detached(priority: .userInitiated) { try ManualMount.start(record) }.value
            outcome = await Task.detached(priority: .userInitiated) { worker.waitForStartup() }.value
        }
        Task { [weak self] in
            let failure = await Task.detached(priority: .utility) { worker.waitForExport() }.value
            guard let self else { return }
            self.refresh()
            if case .mounted = outcome, let failure {
                NSApp.activate()
                self.show(record.pool, failure.localizedDescription)
            }
        }
        if case .failed(let reason) = outcome { throw PoolFailure(reason) }
    }

    private var renameTitle: String {
        word("Pool umbenennen…", "Rename pool…", "Renommer le pool…", "Renombrar pool…")
    }

    private var volumeRenameTitle: String {
        word("Finder-Anzeigenamen ändern…", "Change Finder display name…",
             "Modifier le nom affiché dans le Finder…", "Cambiar el nombre en Finder…")
    }

    private func renameVolume(_ volume: Mounted) async throws {
        let current = try await Task.detached(priority: .userInitiated) { try volume.displayName() }.value
        let prompt = word("Gib den Namen ein, der im Finder angezeigt werden soll.",
                          "Enter the name to display in Finder.",
                          "Saisissez le nom à afficher dans le Finder.",
                          "Introduce el nombre que se mostrará en Finder.")
        guard let label = input(volumeRenameTitle, prompt, initial: current), label != current else { return }
        guard Mounted.validLabel(label) else {
            throw PoolFailure(word(
                "Verwende 1–255 UTF-8-Bytes und vermeide einen Punkt am Anfang, /, : und Leerzeichen am Rand.",
                "Use 1–255 UTF-8 bytes and avoid a leading period, /, : and spaces at either end.",
                "Utilisez 1 à 255 octets UTF-8. Évitez le point initial, /, : et les espaces aux extrémités.",
                "Usa de 1 a 255 bytes UTF-8. Evita un punto inicial, /, : y espacios al principio o al final."))
        }
        writingVolumeName = true
        defer { writingVolumeName = false }
        let updated: Mounted? = try await Task.detached(priority: .userInitiated) {
            let tools = Tools.installed
            let verified = (try? tools.verify()) != nil
            // Record the old title before asking macOS to advance it.
            if verified { tools.refreshFinder(volume) }
            try volume.renameLabel(label)
            guard verified, let mounted = (try? Mounted.all())?.first(where: {
                $0.pool == volume.pool && $0.id == volume.id && !$0.readOnly
            }) else { return nil }
            tools.refreshFinder(mounted)
            return mounted
        }.value
        if let updated { sidebarVolume = (updated, label) }
    }

    private func checkRenameOffers(_ catalog: Catalog) {
        if let restore = restoreStartup {
            if let record = catalog.rows.compactMap(\.record).first(where: {
                $0.pool == restore.target && $0.guid == restore.guid
            }) {
                restoreStartup = nil
                NSApp.activate()
                startup(record)
                return
            }
            if Date().timeIntervalSince(restore.since) > 600 { restoreStartup = nil }
        }
        for row in catalog.rows where row.mount == nil && catalog.pending[row.pool] == nil {
            let path = RenameOffer.path(row.pool)
            guard let offer = try? Catalog.read(path, as: RenameOffer.self), offer.matches(row),
                  unlink(path.path) == 0 else { continue }
            performingJob = true
            NSApp.activate()
            Task {
                defer { performingJob = false; refresh() }
                do { try await renamePool(offer.record, suggested: offer.label.name) }
                catch { show(renameTitle, error.localizedDescription) }
            }
            return
        }
    }

    private func renamePool(_ record: PoolRecord, suggested: String? = nil) async throws {
        guard AccessPlan.enrolled else { throw PoolFailure(AccessPlan.unavailable) }
        let plan = BootPlan(record)
        let configured = plan.installed
        let question = word("Auch den ZFS-Pool umbenennen?", "Rename the ZFS pool too?",
                            "Renommer aussi le pool ZFS ?", "¿Renombrar también el pool ZFS?")
        let intro = word("Der Finder-Anzeigename wurde gespeichert.", "The Finder display name has been saved.",
                         "Le nom affiché dans le Finder a été enregistré.", "Se ha guardado el nombre de Finder.")
        let hint = word("Der Pool ist ausgeworfen. Der neue Name gilt auch auf den Laufwerken. Verwende 1–63 Zeichen aus A–Z, a–z, 0–9 und . _ - und beginne mit einem Buchstaben.",
                        "The pool is ejected. The new name is written to the drives. Use 1–63 characters from A–Z, a–z, 0–9 and . _ - starting with a letter.",
                        "Le pool est démonté. Le nouveau nom sera écrit sur les disques. Utilisez 1 à 63 caractères parmi A–Z, a–z, 0–9 et . _ - en commençant par une lettre.",
                        "El pool está desmontado. Se escribirá el nombre nuevo en las unidades. Usa de 1 a 63 caracteres de A–Z, a–z, 0–9 y . _ - y empieza por una letra.")
        let note = word("Der Autostart wird zuvor deaktiviert. Nach dem Umbenennen kannst du ihn erneut einrichten.",
                        "Automatic startup will be disabled first. You can enable it again after renaming.",
                        "Le démarrage automatique sera désactivé. Vous pourrez le réactiver après le changement de nom.",
                        "Se desactivará el inicio automático. Podrás volver a activarlo después del cambio de nombre.")
        let description = [suggested == nil ? nil : intro, hint, configured ? note : nil]
            .compactMap { $0 }.joined(separator: "\n\n")
        guard let target = input(suggested == nil ? renameTitle : question,
                                 record.pool + "\n\n" + description, initial:suggested ?? record.pool) else { return }
        guard nameOK(target), record.pool.caseInsensitiveCompare(target) != .orderedSame,
              catalog?.rows.contains(where: { $0.pool.caseInsensitiveCompare(target) == .orderedSame }) == false else {
            show(renameTitle, word("Wähle einen gültigen, noch freien Namen.", "Choose a valid, unused name.",
                                   "Choisissez un nom valide et disponible.", "Elige un nombre válido y libre."))
            return
        }
        try await performPoolRename(record, to: target, disablingStartup: configured)
    }

    private func resumePoolRename(_ journal: PoolRenameJournal, finalize: Bool) async throws {
        let alert = NSAlert()
        alert.messageText = "\(journal.original.pool) → \(journal.newName)"
        alert.informativeText = finalize ? word(
            "Die App prüft den neuen Namen auf den Laufwerken und schließt die lokale Registrierung ab.",
            "The app checks the new name on the drives and completes the local registration.",
            "L’app vérifie le nouveau nom sur les disques et termine l’enregistrement local.",
            "La app comprueba el nombre nuevo en las unidades y completa el registro local.") : word(
            "Die App prüft den ursprünglichen Namen auf den Laufwerken und versucht die Umbenennung erneut.",
            "The app checks the original name on the drives and retries the rename.",
            "L’app vérifie le nom d’origine sur les disques et réessaie de renommer le pool.",
            "La app comprueba el nombre original en las unidades y vuelve a intentar el cambio de nombre.")
        alert.addButton(withTitle: nextTitle)
        alert.addButton(withTitle: cancelTitle)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        try await performPoolRename(journal.original, to: journal.newName, recovery: journal, finalize: finalize)
    }

    private func performPoolRename(_ record: PoolRecord, to target: String, disablingStartup: Bool = false,
                                   recovery: PoolRenameJournal? = nil, finalize: Bool = false) async throws {
        renamingPool = true
        defer { renamingPool = false }
        let progress = renameProgress(target, finalize: finalize)
        do {
            defer { progress.close() }
            if disablingStartup {
                try await Task.detached(priority: .userInitiated) {
                    try Catalog.checkRename(record, to: target, recovery: nil, finalize: false)
                    try BootPlan(record).disable()
                }.value
            }
            try await Task.detached(priority: .userInitiated) {
                try Request.rename(record, to: target, recovery: recovery, finalize: finalize)
            }.value
        } catch {
            try await reportPoolRenameFailure(error, record: record, target: target, disablingStartup: disablingStartup)
            return
        }
        if selectedPool == record.pool { selectedPool = target }
        if disablingStartup { restoreStartup = (target, record.guid, Date()) }
        show(target, word("Der Pool wurde umbenannt und lokal registriert.",
                          "The pool was renamed and registered on this Mac.",
                          "Le pool a été renommé et enregistré sur ce Mac.",
                          "Se ha cambiado el nombre del pool y se ha registrado en este Mac."))
    }

    private func reportPoolRenameFailure(_ error: Error, record: PoolRecord, target: String,
                                         disablingStartup: Bool) async throws {
        let latest = await Task.detached(priority: .utility) { try? Catalog.scan() }.value
        let journal = PoolRenameJournal(original: record, newName: target)
        let pending = latest?.rows.first(where: { $0.pendingRename == journal })
        var detail = error.localizedDescription
        if let pending {
            detail += "\n\n" + word(
                "Wähle „Umbenennung abschließen…“ im Pool-Menü, wenn der neue Name bereits auf den Laufwerken steht.",
                "Choose Complete rename… in the pool menu if the new name is already on the drives.",
                "Choisissez « Finaliser le changement de nom… » dans le menu du pool si les disques portent déjà le nouveau nom.",
                "Selecciona «Completar el cambio de nombre…» en el menú del pool si las unidades ya tienen el nuevo nombre.")
            if pending.pool == record.pool {
                detail += " " + word(
                    "„Umbenennung erneut versuchen…“ prüft den ursprünglichen Namen und wiederholt den Vorgang.",
                    "Retry rename… checks the original name and repeats the operation.",
                    "« Réessayer le changement de nom… » vérifie le nom d’origine et relance l’opération.",
                    "«Reintentar el cambio de nombre…» comprueba el nombre original y repite la operación.")
            }
        }
        if disablingStartup, !BootPlan(record).installed {
            detail += "\n\n" + word("Der Autostart für diesen Pool ist deaktiviert.",
                                     "Automatic startup for this pool is disabled.",
                                     "Le démarrage automatique de ce pool est désactivé.",
                                     "El inicio automático de este pool está desactivado.")
            if let latest, pending == nil, latest.pending[record.pool] == nil,
               latest.rows.contains(where: { $0.record == record && $0.mount == nil && !$0.mismatch }) {
                show(renameTitle, detail)
                startup(record)
                return
            }
            if pending != nil || latest?.rows.contains(where: { $0.pool == target && $0.record?.guid == record.guid }) == true {
                restoreStartup = (target, record.guid, Date())
            }
        }
        throw PoolFailure(detail)
    }

    private func renameProgress(_ target: String, finalize: Bool) -> NSWindow {
        let text = finalize ? word("Umbenennung wird geprüft und abgeschlossen…",
                                   "Checking and completing the rename…",
                                   "Vérification et finalisation du changement de nom…",
                                   "Comprobando y finalizando el cambio de nombre…") :
            word("Pool wird geprüft und umbenannt…", "Checking and renaming the pool…",
                 "Vérification et changement de nom du pool…", "Comprobando y cambiando el nombre del pool…")
        return progressWindow(target, text: text)
    }

    private func progressWindow(_ title: String, text: String, label: NSTextField? = nil) -> NSWindow {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let stack = NSStackView(views: [spinner, label ?? NSTextField(labelWithString: text)])
        stack.alignment = .centerY
        stack.spacing = 12
        let size = stack.fittingSize
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.width + 48, height: size.height + 40),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        stack.setFrameOrigin(NSPoint(x: 24, y: 20))
        stack.setFrameSize(size)
        window.contentView?.addSubview(stack)
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private static func showScanProgress(_ update: PoolScanProgress, in label: NSTextField, window: NSWindow) {
        guard window.isVisible, let stack = label.superview as? NSStackView,
              let examined = Int64(exactly: update.examined), let total = Int64(exactly: update.total) else { return }
        let phase = update.resilvering ?
            word("Wiederaufbau", "Rebuild", "Reconstruction", "Reconstrucción") :
            word("Datenprüfung", "Scrub", "Vérification des données", "Verificación de datos")
        let scannedSize = ByteCountFormatter.string(fromByteCount: examined, countStyle: .file)
        let totalSize = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        label.stringValue = "\(phase) · \(scannedSize) / \(totalSize)"
        let size = stack.fittingSize
        let width = max(window.contentView?.bounds.width ?? 0, size.width + 48)
        window.setContentSize(NSSize(width: width, height: size.height + 40))
        stack.setFrameSize(size)
    }

    private func maintenance(_ args: [String], expecting record: PoolRecord? = nil,
                             recheck: (@Sendable () throws -> Void)? = nil) async throws {
        let operation = args[0], pool = args[1]
        let text: String
        switch operation {
        case "create": text = word("Pool wird angelegt…", "Creating the pool…", "Création du pool…", "Creando el pool…")
        case "destroy": text = word("Pool wird gelöscht…", "Destroying the pool…", "Suppression du pool…", "Eliminando el pool…")
        case "register-config", "register-created":
            text = word("Pool wird registriert…", "Registering the pool…",
                        "Enregistrement du pool…", "Registrando el pool…")
        case "scrub": text = word("Datenprüfung läuft…", "Scrubbing the pool…", "Vérification des données…", "Verificando los datos…")
        case "snapshot": text = word("Snapshot wird angelegt…", "Creating the snapshot…",
                                     "Création de l’instantané…", "Creando la instantánea…")
        case "replace": text = word("Laufwerk wird wiederaufgebaut…", "Rebuilding the drive…",
                                    "Reconstruction du disque…", "Reconstruyendo la unidad…")
        default: text = word("Pool und Laufwerke werden geprüft…", "Checking the pool and drives…",
                             "Vérification du pool et des disques…", "Comprobando el pool y las unidades…")
        }
        let label = NSTextField(labelWithString: text)
        let progress = progressWindow(pool, text: text, label: label)
        let report: String
        do {
            defer { progress.close() }
            report = try await Task.detached(priority: .userInitiated) {
                try Request.runGUI(args, expecting: record, recheck: recheck, progress: { update in
                    Task { @MainActor in Self.showScanProgress(update, in: label, window: progress) }
                })
            }.value
        } catch {
            if ["plan", "replace", "finalize"].contains(operation),
               await Task.detached(priority: .utility, operation: {
                   (try? Catalog.scan().pending[pool]) != nil
               }).value {
                let recovery = word("Der Austausch ist weiterhin offen. Nutze im Pool-Menü „Wiederaufbau abschließen…“ oder versuche den Wiederaufbau mit derselben Ersatzpartition erneut.",
                                    "The replacement is still pending. Use Finalize replacement… in the pool menu or retry with the same replacement partition.",
                                    "Le remplacement est toujours en attente. Choisissez « Finaliser le remplacement… » ou recommencez avec la même partition.",
                                    "La sustitución sigue pendiente. Usa «Finalizar sustitución…» o vuelve a intentarlo con la misma partición.")
                throw PoolFailure(error.localizedDescription + "\n\n" + recovery)
            }
            throw error
        }
        var result = word("Vorgang abgeschlossen.", "Completed.", "Opération terminée.", "Operación completada.")
        if operation == "status" {
            result = report
        } else if operation == "register-config" || operation == "register-created" {
            result = word("Der Pool wurde lokal registriert.", "The pool was registered on this Mac.",
                          "Le pool a été enregistré sur ce Mac.", "El pool se ha registrado en este Mac.")
        } else if operation == "plan" {
            result = word("Der Austauschplan wurde geprüft.", "The replacement plan was checked.",
                          "Le plan de remplacement a été vérifié.", "Se ha comprobado el plan de sustitución.")
        } else if operation == "replace",
                  await Task.detached(priority: .utility, operation: {
                      (try? Catalog.scan().pending[pool]) != nil
                  }).value {
            result = word("Der Wiederaufbau wurde geprüft. Schließe die Registrierung mit „Wiederaufbau abschließen…“ ab.",
                          "The rebuild was verified. Choose Finalize replacement… to complete registration.",
                          "La reconstruction a été vérifiée. Choisissez « Finaliser le remplacement… » pour terminer l’enregistrement.",
                          "Se ha comprobado la reconstrucción. Selecciona «Finalizar sustitución…» para completar el registro.")
        }
        show(pool, result)
    }

    private func recoverCreatedPool(_ record: PoolRecord, detail: String? = nil, saved: Bool = true) async throws {
        let conflict = await Task.detached(priority: .utility) {
            Catalog.creationRecoveries().contains {
                $0.pool.caseInsensitiveCompare(record.pool) == .orderedSame && $0 != record
            }
        }.value
        guard !conflict else {
            throw PoolFailure(word("Für diesen Poolnamen wurde eine andere Wiederaufnahme gespeichert.",
                                   "A different registration is awaiting recovery for this pool name.",
                                   "Un autre enregistrement est en attente pour ce nom de pool.",
                                   "Hay otro registro pendiente para este nombre de pool."))
        }
        let prompt = NSAlert()
        prompt.messageText = record.pool
        let next = word("Der Pool wurde angelegt. Prüfe seine Laufwerke erneut und schließe die lokale Registrierung ab.",
                        "The pool was created. Verify its drives again and complete its local registration.",
                        "Le pool a été créé. Vérifiez à nouveau ses disques et terminez l’enregistrement local.",
                        "El pool se ha creado. Comprueba de nuevo las unidades y completa el registro local.")
        let unsaved = word("Die Wiederaufnahme konnte nicht dauerhaft gespeichert werden. Sie steht bis zum Beenden des Menüs zur Verfügung.",
                           "The recovery could not be saved. You can resume until you quit the menu.",
                           "La reprise n’a pas pu être enregistrée. Elle reste possible jusqu’à la fermeture du menu.",
                           "No se pudo guardar la recuperación. Puedes reanudarla hasta que cierres el menú.")
        prompt.informativeText = [detail, next, "GUID \(record.guid)\n\n" + record.members.joined(separator: "\n"),
                                  saved ? nil : unsaved].compactMap { $0 }.joined(separator: "\n\n")
        prompt.addButton(withTitle: word("Registrieren", "Register", "Enregistrer", "Registrar"))
        prompt.addButton(withTitle: cancelTitle)
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        try await maintenance(["register-created", record.pool], expecting: record)
        creationRecovery.removeValue(forKey: record.pool)
    }

    private func populate(_ sub: NSMenu, _ row: Row, _ pending: Pending?) {
        let name = row.pool
        if let volume = row.availableMount {
            add(sub,word("Im Finder öffnen","Open in Finder","Afficher dans le Finder","Abrir en Finder"),"folder") { [weak self] in
                try await self?.reveal(volume)
            }
            add(sub, volumeRenameTitle, "pencil", enabled: !volume.readOnly) { [weak self] in
                try await self?.renameVolume(volume)
            }
            add(sub,word("Auswerfen…","Eject…","Éjecter…","Expulsar…"),"eject") { [weak self] in
                try await Task.detached(priority: .userInitiated) { try volume.eject() }.value
                self?.show(name,word("Der Pool wird exportiert. Trenne das Gehäuse erst, wenn im Menü „Ausgeworfen“ steht und keine Warnung angezeigt wird.",
                    "Exporting the pool. Wait for Unmounted with no warnings in the menu before unplugging.",
                    "Exportation en cours. Avant de débrancher, attendez que le menu affiche « Démonté » sans avertissement.",
                    "Exportando el pool. Antes de desconectar, espera a que el menú muestre «Desmontado» sin avisos."))
            }
        }
        if let journal = row.pendingRename {
            let ready = row.renameRecoveryReady && pending == nil && !bootSetup
            add(sub, word("Umbenennung abschließen…", "Complete rename…",
                          "Finaliser le changement de nom…", "Completar el cambio de nombre…"),
                "checkmark.circle", enabled: ready) { [weak self] in
                try await self?.resumePoolRename(journal, finalize: true)
            }
            if row.pool == journal.original.pool {
                add(sub, word("Umbenennung erneut versuchen…", "Retry rename…",
                              "Réessayer le changement de nom…", "Reintentar el cambio de nombre…"),
                    "arrow.clockwise", enabled: ready) { [weak self] in
                    try await self?.resumePoolRename(journal, finalize: false)
                }
            }
            return
        }
        guard let record = row.record else { return }
        let idle = row.mount == nil && row.activity?.active != true && !row.mismatch
        let all = idle && row.missing.isEmpty && pending == nil
        let plan = BootPlan(record)
        let configured = plan.installed
        if row.availableMount == nil {
            let ready = BootPlan.eligible(row, record: record, pending: pending, reconnecting: true) && !bootSetup
            add(sub,word("Verbinden…","Mount…","Monter…","Montar…"),"externaldrive.badge.plus",enabled:ready) { [weak self] in
                try await self?.mount(record, usingStartup: configured)
            }
        }
        let toggleTitle = configured ?
            word("Autostart deaktivieren…", "Disable automatic startup…",
                 "Désactiver le démarrage automatique…", "Desactivar inicio automático…") :
            word("Beim Systemstart verbinden…", "Connect at startup…",
                 "Connecter au démarrage…", "Conectar al iniciar…")
        add(sub, toggleTitle, configured ? "checkmark.circle.fill" : "power",
            enabled: !bootSetup && row.mount == nil && row.activity?.active != true &&
                (configured || (AccessPlan.enrolled && !row.mismatch && row.missing.isEmpty && pending == nil))) { [weak self] in
            self?.startup(record, disable: configured)
        }
        add(sub,word("Details und Laufwerke…","Details and drives…","Détails et disques…","Detalles y discos…"),
            "info.circle") { [weak self] in
            self?.updateDetails(name)
            self?.detailsWindow?.makeKeyAndOrderFront(nil)
        }
        add(sub, renameTitle, "pencil", enabled: all && !bootSetup) { [weak self] in try await self?.renamePool(record) }
        sub.addItem(.separator())
        add(sub,word("Status prüfen…","Check status…","Vérifier l’état…","Comprobar estado…"),
            "checkmark.shield", enabled: all || (row.availableMount != nil && !row.mismatch)) { [weak self] in
                if row.availableMount != nil {
                    self?.updateDetails(name)
                    self?.detailsWindow?.makeKeyAndOrderFront(nil)
                } else { try await self?.maintenance(["status",name], expecting: record) }
            }
        add(sub,word("Daten prüfen (Scrub)…","Scrub pool…","Vérifier les données (scrub)…","Verificar datos (scrub)…"),
            "stethoscope", enabled: all || (row.availableMount?.readOnly == false && !row.mismatch && pending == nil)) { [weak self] in
                if let volume = row.availableMount {
                    try await Task.detached(priority: .userInitiated) {
                        try Tools.installed.startLiveScrub(record, volume: volume)
                    }.value
                    self?.refresh()
                    self?.updateDetails(name)
                    self?.detailsWindow?.makeKeyAndOrderFront(nil)
                } else { try await self?.maintenance(["scrub",name], expecting: record) }
            }
        add(sub,word("Snapshot anlegen…","Create snapshot…","Créer un instantané…","Crear instantánea…"),
            "camera",enabled:all) { [weak self] in
            if let label = self?.input("Snapshot · \(name)", "Snapshot", initial:"snapshot-\(Int(Date().timeIntervalSince1970))") {
                try await self?.maintenance(["snapshot",name,label], expecting: record)
            }
        }
        if let pending {
            let pair = [pending.original.members[pending.slot],pending.target.members[pending.slot]]
            add(sub,word("Wiederaufbau abschließen…","Finalize replacement…","Finaliser le remplacement…","Finalizar sustitución…"),
                "checkmark.circle",enabled:idle) { [weak self] in
                try await self?.maintenance(["finalize",name] + pair, expecting: record)
            }
        }
        add(sub,word("Auf Ersatzlaufwerk wiederaufbauen…","Rebuild on replacement drive…","Reconstruire sur un disque de remplacement…",
                     "Reconstruir en una unidad de repuesto…"),"arrow.triangle.2.circlepath",enabled:idle && !configured && row.missing.count == 1) { [weak self] in
                try await self?.replace(row, record, pending)
        }
        if row.availableMount != nil {
            add(sub,word("Für Wartung zuerst auswerfen","Eject before maintenance","Éjecter avant la maintenance","Expulsar antes del mantenimiento"))
        }
        sub.addItem(.separator())
        if configured {
            add(sub,word("Vor Austausch oder Löschen Autostart deaktivieren", "Disable startup before replacement or deletion",
                         "Désactiver le démarrage avant remplacement ou suppression", "Desactiva el inicio antes de sustituir o eliminar"))
        }
        add(sub,word("Pool löschen…","Destroy pool…","Détruire le pool…","Eliminar pool…"),"trash",enabled:all && !configured) { [weak self] in
            let message = word("Alle Daten und Snapshots dieses Pools gehen verloren. Die Partitionstabellen bleiben erhalten.",
                               "All data and snapshots in this pool will be lost. Partition tables are preserved.",
                               "Les données et instantanés de ce pool seront perdus. Les tables de partition seront conservées.",
                               "Se perderán todos los datos y las instantáneas de este pool. Se conservan las tablas de particiones.")
            if self?.confirm(name,message + "\n\nGUID \(record.guid)\n" + record.members.joined(separator:"\n")) == true {
                try await self?.maintenance(["destroy",name,record.guid], expecting: record)
            }
        }
    }

    private func input(_ title: String, _ detail: String, initial: String = "", danger: Bool = false) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let field = NSTextField(frame: NSRect(x:0,y:0,width:385,height:26))
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if danger {
            alert.alertStyle = .critical
            alert.addButton(withTitle:cancelTitle)
            alert.addButton(withTitle:word("Bestätigen","Confirm","Confirmer","Confirmar")).hasDestructiveAction = true
        } else {
            alert.addButton(withTitle:nextTitle)
            alert.addButton(withTitle:cancelTitle)
        }
        guard alert.runModal() == (danger ? .alertSecondButtonReturn : .alertFirstButtonReturn) else { return nil }
        return field.stringValue
    }

    private func confirm(_ pool: String, _ text: String) -> Bool {
        let prompt = word("Gib zur Bestätigung den Poolnamen ein.", "Type the pool name to confirm.",
                          "Saisissez le nom du pool pour confirmer.", "Escribe el nombre del pool para confirmar.")
        return input(pool, text + "\n\n" + prompt,danger:true) == pool
    }

    private var noCandidate: String {
        word("Du brauchst freie, nicht eingehängte Laufwerke mit je einer leeren GPT-Partition vom Typ ZFS. Prüfe die Verkabelung und die Partitionsgröße. Es wird nichts formatiert.",
             "You need available, unmounted drives, each with one empty GPT partition of type ZFS. Check the connections and partition size. No drives will be formatted.",
             "Il faut des disques disponibles et non montés, chacun avec une partition GPT vide de type ZFS. Vérifiez les branchements et la taille de la partition. Aucun disque ne sera formaté.",
             "Necesitas unidades libres y sin montar, cada una con una partición GPT vacía de tipo ZFS. Comprueba las conexiones y el tamaño de la partición. No se formateará ninguna unidad.")
    }

    private func choose(_ title: String, from options: [Partition], count: Int) throws -> [Partition]? {
        guard options.count >= count else { throw PoolFailure(noCandidate) }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = word("Wähle genau \(count). Kontrolliere Gerät und Partitions-UUID.",
                                     "Select exactly \(count). Check the device and partition UUID.",
                                     "Sélectionnez exactement \(count). Vérifiez le disque et l’UUID de partition.",
                                     "Selecciona exactamente \(count). Comprueba el disco y el UUID de partición.")
        let boxes = options.map { NSButton(checkboxWithTitle: $0.description,target:nil,action:nil) }
        let stack = NSStackView(views:boxes)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        let button = alert.addButton(withTitle:nextTitle)
        alert.addButton(withTitle:cancelTitle)
        button.isEnabled = false
        let timer = Timer(timeInterval:0.1,repeats:true) { _ in
            MainActor.assumeIsolated { button.isEnabled = boxes.filter { $0.state == .on }.count == count }
        }
        RunLoop.main.add(timer, forMode:.modalPanel)
        // A mount can change any of the candidate drives while this
        // modal picker is open. Dismiss the stale list immediately.
        let center = NSWorkspace.shared.notificationCenter
        let observation = center.addObserver(forName: NSWorkspace.didMountNotification,
                                             object: nil, queue: .main) { [weak alert] _ in
            MainActor.assumeIsolated {
                if let alert, NSApp.modalWindow === alert.window { NSApp.abortModal() }
            }
        }
        defer {
            center.removeObserver(observation)
            timer.invalidate()
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let selection = zip(boxes, options).compactMap { $0.state == .on ? $1 : nil }
        guard selection.count == count && Set(selection.map(\.parent)).count == count else { throw PoolFailure(noCandidate) }
        return selection
    }

    private func create() throws {
        if let creationWindow, creationWindow.isVisible {
            creationWindow.makeKeyAndOrderFront(nil)
            return
        }
        let model = CreationModel()
        let controller = NSHostingController(rootView: CreatePool(model: model))
        let window = DetailsWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.title = word("Pool anlegen", "Create pool", "Créer un pool", "Crear pool")
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 614, height: 636))
        window.center()
        model.close = { [weak window] in window?.close() }
        model.proceed = { [weak self, weak window, weak model] proposed in
            guard let self, let window, let model, window.isVisible, !self.performingJob else { return }
            self.performingJob = true
            defer { self.performingJob = false; self.refresh() }
            guard !self.pendingCreations.contains(where: {
                $0.pool.caseInsensitiveCompare(proposed.name) == .orderedSame ||
                    !Set($0.members).isDisjoint(with: proposed.drives.map(\.uuid))
            }) else {
                self.show(proposed.name, word("Schließe zuerst die offene Pool-Registrierung ab.",
                                               "Complete the pending pool registration first.",
                                               "Terminez d’abord l’enregistrement du pool en attente.",
                                               "Completa primero el registro pendiente del pool."))
                return
            }
            let message = word("Diese Laufwerke werden für den neuen Pool initialisiert. Vorhandene Daten können verloren gehen.",
                               "These drives will be initialized for the new pool. Existing data may be lost.",
                               "Ces disques seront initialisés pour le nouveau pool. Les données existantes risquent d’être perdues.",
                               "Se inicializarán estas unidades para el nuevo pool. Los datos existentes pueden perderse.")
            let count = proposed.drives.count
            let driveCount = word("\(count) Laufwerke", "\(count) drives", "\(count) disques", "\(count) unidades")
            let detail = "\(proposed.layout.title) · \(driveCount)\n" +
                proposed.drives.map(\.description).joined(separator: "\n") + "\n\n" + message
            guard self.confirm(proposed.name, detail) else { return }
            do {
                guard window.isVisible, proposed == model.proposal else { return }
                let unavailable = self.noCandidate
                try await self.maintenance(["create", proposed.name, proposed.layout.rawValue.lowercased()] +
                                           proposed.drives.map(\.uuid)) {
                    guard proposed.matches(try Catalog.scan(choose: true)) else {
                        throw PoolFailure(unavailable)
                    }
                }
                window.close()
            } catch {
                if let failure = error as? GUIProcessError,
                   let record = Request.creationRecoveryRecord(failure, proposal: proposed) {
                    self.creationRecovery[record.pool] = record
                    let saved = await Task.detached(priority: .utility) {
                        (try? Request.rememberCreateRecovery(record)) != nil
                    }.value
                    window.close()
                    do { try await self.recoverCreatedPool(record, detail: failure.localizedDescription, saved: saved) }
                    catch { self.show(record.pool, error.localizedDescription) }
                } else {
                    self.show(proposed.name, error.localizedDescription)
                }
            }
        }
        creationWindow = window
        window.makeKeyAndOrderFront(nil)
        model.scan()
    }

    private func replace(_ row: Row, _ record: PoolRecord, _ pending: Pending?) async throws {
        guard row.missing.count == 1, let old = row.missing.first, let i = record.members.firstIndex(of:old) else { return }
        let slot = i + 1
        let title = row.pool + " · " + word("Laufwerk \(slot)", "Drive \(slot)", "Disque \(slot)", "Unidad \(slot)")
        let unavailable = noCandidate
        let candidates: @Sendable () throws -> [Partition] = {
            let current = try Catalog.scan(choose: true, retryFor: row.pool)
            guard !BootPlan(record).installed, current.pending[row.pool] == pending,
                  current.rows.contains(where: {
                      $0.record == record && $0.mount == nil && $0.missing == [old] &&
                          !$0.mismatch && $0.activity?.active != true
                  }) else { throw PoolFailure(unavailable) }
            return current.options.filter { $0.size >= record.sizes[i] }
        }
        let options = try await Task.detached(priority: .userInitiated, operation: candidates).value
        let replacement: Partition
        if let pending {
            guard pending.slot == i, pending.original == record, let target = options.first(where: {
                $0.uuid == pending.target.members[i] && $0.size == pending.target.sizes[i]
            }) else { throw PoolFailure(noCandidate) }
            replacement = target
        } else {
            guard let selected = try choose(title,from:options,count:1) else { return }
            replacement = selected[0]
        }
        func launch(_ operation: String) async throws {
            try await maintenance([operation, row.pool, old, replacement.uuid], expecting: record) {
                guard try candidates().contains(replacement) else { throw PoolFailure(unavailable) }
            }
        }
        let new = replacement.uuid
        let message = word("Die neue Partition wird nach erfolgreicher Prüfung überschrieben. Halte den Mac eingeschaltet und das Gehäuse während des Wiederaufbaus verbunden.",
                           "The new partition will be overwritten after checks pass. Keep the Mac powered on and the enclosure connected during rebuild.",
                           "La nouvelle partition sera écrasée après vérification. Gardez le Mac allumé et le boîtier branché pendant la reconstruction.",
                           "Se sobrescribirá la nueva partición tras verificarla. Mantén el Mac encendido y la caja conectada durante la reconstrucción.")
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "\(old)\n→ \(new)\n\n" + message
        alert.addButton(withTitle: cancelTitle)
        alert.addButton(withTitle: word("Nur prüfen","Check only","Vérifier seulement","Solo comprobar"))
        alert.addButton(withTitle: word("Wiederaufbauen…","Rebuild…","Reconstruire…","Reconstruir…"))
        switch alert.runModal() {
        case .alertSecondButtonReturn: try await launch("plan")
        case .alertThirdButtonReturn:
            if confirm(row.pool, "\(old)\n→ \(new)\n\n" + message) {
                try await launch("replace")
            }
        default: break
        }
    }

    private func registerPool() async throws {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = [.json]
        dialog.allowsMultipleSelection = false
        dialog.canChooseDirectories = false
        dialog.resolvesAliases = false
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw PoolFailure("pool.json") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              (1...16384).contains(st.st_size),
              let data = try file.read(upToCount: 16385), data.count == st.st_size else {
            throw PoolFailure("pool.json")
        }
        let parsed = try JSONDecoder().decode(PoolRecord.self,from:data)
        let record = try parsed.checked(parsed.pool)
        let alert = NSAlert()
        alert.messageText = record.pool
        alert.informativeText = "\(record.kind.title)  ·  GUID \(record.guid)\n\n" + record.members.joined(separator:"\n")
        alert.addButton(withTitle:word("Übernehmen","Register","Enregistrer","Registrar"))
        alert.addButton(withTitle:cancelTitle)
        if alert.runModal() == .alertFirstButtonReturn {
            // Pass the exact registration shown in the confirmation even
            // if the selected source file changes while an alert is open.
            let staged = try await Task.detached(priority: .userInitiated) { try Request.stageConfig(data) }.value
            defer { _ = unlink(staged.path) }
            try await maintenance(["register-config", record.pool, staged.path])
        }
    }
}
