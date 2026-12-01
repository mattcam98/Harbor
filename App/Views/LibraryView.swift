import HarborCore
import SwiftUI

/// The Apps tab: what's left to set up, how long Harbor has, and the apps.
struct LibraryView: View {
    @Bindable var model: AppModel
    @Environment(Router.self) private var router
    @State private var removing: GuestApp?
    /// Updates waiting for the user to confirm them.
    @State private var confirming: [AppUpdate]?

    var body: some View {
        List {
            Group {
                setupSection
                statusSection
            }
            .disabled(model.isBusy)
            // Apps already open stay reachable during a long download.
            runningSection
            Group {
                updatesSection
                guestsSection
                installedSection
            }
            .disabled(model.isBusy)
        }
        .navigationTitle("Harbor")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { addMenu.disabled(model.isBusy) }
        }
        .animation(.default, value: model.guests.map(\.folderName))
        .animation(.default, value: model.updates.map(\.id))
        .refreshable { await model.checkForUpdates() }
        .task { await model.checkForUpdatesIfDue() }
        .alert(
            UpdatePrompt.title(confirming ?? []),
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { chosen in
            Button(chosen.count == 1 ? "Update" : "Update All") { model.startUpdating(chosen) }
            Button("Cancel", role: .cancel) {}
        } message: { chosen in
            Text(UpdatePrompt.message(chosen))
        }
        .confirmationDialog(
            "Remove \(removing?.name ?? "app")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { guest in
            Button("Remove", role: .destructive) { model.removeGuest(guest) }
        } message: { _ in
            Text("Its data is deleted too.")
        }
    }

    // MARK: Getting started

    private enum SetupStep: CaseIterable {
        case pair, signIn, certificate, automation
    }

    private var setupSteps: [SetupStep] {
        SetupStep.allCases.filter { step in
            switch step {
            case .pair: model.pairing == .missing
            case .signIn: model.appleID == nil
            case .certificate: AppModel.signedGuestsRequired && !model.hasSigningIdentity
            case .automation: model.harborExpiry != nil && model.automationHealth == .notSetUp
            }
        }
    }

    @ViewBuilder
    private var setupSection: some View {
        let steps = setupSteps
        if !steps.isEmpty {
            Section("Get Started") {
                ForEach(steps, id: \.self) { step in
                    setupRow(step)
                }
            }
        }
    }

    @ViewBuilder
    private func setupRow(_ step: SetupStep) -> some View {
        switch step {
        case .pair:
            if PhonePairing.isSupported {
                NavigationLink {
                    PairingView(model: model)
                } label: {
                    SetupRow(symbol: "link", color: .blue, title: "Pair This iPhone", detail: "Lets Harbor install and renew apps.")
                }
            } else {
                Button {
                    router.pick(.pairing)
                } label: {
                    SetupRow(symbol: "link", color: .blue, title: "Import Pairing File", detail: "Harbor Setup on a Mac makes one.")
                }
            }
        case .signIn:
            Button {
                router.showingSignIn = true
            } label: {
                SetupRow(symbol: "person.fill", color: .gray, title: "Sign In", detail: "Your Apple ID signs the apps you install.")
            }
        case .certificate:
            Button {
                router.pick(.certificate)
            } label: {
                SetupRow(symbol: "checkmark.seal.fill", color: .green, title: "Add Signing Certificate", detail: "Needed to open apps. Import a .p12 file.")
            }
        case .automation:
            NavigationLink {
                AutomationView(model: model)
            } label: {
                SetupRow(symbol: "clock.arrow.circlepath", color: .indigo, title: "Renew Automatically", detail: "Keep Harbor running with a daily shortcut.")
            }
        }
    }

    // MARK: Harbor's own expiry

    @ViewBuilder
    private var statusSection: some View {
        if let expiry = model.harborExpiry {
            Section("Renewal") {
                ExpiryRow(expiry: expiry, canRenew: model.appleID != nil) {
                    Task { await model.renewHarbor() }
                }
                if let note = model.renewalNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Apps

    @ViewBuilder
    private var runningSection: some View {
        if !model.sessions.running.isEmpty {
            Section("Open") {
                ForEach(model.sessions.running) { session in
                    Button {
                        model.sessions.show(session.id)
                    } label: {
                        GuestRow(guest: session.guest, icon: model.icon(for: session.guest), caption: "Running")
                    }
                    .swipeActions {
                        Button("Close", role: .destructive) { model.sessions.close(session.id) }
                    }
                }
            }
        }
    }

    private var guestsSection: some View {
        Section {
            if model.guests.isEmpty {
                VStack(spacing: 6) {
                    Text("No Apps Yet")
                        .font(.headline)
                    Text("Add an app from Files or find one in Sources.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    ViewThatFits {
                        HStack { emptyActions }
                        VStack { emptyActions }
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 6)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            ForEach(model.guests) { guest in
                Button {
                    Task { await model.launch(guest) }
                } label: {
                    GuestRow(
                        guest: guest,
                        icon: model.icon(for: guest),
                        caption: caption(for: guest))
                }
                .contextMenu {
                    Button("Open", systemImage: "play") {
                        Task { await model.launch(guest) }
                    }
                    if GuestSessions.isAvailable {
                        if model.opensFullScreen(guest) {
                            Button("Open Inside Harbor", systemImage: "square.grid.2x2") {
                                Task { await model.launch(guest, mode: .beside) }
                            }
                        } else {
                            Button("Open Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                                Task { await model.launch(guest, mode: .wholeApp) }
                            }
                        }
                        // For Picture in Picture and a card of its own in
                        // the app switcher, which only the whole app gets.
                        Toggle("Always Open Full Screen", systemImage: "rectangle.inset.filled", isOn: Binding(
                            get: { model.opensFullScreen(guest) },
                            set: { model.setOpensFullScreen(guest, $0) }
                        ))
                    }
                    Button("Add to Home Screen", systemImage: "plus.app") {
                        Task { await model.offerShortcut(for: guest) }
                    }
                    if let update = model.update(for: guest) {
                        Button("Update to \(update.version.version)", systemImage: "arrow.down.circle") {
                            confirming = [update]
                        }
                    }
                    Divider()
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        removing = guest
                    }
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("Remove", role: .destructive) { removing = guest }
                }
                .swipeActions(edge: .leading) {
                    Button("Home Screen", systemImage: "plus.app") {
                        Task { await model.offerShortcut(for: guest) }
                    }
                    .tint(.blue)
                }
            }
        } header: {
            if !model.guests.isEmpty { Text("In Harbor") }
        } footer: {
            if !model.guests.isEmpty {
                Text("These don't count toward your 3-app limit. Touch and hold an app for more options.")
            }
        }
    }

    @ViewBuilder
    private var emptyActions: some View {
        Button("Add from Files") { router.pick(.guest) }
        Button("Browse Sources") { router.tab = .sources }
    }

    private func caption(for guest: GuestApp) -> String {
        var version = guest.version.isEmpty ? guest.bundleIdentifier : "Version \(guest.version)"
        if model.update(for: guest) != nil {
            version += " · Update available"
        }
        // Full screen is the default, so only the exception is named.
        return model.opensFullScreen(guest) ? version : "Inside Harbor · \(version)"
    }

    // MARK: Updates

    @ViewBuilder
    private var updatesSection: some View {
        if !model.changedFiles.isEmpty {
            Section {
                ForEach(model.changedFiles) { change in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(change.guest.name) \(change.version) was changed")
                                .font(.body.weight(.medium))
                            Text("\(change.source.name) now offers a different file for the version you have. It may have been rebuilt, or the source may have been tampered with. Your copy is unchanged.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange)
                    }
                }
            }
        }
        if !model.updates.isEmpty {
            Section {
                ForEach(model.updates) { update in
                    UpdateRow(update: update, icon: model.icon(for: update.guest)) {
                        confirming = [update]
                    }
                }
            } header: {
                HStack {
                    Text("Updates")
                    Spacer()
                    if model.updates.count > 1 {
                        Button("Update All") { confirming = model.updates }
                            .font(.subheadline.weight(.semibold))
                            .textCase(nil)
                    }
                }
            } footer: {
                Text(updatesFooter)
            }
        }
    }

    private var updatesFooter: String {
        var text = "From the sources these apps were added from. Each app keeps its data."
        if !model.unreadSources.isEmpty {
            text += " Couldn't reach \(model.unreadSources.formatted(.list(type: .and))), so apps from there aren't checked."
        }
        return text
    }

    @ViewBuilder
    private var installedSection: some View {
        if !model.apps.isEmpty {
            Section {
                ForEach(model.apps) { app in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name).font(.body.weight(.medium))
                        Text("Version \(app.version) · \(app.expiry < model.clock ? "Expired" : "Expires \(app.expiry.relative)")")
                            .font(.subheadline)
                            .foregroundStyle(app.expiry < model.clock ? Color.red : Color.secondary)
                        if let unavailable = app.unavailableCapabilities, !unavailable.isEmpty {
                            Text("Unavailable with a free Apple ID: \(unavailable.joined(separator: ", "))")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .swipeActions {
                        Button("Renew") { Task { await model.refresh(app) } }
                            .tint(.blue)
                    }
                }
            } header: {
                Text("On Home Screen")
            } footer: {
                Text("Swipe an app to renew it.")
            }
        }
    }

    private var addMenu: some View {
        Menu {
            Button("Add from Files", systemImage: "folder") { router.pick(.guest) }
            Button("Browse Sources", systemImage: "tray.full") { router.tab = .sources }
            Divider()
            Button("Install on Home Screen", systemImage: "apps.iphone") { router.pick(.app) }
                .disabled(model.appleID == nil || model.pairing == .missing)
        } label: {
            Label("Add", systemImage: "plus")
        }
    }
}

private struct SetupRow: View {
    let symbol: String
    let color: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            SymbolTile(systemName: symbol, color: color)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(Color.primary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
            }
        }
    }
}

/// How long until Harbor stops opening, and the button that renews it.
struct ExpiryRow: View {
    let expiry: Date
    let canRenew: Bool
    let renew: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Redrawn every minute so "in 3 hours" stays true.
        TimelineView(.everyMinute) { context in
            let left = expiry.timeIntervalSince(context.date)
            // At the largest text sizes the button goes underneath.
            let stacked = typeSize.isAccessibilitySize
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                HStack(spacing: 12) {
                    SymbolTile(
                        systemName: left <= 0 ? "exclamationmark.triangle.fill" : "clock.fill",
                        color: left < 48 * 3600 ? .orange : .green,
                        side: 40)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(left <= 0 ? "Harbor has expired" : "Expires \(expiry.relative)")
                            .font(.body.weight(.medium))
                        Text(expiry.dayAndTime(relativeTo: context.date))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if !stacked { Spacer(minLength: 8) }
                Button("Renew", action: renew)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(!canRenew)
            }
            .padding(.vertical, 4)
        }
    }
}

/// An app with a newer version waiting, and the button that gets it.
private struct UpdateRow: View {
    let update: AppUpdate
    let icon: UIImage?
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(image: icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(update.guest.name)
                    .font(.body.weight(.medium))
                Text(caption)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if update.sourceChangedInstalledFile {
                    Label("Source changed the version you have", systemImage: "exclamationmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                } else if !update.isVerifiable {
                    Label("No checksum", systemImage: "exclamationmark.shield")
                        .font(.footnote)
                        .foregroundStyle(update.losesChecksum ? Color.orange : Color.secondary)
                }
                if let notes = update.version.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button("Update", action: action)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("Update \(update.guest.name)")
        }
        .padding(.vertical, 2)
    }

    private var caption: String {
        var parts: [String] = []
        let from = update.guest.version.isEmpty ? "" : "\(update.guest.version) → "
        parts.append(from + update.version.version)
        if let size = update.version.size {
            parts.append(size.formatted(.byteCount(style: .file)))
        }
        parts.append(update.source.name)
        return parts.joined(separator: " · ")
    }
}

/// What confirming updates says: what changes, and anything that is less
/// assured than it was.
enum UpdatePrompt {
    static func title(_ chosen: [AppUpdate]) -> String {
        if chosen.count == 1, let update = chosen.first {
            return "Update \(update.guest.name)?"
        }
        return "Update \(chosen.count) Apps?"
    }

    static func message(_ chosen: [AppUpdate]) -> String {
        var sentences: [String] = []
        if chosen.count == 1, let update = chosen.first {
            let from = update.guest.version.isEmpty ? "" : " from \(update.guest.version)"
            sentences.append("Version \(update.version.version)\(from), from \(update.source.name). Its data is kept.")
        } else {
            sentences.append(chosen.map { "\($0.guest.name) \($0.version.version)" }.joined(separator: "\n"))
            sentences.append("Each app keeps its data.")
        }

        let lost = chosen.filter(\.losesChecksum).map(\.guest.name)
        let unverified = chosen.filter { !$0.isVerifiable && !$0.losesChecksum }.map(\.guest.name)
        if !lost.isEmpty {
            sentences.append("\(names(lost, of: chosen)) came with a checksum before, but this version has none, so Harbor can't confirm the download is genuine.")
        }
        if !unverified.isEmpty {
            sentences.append("The source doesn't publish a checksum for \(names(unverified, of: chosen)), so Harbor can't confirm the download is genuine.")
        }

        let swapped = chosen.filter(\.sourceChangedInstalledFile).map(\.guest.name)
        if !swapped.isEmpty {
            sentences.append("The source has also replaced the file for the version of \(names(swapped, of: chosen)) you have since you added it. It may have been rebuilt, or the source may have been tampered with.")
        }

        let inferred = chosen.filter { $0.match == .onlySourceListingIt }
        for update in inferred {
            sentences.append("Harbor doesn't know where \(update.guest.name) came from. \(update.source.name) is the only source you've added that lists it, so the update comes from there.")
        }

        sentences.append("Apps in Harbor run with Harbor's access. Only update apps you trust.")
        return sentences.joined(separator: "\n\n")
    }

    private static func names(_ names: [String], of chosen: [AppUpdate]) -> String {
        chosen.count == 1 ? "this app" : names.formatted(.list(type: .and))
    }
}
