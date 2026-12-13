import SwiftUI
import SwiftData
import UIKit
import QuartzCore

enum StartupTrace {
    #if DEBUG
    private static let onceLock = NSLock()
    private static var onceEvents = Set<String>()

    static func mark(_ event: @autoclosure () -> String) {
        print(String(format: "[StartupTrace] uptime=%.3f event=%@", ProcessInfo.processInfo.systemUptime, event()))
    }

    static func markOnce(_ event: @autoclosure () -> String) {
        let value = event()
        onceLock.lock()
        let shouldLog = onceEvents.insert(value).inserted
        onceLock.unlock()
        if shouldLog { mark(value) }
    }
    #else
    static func mark(_ event: @autoclosure () -> String) {}
    static func markOnce(_ event: @autoclosure () -> String) {}
    #endif
}

#if DEBUG
@MainActor
private final class StartupFirstDisplayTickProbe: NSObject {
    static let shared = StartupFirstDisplayTickProbe()
    private var displayLink: CADisplayLink?

    func start() {
        #if DEBUG
        guard displayLink == nil else { return }
        StartupTrace.mark("SplashScreenView.displayProbe.begin")
        let displayLink = CADisplayLink(target: self, selector: #selector(firstDisplayTick(_:)))
        self.displayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
        #endif
    }

    @objc private func firstDisplayTick(_ displayLink: CADisplayLink) {
        displayLink.invalidate()
        self.displayLink = nil
        StartupTrace.mark("SplashScreenView.firstDisplayTick")
    }
}
#endif

@MainActor @main struct MyApp: App {
    init() {
        StartupTrace.mark("MyApp.init.begin")
        StartupTrace.mark("VaccineNotificationDelegate.install.begin")
        VaccineNotificationDelegate.shared.installIfAvailable()
        StartupTrace.mark("VaccineNotificationDelegate.install.end")
        StartupTrace.mark("MyApp.init.end")
    }

    var body: some Scene {
        let _ = StartupTrace.markOnce("MyApp.body.evaluate")
        WindowGroup {
            let _ = StartupTrace.markOnce("WindowGroup.rootView.create")
            AppBootstrapView()
        }
    }
}

@MainActor
private enum LocalModelContainerFactory {
    private static var containerTask: Task<ModelContainer, Error>?

    static func load() async throws -> ModelContainer {
        StartupTrace.mark("LocalModelContainerFactory.load.begin")
        if let containerTask {
            let container = try await containerTask.value
            StartupTrace.mark("LocalModelContainerFactory.load.sharedTask.end")
            return container
        }

        let task = Task.detached(priority: .userInitiated) {
            StartupTrace.mark("SwiftData.detached.make.begin")
            do {
                let container = try make()
                StartupTrace.mark("SwiftData.detached.make.end")
                return container
            } catch {
                StartupTrace.mark("SwiftData.detached.make.failed: \(error.localizedDescription)")
                throw error
            }
        }
        containerTask = task
        do {
            let container = try await task.value
            StartupTrace.mark("LocalModelContainerFactory.load.end")
            return container
        } catch {
            containerTask = nil
            throw error
        }
    }

    nonisolated private static func make() throws -> ModelContainer {
        StartupTrace.mark("SwiftData.schema.begin")
        let schema = Schema([CareRecord.self, LocalFamily.self, LocalBaby.self, LocalCloudChange.self, LocalCloudBackfill.self, LocalCloudRecordVersion.self, LocalCloudZoneCheckpoint.self, LocalCloudFamilyBinding.self, LocalFamilyMembershipGrant.self, LocalFamilyMemberProfile.self, LocalFamilyParticipantSnapshot.self, LocalCloudSyncIssue.self])
        StartupTrace.mark("SwiftData.schema.end")
        let configuration = ModelConfiguration(schema: schema, cloudKitDatabase: .none)
        StartupTrace.mark("SwiftData.ModelContainer.init.begin")
        let container = try ModelContainer(for: schema, configurations: [configuration])
        StartupTrace.mark("SwiftData.ModelContainer.init.end")
        return container
    }
}

@MainActor
private struct AppBootstrapView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var appearance = AppearanceManager.shared
    @AppStorage(AppLanguage.storageKey) private var selectedLanguage = AppLanguage.system.rawValue
    @State private var localContainer: ModelContainer?
    @State private var isShowingSplash = true

    init() {
        StartupTrace.mark("AppBootstrapView.init")
    }

    private var appLocale: Locale {
        (AppLanguage(rawValue: selectedLanguage) ?? .system).locale
    }

    var body: some View {
        let _ = StartupTrace.markOnce("AppBootstrapView.body.firstEvaluate")
        ZStack {
            Palette.page
                .ignoresSafeArea()

            if let localContainer {
                AppLaunchView()
                    .modelContainer(localContainer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if isShowingSplash {
                SplashScreenView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.page.ignoresSafeArea())
        .task {
            guard localContainer == nil else { return }
            StartupTrace.mark("AppBootstrapView.task.begin")
            await Task.yield()
            StartupTrace.mark("AppBootstrapView.task.afterYield")

            do {
                localContainer = try await LocalModelContainerFactory.load()
            } catch {
                StartupTrace.mark("AppBootstrapView.localContainer.failed: \(error.localizedDescription)")
                fatalError("无法打开本地数据库：\(error)")
            }
            StartupTrace.mark("AppBootstrapView.localContainer.ready")

            // Let the app content mount behind the existing splash, then enter
            // the app as soon as local storage is ready. The splash appearance
            // stays the same; it no longer adds a fixed startup delay.
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                isShowingSplash = false
            }
            StartupTrace.mark("AppBootstrapView.splash.dismiss.requested")
        }
        .environment(\.locale, appLocale)
        .environmentObject(appearance)
        .preferredColorScheme(appearance.preferredColorScheme)
    }
}

private struct AppLaunchView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var appearance: AppearanceManager

    var body: some View {
        let _ = StartupTrace.markOnce("AppLaunchView.body.firstEvaluate")
        ContentView()
            .modifier(CloudSyncLifecycle())
            .modifier(VaccineAppointmentReminderLifecycle())
            .background(Palette.page.ignoresSafeArea())
            .task {
                // Let SwiftUI commit the first app frame before loading timer data
                // and activating the Watch session.
                await Task.yield()
                StartupTrace.mark("WatchConnectivity.activate.begin")
                WatchConnectivityManager.shared.activate(container: modelContext.container)
                StartupTrace.mark("WatchConnectivity.activate.returned")
            }
            .onAppear {
                StartupTrace.mark("AppLaunchView.onAppear")
                appearance.setReduceMotionEnabled(reduceMotion)
                appearance.becameActive(systemIsDark: systemColorScheme == .dark)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    appearance.becameActive(systemIsDark: systemColorScheme == .dark)
                    WatchConnectivityManager.shared.publishCurrentTimers(context: modelContext)
                } else {
                    appearance.sceneBecameInactive()
                }
            }
            .onChange(of: systemColorScheme) { _, colorScheme in
                appearance.systemAppearanceChanged(isDark: colorScheme == .dark)
            }
            .onChange(of: reduceMotion) { _, enabled in
                appearance.setReduceMotionEnabled(enabled)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                appearance.significantTimeOrZoneChanged()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                appearance.significantTimeOrZoneChanged()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                appearance.significantTimeOrZoneChanged()
            }
    }
}

private struct SplashScreenView: View {
    var body: some View {
        let _ = StartupTrace.markOnce("SplashScreenView.body.firstEvaluate")
        ZStack {
            Palette.page
                .ignoresSafeArea()

            VStack(spacing: 15) {
                ZStack {
                    RoundedRectangle(cornerRadius: 27, style: .continuous)
                        .fill(Palette.surface)
                    Image("BrandArtwork")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 86, height: 86)
                        .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
                }
                .frame(width: 96, height: 96)
                .shadow(color: Palette.brandPrimary.opacity(0.12), radius: 16, x: 0, y: 6)
                .accessibilityHidden(true)

                Text("brand.name")
                    .foregroundStyle(Palette.primary)
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .tracking(-0.35)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.page.ignoresSafeArea())
        .accessibilityElement(children: .combine)
        .onAppear {
            StartupTrace.mark("SplashScreenView.onAppear")
            #if DEBUG
            StartupFirstDisplayTickProbe.shared.start()
            DispatchQueue.main.async {
                StartupTrace.mark("SplashScreenView.nextMainRunLoop")
            }
            #endif
        }
    }
}

import Foundation
import SwiftUI

extension Date {
    func appFormatted(_ style: Date.FormatStyle) -> String {
        style.locale(AppLanguage.effective.locale).format(self)
    }

    func appFormatted(date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle) -> String {
        Date.FormatStyle(date: date, time: time).locale(AppLanguage.effective.locale).format(self)
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"
    case traditionalChinese = "zh-Hant"

    static let storageKey = "app.language"

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .system: "language.option.system"
        case .simplifiedChinese: "language.option.simplifiedChinese"
        case .english: "language.option.english"
        case .traditionalChinese: "language.option.traditionalChinese"
        }
    }

    var locale: Locale {
        self == .system ? .current : Locale(identifier: rawValue)
    }

    static var selected: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "system") ?? .system
    }

    static func ageText(months: Int) -> String {
        let totalMonths = max(0, months)
        let years = totalMonths / 12
        let remainingMonths = totalMonths % 12
        switch effective {
        case .english:
            if years > 0 && remainingMonths > 0 {
                return "\(years) year\(years == 1 ? "" : "s"), \(remainingMonths) month\(remainingMonths == 1 ? "" : "s")"
            }
            if years > 0 { return "\(years) year\(years == 1 ? "" : "s")" }
            return "\(totalMonths) month\(totalMonths == 1 ? "" : "s")"
        case .traditionalChinese:
            return years > 0 ? "\(years)歲\(remainingMonths)個月" : "\(totalMonths)個月"
        case .simplifiedChinese, .system:
            return years > 0 ? "\(years)岁\(remainingMonths)个月" : "\(totalMonths)个月"
        }
    }

    static var effective: AppLanguage {
        guard selected == .system else { return selected }
        let locale = Locale.current
        let language = locale.language.languageCode?.identifier ?? "en"
        guard language == "zh" else { return .english }
        let script = locale.language.script?.identifier
        let region = locale.region?.identifier
        return script == "Hant" || ["TW", "HK", "MO"].contains(region ?? "")
            ? .traditionalChinese
            : .simplifiedChinese
    }

    static func localized(_ key: String, comment: String = "") -> String {
        let locale = effective.locale
        let language = locale.language.languageCode?.identifier ?? "en"
        let normalized = effective == .system ? language : effective.rawValue
        let candidates = [locale.identifier, normalized, language, "en"]

        for candidate in candidates {
            guard let path = Bundle.main.path(forResource: candidate, ofType: "lproj"),
                  let bundle = Bundle(path: path) else { continue }
            // A valid localization can be identical to its source text (for example,
            // Traditional Chinese "iCloud 同步"). Returning only when the value
            // differs from the key incorrectly falls through to English.
            return bundle.localizedString(forKey: key, value: key, table: "Localizable")
        }

        return Bundle.main.localizedString(forKey: key, value: key, table: "Localizable")
    }

    static func localizedError(_ error: Error) -> String {
        if let cloudError = error as? FamilyCloudError, let description = cloudError.errorDescription {
            return description
        }
        let description = error.localizedDescription
        let translated = localized(description, comment: "System error")
        return translated == description
            ? localized("error.operationFailed", comment: "Generic user-facing error")
            : translated
    }

    /// Converts app-generated Simplified Chinese text for Traditional Chinese.
    /// Only use this for UI copy assembled by the app, never for user-entered content.
    static func traditionalUI(_ text: String) -> String {
        guard effective == .traditionalChinese else { return text }
        return text.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? text
    }

    static func localizedList(_ value: String) -> String {
        let parts = value.split(whereSeparator: { "、，,".contains($0) })
            .map { localized(String($0).trimmingCharacters(in: .whitespacesAndNewlines)) }
        return parts.joined(separator: effective == .english ? ", " : "、")
    }

    static func localizedMetricValue(_ value: String) -> String {
        guard effective == .english else { return value }
        let units = ["次": "times", "条": "records", "个": "items", "颗": "teeth", "项": "items", "小时": "hours", "分钟": "minutes"]
        let pattern = #"(\d+)\s*(次|条|个|颗|项|小时|分钟)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let source = value as NSString
        let matches = regex.matches(in: value, range: NSRange(location: 0, length: source.length))
        var result = value
        for match in matches.reversed() where match.numberOfRanges == 3 {
            let count = source.substring(with: match.range(at: 1))
            let unit = source.substring(with: match.range(at: 2))
            if let englishUnit = units[unit], let range = Range(match.range, in: result) {
                result.replaceSubrange(range, with: "\(count) \(englishUnit)")
            }
        }
        return result.replacingOccurrences(of: "均值", with: "Average")
    }
}

struct LanguageSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppLanguage.storageKey) private var selectedLanguage = AppLanguage.system.rawValue

    private var selection: AppLanguage {
        AppLanguage(rawValue: selectedLanguage) ?? .system
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    ForEach(AppLanguage.allCases) { language in
                        Button {
                            selectedLanguage = language.rawValue
                        } label: {
                            HStack(spacing: 12) {
                                Text(LocalizedStringKey(language.titleKey))
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Palette.primary)
                                Spacer()
                                if selection == language {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(Palette.brand)
                                }
                            }
                            .padding(.horizontal, 17)
                            .frame(minHeight: 56)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if language != AppLanguage.allCases.last {
                            Rectangle()
                                .fill(Palette.line.opacity(0.55))
                                .frame(height: 1)
                                .padding(.leading, 17)
                        }
                    }
                }
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.line.opacity(0.6), lineWidth: 1))

                Text("language.restartHint")
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 14)

                Spacer(minLength: 0)
            }
            .padding(20)
            .background(Palette.page.ignoresSafeArea())
            // Resolve the title explicitly so the navigation bar updates when the
            // selected language changes while this sheet is already presented.
            .navigationTitle(Text(AppLanguage.localized("language.title")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Palette.secondary)
                            .frame(width: 32, height: 32)
                            .background(Palette.chip, in: Circle())
                    }
                    .accessibilityLabel(Text("action.close"))
                }
            }
        }
        .tint(Palette.brand)
    }
}
