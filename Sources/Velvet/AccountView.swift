import SwiftUI

/// Settings › Account: signed out, a way in; signed in, who it is, when it last synced, Sync Now
/// and Sign Out.
struct AccountSection: View {
    @State private var account = AccountSync.shared
    @State private var confirmingSignOut = false

    var body: some View {
        Section {
            if let email = account.email {
                LabeledContent("Signed in as", value: email)
                Button {
                    Task { await account.sync() }
                } label: {
                    HStack {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if account.status == .syncing { ProgressView() }
                    }
                }
                .disabled(account.status == .syncing)
                Button("Sign Out", role: .destructive) { confirmingSignOut = true }
                    .confirmationDialog("Sign out?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                        Button("Sign Out", role: .destructive) { account.signOut() }
                    } message: {
                        Text("My List and Continue Watching stay on this phone but stop syncing.")
                    }
            } else {
                NavigationLink {
                    SignInView()
                } label: {
                    Label("Sign In", systemImage: "person.crop.circle")
                }
            }
        } header: {
            Text("Account")
        } footer: {
            switch account.status {
            case .synced(let date) where account.isSignedIn:
                Text("Synced \(date.formatted(.relative(presentation: .named))). My List, Watched and Continue Watching are saved to your account.")
            case .failed(let message) where account.isSignedIn:
                Text(message).foregroundStyle(.red)
            default:
                Text("Optional. Sign in to save My List, Watched and Continue Watching to an account and keep them in step on other phones.")
            }
        }
    }
}

/// Email and password, to sign in or create an account.
private struct SignInView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var email = ""
    @State private var password = ""
    @State private var working = false
    @State private var error: String?
    @State private var notice: String?
    @FocusState private var focus: Field?

    private enum Field { case email, password }

    var body: some View {
        List {
            Section {
                Picker("", selection: $creating) {
                    Text("Sign In").tag(false)
                    Text("Create Account").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }

            Section {
                TextField("Email", text: $email)
                    .keyboardType(.emailAddress)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focus, equals: .email)
                    .onSubmit { focus = .password }
                SecureField("Password", text: $password)
                    .textContentType(creating ? .newPassword : .password)
                    .submitLabel(.go)
                    .focused($focus, equals: .password)
                    .onSubmit(submit)
            } footer: {
                if let error {
                    Text(error).foregroundStyle(.red)
                } else if let notice {
                    Text(notice)
                } else if creating {
                    Text("At least 6 characters. Your list on this phone is added to the new account.")
                } else {
                    Text("Your list on this phone is combined with the account's.")
                }
            }

            Section {
                Button(action: submit) {
                    HStack {
                        Text(creating ? "Create Account" : "Sign In").bold()
                        Spacer()
                        if working { ProgressView() }
                    }
                }
                .disabled(working || email.isEmpty || password.isEmpty)

                if !creating {
                    Button("Forgot Password?") {
                        Task { await resetPassword() }
                    }
                    .disabled(working || email.isEmpty)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.velvetBackground)
        .navigationTitle(creating ? "Create Account" : "Sign In")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: creating) { error = nil; notice = nil }
        .onAppear { focus = .email }
    }

    private func submit() {
        guard !working, !email.isEmpty, !password.isEmpty else { return }
        working = true
        error = nil
        notice = nil
        Task {
            defer { working = false }
            do {
                try await AccountSync.shared.signIn(email: email.trimmingCharacters(in: .whitespaces), password: password, creating: creating)
                dismiss()
            } catch {
                self.error = (error as? AccountSync.SyncError)?.message ?? error.localizedDescription
            }
        }
    }

    private func resetPassword() async {
        working = true
        defer { working = false }
        do {
            try await AccountSync.shared.sendPasswordReset(to: email.trimmingCharacters(in: .whitespaces))
            error = nil
            notice = "A link to reset your password is on its way to \(email)."
        } catch {
            self.error = (error as? AccountSync.SyncError)?.message ?? error.localizedDescription
        }
    }
}
