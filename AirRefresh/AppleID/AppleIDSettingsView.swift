import SwiftUI

/// Settings ▸ Apple ID: the account AirRefresh signs in with by itself.
struct AppleIDSettingsView: View {
    @Bindable var account: AppleAccount
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""

    var body: some View {
        Form {
            switch account.state {
            case .signedIn, .needsAttention:
                signedIn
            case .awaitingCode(let viaSMS):
                codeEntry(viaSMS: viaSMS)
            case .signedOut, .working:
                signInForm
            }

            if let error = account.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { if username.isEmpty { username = account.username } }
    }

    private var isWorking: Bool {
        if case .working = account.state { return true }
        return false
    }

    private var signInForm: some View {
        Section {
            TextField("Apple ID", text: $username, prompt: Text("name@example.com"))
                .textContentType(.username)
                .disableAutocorrection(true)
            SecureField("Password", text: $password)
                .textContentType(.password)
                .onSubmit(signIn)
            HStack {
                if case .working(let message) = account.state {
                    ProgressView().controlSize(.small)
                    Text(message).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Sign In", action: signIn)
                    .keyboardShortcut(.defaultAction)
                    .disabled(username.isEmpty || password.isEmpty || isWorking)
            }
        } header: {
            Text("Sign in once, never again in Xcode")
        } footer: {
            Text("""
                 Use the Apple ID your apps are signed with. AirRefresh keeps the password in your \
                 login keychain and gets provisioning profiles from Apple itself, so refreshes keep \
                 working when Xcode's own sign-in lapses. It talks only to Apple, exactly as Xcode does.
                 """)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func codeEntry(viaSMS: Bool) -> some View {
        Section {
            TextField("Verification code", text: $code, prompt: Text("6-digit code"))
                .onSubmit(submitCode)
            HStack {
                Button("Cancel") { account.cancelSignIn(); code = "" }
                if !viaSMS {
                    Button("Text Me a Code Instead") { Task { await account.sendCodeBySMS() } }
                        .buttonStyle(.link)
                }
                Spacer()
                Button("Verify", action: submitCode)
                    .keyboardShortcut(.defaultAction)
                    .disabled(code.filter(\.isNumber).count < 6)
            }
        } header: {
            Text("Two-factor authentication")
        } footer: {
            Text(viaSMS
                 ? "Enter the code Apple texted to your trusted phone number."
                 : "Enter the code shown on your iPhone or other Apple device. Apple asks for it once per Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var signedIn: some View {
        Section {
            LabeledContent("Apple ID", value: account.username)
            ForEach(account.teams, id: \.id) { team in
                LabeledContent("Team", value: "\(team.name) — \(team.id)")
            }
            if case .needsAttention(let message) = account.state {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                SecureField("Password", text: $password).onSubmit(signIn)
                HStack {
                    Spacer()
                    Button("Sign In Again", action: signIn).disabled(password.isEmpty)
                }
            }
            HStack {
                Spacer()
                Button("Sign Out", role: .destructive) { account.signOut(); password = "" }
            }
        } header: {
            Text("Signed in")
        } footer: {
            Text("Refreshes get their profiles from Apple with this account. Xcode ▸ Settings ▸ Accounts is no longer needed.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func signIn() {
        let user = username.isEmpty ? account.username : username
        let pass = password
        Task {
            await account.signIn(username: user, password: pass)
            if case .signedIn = account.state { password = "" }
        }
    }

    private func submitCode() {
        let entered = code
        Task {
            await account.submitCode(entered)
            if case .signedIn = account.state { code = ""; password = "" }
        }
    }
}
