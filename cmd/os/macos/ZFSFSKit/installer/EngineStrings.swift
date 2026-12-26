// SPDX-License-Identifier: CDDL-1.0

import Foundation

enum InstallLanguage: String, CaseIterable, Sendable {
    case de, en, fr, es

    static var preferred: InstallLanguage {
        preferred(from: Locale.preferredLanguages)
    }

    static func preferred(from languages: [String]) -> InstallLanguage {
        for language in languages {
            let code = language.split(whereSeparator: { $0 == "-" || $0 == "_" }).first
            if let code, let supported = InstallLanguage(rawValue: code.lowercased()) {
                return supported
            }
        }
        return .en
    }
}

enum EngineMessage: CaseIterable, Sendable {
    case installer, app, fileSystemExtension, poolService, deviceHelper, library
    case configuration, otherApp, copyFailed, differingChannels
    case readProfile, developmentBuild, identifyMac, runningApp, checkProcesses
    case checkMounts, unmountVolumes, readSignature, noTeam, noCertificate
    case invalidSignature, signatureMismatch, prepareSignatureCheck
    case profileMismatch, profileExpired, profileWrongChannel, profileNoDevice
    case preflightFailed, destinationOccupied, existingUntrusted, toolMissing
    case keepExistingCommand, aliasConflict, incompletePathBlock, openHome, installerBusy
    case progressCheck, progressCopy, progressApp, previousAppChanged
    case progressTools, skipAlias, keepNewCommand, createCommand, binChanged
    case progressPath, restartTerminal, progressDone, incompleteRollback, rollbackLink
    case installationFailed, unsafeDirectory, openDirectory, createDirectory, stagingDirectory
    case profileFileType, readShellProfile, shellProfileChanged, createShellProfile
    case backupShellProfile, inspectPath, inspectLink, inspectFile, destinationChanged
    case publishFailed, concurrentDestinationChange

    func text(_ language: InstallLanguage, _ argument: String? = nil) -> String {
        let translations = translations
        let text: String
        switch language {
        case .de: text = translations.de
        case .en: text = translations.en
        case .fr: text = translations.fr
        case .es: text = translations.es
        }
        if let argument { return text.replacingOccurrences(of: "%@", with: argument) }
        return text
    }

    private var translations: (de: String, en: String, fr: String, es: String) {
        switch self {
        case .installer:
            ("Installer", "installer", "programme d’installation", "instalador")
        case .app:
            ("App", "app", "application", "aplicación")
        case .fileSystemExtension:
            ("Dateisystemerweiterung", "file system extension", "extension du système de fichiers", "extensión del sistema de archivos")
        case .poolService:
            ("Pool-Dienst", "pool service", "service du pool", "servicio del pool")
        case .deviceHelper:
            ("Gerätehelfer", "device helper", "utilitaire d’accès aux périphériques", "utilidad de acceso a dispositivos")
        case .library:
            ("Bibliothek", "library", "bibliothèque", "biblioteca")
        case .configuration:
            ("Die Installer-Konfiguration ist unvollständig.",
             "The installer configuration is incomplete.",
             "La configuration du programme d’installation est incomplète.",
             "La configuración del instalador está incompleta.")
        case .otherApp:
            ("Eine weitere OpenZFS-FSKit-App ist vorhanden. Entferne die weitere App-Kopie vor der Installation.",
             "Another copy of OpenZFS FSKit is present. Remove that copy before installing.",
             "Une autre copie d’OpenZFS FSKit est présente. Supprimez cette copie avant l’installation.",
             "Hay otra copia de OpenZFS FSKit. Elimina esa copia antes de instalar.")
        case .copyFailed:
            ("Die Installationsdateien konnten nicht kopiert werden.",
             "Couldn’t copy the installation files.",
             "Impossible de copier les fichiers d’installation.",
             "No se pudieron copiar los archivos de instalación.")
        case .differingChannels:
            ("Installer und App verwenden unterschiedliche Signaturtypen.",
             "The installer and the app use different types of code signing.",
             "Le programme d’installation et l’application utilisent des types de signature différents.",
             "El instalador y la aplicación usan tipos de firma distintos.")
        case .readProfile:
            ("Das Bereitstellungsprofil für %@ konnte nicht gelesen werden.",
             "Couldn’t read the provisioning profile for %@.",
             "Impossible de lire le profil de provisionnement (%@).",
             "No se pudo leer el perfil de aprovisionamiento (%@).")
        case .developmentBuild:
            ("Dieser Testbuild funktioniert nur auf Macs, die in allen drei Apple-Entwicklungsprofilen registriert sind.",
             "This test build works only on Macs registered in all three Apple development profiles.",
             "Cette version de test fonctionne uniquement sur les Mac enregistrés dans les trois profils de développement Apple.",
             "Esta versión de prueba solo funciona en los Mac registrados en los tres perfiles de desarrollo de Apple.")
        case .identifyMac:
            ("Dieser Mac konnte für die Apple-Entwicklungsprofile nicht identifiziert werden.",
             "Couldn’t identify this Mac for the Apple development profiles.",
             "Impossible d’identifier ce Mac pour vérifier les profils de développement Apple.",
             "No se pudo identificar este Mac para comprobar los perfiles de desarrollo de Apple.")
        case .runningApp:
            ("Beende OpenZFS und den Pool-Dienst vor der Installation.",
             "Quit OpenZFS and stop the pool service before installing.",
             "Quittez OpenZFS et arrêtez le service du pool avant l’installation.",
             "Cierra OpenZFS y detén el servicio del pool antes de instalar.")
        case .checkProcesses:
            ("Laufende OpenZFS-Prozesse konnten nicht geprüft werden.",
             "Couldn’t check for running OpenZFS processes.",
             "Impossible de vérifier si des processus OpenZFS sont en cours d’exécution.",
             "No se pudo comprobar si hay procesos de OpenZFS en ejecución.")
        case .checkMounts:
            ("Eingehängte OpenZFS-Volumes konnten nicht geprüft werden.",
             "Couldn’t check for mounted OpenZFS volumes.",
             "Impossible de vérifier si des volumes OpenZFS sont montés.",
             "No se pudo comprobar si hay volúmenes de OpenZFS montados.")
        case .unmountVolumes:
            ("Wirf die eingehängten ZFS-Volumes vor der Installation aus.",
             "Eject the mounted ZFS volumes before installing.",
             "Éjectez les volumes ZFS montés avant l’installation.",
             "Expulsa los volúmenes ZFS montados antes de instalar.")
        case .readSignature:
            ("Die Signatur für %@ konnte nicht gelesen werden.",
             "Couldn’t read the code signature for %@.",
             "Impossible de lire la signature du code (%@).",
             "No se pudo leer la firma del código (%@).")
        case .noTeam:
            ("Die Apple-Entwicklersignatur für %@ fehlt.",
             "The Apple developer signature for %@ is missing.",
             "La signature de développeur Apple est absente (%@).",
             "Falta la firma de desarrollador de Apple (%@).")
        case .noCertificate:
            ("Das Signaturzertifikat für %@ fehlt.",
             "The signing certificate for %@ is missing.",
             "Le certificat de signature est absent (%@).",
             "Falta el certificado de firma (%@).")
        case .invalidSignature:
            ("Die Apple-Signatur für %@ ist ungültig.",
             "The Apple signature for %@ is invalid.",
             "La signature Apple est invalide (%@).",
             "La firma de Apple no es válida (%@).")
        case .signatureMismatch:
            ("Die Apple-Signatur für %@ stimmt nicht mit dem Installer überein.",
             "The Apple signature for %@ doesn’t match the installer.",
             "La signature Apple ne correspond pas à celle du programme d’installation (%@).",
             "La firma de Apple no coincide con la del instalador (%@).")
        case .prepareSignatureCheck:
            ("Die Signaturprüfung konnte nicht vorbereitet werden.",
             "Couldn’t prepare signature verification.",
             "Impossible de préparer la vérification des signatures.",
             "No se pudo preparar la verificación de firmas.")
        case .profileMismatch:
            ("Das Apple-Bereitstellungsprofil für %@ passt nicht zur signierten App.",
             "The Apple provisioning profile for %@ doesn’t match the signed app.",
             "Le profil de provisionnement Apple ne correspond pas à l’application signée (%@).",
             "El perfil de aprovisionamiento de Apple no coincide con la aplicación firmada (%@).")
        case .profileExpired:
            ("Das Apple-Bereitstellungsprofil für %@ ist abgelaufen.",
             "The Apple provisioning profile for %@ has expired.",
             "Le profil de provisionnement Apple a expiré (%@).",
             "El perfil de aprovisionamiento de Apple ha caducado (%@).")
        case .profileWrongChannel:
            ("Das Developer-ID-Profil für %@ ist für diesen Installationskanal ungeeignet.",
             "The Developer ID profile for %@ is incompatible with this installation channel.",
             "Le profil Developer ID est incompatible avec ce mode de distribution (%@).",
             "El perfil de Developer ID no es compatible con este canal de distribución (%@).")
        case .profileNoDevice:
            ("Dieser Mac ist im Apple-Entwicklungsprofil für %@ nicht registriert.",
             "This Mac isn’t registered in the Apple development profile for %@.",
             "Ce Mac n’est pas enregistré dans le profil de développement Apple (%@).",
             "Este Mac no está registrado en el perfil de desarrollo de Apple (%@).")
        case .preflightFailed:
            ("Die Installationsvoraussetzungen konnten nicht geprüft werden.",
             "Couldn’t check the installation requirements.",
             "Impossible de vérifier la configuration requise pour l’installation.",
             "No se pudieron comprobar los requisitos de instalación.")
        case .destinationOccupied:
            ("Der Zielname in ~/Applications wird bereits verwendet.",
             "The destination name in ~/Applications is already in use.",
             "Le nom de destination dans ~/Applications est déjà utilisé.",
             "El nombre de destino en ~/Applications ya está en uso.")
        case .existingUntrusted:
            ("In ~/Applications liegt bereits eine App, deren OpenZFS-Signatur nicht bestätigt werden konnte.",
             "An app already exists in ~/Applications and its OpenZFS signature couldn’t be verified.",
             "Une application existe déjà dans ~/Applications et sa signature OpenZFS n’a pas pu être vérifiée.",
             "Ya hay una aplicación en ~/Applications y no se pudo verificar su firma de OpenZFS.")
        case .toolMissing:
            ("Die Installationsdatei für %@ fehlt oder ist nicht ausführbar.",
             "The installation file for %@ is missing or isn’t executable.",
             "Le fichier d’installation est absent ou non exécutable (%@).",
             "El archivo de instalación no existe o no es ejecutable (%@).")
        case .keepExistingCommand:
            ("Der vorhandene Befehl %@ in ~/.local/bin bleibt erhalten.",
             "The existing %@ command in ~/.local/bin will be kept.",
             "La commande %@ déjà présente dans ~/.local/bin sera conservée.",
             "Se conservará el comando %@ que ya existe en ~/.local/bin.")
        case .aliasConflict:
            ("Eine andere Installation verwendet zfs oder zpool. Verwende zfs-fskit für OpenZFS FSKit.",
             "Another installation uses zfs or zpool. Use zfs-fskit for OpenZFS FSKit.",
             "Une autre installation utilise zfs ou zpool. Utilisez zfs-fskit pour OpenZFS FSKit.",
             "Otra instalación usa zfs o zpool. Usa zfs-fskit para OpenZFS FSKit.")
        case .incompletePathBlock:
            ("Der OpenZFS-PATH-Abschnitt in ~/.zprofile ist unvollständig.",
             "The OpenZFS PATH section in ~/.zprofile is incomplete.",
             "La section PATH d’OpenZFS dans ~/.zprofile est incomplète.",
             "La sección PATH de OpenZFS en ~/.zprofile está incompleta.")
        case .openHome:
            ("Der Benutzerordner konnte nicht geöffnet werden.",
             "Couldn’t open the home folder.",
             "Impossible d’ouvrir le dossier de départ.",
             "No se pudo abrir la carpeta de inicio.")
        case .installerBusy:
            ("Es läuft bereits eine OpenZFS-Installation für diesen Benutzer.",
             "An OpenZFS installation is already running for this user.",
             "Une installation d’OpenZFS est déjà en cours pour cet utilisateur.",
             "Ya hay una instalación de OpenZFS en curso para este usuario.")
        case .progressCheck:
            ("Installationsvoraussetzungen prüfen …", "Checking installation requirements…",
             "Vérification de la configuration requise…", "Comprobando los requisitos de instalación…")
        case .progressCopy:
            ("App kopieren und Signatur prüfen …", "Copying the app and verifying its signature…",
             "Copie de l’application et vérification de sa signature…", "Copiando la aplicación y verificando su firma…")
        case .progressApp:
            ("App in ~/Applications einsetzen …", "Installing the app in ~/Applications…",
             "Installation de l’application dans ~/Applications…", "Instalando la aplicación en ~/Applications…")
        case .previousAppChanged:
            ("Die vorhandene App wurde während der Installation geändert.",
             "The existing app changed during installation.",
             "L’application existante a été modifiée pendant l’installation.",
             "La aplicación existente cambió durante la instalación.")
        case .progressTools:
            ("Terminal-Befehle einrichten …", "Setting up Terminal commands…",
             "Configuration des commandes Terminal…", "Configurando los comandos de Terminal…")
        case .skipAlias:
            ("Der Befehl %@ wurde wegen einer anderen Installation übersprungen.",
             "The %@ command was skipped because another installation uses it.",
             "La commande %@ n’a pas été ajoutée, car une autre installation l’utilise.",
             "Se omitió el comando %@ porque lo usa otra instalación.")
        case .keepNewCommand:
            ("Der inzwischen vorhandene Befehl %@ bleibt erhalten.",
             "The %@ command appeared during installation and has been kept.",
             "La commande %@ est apparue pendant l’installation et a été conservée.",
             "El comando %@ apareció durante la instalación y se ha conservado.")
        case .createCommand:
            ("Der Terminal-Befehl %@ konnte nicht eingerichtet werden.",
             "Couldn’t set up the %@ Terminal command.",
             "Impossible de configurer la commande Terminal %@.",
             "No se pudo configurar el comando %@ de Terminal.")
        case .binChanged:
            ("Der Befehlsordner wurde während der Installation geändert.",
             "The command folder changed during installation.",
             "Le dossier des commandes a été modifié pendant l’installation.",
             "La carpeta de comandos cambió durante la instalación.")
        case .progressPath:
            ("PATH in ~/.zprofile ergänzen …", "Updating PATH in ~/.zprofile…",
             "Mise à jour de PATH dans ~/.zprofile…", "Actualizando PATH en ~/.zprofile…")
        case .restartTerminal:
            ("Der aktualisierte PATH gilt für neue Shell-Sitzungen.",
             "New shell sessions use the updated PATH.",
             "Les nouvelles sessions du shell utilisent le PATH mis à jour.",
             "Las nuevas sesiones de shell usarán el PATH actualizado.")
        case .progressDone:
            ("Installation abgeschlossen.", "Installation complete.", "Installation terminée.", "Instalación completada.")
        case .incompleteRollback:
            ("Die Installation konnte nicht vollständig zurückgesetzt werden. Die Sicherung liegt in einem versteckten Ordner mit dem Namen .openzfs-fskit.* unter ~/Applications oder im Benutzerordner.",
             "Couldn’t fully undo the installation. The backup is in a hidden folder named .openzfs-fskit.* in ~/Applications or your home folder.",
             "Impossible d’annuler complètement l’installation. La sauvegarde se trouve dans un dossier masqué nommé .openzfs-fskit.* dans ~/Applications ou dans votre dossier de départ.",
             "No se pudo revertir por completo la instalación. La copia de seguridad está en una carpeta oculta llamada .openzfs-fskit.* en ~/Applications o en tu carpeta de inicio.")
        case .rollbackLink:
            ("Die App-Installation wurde zurückgesetzt. Eine neue Befehlsverknüpfung konnte nicht entfernt werden.",
             "The app installation was undone. A new command link couldn’t be removed.",
             "L’installation de l’application a été annulée. Impossible de supprimer un nouveau lien de commande.",
             "Se revirtió la instalación de la aplicación. No se pudo eliminar un enlace de comando nuevo.")
        case .installationFailed:
            ("Die Installation konnte nicht abgeschlossen werden.",
             "Couldn’t complete the installation.",
             "Impossible de terminer l’installation.",
             "No se pudo completar la instalación.")
        case .unsafeDirectory:
            ("Ein benötigter Ordner im Benutzerverzeichnis ist umgeleitet oder nicht sicher beschreibbar.",
             "A required folder in your home folder is redirected or can’t be written to safely.",
             "Un dossier nécessaire dans votre dossier de départ est redirigé ou ne permet pas une écriture sûre.",
             "Una carpeta necesaria de tu carpeta de inicio está redirigida o no permite escribir de forma segura.")
        case .openDirectory:
            ("Ein benötigter Ordner im Benutzerverzeichnis konnte nicht geöffnet werden.",
             "Couldn’t open a required folder in your home folder.",
             "Impossible d’ouvrir un dossier nécessaire dans votre dossier de départ.",
             "No se pudo abrir una carpeta necesaria de tu carpeta de inicio.")
        case .createDirectory:
            ("Ein benötigter Ordner im Benutzerverzeichnis konnte nicht angelegt werden.",
             "Couldn’t create a required folder in your home folder.",
             "Impossible de créer un dossier nécessaire dans votre dossier de départ.",
             "No se pudo crear una carpeta necesaria en tu carpeta de inicio.")
        case .stagingDirectory:
            ("Der private Installationsordner konnte nicht angelegt werden.",
             "Couldn’t create the private installation folder.",
             "Impossible de créer le dossier d’installation privé.",
             "No se pudo crear la carpeta de instalación privada.")
        case .profileFileType:
            ("~/.zprofile muss eine reguläre, eigene Datei sein.",
             "~/.zprofile must be a regular file owned by you.",
             "~/.zprofile doit être un fichier ordinaire dont vous êtes propriétaire.",
             "~/.zprofile debe ser un archivo normal de tu propiedad.")
        case .readShellProfile:
            ("~/.zprofile konnte nicht gelesen werden.", "Couldn’t read ~/.zprofile.",
             "Impossible de lire ~/.zprofile.", "No se pudo leer ~/.zprofile.")
        case .shellProfileChanged:
            ("~/.zprofile wurde während der Installation geändert.", "~/.zprofile changed during installation.",
             "~/.zprofile a été modifié pendant l’installation.", "~/.zprofile cambió durante la instalación.")
        case .createShellProfile:
            ("Die neue Fassung von ~/.zprofile konnte nicht angelegt werden.",
             "Couldn’t create the updated ~/.zprofile.",
             "Impossible de créer la version mise à jour de ~/.zprofile.",
             "No se pudo crear la versión actualizada de ~/.zprofile.")
        case .backupShellProfile:
            ("~/.zprofile konnte nicht gesichert werden.", "Couldn’t back up ~/.zprofile.",
             "Impossible de sauvegarder ~/.zprofile.", "No se pudo crear una copia de seguridad de ~/.zprofile.")
        case .inspectPath:
            ("Ein Installationspfad konnte nicht geprüft werden.", "Couldn’t check an installation path.",
             "Impossible de vérifier un chemin d’installation.", "No se pudo comprobar una ruta de instalación.")
        case .inspectLink:
            ("Eine Befehlsverknüpfung konnte nicht geprüft werden.", "Couldn’t check a command link.",
             "Impossible de vérifier un lien de commande.", "No se pudo comprobar un enlace de comando.")
        case .inspectFile:
            ("Eine geöffnete Installationsdatei konnte nicht geprüft werden.", "Couldn’t check an open installation file.",
             "Impossible de vérifier un fichier d’installation ouvert.", "No se pudo comprobar un archivo de instalación abierto.")
        case .destinationChanged:
            ("Ein Ziel wurde während der Installation geändert.", "A destination changed during installation.",
             "Une destination a été modifiée pendant l’installation.", "Un destino cambió durante la instalación.")
        case .publishFailed:
            ("Die Installationsdatei konnte nicht sicher eingesetzt werden.",
             "Couldn’t safely place the installation file.",
             "Impossible de placer le fichier d’installation de manière sûre.",
             "No se pudo colocar el archivo de instalación de forma segura.")
        case .concurrentDestinationChange:
            ("Ein Ziel wurde während der Installation gleichzeitig geändert.",
             "Another process changed a destination during installation.",
             "Un autre processus a modifié une destination pendant l’installation.",
             "Otro proceso cambió un destino durante la instalación.")
        }
    }
}
