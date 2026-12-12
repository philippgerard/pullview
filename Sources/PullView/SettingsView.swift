import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let store: PRStore

    var body: some View {
        TabView {
            GeneralSettings(store: store)
                .tabItem { Label("General", systemImage: "gearshape") }
            RepositorySettings(store: store)
                .tabItem { Label("Repositories", systemImage: "folder") }
            AccountSettings(store: store)
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
            AboutSettings()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 500)
    }
}

private struct GeneralSettings: View {
    let store: PRStore
    @AppStorage(PRStore.intervalKey) private var interval = 60
    @AppStorage(PRStore.mergedDaysKey) private var mergedDays = 3
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        Form {
            Picker("Refresh Pull Requests:", selection: $interval) {
                Text("Every 30 seconds").tag(30)
                Text("Every minute").tag(60)
                Text("Every 2 minutes").tag(120)
                Text("Every 5 minutes").tag(300)
                Text("Every 10 minutes").tag(600)
            }
            Picker("Recently Merged:", selection: $mergedDays) {
                Text("Last day").tag(1)
                ForEach(2...7, id: \.self) { Text("Last \($0) days").tag($0) }
            }
            LabeledContent("Startup:") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Open PullView at login", isOn: launchAtLogin)
                    if loginStatus == .requiresApproval {
                        Text("Allow PullView in System Settings > General > Login Items.")
                            .foregroundStyle(.secondary)
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    if let loginError {
                        Text(loginError).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .formStyle(.columns)
        .padding(20)
        .onChange(of: interval) { store.start() }
        .onChange(of: mergedDays) { store.refetch() }
        .onAppear { loginStatus = SMAppService.mainApp.status }
    }

    /// Calls the service once per click and shows the resulting status, so a failure never toggles back and forth.
    private var launchAtLogin: Binding<Bool> {
        Binding {
            loginStatus == .enabled
        } set: { enabled in
            do {
                if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginError = nil
            } catch {
                loginError = error.localizedDescription // e.g. running outside an app bundle
            }
            loginStatus = SMAppService.mainApp.status
        }
    }
}

private struct RepositorySettings: View {
    let store: PRStore

    var body: some View {
        let repositories = store.knownRepositories
        Form {
            LabeledContent("Show Pull Requests From:") {
                VStack(alignment: .leading, spacing: 8) {
                    if repositories.isEmpty {
                        Text(store.isLoading ? "Loading…" : "No repositories yet").foregroundStyle(.secondary)
                    } else if repositories.count <= 10 {
                        toggles(repositories)
                    } else {
                        // Scrolls past 10 repositories, so the window stays a settings pane. A scroll view has no
                        // text baseline, so the label is told where the first row's is.
                        ScrollView { toggles(repositories).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(height: 240)
                            .alignmentGuide(.firstTextBaseline) { $0[.top] + 13 }
                    }
                    Text("An unchecked repository is left out of the menu and the menu bar count. A repository is listed once one of your pull requests is in it.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.columns)
        .padding(20)
    }

    private func toggles(_ repositories: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(repositories, id: \.self) { repository in
                Toggle(repository, isOn: Binding(get: { !store.hidden.contains(repository) }, set: { store.setHidden(repository, !$0) }))
            }
        }
    }
}

private struct AccountSettings: View {
    let store: PRStore
    @AppStorage(TokenMode.key) private var mode = TokenMode.cli
    @State private var draft = ""
    @State private var saved = ""
    @State private var saveFailed = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        Form {
            Picker("GitHub Token:", selection: $mode) {
                Text("From the GitHub CLI (gh auth token)").tag(TokenMode.cli)
                Text("Personal access token").tag(TokenMode.personal)
            }
            .pickerStyle(.radioGroup)

            if mode == .personal {
                SecureField("Token:", text: $draft, prompt: Text("ghp_…"))
                    .focused($fieldFocused)
                    .onSubmit(save)
                LabeledContent("") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("A classic token needs the repo and read:org scopes. PullView keeps it in your keychain.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                LabeledContent("") {
                    Text("Run gh auth login in Terminal to sign in. GH_TOKEN or GITHUB_TOKEN take precedence when set.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            LabeledContent("Status:") { status }
        }
        .formStyle(.columns)
        .padding(20)
        .onAppear { saved = Keychain.read() ?? ""; draft = saved }
        // Settings apply without a Save button: on Return, on leaving the field, and on closing the tab or window.
        .onChange(of: fieldFocused) { if !fieldFocused { save() } }
        .onDisappear(perform: save)
        .onChange(of: draft) { saveFailed = false }
        .onChange(of: mode) {
            saveFailed = false
            store.credentialsChanged()
        }
    }

    @ViewBuilder private var status: some View {
        if saveFailed {
            Label("Could not save the token to the keychain.", systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        } else if store.isLoading {
            ProgressView().controlSize(.small)
        } else if let error = store.error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .fixedSize(horizontal: false, vertical: true)
        } else if let login = store.sections?.viewer?.login {
            Label("Signed in as \(login)", systemImage: "checkmark.circle.fill")
                .symbolRenderingMode(.multicolor)
        } else {
            Text("Not checked yet").foregroundStyle(.secondary)
        }
    }

    private func save() {
        // Trim into a local: assigning draft first would fire onChange(of: draft) and hide a failed save.
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != saved else { return }
        saveFailed = !Keychain.write(value)
        if !saveFailed {
            saved = value
            draft = value
            store.credentialsChanged()
        }
    }
}

private struct AboutSettings: View {
    private static let repository = "https://github.com/philippgerard/pullview"
    /// Nil when run outside the app bundle, e.g. with `swift run`.
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text("PullView").font(.title2.weight(.semibold))
                if let version {
                    Text("Version \(version)").foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text("A menu bar app for your GitHub pull requests: merge queue, stacks, auto-merge and CI checks at a glance.")
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
                link("GitHub Repository", "")
                link("Release Notes", "/releases")
                link("License", "/blob/main/LICENSE")
                link("Report an Issue", "/issues/new")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
    }

    @ViewBuilder private func link(_ title: LocalizedStringKey, _ path: String) -> some View {
        if let url = URL(string: Self.repository + path) { Link(title, destination: url) }
    }
}
