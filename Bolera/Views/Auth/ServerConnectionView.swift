import SwiftUI
import BoleraCore

struct ServerConnectionView: View {
    @EnvironmentObject var auth: AuthManager
    @State private var server: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var code: String = ""
    @State private var show2FA = false
    @State private var loading = false
    @State private var error: String?
    @State private var signInTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.05, blue: 0.08),
                                    Color(red: 0.12, green: 0.05, blue: 0.18)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 24) {
                    Spacer().frame(height: 60)
                    VStack(spacing: 8) {
                        Image("BoleraGlyph")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 96, height: 96)
                        Text("Bolera")
                            .font(.system(size: 36, weight: .heavy))
                        Text("Music from your Jellyfin server")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 12)

                    VStack(spacing: 14) {
                        labeled("Server URL", placeholder: "https://jellyfin.example.com", text: $server, keyboard: .URL)
                        labeled("Username", placeholder: "user", text: $username)
                        SecureField("Password", text: $password)
                            .padding(14)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))

                        if show2FA {
                            labeled("Authenticator code (2FA)", placeholder: "123456", text: $code, keyboard: .numberPad)
                            Text("Enter the 6-digit code from your authenticator app. Works with JellyfinSecurity and TOTP plugins.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                        }
                        Button {
                            withAnimation { show2FA.toggle(); if !show2FA { code = "" } }
                        } label: {
                            Label(show2FA ? "Hide two-factor code" : "My server uses two-factor (2FA)",
                                  systemImage: "lock.shield")
                                .font(.caption)
                                .foregroundStyle(.tint)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal)

                    if auth.sessionExpired {
                        Label("Your session was signed out by the server — please sign in again.",
                              systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }

                    if let error = error {
                        Text(error)
                            .foregroundStyle(.red)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }

                    HStack(spacing: 12) {
                        Button(action: signIn) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color.boleraAccent)
                                    .frame(height: 50)
                                if loading {
                                    ProgressView().tint(Color.onBoleraAccent)
                                } else {
                                    Text("Sign In")
                                        .font(.headline)
                                        .foregroundStyle(Color.onBoleraAccent)
                                }
                            }
                        }
                        .disabled(loading || !canSubmit)
                        .opacity(canSubmit ? 1 : 0.5)

                        if loading {
                            Button(action: cancelSignIn) {
                                Text("Cancel")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: 110)
                                    .frame(height: 50)
                                    .background(Color.red.opacity(0.65),
                                                in: RoundedRectangle(cornerRadius: 12))
                            }
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal)
                    .animation(.easeInOut(duration: 0.2), value: loading)

                    PlayDownloadsButton()
                        .padding(.top, 8)
                        .padding(.horizontal)

                    Spacer()
                }
                .padding(.vertical)
            }
        }
    }

    private var canSubmit: Bool {
        URL(string: server) != nil && !username.isEmpty
    }

    private func labeled(_ title: String, placeholder: String, text: Binding<String>, keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func signIn() {
        guard var url = URL(string: server) else { return }
        if url.scheme == nil {
            url = URL(string: "https://\(server)") ?? url
        }
        loading = true
        error = nil
        signInTask = Task {
            do {
                try await auth.login(server: url, username: username, password: password,
                                     code: show2FA ? code : nil)
            } catch is CancellationError {
                // user cancelled — message set by cancelSignIn()
            } catch let u as URLError where u.code == .cancelled {
                // URLSession surfaced the cancel
            } catch {
                await MainActor.run { self.error = error.localizedDescription }
            }
            await MainActor.run {
                self.loading = false
                self.signInTask = nil
            }
        }
    }

    private func cancelSignIn() {
        signInTask?.cancel()   // propagates to the in-flight URLSession request
        signInTask = nil
        loading = false
        error = "Sign in cancelled."
    }
}

// MARK: - Last.fm onboarding (post sign-in, skippable)

struct LastFmOnboardingView: View {
    @ObservedObject private var lastFm = LastFmService.shared
    let onFinish: () -> Void

    @State private var username: String = ""
    @State private var password: String = ""
    @State private var signingIn = false
    @State private var error: String?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.05, blue: 0.08),
                                    Color(red: 0.12, green: 0.05, blue: 0.18)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            ScrollView {
                VStack(spacing: 28) {
                    Spacer().frame(height: 60)
                    VStack(spacing: 10) {
                        Image("BoleraGlyph")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 84, height: 84)
                        Text("Connect Last.fm")
                            .font(.system(size: 30, weight: .heavy))
                        Text("Optional, but it makes Bolera better.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        FeatureRow(icon: "person.2.fill",
                                   title: "Better Similar Artists",
                                   subtitle: "Curated by Last.fm instead of guessed.")
                        FeatureRow(icon: "text.alignleft",
                                   title: "Artist Bios",
                                   subtitle: "Background info on every artist page.")
                        FeatureRow(icon: "wand.and.stars",
                                   title: "Better AI + Daily Mixes",
                                   subtitle: "The Make-a-Mix generator and daily playlists are dramatically richer with Last.fm tag data.")
                        FeatureRow(icon: "antenna.radiowaves.left.and.right",
                                   title: "Optional Scrobbling",
                                   subtitle: "Build your listening history on last.fm.")
                    }
                    .padding(.horizontal, 24)

                    VStack(spacing: 12) {
                        TextField("Last.fm username", text: $username)
                            .textContentType(.username)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .padding(12).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                            .padding(12).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        if let err = error {
                            Text(err).font(.caption).foregroundStyle(.red)
                        }
                        Button(action: signIn) {
                            if signingIn {
                                ProgressView().tint(.white)
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                            } else {
                                Text("Sign In with Last.fm").bold()
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(signingIn || username.isEmpty)

                        Button("Skip for now", action: onFinish)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                    .padding(.horizontal, 24)

                    Text("You can connect Last.fm any time from Settings → Last.fm.")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .padding(.bottom, 40)
            }
        }
    }

    private func signIn() {
        signingIn = true
        error = nil
        Task {
            do {
                try await lastFm.signIn(username: username, password: password)
                await MainActor.run {
                    signingIn = false
                    onFinish()
                }
            } catch {
                await MainActor.run {
                    signingIn = false
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

private struct FeatureRow: View {
    let icon: String
    let title: String
    let subtitle: String
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}
