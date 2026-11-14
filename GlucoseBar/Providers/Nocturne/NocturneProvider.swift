//
//  NocturneProvider.swift
//  GlucoseBar
//
//  The provider object the app talks to once the wiring unit registers it.
//  Skeleton only: fetching, auth verification and AID extras are later units'
//  work. This exists so `GlucoseBar.xcodeproj` is touched once, here.
//

import Foundation

final class Nocturne: Provider, @unchecked Sendable {

    /// Tenant root, without a trailing slash.
    let baseURL: String
    /// Hands out a valid bearer token, refreshing when needed.
    let tokenProvider: NocturneTokenProvider
    /// Whether device-status snapshots are polled for AID extras.
    let aidEnabled: Bool

    init(baseURL: String, tokenProvider: NocturneTokenProvider, aidEnabled: Bool) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.aidEnabled = aidEnabled
        super.init()

        // `Provider.init()` starts the fetch timer for everything that leaves
        // `isBaseProvider` at its default; flipping it here (as the other
        // providers do) is all this skeleton needs.
        self.isBaseProvider = false

        // Placeholder: the wiring unit adds the real `.nocturne` case to
        // `CGMProvider`. Until then this provider is not selectable, and
        // `.null` keeps the class compiling.
        self.type = .null
    }
}