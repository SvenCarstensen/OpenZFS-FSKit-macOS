// SPDX-License-Identifier: CDDL-1.0

enum UIString {
    case windowTitle
    case assistant
    case language
    case welcome
    case requirements
    case components
    case review
    case installation
    case complete
    case currentStep
    case completedStep
    case pendingStep
    case heroTitle
    case heroDetail
    case finderFeature
    case finderFeatureDetail
    case menuFeature
    case menuFeatureDetail
    case experimental
    case backupAndFormatting
    case requirementsIntro
    case hardware
    case hardwareDetail
    case backup
    case backupDetail
    case requirementsPassed
    case requirementsPassedDetail
    case chooseComponents
    case chooseComponentsDetail
    case appDetail
    case required
    case tools
    case toolsDetail
    case path
    case pathDetail
    case ready
    case readyDetail
    case appAndExtension
    case pathChange
    case installing
    case installingDetail
    case installPreparing
    case installProgress
    case installInterrupted
    case installInterruptedDetail
    case installed
    case installedDetail
    case enableExtension
    case enableExtensionDetail
    case menuStarting
    case menuLaunched
    case menuLaunchFailed
    case menuUsage
    case menuRestart
    case accessTitle
    case accessDetail
    case accessConfigure
    case accessConfiguring
    case accessEnabled
    case accessFailed
    case startupTitle
    case startupDetail
    case startupLoading
    case startupListFailed
    case startupRegister
    case startupPool
    case startupChoose
    case startupConfigure
    case startupAuthorization
    case startupConfiguring
    case startupEnabled
    case startupFailed
    case showApp
    case showTools
    case goBack
    case done
    case next
    case retry
    case install
    case openApp
    case cannotOpen
    case cannotOpenDetail
    case checkingPackage
    case error
    case copyDetails
    case copiedDetails
    case note
    case notes
    case checkPassed
    case installerUsage
    case invalidInstallerArguments
    case ok

    func text(_ language: InstallLanguage) -> String {
        let translations = translations
        switch language {
        case .en: return translations.en
        case .de: return translations.de
        case .fr: return translations.fr
        case .es: return translations.es
        }
    }

    private var translations: (en: String, de: String, fr: String, es: String) {
        switch self {
        case .windowTitle:
            (
                "Install OpenZFS FSKit",
                "OpenZFS FSKit installieren",
                "Installer OpenZFS FSKit",
                "Instalar OpenZFS FSKit"
            )
        case .assistant:
            (
                "Setup assistant",
                "Installationsassistent",
                "Assistant d’installation",
                "Instalador"
            )
        case .language:
            (
                "Language",
                "Sprache",
                "Langue",
                "Idioma"
            )
        case .welcome:
            (
                "Welcome",
                "Willkommen",
                "Bienvenue",
                "Bienvenida"
            )
        case .requirements:
            (
                "Requirements",
                "Voraussetzungen",
                "Prérequis",
                "Requisitos"
            )
        case .components:
            (
                "Components",
                "Komponenten",
                "Composants",
                "Componentes"
            )
        case .review:
            (
                "Summary",
                "Übersicht",
                "Récapitulatif",
                "Resumen"
            )
        case .installation:
            (
                "Installation",
                "Installation",
                "Installation",
                "Instalación"
            )
        case .complete:
            (
                "Finish",
                "Abschluss",
                "Fin",
                "Finalización"
            )
        case .currentStep:
            (
                "Current step",
                "Aktueller Schritt",
                "Étape actuelle",
                "Paso actual"
            )
        case .completedStep:
            (
                "Completed",
                "Abgeschlossen",
                "Terminée",
                "Completado"
            )
        case .pendingStep:
            (
                "Upcoming",
                "Ausstehend",
                "À venir",
                "Pendiente"
            )
        case .heroTitle:
            (
                "ZFS pools\nin Finder",
                "ZFS-Pools\nim Finder",
                "Pools ZFS\ndans le Finder",
                "Pools ZFS\nen Finder"
            )
        case .heroDetail:
            (
                "Manage pools from the menu bar and open their files in Finder.",
                "Verwalte Pools über die Menüleiste und öffne ihre Dateien im Finder.",
                "Gérez vos pools depuis la barre des menus et ouvrez leurs fichiers dans le Finder.",
                "Gestiona tus pools desde la barra de menús y abre sus archivos en Finder."
            )
        case .finderFeature:
            (
                "Work in Finder",
                "Im Finder arbeiten",
                "Dans le Finder",
                "Trabaja en Finder"
            )
        case .finderFeatureDetail:
            (
                "Show pools as volumes under “Locations”.",
                "Pools als Volumes unter „Orte“ anzeigen.",
                "Affichez les pools comme volumes sous « Emplacements ».",
                "Muestra los pools como volúmenes en «Ubicaciones»."
            )
        case .menuFeature:
            (
                "Manage pools",
                "Pools verwalten",
                "Gérer les pools",
                "Gestiona pools"
            )
        case .menuFeatureDetail:
            (
                "Create pools and check drive health from the menu bar.",
                "Über die Menüleiste Pools anlegen und den Laufwerkszustand prüfen.",
                "Créez des pools et vérifiez les disques depuis la barre des menus.",
                "Crea pools y comprueba las unidades desde la barra de menús."
            )
        case .experimental:
            (
                "Experimental software",
                "Experimentelle Software",
                "Logiciel expérimental",
                "Software experimental"
            )
        case .backupAndFormatting:
            (
                "Back up your data to an external drive first. The installer does not format drives.",
                "Sichere deine Daten vorab auf einem externen Laufwerk. Der Installer formatiert keine Laufwerke.",
                "Sauvegardez d’abord vos données sur un disque externe. Le programme d’installation ne formate aucun disque.",
                "Guarda antes una copia de tus datos en un disco externo. El instalador no formatea unidades."
            )
        case .requirementsIntro:
            (
                "The assistant checks whether this installation package can be used on your Mac.",
                "Der Assistent prüft, ob dieses Installationspaket auf deinem Mac verwendet werden kann.",
                "L’assistant vérifie si ce programme d’installation est compatible avec votre Mac.",
                "El asistente comprueba si el paquete se puede instalar en tu Mac."
            )
        case .hardware:
            (
                "Apple silicon and macOS 27 or later",
                "Apple-Chip und macOS 27 oder neuer",
                "Puce Apple et macOS 27 ou ultérieur",
                "Chip de Apple y macOS 27 o posterior"
            )
        case .hardwareDetail:
            (
                "For the app and its FSKit file system extension.",
                "Für die App und ihre FSKit-Dateisystemerweiterung.",
                "Pour l’app et son extension de système de fichiers FSKit.",
                "Para la app y su extensión del sistema de archivos FSKit."
            )
        case .backup:
            (
                "External backup",
                "Externes Backup",
                "Sauvegarde externe",
                "Copia de seguridad externa"
            )
        case .backupDetail:
            (
                "Keep a copy of important data on a separate drive before use.",
                "Bewahre vor der Nutzung eine Kopie wichtiger Daten auf einem separaten Datenträger auf.",
                "Conservez une copie des données importantes sur un disque distinct avant utilisation.",
                "Guarda una copia de los datos importantes en otra unidad antes de usarlo."
            )
        case .requirementsPassed:
            (
                "Requirements checked",
                "Voraussetzungen geprüft",
                "Prérequis vérifiés",
                "Requisitos comprobados"
            )
        case .requirementsPassedDetail:
            (
                "You can now select the components to install.",
                "Du kannst die Komponenten für diese Installation auswählen.",
                "Vous pouvez maintenant choisir les composants à installer.",
                "Ya puedes elegir los componentes que quieres instalar."
            )
        case .chooseComponents:
            (
                "Choose components",
                "Komponenten auswählen",
                "Choisir les composants",
                "Elige los componentes"
            )
        case .chooseComponentsDetail:
            (
                "Install the app and choose whether to add the command-line tools.",
                "Installiere die App und bei Bedarf die Kommandozeilenwerkzeuge.",
                "Installez l’app et choisissez si vous souhaitez ajouter les outils en ligne de commande.",
                "Instala la app y elige si quieres añadir las herramientas de línea de comandos."
            )
        case .appDetail:
            (
                "Includes the file system extension and the menu bar icon. The icon works without updating PATH.",
                "Enthält die Dateisystemerweiterung und das Menüleistensymbol. Das Symbol funktioniert ohne PATH-Anpassung.",
                "Inclut l’extension de système de fichiers et l’icône dans la barre des menus. L’icône fonctionne sans modifier le PATH.",
                "Incluye la extensión del sistema de archivos y el icono de la barra de menús. El icono funciona sin modificar el PATH."
            )
        case .required:
            (
                "Required",
                "Erforderlich",
                "Obligatoire",
                "Obligatorio"
            )
        case .tools:
            (
                "Command-line tools",
                "Kommandozeilenwerkzeuge",
                "Outils en ligne de commande",
                "Herramientas de línea de comandos"
            )
        case .toolsDetail:
            (
                "Commands for pools, drives and files. If the names are available, limited versions of zfs and zpool are included.",
                "Befehle für Pools, Laufwerke und Dateien. Wenn die Namen frei sind, stehen auch eingeschränkte Varianten von zfs und zpool bereit.",
                "Commandes pour les pools, les disques et les fichiers. Si les noms sont disponibles, des variantes de zfs et zpool aux fonctions limitées sont incluses.",
                "Comandos para pools, discos y archivos. Si los nombres están disponibles, se incluyen variantes de zfs y zpool con funciones limitadas."
            )
        case .path:
            (
                "Run commands directly in Terminal",
                "Befehle direkt im Terminal aufrufen",
                "Exécuter les commandes directement dans le Terminal",
                "Ejecutar comandos directamente en Terminal"
            )
        case .pathDetail:
            (
                "Adds the tools folder to PATH in ~/.zprofile for future shell sessions.",
                "Ergänzt den Werkzeugordner im PATH in ~/.zprofile für künftige Shell-Sitzungen.",
                "Ajoute le dossier des outils au PATH dans ~/.zprofile pour les futures sessions du shell.",
                "Añade la carpeta de herramientas al PATH en ~/.zprofile para las próximas sesiones de shell."
            )
        case .ready:
            (
                "Ready to install",
                "Bereit zur Installation",
                "Prêt à installer",
                "Todo listo para instalar"
            )
        case .readyDetail:
            (
                "Review your selection, then click Install.",
                "Prüfe deine Auswahl. Mit „Installieren“ startet der Assistent.",
                "Vérifiez votre sélection, puis cliquez sur « Installer ».",
                "Revisa tu selección y pulsa «Instalar»."
            )
        case .appAndExtension:
            (
                "App and file system extension",
                "App und Dateisystemerweiterung",
                "App et extension de système de fichiers",
                "App y extensión del sistema de archivos"
            )
        case .pathChange:
            (
                "Update Terminal PATH",
                "Terminal-Pfad ergänzen",
                "Mettre à jour le PATH du Terminal",
                "Actualizar el PATH de Terminal"
            )
        case .installing:
            (
                "Installing OpenZFS FSKit",
                "OpenZFS FSKit wird installiert",
                "Installation d’OpenZFS FSKit",
                "Instalando OpenZFS FSKit"
            )
        case .installingDetail:
            (
                "This window stays open until installation is complete.",
                "Das Fenster bleibt bis zum Abschluss der Installation geöffnet.",
                "Cette fenêtre reste ouverte jusqu’à la fin de l’installation.",
                "Esta ventana permanecerá abierta hasta que termine la instalación."
            )
        case .installPreparing:
            (
                "Preparing installation…",
                "Installation wird vorbereitet …",
                "Préparation de l’installation…",
                "Preparando la instalación…"
            )
        case .installProgress:
            (
                "Installation progress",
                "Installationsfortschritt",
                "Progression de l’installation",
                "Progreso de la instalación"
            )
        case .installInterrupted:
            (
                "Installation interrupted",
                "Installation unterbrochen",
                "Installation interrompue",
                "Instalación interrumpida"
            )
        case .installInterruptedDetail:
            (
                "Go back to the summary to try the installation again.",
                "Gehe zurück zur Übersicht, um die Installation erneut zu starten.",
                "Revenez au récapitulatif pour réessayer l’installation.",
                "Vuelve al resumen para intentar la instalación de nuevo."
            )
        case .installed:
            (
                "Installation complete",
                "Installation abgeschlossen",
                "Installation terminée",
                "Instalación completada"
            )
        case .installedDetail:
            (
                "Enable the file system extension to use your pools in Finder.",
                "Aktiviere die Dateisystemerweiterung, um deine Pools im Finder zu verwenden.",
                "Activez l’extension de système de fichiers pour utiliser vos pools dans le Finder.",
                "Activa la extensión del sistema de archivos para usar tus pools en Finder."
            )
        case .enableExtension:
            (
                "Enable the file system extension",
                "Dateisystemerweiterung aktivieren",
                "Activer l’extension de système de fichiers",
                "Activar la extensión del sistema de archivos"
            )
        case .enableExtensionDetail:
            (
                "In System Settings, go to General → Login Items & Extensions. Under File System Extensions, enable “OpenZFS Filesystem Extension”. Then choose “Mount…” from the OpenZFS menu if you want to connect now.",
                "Öffne in den Systemeinstellungen „Allgemein“ → „Anmeldeobjekte & Erweiterungen“. Aktiviere unter „Dateisystemerweiterungen“ die „OpenZFS Filesystem Extension“. Wenn du den Pool jetzt verbinden möchtest, wähle anschließend im OpenZFS-Menü „Verbinden…“.",
                "Dans Réglages Système, ouvrez Général → Ouverture et extensions. Sous Extensions de système de fichiers, activez « OpenZFS Filesystem Extension ». Pour monter le pool maintenant, choisissez ensuite « Monter… » dans le menu OpenZFS.",
                "En Ajustes del Sistema, abre General → Ítems de inicio y extensiones. En Extensiones del sistema de archivos, activa «OpenZFS Filesystem Extension». Si quieres montar el pool ahora, elige después «Montar…» en el menú de OpenZFS."
            )
        case .menuStarting:
            (
                "Starting the menu bar app…",
                "Menüleisten-App wird gestartet …",
                "Démarrage de l’app de la barre des menus…",
                "Iniciando la app de la barra de menús…"
            )
        case .menuLaunched:
            (
                "Menu bar app started",
                "Menüleisten-App gestartet",
                "App de la barre des menus démarrée",
                "App de la barra de menús iniciada"
            )
        case .menuLaunchFailed:
            (
                "Could not start the menu bar app",
                "Menüleisten-App konnte nicht gestartet werden",
                "Impossible de démarrer l’app de la barre des menus",
                "No se pudo iniciar la app de la barra de menús"
            )
        case .menuUsage:
            (
                "Use the OpenZFS icon in the menu bar to register, mount and manage pools.",
                "Über das OpenZFS-Symbol in der Menüleiste kannst du Pools registrieren, verbinden und verwalten.",
                "Utilisez l’icône OpenZFS dans la barre des menus pour enregistrer, monter et gérer les pools.",
                "Usa el icono de OpenZFS en la barra de menús para registrar, montar y gestionar pools."
            )
        case .menuRestart:
            (
                "Eject any active ZFS volumes and wait for export before opening OpenZFS FSKit to retry.",
                "Wirf aktive ZFS-Volumes aus und warte auf den Export. Öffne dann OpenZFS FSKit, um es erneut zu versuchen.",
                "Éjectez les volumes ZFS actifs et attendez la fin de l’export avant de rouvrir OpenZFS FSKit.",
                "Expulsa los volúmenes ZFS activos y espera a que se exporten antes de volver a abrir OpenZFS FSKit."
            )
        case .accessTitle:
            (
                "Pool management",
                "Poolverwaltung",
                "Gestion des pools",
                "Gestión de pools"
            )
        case .accessDetail:
            (
                "Allow this account to manage external drives with unmounted ZFS partitions, including drives connected later. An administrator approves setup once. Creating or destroying a pool and replacing a drive still require confirmation.",
                "Dieses Konto darf externe Laufwerke mit ungemounteten ZFS-Partitionen verwalten, auch später angeschlossene. Für die Einrichtung ist einmalig eine Adminfreigabe nötig. Das Anlegen oder Löschen eines Pools und der Austausch eines Laufwerks erfordern weiterhin eine Bestätigung.",
                "Autorisez ce compte à gérer les disques externes dotés de partitions ZFS non montées, y compris ceux connectés ultérieurement. Un administrateur approuve la configuration une seule fois. La création ou la suppression d’un pool et le remplacement d’un disque demandent toujours une confirmation.",
                "Permite que esta cuenta gestione unidades externas con particiones ZFS desmontadas, incluidas las que se conecten más adelante. Un administrador autoriza la configuración una sola vez. Crear o eliminar un pool y sustituir una unidad sigue requiriendo confirmación."
            )
        case .accessConfigure:
            (
                "Set up pool access…",
                "Poolzugriff einrichten…",
                "Configurer l’accès aux pools…",
                "Configurar el acceso a los pools…"
            )
        case .accessConfiguring:
            (
                "Setting up pool management…",
                "Poolverwaltung wird eingerichtet …",
                "Configuration de la gestion des pools…",
                "Configurando la gestión de pools…"
            )
        case .accessEnabled:
            (
                "Pool management is ready for this account.",
                "Die Poolverwaltung ist für dieses Konto eingerichtet.",
                "La gestion des pools est configurée pour ce compte.",
                "La gestión de pools está configurada para esta cuenta."
            )
        case .accessFailed:
            (
                "Could not set up pool management. Review the error details and retry.",
                "Die Poolverwaltung konnte nicht eingerichtet werden. Prüfe die Fehlerdetails und versuche es erneut.",
                "Impossible de configurer la gestion des pools. Consultez le détail de l’erreur et réessayez.",
                "No se pudo configurar la gestión de pools. Consulta los detalles del error y vuelve a intentarlo."
            )
        case .startupTitle:
            (
                "Connect at startup (optional)",
                "Beim Systemstart verbinden (optional)",
                "Connecter au démarrage (facultatif)",
                "Conectar al iniciar (opcional)"
            )
        case .startupDetail:
            (
                "One registered pool per Mac can connect in the background when all its authorized drives and the file system extension are ready. If startup cannot connect, macOS tries again at login.",
                "Pro Mac kann ein registrierter Pool im Hintergrund verbunden werden, sobald alle seine autorisierten Laufwerke und die Dateisystemerweiterung bereit sind. Falls die Verbindung beim Start nicht möglich ist, versucht es macOS bei der Anmeldung erneut.",
                "Un seul pool enregistré par Mac peut être monté en arrière-plan lorsque tous ses disques autorisés et l’extension de système de fichiers sont prêts. Si le montage échoue au démarrage, macOS réessaie à l’ouverture de session.",
                "Un pool registrado por Mac puede montarse en segundo plano cuando estén listas todas sus unidades autorizadas y la extensión del sistema de archivos. Si no se puede montar al arrancar, macOS vuelve a intentarlo al iniciar sesión."
            )
        case .startupLoading:
            (
                "Looking for registered pools…",
                "Registrierte Pools werden gesucht …",
                "Recherche des pools enregistrés…",
                "Buscando pools registrados…"
            )
        case .startupListFailed:
            (
                "Could not read the local pool registrations. You can set up automatic startup from the OpenZFS menu.",
                "Die lokalen Pool-Registrierungen konnten nicht gelesen werden. Du kannst den Autostart im OpenZFS-Menü einrichten.",
                "Impossible de lire les enregistrements locaux. Vous pouvez configurer le démarrage automatique dans le menu OpenZFS.",
                "No se pudieron leer los registros locales. Puedes configurar el inicio automático en el menú de OpenZFS."
            )
        case .startupRegister:
            (
                "Register an existing pool from the OpenZFS menu, then choose “Connect at startup…” in its pool menu.",
                "Wähle im OpenZFS-Menü „Pool übernehmen…“ und danach im Poolmenü „Beim Systemstart verbinden…“.",
                "Dans le menu OpenZFS, choisissez « Enregistrer un pool… », puis « Connecter au démarrage… » dans le menu du pool.",
                "En el menú de OpenZFS, elige «Registrar pool existente…» y después «Conectar al iniciar…» en el menú del pool."
            )
        case .startupPool:
            (
                "Pool",
                "Pool",
                "Pool",
                "Pool"
            )
        case .startupChoose:
            (
                "Select a pool…",
                "Pool auswählen …",
                "Sélectionner un pool…",
                "Seleccionar un pool…"
            )
        case .startupConfigure:
            (
                "Enable",
                "Aktivieren",
                "Activer",
                "Activar"
            )
        case .startupAuthorization:
            (
                "You can change the startup pool later in the OpenZFS menu.",
                "Den Startpool kannst du später im OpenZFS-Menü ändern.",
                "Vous pouvez modifier le pool de démarrage dans le menu OpenZFS.",
                "Puedes cambiar el pool de inicio desde el menú de OpenZFS."
            )
        case .startupConfiguring:
            (
                "Setting up automatic startup…",
                "Autostart wird eingerichtet …",
                "Configuration du démarrage automatique…",
                "Configurando el inicio automático…"
            )
        case .startupEnabled:
            (
                "Automatic startup is enabled for this pool.",
                "Autostart ist für diesen Pool aktiviert.",
                "Le démarrage automatique est activé pour ce pool.",
                "El inicio automático está activado para este pool."
            )
        case .startupFailed:
            (
                "Could not finish setup. Check that all registered drives are connected and the pool is ejected, then retry here or use the OpenZFS menu.",
                "Die Einrichtung konnte nicht abgeschlossen werden. Prüfe, ob alle registrierten Laufwerke angeschlossen sind und der Pool ausgeworfen ist. Versuche es hier erneut oder nutze das OpenZFS-Menü.",
                "La configuration n’a pas abouti. Vérifiez que tous les disques enregistrés sont branchés et que le pool est éjecté, puis réessayez ici ou dans le menu OpenZFS.",
                "No se pudo completar la configuración. Comprueba que todas las unidades registradas estén conectadas y que el pool esté expulsado. Vuelve a intentarlo aquí o desde el menú de OpenZFS."
            )
        case .showApp:
            (
                "Show app in Finder",
                "App im Finder zeigen",
                "Afficher l’app dans le Finder",
                "Mostrar la app en Finder"
            )
        case .showTools:
            (
                "Show tools folder",
                "Werkzeugordner zeigen",
                "Afficher les outils",
                "Mostrar carpeta de herramientas"
            )
        case .goBack:
            (
                "Back",
                "Zurück",
                "Retour",
                "Atrás"
            )
        case .done:
            (
                "Done",
                "Fertig",
                "Terminé",
                "Listo"
            )
        case .next:
            (
                "Continue",
                "Weiter",
                "Continuer",
                "Continuar"
            )
        case .retry:
            (
                "Check again",
                "Erneut prüfen",
                "Vérifier à nouveau",
                "Volver a comprobar"
            )
        case .install:
            (
                "Install",
                "Installieren",
                "Installer",
                "Instalar"
            )
        case .openApp:
            (
                "Open OpenZFS FSKit",
                "OpenZFS FSKit öffnen",
                "Ouvrir OpenZFS FSKit",
                "Abrir OpenZFS FSKit"
            )
        case .cannotOpen:
            (
                "Could not open OpenZFS FSKit",
                "OpenZFS FSKit konnte nicht geöffnet werden",
                "Impossible d’ouvrir OpenZFS FSKit",
                "No se pudo abrir OpenZFS FSKit"
            )
        case .cannotOpenDetail:
            (
                "You can manage pools from the OpenZFS menu bar icon.",
                "Über das OpenZFS-Symbol in der Menüleiste kannst du Pools verwalten.",
                "Vous pouvez gérer les pools depuis l’icône OpenZFS dans la barre des menus.",
                "Puedes gestionar los pools desde el icono de OpenZFS en la barra de menús."
            )
        case .checkingPackage:
            (
                "Checking the installation package…",
                "Installationspaket wird geprüft …",
                "Vérification du programme d’installation…",
                "Comprobando el paquete de instalación…"
            )
        case .error:
            (
                "A problem occurred",
                "Ein Problem ist aufgetreten",
                "Un problème est survenu",
                "Se ha producido un problema"
            )
        case .copyDetails:
            (
                "Copy details",
                "Details kopieren",
                "Copier les détails",
                "Copiar los detalles"
            )
        case .copiedDetails:
            (
                "Details copied",
                "Details kopiert",
                "Détails copiés",
                "Detalles copiados"
            )
        case .note:
            (
                "Note",
                "Hinweis",
                "Remarque",
                "Nota"
            )
        case .notes:
            (
                "Notes",
                "Hinweise",
                "Remarques",
                "Notas"
            )
        case .checkPassed:
            (
                "Installation checks passed.",
                "Installationsprüfung erfolgreich.",
                "Vérifications d’installation réussies.",
                "Comprobaciones de instalación superadas."
            )
        case .installerUsage:
            (
                """
                Usage: OpenZFSInstaller [command]
                Run without arguments to open the installer window.

                  --help, -h           Show this help.
                  --check [--language de|en|fr|es]
                                       Check the installation requirements.
                  --install            Install the app and CLI for the current user.
                  --verify-extension   Verify the running filesystem extension.
                  --enable-access      Set up pool access for the current user.
                """,
                """
                Aufruf: OpenZFSInstaller [Befehl]
                Ohne Argumente öffnet sich das Installationsfenster.

                  --help, -h           Diese Hilfe anzeigen.
                  --check [--language de|en|fr|es]
                                       Die Installationsvoraussetzungen prüfen.
                  --install            App und Kommandozeilenwerkzeuge für den aktuellen Benutzer installieren.
                  --verify-extension   Die laufende Dateisystemerweiterung überprüfen.
                  --enable-access      Den Pool-Zugriff für den aktuellen Benutzer einrichten.
                """,
                """
                Utilisation : OpenZFSInstaller [commande]
                Sans argument, la fenêtre d’installation s’ouvre.

                  --help, -h           Afficher cette aide.
                  --check [--language de|en|fr|es]
                                       Vérifier la configuration requise pour l’installation.
                  --install            Installer l’app et les outils en ligne de commande pour l’utilisateur actuel.
                  --verify-extension   Vérifier l’extension de système de fichiers en cours d’exécution.
                  --enable-access      Configurer l’accès aux pools pour l’utilisateur actuel.
                """,
                """
                Uso: OpenZFSInstaller [comando]
                Si se ejecuta sin argumentos, se abre la ventana del instalador.

                  --help, -h           Mostrar esta ayuda.
                  --check [--language de|en|fr|es]
                                       Comprobar los requisitos de instalación.
                  --install            Instalar la app y las herramientas de línea de comandos para el usuario actual.
                  --verify-extension   Verificar la extensión del sistema de archivos en ejecución.
                  --enable-access      Configurar el acceso a los pools para el usuario actual.
                """
            )
        case .invalidInstallerArguments:
            (
                "Invalid arguments:",
                "Ungültige Argumente:",
                "Arguments non valides :",
                "Argumentos no válidos:"
            )
        case .ok:
            (
                "OK",
                "OK",
                "OK",
                "Aceptar"
            )
        }
    }
}

extension InstallLanguage {
    var endonym: String {
        switch self {
        case .de: "Deutsch"
        case .en: "English"
        case .fr: "Français"
        case .es: "Español"
        }
    }
}
