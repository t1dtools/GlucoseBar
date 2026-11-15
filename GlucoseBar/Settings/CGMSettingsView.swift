//
//  CGMView.swift
//  GlucoseBar
//
//  Created by Andreas Stokholm on 2025-06-03.
//

import Foundation
import SwiftUI

struct CGMSettingsView: View {
    @EnvironmentObject var s: SettingsStore
    @EnvironmentObject var g: Glucose

    @State var isValidating: Bool = false
    @State var isDeletingCGMProvider: Bool = false
    @State var cgmCredentialsError: Bool = false
    @State var cgmCredentialsSuccess: Bool = false
    @State var validatedProvider: CGMProvider = .null

    @FocusState var nsSecretFailedValidationFocus: Bool
    @State var nsSecretFailedValidation: Bool = false

    struct SimulatorView: View {
        var body: some View {
            HStack {
                Text("The simulator has no settings and is a CGM provider implemented to enable you to test the application without connecting a real CGM provider such as Dexcom or Nightscout.")
                Spacer()
            }
        }
    }

    struct NightscoutView: View {
        @EnvironmentObject var s: SettingsStore
        @EnvironmentObject var g: Glucose

        @FocusState var nsSecretFailedValidationFocus: Bool

        var body: some View {
            VStack {
                HStack {
                    Text("Server URL").frame(width: 130, alignment: .leading)
                    Spacer()
                    TextField("", text: $s.nsURL).textFieldStyle(RoundedBorderTextFieldStyle())
                }
                HStack {
                    Text("Must start with http:// or https://").font(.footnote)
                    Spacer()
                }
                HStack {
                    Text("Token").frame(width: 130, alignment: .leading)
                    Spacer()
                    TextField("", text: $s.nsSecret).textFieldStyle(RoundedBorderTextFieldStyle())
                        .focused($nsSecretFailedValidationFocus).onChange(of: s.nsSecret) { _, newVal in
                            s.nsSecret = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                }
                HStack {
                    Text("This token needs to have the permission \"readable\" in Nightscout.").font(.footnote)
                    Spacer()
                }
            }
        }
    }

    struct DexcomShareView: View {
        @EnvironmentObject var s: SettingsStore

        var body: some View {
            VStack {
                HStack {
                    Text("Dexcom Region").frame(width: 130, alignment: .leading)
                    Spacer()
                    Picker("", selection: $s.dxServer) {
                        ForEach(DexcomServer.allCases) { server in
                            Text(server.presentable).tag(server)
                        }
                    }.pickerStyle(SegmentedPickerStyle()).frame(alignment: .trailing)
                }
                HStack {
                    Text("Email or Username").frame(width: 130, alignment: .leading)
                    Spacer()
                    TextField("", text: $s.dxEmail).autocorrectionDisabled(true)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }
                HStack {
                    Text("Password").frame(width: 130, alignment: .leading)
                    Spacer()
                    SecureField("", text: $s.dxPassword).textFieldStyle(RoundedBorderTextFieldStyle())
                }
                Text("These credentials are the ones from your primary Dexcom account. You must also have at least one follower in the Dexcom app.").font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    struct TandemSourceView: View {
        @EnvironmentObject var s: SettingsStore

        var body: some View {
            VStack {
                HStack {
                    Text("Email").frame(width: 130, alignment: .leading)
                    Spacer()
                    TextField("", text: $s.tandemEmail).autocorrectionDisabled(true)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }
                HStack {
                    Text("Password").frame(width: 130, alignment: .leading)
                    Spacer()
                    SecureField("", text: $s.tandemPassword).textFieldStyle(RoundedBorderTextFieldStyle())
                }
                HStack {
                    Text("Region").frame(width: 130, alignment: .leading)
                    Spacer()
                    Picker("", selection: $s.tandemRegion) {
                        ForEach(TandemRegion.allCases) { r in
                            Text(r.presentable).tag(r)
                        }
                    }.pickerStyle(SegmentedPickerStyle()).frame(width: 130)
                }
                Text("Your Tandem Source (t:connect) login credentials.").font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    struct NocturneView: View {
        @EnvironmentObject var s: SettingsStore
        @EnvironmentObject var g: Glucose

        @State private var authorization: NocturneDeviceAuthorization?
        @State private var isStarting = false
        @State private var isWaiting = false
        @State private var signInError: String?
        @State private var signInTask: Task<Void, Never>?

        var body: some View {
            VStack {
                HStack {
                    Text("Tenant URL").frame(width: 130, alignment: .leading)
                    Spacer()
                    TextField("", text: $s.nocturneURL)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .disabled(isStarting || isWaiting)
                }
                HStack {
                    Text("The address of your own Nocturne tenant, e.g. https://dev.example.com — no path.", comment: "Footnote under the Nocturne tenant URL field").font(.footnote)
                    Spacer()
                }

                if s.nocturneSignedIn {
                    HStack {
                        Text("Signed in", comment: "Nocturne settings: the sign-in is approved and stored").font(.footnote).foregroundColor(.green)
                        Spacer()
                        Button("Sign out") {
                            Task { @MainActor in
                                await s.nocturneSignOut()
                                g.reset(s)
                            }
                        }
                    }
                    .padding(.top, 6)
                } else if let authorization {
                    VStack(spacing: 8) {
                        Text(authorization.userCode)
                            .font(.system(size: 28, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                        Text("Enter this code in Nocturne to approve GlucoseBar.", comment: "Instruction for the Nocturne device code").font(.footnote)
                        HStack(spacing: 12) {
                            Button("Open Nocturne to approve") {
                                NSWorkspace.shared.open(authorization.approvalURL)
                            }
                            if isWaiting {
                                HStack(spacing: 4) {
                                    ProgressView().controlSize(.small)
                                    Text("Waiting for approval", comment: "Nocturne settings: polling the tenant for approval").font(.footnote)
                                }
                            }
                            Spacer()
                            Button("Cancel") { cancelSignIn() }
                        }
                        if let signInError {
                            HStack {
                                Text(signInError).font(.footnote).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                                Spacer()
                            }
                        }
                    }
                    .padding(.top, 6)
                } else {
                    HStack {
                        Spacer()
                        Button(isStarting ? "Signing in…" : "Sign in") { startSignIn() }
                            .disabled(isStarting || s.nocturneURL.isEmpty)
                    }
                    .padding(.top, 6)
                    if let signInError {
                        HStack {
                            Text(signInError).font(.footnote).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                        }
                    }
                }
            }
        }

        /// Starts the device grant and keeps polling until the user approves it.
        /// The code is shown here as soon as the tenant issues it, so the user is
        /// never waiting on a blank screen.
        private func startSignIn() {
            signInError = nil
            authorization = nil
            isStarting = true
            isWaiting = false
            signInTask?.cancel()
            signInTask = Task { @MainActor in
                do {
                    let started = try await s.nocturneSignIn()
                    authorization = started
                    isStarting = false
                    isWaiting = true
                    _ = try await s.nocturneAwaitApproval(started)
                    authorization = nil
                    isWaiting = false
                    g.reset(s)
                } catch is CancellationError {
                    isStarting = false
                    isWaiting = false
                } catch NocturneOAuthError.sessionEnded {
                    // Cancelled while the token response was already in flight: the
                    // pair was discarded, so this is just a cancel.
                    isStarting = false
                    isWaiting = false
                } catch {
                    isStarting = false
                    isWaiting = false
                    authorization = nil
                    signInError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }

        private func cancelSignIn() {
            // End the session before cancelling the task: a token response that
            // has already landed is then discarded instead of signing the user
            // in with the request they cancelled.
            s.nocturneCancelSignIn()
            signInTask?.cancel()
            signInTask = nil
            authorization = nil
            isStarting = false
            isWaiting = false
        }
    }

    struct Validation: View {
        @EnvironmentObject var s: SettingsStore
        @EnvironmentObject var g: Glucose

        @State var isValidating: Bool = false
        @State var isDeletingCGMProvider: Bool = false
        @State var cgmCredentialsError: Bool = false
        @State var cgmCredentialsSuccess: Bool = false
        @State var cgmValidationIssue: ProviderIssueKind = .none
        @State var validatedProvider: CGMProvider = .null

        /// Message shown under the Save button when a field can not be used.
        /// Validation owns the Save button, so the reason has to be rendered
        /// here: the `nsSecretFailedValidation` flag this used to set lived in a
        /// sibling view and never reached the screen.
        @State var settingsSaveError: String?

        /// Result copy keyed off the failure classification, so a wrong password
        /// reads differently from a temporary outage.
        private var validationErrorMessage: String {
            switch cgmValidationIssue {
            case .credentials: return String(localized: "Invalid credentials — check the details above")
            case .configuration: return String(localized: "Check the settings above")
            case .apiChange: return String(localized: "This service changed and is temporarily unavailable")
            default: return String(localized: "Service unreachable")
            }
        }

        private var validationErrorIcon: String {
            cgmValidationIssue == .credentials ? "key.slash" : "exclamationmark.triangle"
        }

        /// Validates the fields that both Save and Test Connection depend on,
        /// and normalises the server URL so what gets stored is exactly what was
        /// checked. Returns false (with `settingsSaveError` set) when the user
        /// still has something to fix.
        private func validateFields() -> Bool {
            settingsSaveError = nil

            if s.cgmProvider == .nocturne {
                switch ProviderURL.validate(s.nocturneURL) {
                case .success(let url):
                    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                        settingsSaveError = String(localized: "The tenant URL must start with http:// or https://", comment: "Validation message for a Nocturne tenant URL that is missing a supported scheme")
                        return false
                    }
                    guard NocturneTenant.isRoot(url) else {
                        settingsSaveError = String(localized: "The tenant URL must be the address only: remove the path, query, or fragment.", comment: "Validation message for a Nocturne tenant URL that includes a path, query, or fragment")
                        return false
                    }
                    s.nocturneURL = url.absoluteString
                case .failure(let invalid):
                    settingsSaveError = invalid.message
                    return false
                }
                return true
            }

            guard s.cgmProvider == .nightscout else { return true }

            switch ProviderURL.validate(s.nsURL) {
            case .success(let url):
                s.nsURL = url.absoluteString
            case .failure(let invalid):
                settingsSaveError = invalid.message
                return false
            }

            guard s.nsSecret.count > 0 else {
                settingsSaveError = String(localized: "The Token is required for GlucoseBar to function correctly. Please ensure your Nightscout instance has one set up and use it here.", comment: "Validation message shown when the Nightscout token field is left blank")
                return false
            }

            return true
        }

        var body: some View {
            if let providerIssue = g.provider.providerIssue {
                Text("Provider issue: \(providerIssue)").fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if s.cgmProvider != .simulator {
                    Button(action: {
                        isDeletingCGMProvider = true
                    }) {
                        Image(systemName: "trash.fill").foregroundColor(.red)
                    }.disabled(isValidating || ![.nightscout, .dexcomshare, .tandemsource, .nocturne].contains(s.cgmProvider)).help("Delete data for \(s.cgmProvider.presentable)?").confirmationDialog(
                        "Are you sure you want to remove data for \(s.cgmProvider.presentable)?",
                        isPresented: $isDeletingCGMProvider
                    ) {
                        Button("Delete") {
                            Task { @MainActor in
                                // Await the delete before rebuilding: the running
                                // provider holds a cached Nocturne token and would
                                // keep fetching after its record is gone.
                                await s.deleteCGMProvider()
                                g.reset(s)
                            }
                            isDeletingCGMProvider = false
                        }
                        Button("Cancel", role: .cancel) {
                            isDeletingCGMProvider = false
                        }
                    }

                    Button(action: {
                        guard validateFields() else { return }

                        isValidating = true
                        Task {
                            validatedProvider = s.cgmProvider
                            g.reset(s)
                            let providerIssue = await s.testCGMProvider()

                            cgmValidationIssue = providerIssue
                            cgmCredentialsError = providerIssue != .none
                            cgmCredentialsSuccess = providerIssue == .none
                            isValidating = false
                            s.validSettings = providerIssue == .none
                        }
                    }) {
                        Text("Test Connection")
                    }.disabled(isValidating)
                }
                if !isValidating && cgmCredentialsError && s.cgmProvider == validatedProvider {
                    HStack {
                        Text(validationErrorMessage).foregroundColor(.orange)
                        Image(systemName: validationErrorIcon).foregroundColor(.orange)
                    }
                }
                if !isValidating && cgmCredentialsSuccess && s.cgmProvider == validatedProvider {
                    HStack {
                        Text("Connection OK").foregroundColor(.green)
                        Image(systemName: "checkmark.circle").foregroundColor(.green)
                    }
                }
                if isValidating {
                    ProgressView()
                        .controlSize(.small)
                        .progressViewStyle(CircularProgressViewStyle())
                        .padding(.leading, 2)
                }
                Spacer()
                Button("Save") {
                    guard validateFields() else { return }
                    s.save()
                    g.reset(s)
                }.disabled(isValidating)
            }

            if let settingsSaveError {
                HStack {
                    Text(settingsSaveError).font(.footnote).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
            }

            // A credential that could not be written to the Keychain has to be said
            // out loud: silently keeping only the old value would look like the save
            // worked.
            if let credentialSaveError = s.credentialSaveError {
                HStack {
                    Text(credentialSaveError).font(.footnote).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
            }
        }
    }

    struct ProviderSelection: View {

        @EnvironmentObject var s: SettingsStore

        var body: some View {
            HStack {
                Text("Provider")
                Spacer()
                Picker("", selection: $s.cgmProvider) {
                    if s.cgmProvider == .null {
                        Text("Select a provider").tag(CGMProvider.null).selectionDisabled()
                    }
                    ForEach(CGMProvider.allCases) { provider in
                        if provider != .null {
                            Text(provider.presentable).tag(provider)
                        }
                    }
                }.frame(width: 200, alignment: .trailing).onChange(of: s.cgmProvider) {
                    s.save()
                }
            }.padding()
        }
    }

    var body: some View {
        ScrollView {
            VStack {
                Text("Select CGM").font(.headline).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.top)

                GroupBox {
                    ProviderSelection()
                }.padding(.horizontal).padding(.bottom)

                if s.cgmProvider != .null {
                    VStack {
                        Text("\(s.cgmProvider.presentable) Settings", comment: "Settings for CGM providers. For example: Dexcom Share Settings").font(.headline).frame(maxWidth: .infinity, alignment: .leading).padding(.leading)
                        GroupBox {
                            if s.cgmProvider == .simulator {
                                SimulatorView().padding()
                            }

                            if s.cgmProvider == .nightscout {
                                NightscoutView().padding()
                            }

                            if s.cgmProvider == .dexcomshare {
                                DexcomShareView(s: _s).padding()
                            }

                            if s.cgmProvider == .tandemsource {
                                TandemSourceView().padding()
                            }

                            if s.cgmProvider == .nocturne {
                                NocturneView().padding()
                            }
                        }.padding(.horizontal).padding(.bottom)

                        Validation().padding(.horizontal).padding(.bottom)
                    }
                }
            }
        }
    }
}
