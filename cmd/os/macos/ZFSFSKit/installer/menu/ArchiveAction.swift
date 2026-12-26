// SPDX-License-Identifier: CDDL-1.0
import AppKit
import UniformTypeIdentifiers

enum ArchiveAction: String, Sendable {
    case create, restore

    static var menuTitle: String { word("macOS-Archive", "macOS archives", "Archives macOS", "Archivos de macOS") }

    static var metadataTitle: String {
        word("Finder-Metadaten und Berechtigungen", "Finder metadata and permissions",
             "Métadonnées et autorisations dans le Finder", "Metadatos y permisos en el Finder")
    }

    static var metadataDetail: String {
        word(
            "Unterstützte Finder-Tags und Kommentare bleiben auf dem OpenZFS-Volume erhalten. Der Finder kann dort keine nativen macOS-Zugriffslisten (ACLs) übernehmen oder anwenden. Unter macOS 27.2.1 waren Resource Forks bis 262.143 Byte über den Mount nachweisbar.\n\nErstelle ein Archiv vom Original, um native ACLs, Eigentümer, Hardlinks und größere Resource Forks zu erhalten. Speichere die Archivdatei auf dem Pool und stelle sie auf einem ACL-fähigen Volume mit aktivierter Eigentümerschaft wieder her, etwa auf APFS.",
            "Supported Finder tags and comments are kept on the OpenZFS volume. Finder cannot copy or enforce native macOS access control lists (ACLs) there. On macOS 27.2.1 the mounted volume preserved resource forks up to 262,143 bytes in testing.\n\nArchive the original to preserve native ACLs, owners, hard links and larger resource forks. Store the archive file on the pool and restore to an ACL-capable volume with ownership enabled, such as APFS.",
            "Les tags et commentaires pris en charge sont conservés sur le volume OpenZFS. Le Finder ne peut pas y copier ni appliquer les listes de contrôle d’accès (ACL) natives de macOS. Les essais sous macOS 27.2.1 ont confirmé la conservation de branches de ressources jusqu’à 262 143 octets sur le volume monté.\n\nArchivez l’original pour conserver les ACL natives, les propriétaires, les liens physiques et les branches de ressources plus volumineuses. Stockez l’archive sur le pool et restaurez-la sur un volume prenant en charge les ACL avec la gestion des propriétaires activée, tel qu’un volume APFS.",
            "El volumen OpenZFS conserva las etiquetas y los comentarios compatibles del Finder. El Finder no puede copiar ni aplicar allí las listas de control de acceso (ACL) nativas de macOS. En las pruebas de macOS 27.2.1, el volumen montado conservó bifurcaciones de recursos de hasta 262 143 bytes.\n\nArchiva el original para conservar las ACL nativas, los propietarios, los enlaces físicos y las bifurcaciones de recursos de mayor tamaño. Guarda el archivo en el pool y restáuralo en un volumen compatible con ACL y con la propiedad activada, como APFS.")
    }

    var title: String {
        switch self {
        case .create: word("Ordner archivieren", "Archive a folder", "Archiver un dossier", "Archivar una carpeta")
        case .restore: word("Archiv wiederherstellen", "Restore an archive", "Restaurer une archive", "Restaurar un archivo")
        }
    }

    var successTitle: String {
        switch self {
        case .create: word("Archiv erstellt", "Archive created", "Archive créée", "Archivo creado")
        case .restore: word("Archiv wiederhergestellt", "Archive restored", "Archive restaurée", "Archivo restaurado")
        }
    }

    var progressTitle: String {
        switch self {
        case .create: word("Archiv wird erstellt…", "Creating archive…", "Création de l’archive…", "Creando archivo…")
        case .restore: word("Archiv wird wiederhergestellt…", "Restoring archive…", "Restauration de l’archive…", "Restaurando archivo…")
        }
    }

    private var sourceMessage: String {
        switch self {
        case .create:
            word("Wähle den Originalordner auf einem ACL-fähigen Volume mit aktivierter Eigentümerschaft, etwa auf APFS.",
                 "Choose the original folder on an ACL-capable volume with ownership enabled, such as APFS.",
                 "Choisissez le dossier d’origine sur un volume prenant en charge les ACL avec la gestion des propriétaires activée, tel qu’un volume APFS.",
                 "Elige la carpeta original en un volumen compatible con ACL y con la propiedad activada, como APFS.")
        case .restore:
            word("Wähle ein vertrauenswürdiges OpenZFS-Archiv (.aar).",
                 "Choose a trusted OpenZFS archive (.aar).",
                 "Choisissez une archive OpenZFS (.aar) de confiance.",
                 "Elige un archivo de OpenZFS (.aar) de confianza.")
        }
    }

    private var destinationMessage: String {
        switch self {
        case .create:
            word("Speichere eine neue Archivdatei, zum Beispiel auf dem OpenZFS-Volume.",
                 "Save a new archive file, for example on the OpenZFS volume.",
                 "Enregistrez une nouvelle archive, par exemple sur le volume OpenZFS.",
                 "Guarda un archivo nuevo, por ejemplo, en el volumen OpenZFS.")
        case .restore:
            word("Gib einen neuen Ordner auf einem ACL-fähigen Volume mit aktivierter Eigentümerschaft an, etwa auf APFS.",
                 "Name a new folder on an ACL-capable volume with ownership enabled, such as APFS.",
                 "Nommez un nouveau dossier sur un volume prenant en charge les ACL avec la gestion des propriétaires activée, tel qu’un volume APFS.",
                 "Ponle nombre a una carpeta nueva en un volumen compatible con ACL y con la propiedad activada, como APFS.")
        }
    }

    enum Sync: String, Sendable {
        case device = "OpenZFS-Archive-DeviceFlush"
        case filesystem = "OpenZFS-Archive-FileSync"

        var notice: String? {
            guard self == .filesystem else { return nil }
            return word("Die Dateien wurden synchronisiert. Das Ziel unterstützt keine vollständige Gerätesynchronisierung.",
                        "The files were synchronized. The destination does not support a full device flush.",
                        "Les fichiers ont été synchronisés. La destination ne prend pas en charge la synchronisation complète du périphérique.",
                        "Los archivos se han sincronizado. El destino no admite el vaciado completo de la caché del dispositivo.")
        }
    }

    func arguments(source: URL, destination: URL) -> [String] {
        ["--gui", "archive", rawValue, source.path, destination.path]
    }

    static func receipt(_ output: Data) throws -> Sync {
        let lines = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let last = lines.last, let receipt = Sync(rawValue: String(last)) else {
            throw PoolFailure(word("Das Archivergebnis wurde nicht bestätigt.", "The archive result could not be confirmed.",
                                   "Le résultat de l’archivage n’a pas pu être confirmé.", "No se pudo confirmar el resultado del archivado."))
        }
        return receipt
    }

    @MainActor func selectPaths(pool: URL?) -> (source: URL, destination: URL)? {
        let archiveType = UTType(filenameExtension: "aar") ?? .archive
        let input = NSOpenPanel()
        input.title = title
        input.message = sourceMessage
        input.canChooseDirectories = self == .create
        input.canChooseFiles = self == .restore
        input.allowsMultipleSelection = false
        input.resolvesAliases = false
        if self == .restore {
            input.allowedContentTypes = [archiveType]
            input.directoryURL = pool
        }
        guard input.runModal() == .OK, let source = input.url else { return nil }

        let output = NSSavePanel()
        output.title = title
        output.message = destinationMessage
        output.canCreateDirectories = true
        if self == .create {
            output.allowedContentTypes = [archiveType]
            output.directoryURL = pool
            output.nameFieldStringValue = source.lastPathComponent + ".aar"
        } else {
            let name = source.deletingPathExtension().lastPathComponent
            output.nameFieldStringValue = word("\(name) wiederhergestellt", "\(name) restored",
                                               "\(name) restauré", "\(name) restaurado")
        }
        guard output.runModal() == .OK, let destination = output.url else { return nil }
        return (source, destination)
    }
}
