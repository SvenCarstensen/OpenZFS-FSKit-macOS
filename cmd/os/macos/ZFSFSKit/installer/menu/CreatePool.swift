// SPDX-License-Identifier: CDDL-1.0
import AppKit
import Combine
import SwiftUI

struct PoolProposal: Equatable, Sendable {
    let name: String
    let layout: PoolLayout
    let drives: [Partition]

    func matches(_ catalog: Catalog) -> Bool {
        guard nameOK(name), layout.permits(drives.count), layout.capacity(drives) != nil,
              Set(drives.map(\.uuid)).count == drives.count,
              Set(drives.map(\.parent)).count == drives.count,
              drives.allSatisfy(catalog.options.contains),
              !catalog.createRecoveries.contains(where: {
                  $0.pool.caseInsensitiveCompare(name) == .orderedSame
              }),
              !catalog.rows.contains(where: {
                  $0.pool.caseInsensitiveCompare(name) == .orderedSame || $0.mismatch ||
                  ($0.record == nil && !$0.unregistered)
              }) else { return false }
        let taken = Set(catalog.rows.flatMap { $0.record?.members ?? [] } +
                        catalog.pending.values.flatMap { $0.target.members } +
                        catalog.createRecoveries.flatMap(\.members))
        return taken.isDisjoint(with: drives.map(\.uuid))
    }
}

@MainActor
final class CreationModel: ObservableObject {
    @Published var name = ""
    @Published var level: PoolLayout = .raidz1
    @Published var selected = [Partition]()
    @Published private(set) var catalog: Catalog?
    @Published private(set) var working = false
    @Published private(set) var issue: String?
    var proceed: (@MainActor (PoolProposal) async -> Void)?
    var close: (() -> Void)?

    private let load: @Sendable () throws -> Catalog
    private var needsScan = false

    init(initial: Catalog? = nil, load: @escaping @Sendable () throws -> Catalog = { try Catalog.scan(choose:true) }) {
        catalog = initial
        self.load = load
    }

    var choices: [Partition] {
        (catalog?.options ?? []).sorted { $0.device.localizedStandardCompare($1.device) == .orderedAscending }
    }
    var available: Int { Set(choices.map(\.parent)).count }
    var proposal: PoolProposal { PoolProposal(name: name, layout: level, drives: selected) }
    var ready: Bool { !working && catalog.map { proposal.matches($0) } == true }

    func toggle(_ part: Partition) {
        guard !working else { return }
        if let index = selected.firstIndex(of: part) {
            selected.remove(at: index)
        } else if selected.count < 4, choices.contains(part),
                  !selected.contains(where: { $0.parent == part.parent || $0.uuid == part.uuid }) {
            selected.append(part)
        }
    }

    func volumesChanged() {
        catalog = nil
        selected = []
        if working { needsScan = true }
        else { scan() }
    }

    func scan(confirm: Bool = false) {
        guard !working else { return }
        let original = proposal
        working = true
        issue = nil
        Task {
            defer {
                working = false
                if needsScan {
                    needsScan = false
                    scan()
                }
            }
            let result = await Task.detached(priority: .userInitiated, operation: load).result
            guard !needsScan else { return }
            switch result {
            case .success(let latest):
                catalog = latest
                selected.removeAll { !latest.options.contains($0) }
                if confirm {
                    guard proposal == original, original.matches(latest) else {
                        issue = word("Auswahl geändert. Bitte erneut prüfen.", "Selection changed. Please review.",
                                     "Sélection modifiée. Vérifiez-la.", "La selección ha cambiado. Revísala.")
                        return
                    }
                    await proceed?(original)
                }
            case .failure:
                catalog = nil
                selected = []
                issue = word("Laufwerke konnten nicht geprüft werden.", "Could not check the drives.",
                             "Impossible de vérifier les disques.", "No se pudieron comprobar las unidades.")
            }
        }
    }
}

struct CreatePool: View {
    @ObservedObject var model: CreationModel
    @FocusState private var editing: Bool
    private var count: Int { model.selected.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(Color.blue.gradient)
                    .frame(width: 50, height: 50)
                    .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    Text(word("Pool anlegen", "Create pool", "Créer un pool", "Crear pool"))
                        .font(.system(size: 23, weight: .semibold))
                    Text(word("Wähle die RAID-Stufe und die Laufwerke für den neuen Pool.",
                              "Choose a layout and the drives for the new pool.",
                              "Choisissez le niveau RAID et les disques du nouveau pool.",
                              "Elige el nivel RAID y las unidades del nuevo pool."))
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                Text(word("Poolname", "Pool name", "Nom du pool", "Nombre del pool")).fontWeight(.medium)
                TextField(word("z. B. Archiv", "e.g. Archive", "p. ex. Archives", "p. ej. Archivo"), text: $model.name)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($editing)
            }
            HStack(spacing: 10) {
                ForEach(PoolLayout.allCases, id:\.self) { level in
                    let enabled = level.minimum <= model.available
                    let chosen = level == model.level && enabled
                    let driveCount = level.minimum == 4 ? "4" : "\(level.minimum)–4"
                    Button { model.level = level } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(level.title).font(.headline)
                                Spacer(minLength: 3)
                                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(chosen ? Color.accentColor : Color.secondary)
                            }
                            Text(word("\(driveCount) Laufwerke", "\(driveCount) drives",
                                      "\(driveCount) disques", "\(driveCount) unidades"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .background(chosen ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 11))
                        .overlay { RoundedRectangle(cornerRadius: 11)
                            .strokeBorder(chosen ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: chosen ? 1.5 : 1) }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .opacity(enabled ? 1 : 0.6)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(word("Laufwerke", "Drives", "Disques", "Unidades")).font(.headline)
                    Spacer()
                    if model.working { ProgressView().controlSize(.small) }
                    Text(word("\(model.available) verfügbar · \(count) ausgewählt",
                              "\(model.available) available · \(count) selected",
                              "\(model.available) disponibles · \(count) sélectionnés",
                              "\(model.available) disponibles · \(count) seleccionadas"))
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button { model.scan() } label: { Image(systemName: "arrow.clockwise") }
                        .help(word("Aktualisieren","Refresh","Actualiser","Actualizar"))
                        .disabled(model.working)
                }
                driveList
                Text(word("Zur Auswahl stehen nur freie, nicht eingehängte Laufwerke mit vorbereiteter ZFS-Partition. Vor dem Schreiben prüft OpenZFS die Auswahl erneut.",
                          "Only available, unmounted drives with a prepared ZFS partition can be selected. OpenZFS rechecks the selection before writing.",
                          "Seuls les disques disponibles et non montés disposant d’une partition ZFS préparée peuvent être sélectionnés. OpenZFS revérifie la sélection avant toute écriture.",
                          "Solo se pueden seleccionar unidades libres y sin montar que tengan una partición ZFS preparada. OpenZFS vuelve a comprobar la selección antes de escribir."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            summary
            Divider()
            HStack {
                Spacer()
                Button(word("Abbrechen", "Cancel", "Annuler", "Cancelar")) { model.close?() }
                    .keyboardShortcut(.cancelAction)
                Button(word("Auswahl prüfen…", "Review…", "Vérifier…", "Revisar…")) { model.scan(confirm: true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.ready)
            }
            .controlSize(.large)
        }
        .padding(23)
        .frame(width: 614, height: 636)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { editing = true }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification))
            .receive(on: DispatchQueue.main)) { _ in
                model.volumesChanged()
            }
    }

    private var driveList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(model.choices, id:\.uuid) { part in
                    let marked = model.selected.contains(part)
                    Button { model.toggle(part) } label: {
                        HStack(spacing: 11) {
                            Image(systemName: marked ? "checkmark.square.fill" : "square")
                                .font(.system(size: 16)).foregroundStyle(marked ? Color.accentColor : .secondary)
                            drive(part)
                        }
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                        .background(marked ? Color.accentColor.opacity(0.07) : .clear)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.working)
                    .disabled(!marked && (count >= 4 || model.selected.contains(where: { $0.parent == part.parent })))
                    .accessibilityAddTraits(marked ? .isSelected : [])
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
        .overlay {
            if model.choices.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "externaldrive").font(.title)
                    Text(model.working ? word("Suche nach Laufwerken …", "Looking for drives…", "Recherche de disques…", "Buscando unidades…") :
                        word("Keine verfügbaren Laufwerke", "No available drives", "Aucun disque disponible", "No hay unidades disponibles"))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(.secondary)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.10)).allowsHitTesting(false) }
    }

    private func drive(_ part: Partition) -> some View {
        HStack(spacing: 9) {
            Text(verbatim: part.mediaName ?? word("ZFS-Partition", "ZFS partition", "Partition ZFS", "Partición ZFS"))
                .fontWeight(.medium).truncationMode(.middle).layoutPriority(-1)
            Text(verbatim: part.device).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            Text(verbatim: "…" + part.uuid.suffix(8)).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(ByteCountFormatter.string(fromByteCount: part.size, countStyle: .decimal))
                .monospacedDigit().frame(minWidth: 64, alignment: .trailing)
        }
        .lineLimit(1)
        .frame(height: 41)
        .help(part.uuid)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5) }
    }

    private var notice: String? {
        if let issue = model.issue { return issue }
        if model.catalog == nil { return nil }
        if model.available < 2 {
            return word("Für einen neuen Pool brauchst du mindestens zwei freie Laufwerke.",
                        "A new pool needs at least two available drives.",
                        "Il faut au moins deux disques disponibles pour créer un pool.",
                        "Se necesitan al menos dos unidades libres para crear un pool.")
        }
        if !model.name.isEmpty && !nameOK(model.name) {
            return word("Beginne mit einem Buchstaben. Erlaubt sind A–Z, a–z, 0–9 und . _ - (max. 63 Zeichen).",
                        "Start with a letter. Use A–Z, a–z, 0–9 or . _ - (up to 63 characters).",
                        "Commencez par une lettre. Utilisez A–Z, a–z, 0–9 ou . _ - (63 caractères max.).",
                        "Empieza con una letra. Usa A–Z, a–z, 0–9 o . _ - (máximo 63 caracteres).")
        }
        if model.catalog?.rows.contains(where: { $0.pool.caseInsensitiveCompare(model.name) == .orderedSame }) == true {
            return word("Dieser Name ist bereits vergeben.", "This name is in use.", "Ce nom est déjà pris.", "Este nombre ya está en uso.")
        }
        if model.catalog?.rows.contains(where: { $0.mismatch || ($0.record == nil && !$0.unregistered) }) == true {
            return word("Prüfe zuerst die vorhandenen Poolzuordnungen.", "Check existing pool assignments first.",
                        "Vérifiez d’abord les affectations existantes.", "Revisa primero las asignaciones existentes.")
        }
        let n = model.level.minimum
        if count < n {
            return word("Wähle für \(model.level.title) mindestens \(n) Laufwerke aus.", "Select at least \(n) drives for \(model.level.title).",
                        "Sélectionnez au moins \(n) disques pour \(model.level.title).", "Elige al menos \(n) unidades para \(model.level.title).")
        }
        return nil
    }

    private var summary: some View {
        HStack(spacing: 10) {
            if let notice {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text(notice)
            } else if let bytes = model.level.capacity(model.selected) {
                Image(systemName: "checkmark.shield.fill").foregroundStyle(.blue)
                Text(model.level.protection(count))
                Spacer()
                Text("≈ " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal))
                    .font(.headline).monospacedDigit()
                Text(word("nutzbar", "usable", "utilisables", "utilizables"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.subheadline)
        .padding(13)
        .background(Color.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .frame(height: 48)
    }
}
