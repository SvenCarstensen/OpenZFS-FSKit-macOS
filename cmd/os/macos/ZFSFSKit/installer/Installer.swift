// SPDX-License-Identifier: CDDL-1.0

import AppKit
import Darwin
import SwiftUI

@main
enum InstallerEntry {
    @MainActor
    static func main() {
#if SCREENSHOT
        screenshot()
#else
        let arguments = Array(CommandLine.arguments.dropFirst())
        // Launch Services can pass a legacy process serial number.
        let launchServicesArgument = arguments.count == 1 && arguments[0].range(
            of: #"\A-psn_[0-9]+_[0-9]+\z"#, options: .regularExpression) != nil

        switch arguments {
        case _ where arguments.isEmpty || launchServicesArgument:
            OpenZFSInstaller.main()
        case ["--help"], ["-h"]:
            print(UIString.installerUsage.text(.preferred))
        case _ where arguments.first == "--check":
            runCheck(Array(arguments.dropFirst()))
        case ["--install"]:
            runInstall()
        case ["--verify-extension"]:
            do {
                let active = try InstallEngine.verifyRunningExtension()
                print((active ? EngineMessage.extensionVerified : .extensionPending).text(.preferred))
                if !active { exit(4) }
            } catch {
                writeError(error.localizedDescription)
                exit(1)
            }
        case ["--enable-access"]:
            do { try MenuHelper.enableAccess(language: .preferred) }
            catch { writeError(error.localizedDescription); exit(1) }
        default:
            usageError(arguments)
        }
#endif
    }

#if SCREENSHOT
    @MainActor
    private static func screenshot() {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2, arguments.count <= 6 else {
            print("Usage: installer-preview OUTPUT.png [light|dark] [WIDTH] [HEIGHT] [de|en|fr|es]")
            exit(2)
        }
        let language = arguments.count == 6 ? InstallLanguage(rawValue: arguments[5]) : .preferred
        guard let language else { exit(2) }

        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        let dark = arguments.count > 2 && arguments[2] == "dark"
        let width = arguments.count > 3 ? (Int(arguments[3]) ?? 980) : 980
        let height = arguments.count > 4 ? (Int(arguments[4]) ?? 650) : 650
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        let view = NSHostingView(rootView: InstallerView(model: InstallerModel(language: language))
            .environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        view.frame = bounds
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else { exit(1) }
        view.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
        do {
            try data.write(to: URL(fileURLWithPath: arguments[1]))
        } catch {
            writeError(error.localizedDescription)
            exit(1)
        }
    }
#else
    // Explicit, per-user command-line install with the default components.
    // It uses the same signed transaction as the GUI and never edits PATH.
    private static func runInstall() {
        do {
            guard getuid() != 0, getuid() == geteuid() else { exit(2) }
            let notes = try InstallEngine.install(includeCLI: true, updatePath: false) { _, step in
                print(step)
            }
            notes.forEach { print($0) }
            let menu = InstallEngine.destination.appendingPathComponent(InstallEngine.menuRelativePath)
            let start = Process()
            start.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            start.arguments = ["-g", menu.path]
            try start.run()
            start.waitUntilExit()
            if start.terminationStatus != 0 { exit(3) }
        } catch {
            writeError(error.localizedDescription)
            exit(1)
        }
    }

    private static func runCheck(_ arguments: [String]) {
        let language: InstallLanguage
        if arguments.isEmpty {
            language = .preferred
        } else if arguments.count == 2, arguments[0] == "--language",
                  let requested = InstallLanguage(rawValue: arguments[1]) {
            language = requested
        } else {
            usageError(["--check"] + arguments)
        }

        do {
            let notes = try InstallEngine.preflight(includeCLI: true, updatePath: false, language: language)
            print(UIString.checkPassed.text(language))
            notes.forEach { print($0) }
        } catch {
            writeError(error.localizedDescription)
            exit(1)
        }
    }

    private static func usageError(_ arguments: [String]) -> Never {
        let language = InstallLanguage.preferred
        let supplied = arguments.map { String(reflecting: $0) }.joined(separator: " ")
        writeError("\(UIString.invalidInstallerArguments.text(language)) \(supplied)\n\n"
            + UIString.installerUsage.text(language))
        exit(2)
    }
#endif

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

private struct OpenZFSInstaller: App {
    @NSApplicationDelegateAdaptor(InstallerDelegate.self) private var delegate

    var body: some Scene {
        Window(UIString.windowTitle.text(delegate.model.language), id: "installer") {
            InstallerView(model: delegate.model)
                .frame(minWidth: 760, minHeight: 535)
        }
        .defaultSize(width: 980, height: 650)
        .windowResizability(.contentMinSize)
    }
}

@MainActor
private final class InstallerDelegate: NSObject, NSApplicationDelegate {
    let model = InstallerModel()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.isBusy {
            NSSound.beep()
            return .terminateCancel
        }
        return .terminateNow
    }
}

private enum InstallerStep: Int, CaseIterable {
    case welcome, requirements, components, review, installation, complete

    var title: UIString {
        switch self {
        case .welcome: .welcome
        case .requirements: .requirements
        case .components: .components
        case .review: .review
        case .installation: .installation
        case .complete: .complete
        }
    }

    var symbol: String {
        switch self {
        case .welcome: "sparkle"
        case .requirements: "checkmark.shield"
        case .components: "square.stack.3d.up"
        case .review: "list.bullet.rectangle"
        case .installation: "arrow.down.to.line"
        case .complete: "checkmark.circle"
        }
    }
}

private enum MenuLaunchStatus {
    case starting, launched, failed
}

private enum StartupPools {
    case loading, available([String]), unavailable
}

private enum StartupStatus {
    case idle, configuring, enabled, failed
}

private enum AccessStatus {
    case checking, needed, configuring, enabled, failed
}

private enum MenuHelper {
    static func registeredPools(language: InstallLanguage) throws -> [String] {
        let data = try run(["--list-registered-pools"], language: language, captureOutput: true)
        return try JSONDecoder().decode([String].self, from: data)
    }

    static func enable(for pool: String, language: InstallLanguage) throws {
        _ = try run(["--enable-boot", pool], language: language, captureOutput: false)
    }

    static func accessReady(language: InstallLanguage) -> Bool {
        (try? run(["--access-ready"], language: language, captureOutput: false)) != nil
    }

    static func enableAccess(language: InstallLanguage) throws {
        _ = try run(["--enable-access"], language: language, captureOutput: false)
    }

    private static func run(_ arguments: [String], language: InstallLanguage, captureOutput: Bool) throws -> Data {
        let process = Process()
        let output = captureOutput ? Pipe() : nil
        let error = Pipe()
        process.arguments = MenuSetupLanguage.arguments(arguments, language: language)
        process.standardInput = FileHandle.nullDevice
        process.standardError = error
        process.standardOutput = output.map { $0 as Any } ?? FileHandle.nullDevice
        do {
            process.executableURL = try InstallEngine.verifiedMenuExecutable(language: language)
            try process.run()
        } catch {
            throw InstallerError.localized(error, for: language, fallback: .menuHelperFailed)
        }
        let data = output?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        let diagnostics = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let detail = String(decoding: diagnostics, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !detail.isEmpty { throw MenuFailure(detail) }
            throw InstallerError(.menuHelperFailed, language: language)
        }
        return data
    }

    private struct MenuFailure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }
}

@MainActor
private final class InstallerModel: ObservableObject {
    @Published var language: InstallLanguage
    @Published private(set) var step: InstallerStep = .welcome
    @Published var includeCLI = true {
        didSet {
            if !includeCLI { updatePath = false }
        }
    }
    @Published var updatePath = false
    @Published private(set) var isChecking = false
    @Published private(set) var isInstalling = false
    @Published private(set) var preflightNotes: [String] = []
    @Published private(set) var installNotes: [String] = []
    @Published private(set) var menuLaunchStatus: MenuLaunchStatus = .starting
    @Published private(set) var accessStatus: AccessStatus = .checking
    @Published private(set) var accessFailure: String?
    @Published private(set) var startupPools: StartupPools = .loading
    @Published private(set) var startupStatus: StartupStatus = .idle
    @Published var startupPool: String?
    @Published private(set) var failure: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var progressLabel = ""

    init(language: InstallLanguage = .preferred) {
        self.language = language
    }

    var usesPath: Bool { includeCLI && updatePath }

    var isBusy: Bool { isInstalling || startupStatus == .configuring || accessStatus == .configuring }

    var canConfigureStartup: Bool {
        accessStatus == .enabled && startupPool != nil && (startupStatus == .idle || startupStatus == .failed)
    }

    var canGoBack: Bool {
        switch step {
        case .welcome, .complete: false
        case .installation: !isInstalling
        default: !isChecking
        }
    }

    var canAdvance: Bool {
        step != .installation && !isChecking
    }

    var primaryTitle: UIString {
        switch step {
        case .requirements where failure != nil, .components where failure != nil: .retry
        case .review: .install
        case .complete: .openApp
        default: .next
        }
    }

    func advance() {
        guard canAdvance else { return }
        switch step {
        case .welcome:
            step = .requirements
            check(then: nil)
        case .requirements:
            if failure == nil {
                step = .components
            } else {
                check(then: nil)
            }
        case .components:
            check(then: .review)
        case .review:
            install()
        case .installation, .complete:
            break
        }
    }

    func goBack() {
        guard canGoBack, let previous = InstallerStep(rawValue: step.rawValue - 1) else { return }
        failure = nil
        step = previous
    }

    private func check(then next: InstallerStep?) {
        let includeCLI = step == .components && includeCLI
        let updatePath = includeCLI && usesPath
        let language = language
        isChecking = true
        failure = nil

        Task {
            defer { isChecking = false }
            do {
                preflightNotes = try await Task.detached(priority: .userInitiated) {
                    try InstallEngine.preflight(includeCLI: includeCLI, updatePath: updatePath, language: language)
                }.value
                if let next { step = next }
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func install() {
        let includeCLI = includeCLI
        let updatePath = usesPath
        let language = language
        failure = nil
        installNotes = []
        progress = 0
        progressLabel = UIString.installPreparing.text(language)
        isInstalling = true
        step = .installation

        let reportProgress: @Sendable (Double, String) -> Void = { [weak self] value, label in
            Task { @MainActor in
                guard let self, self.isInstalling, value >= self.progress else { return }
                self.progress = min(value, 1)
                self.progressLabel = label
            }
        }

        Task {
            do {
                installNotes = try await Task.detached(priority: .userInitiated) {
                    try InstallEngine.install(includeCLI: includeCLI, updatePath: updatePath, language: language, progress: reportProgress)
                }.value
            } catch {
                failure = error.localizedDescription
                isInstalling = false
                return
            }

            isInstalling = false
            progress = 1
            step = .complete
            await launchMenuBarApp()
            let ready = await Task.detached(priority: .utility) { MenuHelper.accessReady(language: language) }.value
            accessStatus = ready ? .enabled : .needed
            await loadStartupPools()
        }
    }

    private func launchMenuBarApp() async {
        let url = InstallEngine.destination
            .appendingPathComponent(InstallEngine.menuRelativePath, isDirectory: true)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false

        do {
            let application = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            menuLaunchStatus = application.isTerminated ? .failed : .launched
        } catch {
            menuLaunchStatus = .failed
        }
    }

    private func loadStartupPools() async {
        let language = language
        do {
            startupPools = .available(try await Task.detached(priority: .utility) {
                try MenuHelper.registeredPools(language: language)
            }.value)
        } catch {
            startupPools = .unavailable
        }
    }

    func configureAccess() {
        guard step == .complete, !isBusy, accessStatus == .needed || accessStatus == .failed else { return }
        let language = language
        accessStatus = .configuring
        accessFailure = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MenuHelper.enableAccess(language: language)
                }.value
                accessStatus = .enabled
                await loadStartupPools()
            } catch {
                accessFailure = error.localizedDescription
                accessStatus = .failed
            }
        }
    }

    func configureStartup() {
        guard step == .complete, canConfigureStartup, let pool = startupPool,
              case .available(let pools) = startupPools, pools.contains(pool) else { return }
        let language = language
        startupStatus = .configuring
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MenuHelper.enable(for: pool, language: language)
                }.value
                startupStatus = .enabled
            } catch {
                startupStatus = .failed
            }
        }
    }
}

private struct InstallerView: View {
    @ObservedObject var model: InstallerModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false
    @State private var launchFailed = false
    @State private var launchNotice: String?
    @State private var isLaunchingHost = false

    private var palette: InstallerPalette { InstallerPalette(dark: colorScheme == .dark) }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 208)
                .background(palette.sidebar)

            Rectangle()
                .fill(palette.rule)
                .frame(width: 1)
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                GeometryReader { viewport in
                    let compact = viewport.size.height < 560
                    ScrollView {
                        page(compact: compact)
                            .frame(maxWidth: 780, alignment: .leading)
                            .padding(.horizontal, 34)
                            .padding(.vertical, compact ? 17 : 24)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .id(model.step)
                }
                footer
            }
            .background(palette.background)
        }
        .tint(palette.accent)
        .environment(\.locale, Locale(identifier: model.language.rawValue))
        .navigationTitle(t(.windowTitle))
        .windowDismissBehavior(model.isBusy ? .disabled : .enabled)
        .onChange(of: model.failure) { _, _ in copied = false }
        .alert(t(.cannotOpen), isPresented: $launchFailed) {
            Button(t(.ok), role: .cancel) {}
        } message: {
            Text(launchNotice ?? t(.cannotOpenDetail))
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 35) {
            HStack(spacing: 10) {
                ZFSPoolMark()
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("OpenZFS FSKit")
                        .font(.system(size: 15, weight: .semibold))
                    Text(t(.assistant))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 7)
            .accessibilityElement(children: .combine)

            VStack(spacing: 5) {
                ForEach(InstallerStep.allCases, id: \.self) { step in
                    sidebarRow(step)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 30)
    }

    private func sidebarRow(_ step: InstallerStep) -> some View {
        let current = step == model.step
        let done = step.rawValue < model.step.rawValue

        return HStack(spacing: 10) {
            Image(systemName: step.symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(t(step.title))
                .font(.system(size: 13, weight: current ? .semibold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.90)
            Spacer(minLength: 0)
            if done {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(current ? palette.accent : done ? Color.primary : Color.secondary)
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(current ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
        .accessibilityValue(t(current ? .currentStep : done ? .completedStep : .pendingStep))
    }

    @ViewBuilder
    private func page(compact: Bool) -> some View {
        switch model.step {
        case .welcome: welcomePage(compact: compact)
        case .requirements: requirementsPage
        case .components: componentsPage
        case .review: reviewPage
        case .installation: installationPage
        case .complete: completePage
        }
    }

    private func welcomePage(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 16) {
            languagePicker

            GeometryReader { geometry in
                let narrow = geometry.size.width < 600
                ZStack(alignment: .leading) {
                    ZFSPoolStage()
                        .accessibilityHidden(true)
                    ZFSPoolIllustration()
                        .frame(width: geometry.size.width * (narrow ? 0.51 : 0.53))
                        .padding(.trailing, narrow ? 4 : 12)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 13) {
                        Text(t(.heroTitle))
                            .font(.system(size: narrow ? 33 : 43, weight: .semibold))
                            .tracking(narrow ? -1.2 : -1.7)
                            .foregroundStyle(.white)
                            .accessibilityAddTraits(.isHeader)
                        Text(t(.heroDetail))
                            .font(.system(size: narrow ? 13 : 15))
                            .foregroundStyle(Color(red: 0.83, green: 0.87, blue: 1))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: geometry.size.width * 0.45, alignment: .leading)
                    .padding(.leading, narrow ? 24 : 30)
                }
                .clipShape(RoundedRectangle(cornerRadius: 19))
            }
            .frame(height: compact ? 179 : 250)

            HStack(alignment: .top, spacing: 12) {
                feature(t(.finderFeature), t(.finderFeatureDetail), symbol: "macwindow", compact: compact)
                feature(t(.menuFeature), t(.menuFeatureDetail), symbol: "menubar.rectangle", compact: compact)
            }

            notice(
                t(.experimental),
                t(.backupAndFormatting),
                symbol: "exclamationmark.triangle",
                caution: true
            )
        }
    }

    private var languagePicker: some View {
        HStack(spacing: 10) {
            Label(t(.language), systemImage: "globe")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer()
            Picker(t(.language), selection: $model.language) {
                ForEach(InstallLanguage.allCases, id: \.self) { language in
                    Text(language.endonym).tag(language)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 306)
        }
    }

    private var requirementsPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading(t(.requirements), t(.requirementsIntro))

            VStack(spacing: 0) {
                infoRow(t(.hardware), t(.hardwareDetail), symbol: "desktopcomputer")
                Divider().padding(.leading, 50)
                infoRow(t(.backup), t(.backupDetail), symbol: "externaldrive.badge.checkmark")
            }
            .installerCard(palette)

            if model.isChecking {
                checking
            } else if model.failure == nil {
                notice(t(.requirementsPassed), t(.requirementsPassedDetail), symbol: "checkmark.circle")
            }
            notes(model.preflightNotes)
            failureCard
        }
    }

    private var componentsPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading(t(.chooseComponents), t(.chooseComponentsDetail))

            VStack(spacing: 0) {
                infoRow("OpenZFS FSKit", t(.appDetail), symbol: "macwindow", trailing: t(.required))
                Divider().padding(.leading, 50)
                Toggle(isOn: $model.includeCLI) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(t(.tools)).font(.system(size: 14, weight: .semibold))
                        Text(t(.toolsDetail))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .padding(15)
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider().padding(.leading, 37)
                Toggle(isOn: $model.updatePath) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(t(.path)).font(.system(size: 14, weight: .semibold))
                        Text(t(.pathDetail))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .padding(15)
                .padding(.leading, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(!model.includeCLI)
            }
            .disabled(model.isChecking)
            .installerCard(palette)

            if model.isChecking { checking }
            failureCard
        }
    }

    private var reviewPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading(t(.ready), t(.readyDetail))

            VStack(spacing: 0) {
                infoRow(t(.appAndExtension), displayPath(InstallEngine.destination), symbol: "macwindow")
                if model.includeCLI {
                    Divider().padding(.leading, 50)
                    infoRow(t(.tools), displayPath(InstallEngine.cliDirectory), symbol: "terminal")
                }
                if model.usesPath {
                    Divider().padding(.leading, 50)
                    infoRow(t(.pathChange), "~/.zprofile", symbol: "text.document")
                }
            }
            .installerCard(palette)

            notes(model.preflightNotes)
        }
    }

    private var installationPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            if model.failure == nil {
                heading(t(.installing), t(.installingDetail))
                VStack(alignment: .leading, spacing: 13) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(model.progressLabel)
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Text(model.progress, format: .percent.precision(.fractionLength(0)))
                            .font(.system(size: 13, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    ProgressView(value: model.progress)
                        .accessibilityLabel(t(.installProgress))
                }
                .padding(18)
                .installerCard(palette)
            } else {
                heading(t(.installInterrupted), t(.installInterruptedDetail))
                failureCard
            }
        }
    }

    private var completePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 29))
                    .foregroundStyle(palette.accent)
                    .padding(.top, 4)
                    .accessibilityHidden(true)
                heading(t(.installed), t(.installedDetail))
            }

            notice(
                t(.enableExtension),
                t(.enableExtensionDetail),
                symbol: "switch.2"
            )

            menuBarNotice

            accessSetup

            if model.accessStatus == .enabled { startupSetup }

            HStack(spacing: 12) {
                Button(t(.showApp), systemImage: "finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([InstallEngine.destination])
                }
                if model.includeCLI {
                    Button(t(.showTools), systemImage: "folder") {
                        let directory = InstallEngine.cliDirectory
                        if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([directory])
                        }
                    }
                }
            }

            notes(model.installNotes)
        }
    }

    private var accessSetup: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(t(.accessTitle), systemImage: "key")
                .font(.system(size: 13, weight: .semibold))
            switch model.accessStatus {
            case .checking, .configuring:
                ProgressView(t(.accessConfiguring)).controlSize(.small)
            case .enabled:
                Label(t(.accessEnabled), systemImage: "checkmark.circle")
            case .needed, .failed:
                Text(t(.accessDetail)).foregroundStyle(.secondary)
                if model.accessStatus == .failed {
                    Label(t(.accessFailed), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning)
                    if let detail = model.accessFailure {
                        Text(detail).foregroundStyle(.secondary)
                    }
                }
                Button(t(.accessConfigure), action: model.configureAccess)
                    .disabled(isLaunchingHost || model.isBusy)
            }
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .installerCard(palette)
    }

    private var menuBarNotice: some View {
        switch model.menuLaunchStatus {
        case .starting:
            notice(t(.menuStarting), t(.menuUsage), symbol: "menubar.rectangle")
        case .launched:
            notice(t(.menuLaunched), t(.menuUsage), symbol: "menubar.rectangle")
        case .failed:
            notice(t(.menuLaunchFailed), t(.menuRestart), symbol: "menubar.rectangle")
        }
    }

    private var startupSetup: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(t(.startupTitle), systemImage: "power")
                .font(.system(size: 13, weight: .semibold))
            Text(t(.startupDetail))
                .foregroundStyle(.secondary)
            switch model.startupPools {
            case .loading:
                ProgressView(t(.startupLoading)).controlSize(.small)
            case .unavailable:
                Text(t(.startupListFailed)).foregroundStyle(.secondary)
            case .available(let pools) where pools.isEmpty:
                Text(t(.startupRegister)).foregroundStyle(.secondary)
            case .available(let pools):
                HStack(spacing: 10) {
                    Picker(t(.startupPool), selection: $model.startupPool) {
                        Text(t(.startupChoose)).tag(nil as String?)
                        ForEach(pools, id: \.self) { pool in
                            Text(verbatim: pool).tag(Optional(pool))
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 340)
                    .disabled(model.isBusy || model.startupStatus == .enabled)

                    Button(t(.startupConfigure), action: model.configureStartup)
                        .disabled(isLaunchingHost || !model.canConfigureStartup)
                }
                switch model.startupStatus {
                case .idle:
                    Text(t(.startupAuthorization)).foregroundStyle(.secondary)
                case .configuring:
                    ProgressView(t(.startupConfiguring)).controlSize(.small)
                case .enabled:
                    Label(t(.startupEnabled), systemImage: "checkmark.circle")
                case .failed:
                    Label(t(.startupFailed), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning)
                }
            }
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .installerCard(palette)
    }

    private func openInstalledHost() async {
        guard !isLaunchingHost, !model.isBusy else { return }
        isLaunchingHost = true
        launchNotice = nil
        defer { isLaunchingHost = false }

        let host = InstallEngine.destination
        guard host.path == host.resolvingSymlinksInPath().path,
              let bundle = Bundle(url: host), let identifier = bundle.bundleIdentifier,
              let executable = bundle.executableURL,
              executable.path == executable.resolvingSymlinksInPath().path else {
            launchFailed = true
            return
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { !$0.isTerminated }
        if let app = running.first(where: {
            $0.bundleURL?.resolvingSymlinksInPath().path == host.path &&
                $0.executableURL?.resolvingSymlinksInPath().path == executable.path
        }) {
            NSApplication.shared.yieldActivation(to: app)
            launchFailed = !app.activate(from: .current, options: [])
            return
        }
        guard running.isEmpty, Self.mountTableIsClear() else {
            switch model.language {
            case .de:
                launchNotice = "Wirf aktive ZFS-Volumes aus, warte auf den Export und beende gegebenenfalls andere OpenZFS-Kopien. Versuche es dann erneut."
            case .en:
                launchNotice = "Eject active ZFS volumes, wait for export, and quit any other OpenZFS copies before trying again."
            case .fr:
                launchNotice = "Éjectez les volumes ZFS actifs, attendez la fin de l’export et quittez les autres copies d’OpenZFS avant de réessayer."
            case .es:
                launchNotice = "Expulsa los volúmenes ZFS activos, espera a que se exporten y cierra las demás copias de OpenZFS antes de volver a intentarlo."
            }
            launchFailed = true
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        do {
            let app = try await NSWorkspace.shared.openApplication(at: host, configuration: configuration)
            launchFailed = app.isTerminated
        } catch { launchFailed = true }
    }

    private static func mountTableIsClear() -> Bool {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&entries, MNT_NOWAIT)
        defer { free(entries) }
        guard count > 0, let entries else { return false }

        func field<T>(_ value: T) -> String? {
            withUnsafeBytes(of: value) { bytes in
                guard let end = bytes.firstIndex(of: 0) else { return nil }
                return String(bytes: bytes[..<end], encoding: .utf8)
            }
        }
        return UnsafeBufferPointer(start: entries, count: Int(count)).allSatisfy { entry in
            guard let type = field(entry.f_fstypename), !type.isEmpty,
                  let source = field(entry.f_mntfromname), !source.isEmpty else { return false }
            return type.lowercased() != "zfs" && !source.lowercased().hasPrefix("zfs:")
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(palette.rule).frame(height: 1)
                .accessibilityHidden(true)

            HStack(spacing: 10) {
                if model.canGoBack {
                    Button(t(.goBack)) { model.goBack() }
                } else if model.step == .complete {
                    Button(t(.done)) { NSApplication.shared.terminate(nil) }
                        .disabled(model.isBusy)
                }

                Spacer()

                if model.canAdvance || model.isChecking {
                    Button(t(model.primaryTitle)) {
                        if model.step == .complete {
                            Task { await openInstalledHost() }
                        } else {
                            model.advance()
                        }
                    }
                    .buttonStyle(InstallerPrimaryButton(palette: palette))
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isChecking || model.isBusy || isLaunchingHost)
                }
            }
            .controlSize(.large)
            .padding(.horizontal, 34)
            .frame(height: 68)
        }
        .background(palette.background)
    }

    private var checking: some View {
        HStack(spacing: 10) {
            ProgressView(t(.checkingPackage))
                .labelsHidden()
                .controlSize(.small)
            Text(t(.checkingPackage))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var failureCard: some View {
        if let message = model.failure {
            VStack(alignment: .leading, spacing: 10) {
                Label(t(.error), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 14, weight: .semibold))
                Text(message)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                Button(copied ? t(.copiedDetails) : t(.copyDetails), systemImage: copied ? "checkmark" : "document.on.document") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(message, forType: .string)
                }
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .installerCard(palette)
        }
    }

    @ViewBuilder
    private func notes(_ messages: [String]) -> some View {
        if !messages.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Label(messages.count == 1 ? t(.note) : t(.notes), systemImage: "info.circle")
                    .font(.system(size: 13, weight: .semibold))
                ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .installerCard(palette)
        }
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 31, weight: .semibold))
                .tracking(-0.7)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 3)
    }

    private func feature(_ title: String, _ detail: String, symbol: String, compact: Bool) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(alignment: .top, spacing: 9))
                             : AnyLayout(VStackLayout(alignment: .leading, spacing: 9))
        return layout {
            glyph(symbol, size: compact ? 29 : 33)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(compact ? 12 : 15)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .installerCard(palette)
        .accessibilityElement(children: .combine)
    }

    private func infoRow(_ title: String, _ detail: String, symbol: String, trailing: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 11) {
            glyph(symbol, size: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if let trailing {
                Text(trailing)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.top, 3)
            }
        }
        .padding(14)
    }

    private func notice(_ title: String, _ detail: String, symbol: String, caution: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(caution ? palette.warning : palette.accent)
                .frame(width: 21, height: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .installerCard(palette, fill: caution ? palette.warningSurface : nil)
    }

    private func glyph(_ symbol: String, size: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(palette.accent)
            .frame(width: size, height: size)
            .background(palette.selection, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }

    private func displayPath(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    private func t(_ string: UIString) -> String {
        string.text(model.language)
    }
}

private struct InstallerPrimaryButton: ButtonStyle {
    let palette: InstallerPalette
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)

        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(palette.dark ? Color(red: 0.07, green: 0.12, blue: 0.26) : .white)
            .frame(minWidth: 64)
            .padding(.horizontal, 13)
            .frame(height: 34)
            .background(palette.accent.opacity(configuration.isPressed ? 0.82 : 1), in: shape)
            .opacity(isEnabled ? 1 : 0.5)
            .overlay {
                if isFocused {
                    shape.strokeBorder(palette.background, lineWidth: 2)
                        .padding(2)
                }
            }
    }
}

private extension View {
    func installerCard(_ palette: InstallerPalette, fill: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return background(fill ?? palette.surface, in: shape)
            .overlay { shape.strokeBorder(palette.rule) }
    }
}
