import DownloadEngine
import SwiftUI

/// Settings › Logins: saved logins for sites (passwords in the Keychain).
struct LoginSettings: View {
    @Environment(AppState.self) private var app
    @Local private var selection: SiteLogin.ID?
    @Local private var editing: LoginEdit?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Table(app.logins.sites, selection: $selection) {
                TableColumn("Site") { Text($0.site) }
                TableColumn("User") { Text($0.user) }
            }
            .contextMenu(forSelectionType: SiteLogin.ID.self) { ids in
                if let login = app.logins.sites.first(where: { ids.contains($0.id) }) {
                    Button("Edit…") { editing = LoginEdit(original: login) }
                    Button("Delete…") { delete(login) }
                }
            } primaryAction: { ids in
                if let login = app.logins.sites.first(where: { ids.contains($0.id) }) { editing = LoginEdit(original: login) }
            }
            HStack {
                Button { editing = LoginEdit(original: nil) } label: { Image(systemName: "plus") }
                Button {
                    if let login = app.logins.sites.first(where: { $0.id == selection }) { delete(login) }
                } label: { Image(systemName: "minus") }
                .disabled(selection == nil)
                Button("Edit…") {
                    if let login = app.logins.sites.first(where: { $0.id == selection }) { editing = LoginEdit(original: login) }
                }
                .disabled(selection == nil)
                Spacer()
            }
            Text("Used when a site asks for a login (Basic, Digest or NTLM). “example.com” covers the whole site and its subdomains; add a path (“example.com/members”) for one part of it. Passwords are kept in your Keychain.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .sheet(item: $editing) { edit in LoginEditor(edit: edit) }
    }

    private func delete(_ login: SiteLogin) {
        guard app.confirm(String(localized: "Delete the login for “\(login.site)”?"), String(localized: "Its password is removed from your Keychain."), button: String(localized: "Delete")) else { return }
        app.logins.remove(login)
        if selection == login.id { selection = nil }
    }
}

struct LoginEdit: Identifiable {
    let id = UUID()
    var original: SiteLogin?
    var site = ""
}

struct LoginEditor: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let edit: LoginEdit
    @Local private var site = ""
    @Local private var user = ""
    @Local private var password = ""
    @Local private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(edit.original == nil ? String(localized: "New Login") : String(localized: "Edit Login")).font(.title3.bold())
            Form {
                TextField("Site", text: $site, prompt: Text("example.com or example.com/members"))
                TextField("User name", text: $user)
                SecureField("Password", text: $password, prompt: Text(edit.original == nil ? "" : String(localized: "Unchanged")))
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(SiteLogin(site: site, user: user).parts == nil || user.isEmpty || (edit.original == nil && password.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            site = edit.original?.site ?? edit.site
            user = edit.original?.user ?? ""
        }
    }

    private func save() {
        let login = SiteLogin(site: site.trimmingCharacters(in: .whitespaces), user: user)
        var secret = password
        if secret.isEmpty, let original = edit.original { secret = app.logins.keychain.sitePassword(original) ?? "" }
        app.logins.save(login, password: secret, replacing: edit.original)
        dismiss()
    }
}

/// Asked when a download stopped because its server wants a login.
struct LoginPrompt: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let request: LoginRequest
    @Local private var user = ""
    @Local private var password = ""
    @Local private var rememberForSite = true

    var body: some View {
        let item = app.center.item(request.downloadID)
        VStack(alignment: .leading, spacing: 12) {
            Label("\(request.host) asks for a login", systemImage: "person.badge.key").font(.title3.bold())
            if let item {
                Text("To download “\(item.displayName)”.").foregroundStyle(.secondary)
            }
            Form {
                TextField("User name", text: $user)
                SecureField("Password", text: $password)
                Toggle("Remember it for \(request.host)", isOn: $rememberForSite)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            Text("Kept in your Keychain. Without “Remember”, it's used for this download only.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Not Now", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Log In and Resume") {
                    if rememberForSite {
                        app.logins.save(SiteLogin(site: request.host, user: user), password: password)
                    } else {
                        app.setDownloadLogin(request.downloadID, user: user, password: password)
                    }
                    app.center.resume([request.downloadID])
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(user.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { user = item?.loginUser ?? app.logins.sites.first { $0.parts?.host == request.host }?.user ?? "" }
    }
}

extension AppState {
    /// A login for one download (nil user removes it).
    func setDownloadLogin(_ id: UUID, user: String?, password: String) {
        if let user, !user.isEmpty {
            logins.keychain.saveDownload(id, user: user, password: password)
        } else {
            logins.keychain.removeDownload(id)
        }
        center.edit(id) { $0.loginUser = (user?.isEmpty ?? true) ? nil : user }
    }
}

/// Settings › Connections: how downloads reach the internet.
struct ProxySettingsSection: View {
    @Environment(AppState.self) private var app
    @Local private var exceptions = ""
    @Local private var loaded = false

    var body: some View {
        @Bindable var app = app
        Section("Proxy") {
            Picker("Connect", selection: $app.proxy.kind) {
                Text("Like the rest of the Mac (System Settings)").tag(ProxySettings.Kind.system)
                Text("Directly, without a proxy").tag(ProxySettings.Kind.none)
                Text("Through an HTTP/HTTPS proxy").tag(ProxySettings.Kind.http)
                Text("Through a SOCKS proxy").tag(ProxySettings.Kind.socks)
                Text("With an automatic configuration file (PAC)").tag(ProxySettings.Kind.pac)
            }
            switch app.proxy.kind {
            case .http, .socks:
                HStack {
                    TextField(app.proxy.kind == .socks ? String(localized: "SOCKS server") : String(localized: "HTTP server"), text: $app.proxy.host, prompt: Text("proxy.example.com"))
                    TextField("Port", value: $app.proxy.port, format: .number.grouping(.never)).frame(width: 110)
                }
                if app.proxy.kind == .http {
                    HStack {
                        TextField("HTTPS server", text: optional(\.httpsHost), prompt: Text("The same"))
                        TextField("Port", value: Binding(get: { app.proxy.httpsPort }, set: { app.proxy.httpsPort = $0 }),
                                  format: .number.grouping(.never), prompt: Text("\(app.proxy.port)")).frame(width: 110)
                    }
                    HStack {
                        TextField("SOCKS server for FTP", text: optional(\.socksHost), prompt: Text("None"))
                        TextField("Port", value: Binding(get: { app.proxy.socksPort }, set: { app.proxy.socksPort = $0 }),
                                  format: .number.grouping(.never), prompt: Text("1080")).frame(width: 110)
                    }
                }
                if app.proxy.kind == .socks || !(app.proxy.socksHost ?? "").isEmpty {
                    Picker("SOCKS version", selection: Binding(get: { app.proxy.socksVersion == 4 ? 4 : 5 },
                                                               set: { app.proxy.socksVersion = $0 == 5 ? nil : $0 })) {
                        Text("5").tag(5)
                        Text("4 (4a)").tag(4)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("For FTP downloads. Web downloads go through macOS, which uses SOCKS 5.")
                    HStack {
                        TextField("SOCKS user name", text: optional(\.socksUser), prompt: Text("None"))
                        SecureField("Password", text: Binding(get: { app.proxy.socksPassword ?? "" },
                                                              set: { app.proxy.socksPassword = $0.isEmpty ? nil : $0 }))
                            .frame(width: 160)
                    }
                    .help("If the SOCKS proxy asks for a login. The password is kept in your Keychain.")
                }
                HStack {
                    TextField("FTP proxy", text: optional(\.ftpHost), prompt: Text("None"))
                    TextField("Port", value: Binding(get: { app.proxy.ftpPort }, set: { app.proxy.ftpPort = $0 }),
                              format: .number.grouping(.never), prompt: Text("21")).frame(width: 110)
                }
                .help("A proxy that is told the server in the user name (USER name@server). FTP goes through it instead of SOCKS.")
                TextField("Don't use it for", text: $exceptions, prompt: Text("localhost, *.local"))
                    .onSubmit(saveExceptions)
                    .onChange(of: exceptions) { saveExceptions() }
                Text("If an HTTP proxy asks for a login, add one for its server name in Settings › Logins.")
                    .font(.caption).foregroundStyle(.secondary)
            case .pac:
                TextField("Configuration file", text: $app.proxy.pacURL, prompt: Text("http://wpad.example.com/proxy.pac"))
                Text("FTP downloads connect directly.").font(.caption).foregroundStyle(.secondary)
            case .system:
                Text("FTP downloads use the Mac's FTP or SOCKS proxy when one is set.").font(.caption).foregroundStyle(.secondary)
            default:
                EmptyView()
            }
            if app.proxy.kind != .system && app.proxy.dictionary == nil {
                Text("Fill in the proxy's details; until then the Mac's own settings are used.").font(.caption).foregroundStyle(.orange)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            exceptions = app.proxy.exceptions.joined(separator: ", ")
        }
    }

    /// A text field for an optional setting: empty stores nil.
    private func optional(_ key: WritableKeyPath<ProxySettings, String?>) -> Binding<String> {
        Binding(get: { app.proxy[keyPath: key] ?? "" },
                set: { value in
                    let trimmed = value.trimmingCharacters(in: .whitespaces)
                    app.proxy[keyPath: key] = trimmed.isEmpty ? nil : trimmed
                })
    }

    private func saveExceptions() {
        let list = exceptions.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init).filter { !$0.isEmpty }
        if list != app.proxy.exceptions { app.proxy.exceptions = list }
    }
}
