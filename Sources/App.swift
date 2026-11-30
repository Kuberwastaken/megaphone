import AppKit
import Combine
import SwiftUI

@main
struct MegaphoneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var menuBarIcon = MenuBarIconVisibility()

    var body: some Scene {
        MenuBarExtra(isInserted: menuBarIcon.binding) {
            MenuBarView()
                .environmentObject(appDelegate.appState)
        } label: {
            MenuBarLabel()
                .environmentObject(appDelegate.appState)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Whether the menu bar icon is inserted, kept in step with the
/// "Show menu bar icon" setting.
///
/// Binding `MenuBarExtra(isInserted:)` straight to an App-level `@AppStorage`
/// misses the first change after launch: with the icon hidden by default,
/// ticking the setting did nothing until it was toggled a second time (#17).
/// Observing UserDefaults explicitly delivers every change.
@MainActor
final class MenuBarIconVisibility: ObservableObject {
    static let storageKey = "show_menu_bar_icon"

    @Published private(set) var isInserted: Bool
    private var defaultsObserver: AnyCancellable?

    init() {
        isInserted = UserDefaults.standard.bool(forKey: Self.storageKey)
        defaultsObserver = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.update(UserDefaults.standard.bool(forKey: Self.storageKey))
            }
    }

    /// MenuBarExtra writes this binding back on every scene update (and sets
    /// it to false when the user drags the icon out of the menu bar). Only a
    /// real change may be assigned: every `@Published` write re-renders the
    /// scene, so echoing an unchanged value back would loop forever.
    var binding: Binding<Bool> {
        Binding(get: { self.isInserted }, set: { self.update($0) })
    }

    private func update(_ value: Bool) {
        guard value != isInserted else { return }
        isInserted = value
        if UserDefaults.standard.bool(forKey: Self.storageKey) != value {
            UserDefaults.standard.set(value, forKey: Self.storageKey)
        }
    }
}

@MainActor
struct MenuBarLabel: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var meetings = MeetingRecorder.shared
    @ObservedObject var notificationManager = VocabularyNotificationManager.shared

    private var iconName: String {
        if appState.isRecording || meetings.phase == .recording { return "record.circle" }
        if appState.isTranscribing { return "ellipsis.circle" }
        return "waveform"
    }

    var body: some View {
        HStack(spacing: 4) {
            if notificationManager.showCheckmark {
                Image(systemName: "checkmark")
            }
            if AppBuild.isDevBundle && !appState.isRecording && !appState.isTranscribing && meetings.phase != .recording {
                Image(nsImage: StampedMenuBarIcon.templateImage)
                    .renderingMode(.template)
            } else {
                Image(systemName: iconName)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: notificationManager.showCheckmark)
    }
}

enum StampedMenuBarIcon {
    static let templateImage: NSImage = {
        let size = NSSize(width: 18, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath()
            path.windingRule = .evenOdd
            path.append(NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3))
            let bars: [(x: CGFloat, y: CGFloat, h: CGFloat)] = [
                (3.0,  7.0,  2.0),
                (5.5,  5.0,  6.0),
                (8.0,  3.0, 10.0),
                (10.5, 4.0,  8.0),
                (13.0, 6.0,  4.0),
            ]
            for bar in bars {
                path.append(NSBezierPath(
                    roundedRect: NSRect(x: bar.x, y: bar.y, width: 1.5, height: bar.h),
                    xRadius: 0.75, yRadius: 0.75
                ))
            }
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
