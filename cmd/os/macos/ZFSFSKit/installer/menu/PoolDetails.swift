// SPDX-License-Identifier: CDDL-1.0
import AppKit
import SwiftUI

struct PoolDetails: View {
    let row: Row
    let record: PoolRecord
    let pending: Pending?
    let refreshed: Date
    let openFinder: () -> Void
    let close: () -> Void

    private struct Reading {
        let volume: Mounted
        let guid: String
        let when: Date
        let report: LivePoolStatus
    }
    @State private var reading: Reading?
    private var live: LivePoolStatus? {
        guard let reading, reading.guid == record.guid, reading.volume == row.availableMount,
              !outdated, (0...45).contains(Date().timeIntervalSince(reading.when)) else { return nil }
        return reading.report
    }
    @State private var showsTechnicalDetails = false

    private struct Status {
        let title: String
        let icon: String
        let color: Color
    }

    private enum DriveState {
        case detected, missing, check

        var title: String {
            switch self {
            case .detected: word("Erkannt", "Detected", "Détecté", "Detectado")
            case .missing: word("Fehlt", "Missing", "Absent", "Falta")
            case .check: word("Prüfen", "Check", "À vérifier", "Revisar")
            }
        }

        var icon: String {
            switch self {
            case .detected: "checkmark.circle.fill"
            case .missing: "minus.circle.fill"
            case .check: "exclamationmark.triangle.fill"
            }
        }
    }

    private var outdated: Bool { Date().timeIntervalSince(refreshed) > 45 }
    private var busy: Bool { row.activity?.active == true }
    private var inconsistent: Bool { row.mismatch || !row.suspect.isEmpty }
    private var canOpenFinder: Bool {
        row.availableMount != nil && !inconsistent && !row.warning && !busy && !outdated && pending == nil
    }
    private var online: Bool {
        guard let activity = row.activity, activity.operation == "mount", activity.state == "ONLINE" else { return false }
        return live?.healthy == true && canOpenFinder && row.mount?.readOnly == false && row.missing.isEmpty &&
            record.members.allSatisfy { row.devices[$0] != nil }
    }

    private var status: Status {
        if outdated {
            return Status(title: word("Stand veraltet", "Out of date", "État obsolète", "Estado desactualizado"),
                          icon: "clock.badge.exclamationmark", color: .orange)
        }
        if inconsistent {
            return Status(title: word("Laufwerke prüfen", "Check drives", "Vérifier les disques", "Revisar discos"),
                          icon: "exclamationmark.triangle.fill", color: .orange)
        }
        if busy { return Status(title: row.status, icon: "arrow.triangle.2.circlepath", color: .blue) }
        if pending != nil {
            return Status(title: word("Austausch offen", "Replacement pending", "Remplacement en attente", "Sustitución pendiente"),
                          icon: "arrow.triangle.2.circlepath", color: .orange)
        }
        if row.interruptedMount || row.activity?.exportUnconfirmed == true {
            return Status(title: row.status, icon: "exclamationmark.triangle.fill", color: .orange)
        }
        if row.warning || live?.healthy == false { return Status(title: word("Prüfung erforderlich", "Check required", "Vérification nécessaire", "Se necesita revisión"), icon: "exclamationmark.triangle.fill", color: .orange) }
        if row.mount?.readOnly == true { return Status(title: row.status, icon: "lock.fill", color: .orange) }
        if online {
            return Status(title: word("Online", "Online", "En ligne", "En línea"),
                          icon: "checkmark.circle.fill", color: .green)
        }
        if row.mount != nil {
            return Status(title: word("Eingehängt", "Mounted", "Monté", "Montado"), icon: "externaldrive", color: .secondary)
        }
        return Status(title: row.status, icon: "externaldrive", color: .secondary)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    storage
                    PoolCompression(stats: outdated ? nil : row.compression)
                    if row.availableMount != nil { scanStatus }
                    drives
                    technicalDetails
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 19)
            }
            Divider()
            footer
        }
        .frame(width: 570, height: 610)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: refreshed) {
            guard let volume = row.availableMount, !row.mismatch else { reading = nil; return }
            let selected = record
            let result = await Task.detached(priority: .utility) {
                let tools = Tools.installed
                guard (try? tools.verify()) != nil else { return nil as LivePoolStatus? }
                return try? tools.liveStatus(selected)
            }.value
            if !Task.isCancelled { reading = result.map { Reading(volume: volume, guid: selected.guid, when: Date(), report: $0) } }
        }
        .onExitCommand(perform: close)
    }

    private var scanStatus: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle(word("ZFS-Datenprüfung", "ZFS scan", "Vérification ZFS", "Verificación ZFS"))
            if let live {
                let title = live.scan == "resilver" ? word("Wiederaufbau", "Resilver", "Reconstruction", "Reconstrucción") : "Scrub"
                switch live.state {
                case "running", "paused":
                    Text(title + (live.state == "paused" ? " · " + word("Pausiert", "Paused", "En pause", "En pausa") : ""))
                    if live.total > 0 {
                        ProgressView(value: min(Double(live.examined) / Double(live.total), 1))
                    }
                    Text("\(byteCount(Double(live.examined))) / \(byteCount(Double(live.total)))").monospacedDigit()
                case "finished": Text(title + " · " + word("Abgeschlossen", "Completed", "Terminé", "Finalizado"))
                case "canceled": Text(title + " · " + word("Abgebrochen", "Canceled", "Annulé", "Cancelado"))
                case "none": Text(word("Keine Prüfung aufgezeichnet", "No scan recorded", "Aucune vérification enregistrée", "Ninguna verificación registrada"))
                default: Text(word("Status unbekannt", "Unknown status", "État inconnu", "Estado desconocido"))
                }
                if live.scan != "none" {
                    Text(word("Prüffehler", "Scan errors", "Erreurs de vérification", "Errores de verificación") + " · " + String(live.errors))
                }
            } else {
                Text(word("Live-Daten nicht verfügbar", "Live data unavailable", "Données en direct indisponibles", "Datos en vivo no disponibles"))
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 15) {
            Image(systemName: "externaldrive.connected.to.line.below.fill")
                .font(.system(size: 28, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.blue.gradient)
                .frame(width: 62, height: 62)
                .background(Color.blue.opacity(0.10).gradient, in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    RoundedRectangle(cornerRadius: 16).strokeBorder(Color.blue.opacity(0.12))
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        poolName.fixedSize()
                        Spacer(minLength: 0)
                        statusBadge
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        poolName
                        statusBadge
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(record.kind.title)
                        .fontWeight(.semibold)
                    if online {
                        Text("·").accessibilityHidden(true)
                        Text(record.kind.protection(record.members.count))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, 2)
    }

    private var poolName: some View {
        Text(verbatim: record.pool)
            .font(.system(size: 29, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .truncationMode(.middle)
            .help(record.pool)
            .accessibilityAddTraits(.isHeader)
    }

    private var statusBadge: some View {
        let state = status
        return Label {
            Text(state.title)
        } icon: {
            Image(systemName: state.icon).foregroundStyle(state.color)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(state.color.opacity(0.12), in: Capsule())
        .fixedSize()
    }

    private var storage: some View {
        let usage = row.availableMount?.usage
        let used = usage.map { Double($0.used) }
        let available = usage.map { Double($0.available) }
        let total: Double? = if let used, let available, used >= 0, available >= 0 {
            used + available
        } else { nil }
        let fraction: Double = if let used, let total, total > 0 { used / total } else { 0 }
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle(word("Speicher", "Storage", "Stockage", "Almacenamiento"))
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    metric(word("Belegt", "Used", "Utilisé", "Usado"), used, dot: .blue)
                    metric(word("Frei", "Available", "Disponible", "Libre"), available,
                           dot: Color(nsColor: .tertiaryLabelColor))
                    metric(word("Gesamt", "Total", "Total", "Total"), total)
                }
                GeometryReader { geometry in
                    let width = geometry.size.width
                    Capsule().fill(Color(nsColor: .quaternaryLabelColor))
                        .overlay(alignment: .leading) {
                            if fraction > 0 {
                                Capsule().fill(Color.blue.gradient).frame(width: min(width, max(3, width * fraction)))
                            }
                        }
                }
                .frame(height: 7)
                .accessibilityHidden(true)
                Divider()
                Label {
                    Text(verbatim: row.mount?.path ?? word("Nicht eingehängt", "Not mounted", "Non monté", "Sin montar"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.mount?.path ?? "")
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "folder")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .modifier(DetailsCard())
        }
    }

    private func metric(_ title: String, _ bytes: Double?, dot: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if let dot {
                    Circle().fill(dot).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            Text(byteCount(bytes))
                .font(.system(size: 21, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var drives: some View {
        let detected = record.members.count { row.devices[$0] != nil }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                sectionTitle(word("Laufwerke", "Drives", "Disques", "Unidades"))
                Spacer()
                Text(word("\(detected) von \(record.members.count) erkannt", "\(detected) of \(record.members.count) detected", "\(detected) sur \(record.members.count) détectés", "\(detected) de \(record.members.count) detectadas"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(record.members.indices, id: \.self) { slot in
                    if slot > 0 { Divider().padding(.leading, 14) }
                    drive(slot)
                }
            }
            .modifier(DetailsCard())
        }
    }

    private func drive(_ slot: Int) -> some View {
        let id = record.members[slot]
        let device = row.devices[id]
        let member = live?.members.first(where: { $0.slot == slot + 1 })
        let hasErrors = member.map { $0.state != "ONLINE" || $0.read != 0 || $0.write != 0 || $0.checksum != 0 } ?? false
        let state: DriveState = if hasErrors || row.suspect.contains(id) { .check }
        else if row.missing.contains(id) { .missing }
        else if device != nil { .detected }
        else { .check }
        let color: Color = switch state {
        case .detected: online ? .green : .secondary
        case .missing: row.mount == nil && row.missing.count == record.members.count ? .secondary : .orange
        case .check: .orange
        }
        return HStack(spacing: 10) {
            Image(systemName: "internaldrive")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 19)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(driveName(slot)).fontWeight(.medium)
                if let member {
                    Text("R \(member.read) · W \(member.write) · CKSUM \(member.checksum)")
                        .font(.caption.monospacedDigit())
                        .help(word("Lese-, Schreib- und Prüfsummenfehler", "Read, write and checksum errors",
                                   "Erreurs de lecture, d’écriture et de somme de contrôle", "Errores de lectura, escritura y suma de verificación"))
                }
            }
            Text(verbatim: device ?? "–")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(byteCount(Double(record.sizes[slot])))
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 76, alignment: .trailing)
            Label {
                Text(state.title).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: state.icon).foregroundStyle(color)
            }
            .font(.subheadline)
            .fixedSize()
            .frame(width: 110, alignment: .leading)
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .accessibilityElement(children: .combine)
    }

    private var technicalDetails: some View {
        DisclosureGroup(isExpanded: $showsTechnicalDetails) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                identifier(word("Pool-GUID", "Pool GUID", "GUID du pool", "GUID del pool"), record.guid)
                ForEach(record.members.indices, id: \.self) { slot in
                    let name = driveName(slot)
                    identifier(word("\(name) · Partitions-UUID", "\(name) · Partition UUID",
                                    "\(name) · UUID de partition", "\(name) · UUID de partición"), record.members[slot])
                }
            }
            .padding(.top, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(word("Technische Details", "Technical details", "Détails techniques", "Detalles técnicos"))
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .modifier(DetailsCard())
    }

    private func identifier(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(.caption, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
                .textSelection(.enabled)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Label(word("Aktualisiert um \(refreshTime)", "Updated at \(refreshTime)",
                       "Mis à jour à \(refreshTime)", "Actualizado a las \(refreshTime)"), systemImage: "clock")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer()
            if canOpenFinder {
                Button(action: openFinder) {
                    Label(word("Im Finder öffnen", "Open in Finder", "Afficher dans le Finder", "Abrir en Finder"),
                          systemImage: "folder")
                        .labelStyle(.titleAndIcon)
                }
            }
            Button(word("Schließen", "Close", "Fermer", "Cerrar"), action: close)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 24)
        .frame(height: 53)
    }

    private var refreshTime: String { refreshed.formatted(date: .omitted, time: .standard) }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }

    private func driveName(_ slot: Int) -> String {
        word("Laufwerk", "Drive", "Disque", "Unidad") + " \(slot + 1)"
    }
}

private struct PoolCompression: View {
    let stats: CompressionStats?

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(word("Kompression", "Compression", "Compression", "Compresión"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Group {
                if let stats {
                    measurements(stats)
                } else {
                    Label(word("Keine aktuellen Kompressionsdaten", "No current compression data",
                               "Aucune donnée de compression récente", "Sin datos recientes de compresión"),
                          systemImage: "info.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .modifier(DetailsCard())
        }
    }

    private func measurements(_ stats: CompressionStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    ratio(stats).fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    savings(stats).fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(alignment: .leading, spacing: 10) {
                    ratio(stats)
                    savings(stats)
                }
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    rawSize(beforeTitle, stats.uncompressedBytes)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    rawSize(afterTitle, stats.compressedBytes)
                }
                VStack(alignment: .leading, spacing: 6) {
                    rawSize(beforeTitle, stats.uncompressedBytes)
                    rawSize(afterTitle, stats.compressedBytes)
                }
            }
        }
        .help(word("Referenzierte Daten des ZFS-Wurzeldatasets einschließlich Metadaten. Die Ersparnis bezieht sich auf die Größe vor der Kompression.",
                   "Referenced data in the root ZFS dataset, including metadata. Savings are relative to the size before compression.",
                   "Données référencées par le jeu de données ZFS racine, métadonnées comprises. L’économie est calculée par rapport à la taille avant compression.",
                   "Datos referenciados por el conjunto de datos ZFS raíz, incluidos los metadatos. El ahorro se calcula sobre el tamaño antes de comprimir."))
    }

    private func ratio(_ stats: CompressionStats) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(word("Kompressionsverhältnis", "Compression ratio", "Taux de compression", "Relación de compresión"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(stats.ratio.formatted(.number.precision(.fractionLength(2)).locale(locale)) + "×")
                .font(.title2.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .combine)
    }

    private func savings(_ stats: CompressionStats) -> some View {
        let percent = (stats.savedPercent / 100).formatted(.percent.precision(.fractionLength(0...1)).locale(locale))
        return VStack(alignment: .leading, spacing: 4) {
            Text(word("Platz gespart", "Space saved", "Espace économisé", "Espacio ahorrado"))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(byteCount(Double(stats.savedBytes), locale: locale))
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(percent)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.teal.opacity(0.14), in: Capsule())
                    .fixedSize()
            }
            .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var beforeTitle: String {
        word("Vor der Kompression", "Before compression", "Avant compression", "Antes de comprimir")
    }

    private var afterTitle: String {
        word("Nach der Kompression", "After compression", "Après compression", "Después de comprimir")
    }

    private func rawSize(_ title: String, _ bytes: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(byteCount(Double(bytes), locale: locale))
                .fontWeight(.medium)
                .monospacedDigit()
        }
        .font(.caption)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private func byteCount(_ bytes: Double?, locale: Locale = .current) -> String {
    guard let bytes, bytes >= 0 else { return "–" }
    let units: [UnitInformationStorage] = [.bytes, .kilobytes, .megabytes, .gigabytes, .terabytes,
                                           .petabytes, .exabytes]
    let unit = units.last { bytes >= $0.converter.baseUnitValue(fromValue: 1) } ?? .bytes
    return Measurement(value: bytes, unit: UnitInformationStorage.bytes)
        .converted(to: unit)
        .formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                numberFormatStyle: .number.precision(.fractionLength(0...2))).locale(locale))
}

private struct DetailsCard: ViewModifier {
    private let shape = RoundedRectangle(cornerRadius: 10)

    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.09)).allowsHitTesting(false) }
    }
}
