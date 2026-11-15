//
//  NocturneOAuthTests.swift
//  GlucoseBarTests
//

import XCTest
import Combine
@testable import GlucoseBar

/// Covers `NocturneOAuth`: the device grant's polling state machine, refresh
/// rotation, the single-flight token source, revocation on sign-out, and the rule
/// that no secret reaches an error description.
///
/// No network and no keychain: the client takes a stubbed transport, a fake
/// credential store, a fixed clock and a recorded sleep, so every test is
/// deterministic and runs instantly.
final class NocturneOAuthTests: XCTestCase {

    // MARK: - Fixtures

    private let tenant = URL(string: "https://tenant.example")!
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    /// Values that must never appear in anything shown to a user or written to a
    /// log line.
    private let clientID = "CLIENT-ID-ABC"
    private let deviceCode = "DEVICE-CODE-ABC"
    private let userCode = "ABCD-EFGH"
    private let accessToken = "ACCESS-TOKEN-1"
    private let refreshToken = "REFRESH-TOKEN-1"

    private var secrets: [String] {
        [clientID, deviceCode, userCode, accessToken, refreshToken]
    }

    private func data(_ json: String) -> Data { Data(json.utf8) }

    private func registrationBody() -> String {
        #"{"client_id":"\#(clientID)","client_name":"GlucoseBar"}"#
    }

    private func deviceBody(interval: Double = 2, expiresIn: Double = 600, resolved: URL = URL(string: "https://tenant.example")!) -> String {
        """
        {"device_code":"\(deviceCode)","user_code":"\(userCode)",
         "verification_uri":"\(resolved)/oauth/device",
         "verification_uri_complete":"\(resolved)/oauth/device?user_code=\(userCode)",
         "expires_in":\(expiresIn),"interval":\(interval)}
        """
    }

    private func tokenBody(access: String = "ACCESS-TOKEN-1", refresh: String? = "REFRESH-TOKEN-1") -> String {
        var fields = [#""access_token":"\#(access)""#]
        if let refresh {
            fields.append(#""refresh_token":"\#(refresh)""#)
        }
        fields.append(#""expires_in":900"#)
        fields.append(#""token_type":"Bearer""#)
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func authorization(interval: Double = 2, expiresAt: Date? = nil) -> NocturneDeviceAuthorization {
        NocturneDeviceAuthorization(
            deviceCode: deviceCode,
            clientId: clientID,
            userCode: userCode,
            verificationURI: URL(string: "https://tenant.example/oauth/device")!,
            verificationURIComplete: URL(string: "https://tenant.example/oauth/device?user_code=\(userCode)"),
            expiresAt: expiresAt ?? fixedNow.addingTimeInterval(600),
            interval: interval
        )
    }

    private func storedCredentials(expiresAt: Date? = nil) -> NocturneCredentials {
        NocturneCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt ?? fixedNow.addingTimeInterval(900),
            clientId: clientID,
            tenantURL: "https://tenant.example"
        )
    }

    private func makeClient(transport: StubTransport, store: StubCredentialStore, sleeps: SleepRecorder) -> NocturneOAuthClient {
        NocturneOAuthClient(
            tenantURL: tenant,
            transport: transport,
            storage: store,
            now: { [fixedNow] in fixedNow },
            sleep: { try await sleeps.record($0) }
        )
    }

    /// Device authorization plus registration, so a poll test starts from a client
    /// that already knows its client id.
    private func makeReadyClient(transport: StubTransport, store: StubCredentialStore, sleeps: SleepRecorder) -> NocturneOAuthClient {
        try? store.saveRegistration(NocturneClientRegistration(tenantURL: "https://tenant.example", clientId: clientID))
        return makeClient(transport: transport, store: store, sleeps: sleeps)
    }

    // MARK: - Registration and the device grant

    func testRegistrationIsAnonymousAndReusedForTheSameTenant() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: registrationBody())
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        let first = try await client.registerClient()
        let second = try await client.registerClient()

        XCTAssertEqual(first, clientID)
        XCTAssertEqual(second, clientID)
        XCTAssertEqual(transport.requestCount, 1, "the second sign-in must not register again")
        XCTAssertEqual(store.savedRegistration?.clientId, clientID)
        XCTAssertEqual(transport.paths.first, "/api/oauth/register")

        let body = transport.bodies.first ?? ""
        XCTAssertTrue(body.contains(#""client_name":"GlucoseBar""#), body)
        XCTAssertTrue(body.contains(#""software_id":"tools.t1d.glucosebar""#), body)
        XCTAssertTrue(body.contains(#""client_uri":"https://github.com/t1dtools/GlucoseBar""#), body)
        XCTAssertTrue(body.contains(#""scope":"glucose.read devices.read treatments.read""#), body)
        XCTAssertFalse(body.contains("redirect_uri"), "no redirect URIs are sent")
    }

    func testDeviceAuthorizationReturnsTheCodeAndBothURLs() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: registrationBody())
        transport.enqueue(status: 200, body: deviceBody(interval: 2, expiresIn: 600))
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        let authorization = try await client.startDeviceAuthorization()

        XCTAssertEqual(authorization.userCode, userCode)
        XCTAssertEqual(authorization.deviceCode, deviceCode)
        XCTAssertEqual(authorization.verificationURI.absoluteString, "https://tenant.example/oauth/device")
        XCTAssertEqual(authorization.approvalURL.absoluteString, "https://tenant.example/oauth/device?user_code=\(userCode)")
        XCTAssertEqual(authorization.interval, 2)
        XCTAssertEqual(authorization.expiresAt, fixedNow.addingTimeInterval(600))

        let deviceRequest = transport.bodies[1]
        XCTAssertTrue(deviceRequest.contains("client_id=\(clientID)"), deviceRequest)
        XCTAssertTrue(deviceRequest.contains("scope=glucose.read%20devices.read%20treatments.read"), deviceRequest)
        XCTAssertNil(transport.requests[1].value(forHTTPHeaderField: "Origin"), "no Origin header is ever sent")
    }

    // MARK: - Polling

    func testPendingKeepsPollingUntilApproved() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 400, body: #"{"error":"authorization_pending"}"#)
        transport.enqueue(status: 400, body: #"{"error":"authorization_pending"}"#)
        transport.enqueue(status: 200, body: tokenBody())
        let client = makeReadyClient(transport: transport, store: store, sleeps: sleeps)

        let credentials = try await client.pollForTokens(authorization(interval: 2))

        XCTAssertEqual(credentials.accessToken, accessToken)
        XCTAssertEqual(credentials.refreshToken, refreshToken)
        XCTAssertEqual(credentials.expiresAt, fixedNow.addingTimeInterval(900))
        XCTAssertEqual(transport.requestCount, 3)

        let waits = sleeps.intervals
        XCTAssertEqual(waits, [2, 2], "each pending response waits the advertised interval")

        let pollBody = transport.bodies[0]
        XCTAssertTrue(pollBody.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code"), pollBody)
        XCTAssertTrue(pollBody.contains("device_code=\(deviceCode)"), pollBody)

        XCTAssertEqual(store.savedCredentials?.accessToken, accessToken)
        XCTAssertEqual(store.savedCredentials?.tenantURL, "https://tenant.example")
    }

    func testSlowDownWidensTheIntervalForTheRestOfTheGrant() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 400, body: #"{"error":"authorization_pending"}"#)
        transport.enqueue(status: 400, body: #"{"error":"slow_down","error_description":"Polling too frequently. Increase interval."}"#)
        transport.enqueue(status: 400, body: #"{"error":"slow_down"}"#)
        transport.enqueue(status: 200, body: tokenBody())
        let client = makeReadyClient(transport: transport, store: store, sleeps: sleeps)

        _ = try await client.pollForTokens(authorization(interval: 2))

        XCTAssertEqual(sleeps.intervals, [2, 7, 12], "each slow_down adds five seconds and it sticks")
    }

    func testExpiredTokenIsTerminal() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 400, body: #"{"error":"expired_token"}"#)
        let client = makeReadyClient(transport: transport, store: store, sleeps: sleeps)

        do {
            _ = try await client.pollForTokens(authorization())
            XCTFail("an expired device code must not resolve")
        } catch let error as NocturneOAuthError {
            XCTAssertEqual(error, .expired)
            XCTAssertEqual(error.issueKind, .credentials, "the user has to start over; this is not transient")
        }

        XCTAssertEqual(transport.requestCount, 1, "a terminal answer stops the poll")
        XCTAssertNil(store.savedCredentials)
    }

    func testAccessDeniedIsTerminal() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 400, body: #"{"error":"access_denied"}"#)
        let client = makeReadyClient(transport: transport, store: store, sleeps: sleeps)

        do {
            _ = try await client.pollForTokens(authorization())
            XCTFail("a declined grant must not resolve")
        } catch let error as NocturneOAuthError {
            XCTAssertEqual(error, .declined(code: "access_denied"))
            XCTAssertEqual(error.issueKind, .credentials)
        }

        XCTAssertEqual(transport.requestCount, 1)
        XCTAssertNil(store.savedCredentials)
    }

    func testExpiredDeviceCodeNeverPolls() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        let client = makeReadyClient(transport: transport, store: store, sleeps: sleeps)

        do {
            _ = try await client.pollForTokens(authorization(expiresAt: fixedNow.addingTimeInterval(-1)))
            XCTFail("an already-expired authorization must not poll")
        } catch let error as NocturneOAuthError {
            XCTAssertEqual(error, .expired)
        }

        XCTAssertEqual(transport.requestCount, 0)
    }

    // MARK: - Refresh

    func testRefreshRotationReplacesTheStoredPairInOneWrite() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"))
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        let rotated = try await client.refresh(storedCredentials())

        XCTAssertEqual(rotated.accessToken, "ACCESS-TOKEN-2")
        XCTAssertEqual(rotated.refreshToken, "REFRESH-TOKEN-2")
        XCTAssertEqual(rotated.expiresAt, fixedNow.addingTimeInterval(900))
        XCTAssertEqual(store.savedCredentials?.refreshToken, "REFRESH-TOKEN-2", "the rotated token is the stored one")
        XCTAssertEqual(store.saveCount, 1, "both tokens land in a single write")
        XCTAssertEqual(store.deleteCount, 0)

        let body = transport.bodies[0]
        XCTAssertTrue(body.contains("grant_type=refresh_token"), body)
        XCTAssertTrue(body.contains("refresh_token=REFRESH-TOKEN-1"), body)
    }

    func testRejectedRefreshIsCredentialsAndClearsTheRecord() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 400, body: #"{"error":"invalid_grant","error_description":"Refresh token is invalid."}"#)
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        do {
            _ = try await client.refresh(storedCredentials())
            XCTFail("a rejected refresh must throw")
        } catch let error as NocturneOAuthError {
            XCTAssertEqual(error, .refreshRejected)
            XCTAssertEqual(error.issueKind, .credentials, "a dead grant is a sign-in problem, not a transient one")
        }

        XCTAssertEqual(store.deleteCount, 1, "the dead record is cleared")
        XCTAssertNil(store.savedCredentials)
    }

    func testTransientRefreshFailureKeepsTheStoredRecord() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials())
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 503, body: "{}")
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        do {
            _ = try await client.refresh(storedCredentials())
            XCTFail("a 503 must throw")
        } catch let error as NocturneOAuthError {
            XCTAssertEqual(error, .http(status: 503))
            XCTAssertEqual(error.issueKind, .transient)
        }

        XCTAssertEqual(store.deleteCount, 0, "an outage must not destroy a working grant")
        XCTAssertEqual(store.savedCredentials?.refreshToken, refreshToken)
    }

    // MARK: - Token source

    func testConcurrentCallersTriggerExactlyOneRefresh() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials(expiresAt: fixedNow.addingTimeInterval(-10)))
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"), delay: .milliseconds(120))
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        let source = NocturneTokenSource(client: client, storage: store, now: { [fixedNow] in fixedNow })

        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask { try await source.validAccessToken() }
            }
            var results: [String] = []
            for try await token in group { results.append(token) }
            return results
        }

        XCTAssertEqual(transport.requestCount, 1, "five callers, one refresh")
        XCTAssertEqual(store.saveCount, 1, "one rotation, one write")
        XCTAssertEqual(tokens.count, 5)
        XCTAssertTrue(tokens.allSatisfy { $0 == "ACCESS-TOKEN-2" }, "\(tokens)")
    }

    func testValidTokenIsReturnedWithoutRefreshing() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials(expiresAt: fixedNow.addingTimeInterval(900)))
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        let source = NocturneTokenSource(client: client, storage: store, now: { [fixedNow] in fixedNow })

        let token = try await source.validAccessToken()

        XCTAssertEqual(token, accessToken)
        XCTAssertEqual(transport.requestCount, 0, "a token with a valid margin needs no network")
    }

    func testTokenInsideTheSafetyMarginIsRefreshed() async throws {
        let store = StubCredentialStore()
        // 30 s of life left is inside the 60 s margin.
        store.seed(storedCredentials(expiresAt: fixedNow.addingTimeInterval(30)))
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"))
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        let source = NocturneTokenSource(client: client, storage: store, now: { [fixedNow] in fixedNow })

        let token = try await source.validAccessToken()

        XCTAssertEqual(token, "ACCESS-TOKEN-2")
        XCTAssertEqual(transport.requestCount, 1)
    }

    func testNothingStoredIsNotConfigured() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        let source = NocturneTokenSource(client: client, storage: store, now: { [fixedNow] in fixedNow })

        do {
            _ = try await source.validAccessToken()
            XCTFail("no stored credential must throw")
        } catch let error as NocturneOAuthError {
            XCTAssertEqual(error, .notConfigured)
            XCTAssertEqual(error.issueKind, .configuration)
        }
    }

    // MARK: - Sign-out

    func testSignOutClearsStoredCredentialsEvenWhenRevocationFails() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials())
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(error: URLError(.notConnectedToInternet))
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        await client.signOut(storedCredentials())

        XCTAssertEqual(store.deleteCount, 1, "sign-out clears the record whatever the server does")
        XCTAssertNil(store.savedCredentials)
        XCTAssertEqual(transport.paths.first, "/api/oauth/revoke")
    }

    func testSignOutRevokesWithTheRefreshToken() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials())
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: "{}")
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        await client.signOut(storedCredentials())

        let body = transport.bodies.first ?? ""
        XCTAssertTrue(body.contains("token=\(refreshToken)"), body)
        XCTAssertTrue(body.contains("token_type_hint=refresh_token"), body)
        XCTAssertEqual(store.deleteCount, 1)
    }

    // MARK: - Cross-instance concurrency

    /// The app builds a new token source for every provider construction and again
    /// for Test Connection. A per-object guard cannot stop two of them from
    /// rotating the same refresh token, so the single-flight has to be process-wide.
    func testTwoDifferentTokenSourcesShareOneRefresh() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials(expiresAt: fixedNow.addingTimeInterval(-10)))
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"), delay: .milliseconds(120))

        // Two clients, two sources, same tenant — the shape the app produces.
        let sourceA = NocturneTokenSource(client: makeClient(transport: transport, store: store, sleeps: sleeps), storage: store, now: { [fixedNow] in fixedNow })
        let sourceB = NocturneTokenSource(client: makeClient(transport: transport, store: store, sleeps: sleeps), storage: store, now: { [fixedNow] in fixedNow })

        async let tokenA = sourceA.validAccessToken()
        async let tokenB = sourceB.validAccessToken()
        let tokens = try await [tokenA, tokenB]

        XCTAssertEqual(transport.requestCount, 1, "two sources, one refresh request")
        XCTAssertEqual(store.saveCount, 1, "one rotation, one write")
        XCTAssertEqual(tokens, ["ACCESS-TOKEN-2", "ACCESS-TOKEN-2"])
        XCTAssertEqual(store.savedCredentials?.refreshToken, "REFRESH-TOKEN-2")
    }

    /// The API client's 401 retry must rotate the token, not re-send the one the
    /// server just rejected.
    func testAPIRetryAfter401RefreshesTheToken() async throws {
        let store = StubCredentialStore()
        // Deliberately still valid by the clock: the server rejects it early.
        store.seed(storedCredentials(expiresAt: fixedNow.addingTimeInterval(900)))

        let sleeps = SleepRecorder()

        // One transport plays both roles: the first v4 read is rejected, the token
        // endpoint answers, the retried read succeeds.
        let transport = StubTransport()
        let oauthClient = makeClient(transport: transport, store: store, sleeps: sleeps)
        let source = NocturneTokenSource(client: oauthClient, storage: store, now: { [fixedNow] in fixedNow })

        transport.enqueue(status: 401, body: "{}")
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"))
        transport.enqueue(status: 200, body: #"{"data":[],"pagination":{"limit":1,"offset":0}}"#)

        let api = NocturneAPIClient(baseURL: tenant, tokenProvider: source, transport: transport)
        let page = try await api.sensorGlucose(limit: 1)

        XCTAssertTrue(page.data.isEmpty)
        XCTAssertEqual(transport.paths, ["/api/v4/glucose/sensor", "/api/oauth/token", "/api/v4/glucose/sensor"])
        XCTAssertEqual(transport.requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer ACCESS-TOKEN-2",
                       "the retry must carry the rotated token")
        XCTAssertEqual(store.savedCredentials?.refreshToken, "REFRESH-TOKEN-2", "the rotation is persisted")
    }

    // MARK: - Refresh base

    /// This source has a cached pair; another source for the same tenant has since
    /// rotated the store's record. The refresh must send the store's token: the
    /// cached one is superseded and would earn an `invalid_grant` that deletes the
    /// good record.
    func testRefreshPrefersTheStoreOverASupersededCache() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials(expiresAt: fixedNow.addingTimeInterval(900)))
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        let source = NocturneTokenSource(client: client, storage: store, now: { [fixedNow] in fixedNow })

        // This source caches the pair that is current right now.
        _ = try await source.validAccessToken()

        // Another source (Test Connection, a provider rebuild) rotates the store.
        store.seed(NocturneCredentials(
            accessToken: "ACCESS-ROTATED",
            refreshToken: "REFRESH-ROTATED",
            expiresAt: fixedNow.addingTimeInterval(900),
            clientId: clientID,
            tenantURL: "https://tenant.example"
        ))

        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"))
        _ = try await source.refreshedAccessToken()

        let body = transport.bodies.first ?? ""
        XCTAssertTrue(body.contains("refresh_token=REFRESH-ROTATED"), body)
        XCTAssertFalse(body.contains("REFRESH-TOKEN-1"), "the superseded cached token must not go on the wire")
    }

    // MARK: - Sign-out during a refresh

    /// A refresh that lands after sign-out must not write the record back: the user
    /// asked to be signed out and has revoked the grant they were holding.
    func testRefreshInFlightDoesNotResurrectTheRecordAfterSignOut() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials())
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"), delay: .milliseconds(300))
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        // Build the record outside the task: capturing the test case in a sending
        // closure is a data-race warning under Swift 6.
        let base = storedCredentials()

        let refresh = Task { try await client.refresh(base) }
        // Let the refresh reach the network, then sign out underneath it.
        try await Task.sleep(for: .milliseconds(60))
        await client.signOut(base)

        var refreshError: Error?
        do { _ = try await refresh.value } catch { refreshError = error }
        XCTAssertNotNil(refreshError, "the superseded refresh must not report success")
        XCTAssertNil(store.savedCredentials, "sign-out must survive the in-flight refresh")
        XCTAssertEqual(store.savedCredentials, nil)
    }

    /// The guard's contract is the generation, not cancellation, and not timing.
    /// The stub holds the response until this test releases it, so there is no
    /// budget in which the reply could arrive early on a stalled runner.
    func testGenerationGuardDiscardsASaveThatOutlivesSignOut() async throws {
        let store = StubCredentialStore()
        let base = storedCredentials()
        store.seed(base)
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(
            status: 200,
            body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"),
            survivesCancellation: true,
            waitsRelease: true
        )
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)

        let refresh = Task { try await client.refresh(base) }
        // The stub has the request in hand and is holding its reply: sign out now,
        // then let the response through. No sleep decides the order.
        await transport.waitForRequestCount(1)
        await client.signOut(base)
        transport.releaseHeldResponses()

        var refreshError: Error?
        do { _ = try await refresh.value } catch { refreshError = error }
        XCTAssertEqual(refreshError as? NocturneOAuthError, .sessionEnded,
                       "the generation guard, not cancellation, dropped the result")
        XCTAssertEqual(transport.paths.first, "/api/oauth/token", "the refresh did go out")
        XCTAssertEqual(store.saveCount, 0, "the rotated pair must not be written after sign-out")
        XCTAssertNil(store.savedCredentials)
    }

    /// A token response that lands after the sign-in was cancelled must not sign
    /// the user in: the poll's session ended, so the save is discarded.
    func testPollResponseArrivingAfterCancelIsDiscarded() async throws {
        let store = StubCredentialStore()
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 200, body: tokenBody(), delay: .milliseconds(200), survivesCancellation: true)
        let client = makeReadyClient(transport: transport, store: store, sleeps: sleeps)
        // Build the authorization outside the task: capturing the test case in a
        // sending closure is a data-race warning under Swift 6.
        let auth = authorization()

        let poll = Task { try await client.pollForTokens(auth) }
        try await Task.sleep(for: .milliseconds(60))
        // What the Cancel button does before it cancels the polling task.
        client.invalidateSession()

        var pollError: Error?
        do { _ = try await poll.value } catch { pollError = error }
        XCTAssertEqual(pollError as? NocturneOAuthError, .sessionEnded)
        XCTAssertEqual(store.saveCount, 0, "a response that arrived after Cancel must not sign anyone in")
        XCTAssertNil(store.savedCredentials)
    }

    // MARK: - Tenant address

    /// The tenant field's copy says "no path", and every v4/OAuth path is appended
    /// to the validated address: a path here would send every call to
    /// `/nocturne/api/…` and 404.
    func testTenantAddressIsTheRootOnly() {
        XCTAssertNotNil(NocturneTenant.url(from: "https://tenant.example"))
        XCTAssertNotNil(NocturneTenant.url(from: "https://tenant.example/"), "a bare trailing slash is still the root")

        XCTAssertNil(NocturneTenant.url(from: "https://tenant.example/nocturne"))
        XCTAssertNil(NocturneTenant.url(from: "https://tenant.example?tenant=x"))
        XCTAssertNil(NocturneTenant.url(from: "https://tenant.example/#setup"))
        XCTAssertNil(NocturneTenant.url(from: "ws://tenant.example"), "Nocturne has no socket form")
    }

    // MARK: - Secrets

    func testErrorDescriptionsNeverContainSecrets() async throws {
        var descriptions: [String] = [
            NocturneOAuthError.expired,
            NocturneOAuthError.refreshRejected,
            NocturneOAuthError.declined(code: "access_denied"),
            NocturneOAuthError.invalidResponse("token response"),
            NocturneOAuthError.http(status: 400),
            NocturneOAuthError.registrationFailed(status: 400),
            NocturneOAuthError.transport("The request timed out."),
            NocturneOAuthError.notConfigured,
        ].compactMap(\.errorDescription)

        // Errors actually thrown by the flow, not just constructed values.
        let store = StubCredentialStore()
        store.seed(storedCredentials())
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        transport.enqueue(status: 400, body: #"{"error":"invalid_grant","error_description":"Refresh token \(refreshToken) is invalid."}"#)
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        do {
            _ = try await client.refresh(storedCredentials())
        } catch let error as NocturneOAuthError {
            descriptions.append(error.errorDescription ?? "")
        }

        let deviceTransport = StubTransport()
        deviceTransport.enqueue(status: 400, body: #"{"error":"access_denied","error_description":"\(deviceCode)"}"#)
        let deviceClient = makeReadyClient(transport: deviceTransport, store: store, sleeps: sleeps)
        do {
            _ = try await deviceClient.pollForTokens(authorization())
        } catch let error as NocturneOAuthError {
            descriptions.append(error.errorDescription ?? "")
        }

        for description in descriptions {
            for secret in secrets {
                XCTAssertFalse(description.contains(secret), "error description leaked a secret: \(description)")
            }
        }
    }

    // MARK: - Refresh after a lost write

    /// A rotation whose keychain write failed leaves the store holding the
    /// superseded token while the live pair sits in memory. When the store's token
    /// is then rejected, the client retries once from memory instead of deleting
    /// the record and forcing a re-sign-in.
    func testInvalidGrantRetriesOnceFromTheInMemoryPair() async throws {
        let store = StubCredentialStore()
        store.seed(storedCredentials(expiresAt: fixedNow.addingTimeInterval(-10)))
        let sleeps = SleepRecorder()
        let transport = StubTransport()
        let client = makeClient(transport: transport, store: store, sleeps: sleeps)
        let source = NocturneTokenSource(client: client, storage: store, now: { [fixedNow] in fixedNow })

        // Rotate, but lose the write: only the in-memory cache gets the new pair.
        store.setFailsSaves(true)
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-2", refresh: "REFRESH-TOKEN-2"))
        let rotated = try await source.validAccessToken()
        XCTAssertEqual(rotated, "ACCESS-TOKEN-2")
        XCTAssertEqual(store.savedCredentials?.refreshToken, refreshToken,
                       "the write failed, so the store kept the superseded pair")
        store.setFailsSaves(false)

        // The store's (superseded) token is rejected; the in-memory one is live.
        transport.enqueue(status: 400, body: #"{"error":"invalid_grant"}"#)
        transport.enqueue(status: 200, body: tokenBody(access: "ACCESS-TOKEN-3", refresh: "REFRESH-TOKEN-3"))

        let retried = try await source.refreshedAccessToken()
        XCTAssertEqual(retried, "ACCESS-TOKEN-3")
        XCTAssertEqual(transport.bodies.count, 3, "one rotation, one rejection, one retry")
        XCTAssertTrue(transport.bodies[1].contains("refresh_token=\(refreshToken)"), transport.bodies[1])
        XCTAssertTrue(transport.bodies[2].contains("refresh_token=REFRESH-TOKEN-2"), transport.bodies[2])
        XCTAssertEqual(store.savedCredentials?.refreshToken, "REFRESH-TOKEN-3", "the retry persisted the live pair")
        XCTAssertEqual(store.deleteCount, 0, "no dead grant was concluded while a live pair was in hand")
    }

    // MARK: - AID failure reporting (NocturneProvider)

    private var glucoseBody: String {
        #"{"data":[{"id":"g1","mgdl":120,"mills":1794702232223}],"pagination":{"limit":1,"offset":0}}"#
    }

    /// A tenant whose AID endpoints answer 403 from the first cycle has a working
    /// glucose grant that lacks the AID scope. That is actionable and must be said:
    /// the "no loop yet" guard used to silence it forever, because
    /// `RemoteGlucoseSource` is only set after a *successful* AID fetch.
    @MainActor
    func testAIDForbiddenFromTheFirstCycleIsReported() async {
        let transport = StubTransport()
        transport.enqueue(status: 200, body: glucoseBody)
        transport.enqueue(status: 403, body: "{}")
        let provider = Nocturne(
            baseURL: "https://tenant.example",
            tokenProvider: StubTokenProvider(token: accessToken),
            aidEnabled: true,
            transport: transport
        )

        await provider.fetch()

        XCTAssertEqual(provider.RemoteGlucoseSource, .null, "no AID snapshot was ever read")
        XCTAssertEqual(provider.issueKind, .credentials, "a missing AID scope is something the user can fix")
        XCTAssertEqual(provider.providerIssue, NocturneAPIError.forbidden.errorDescription)
        XCTAssertFalse(provider.getSafeGlucoseEntries().isEmpty, "the glucose reading is kept")
    }

    /// The one silent case: a tenant that has never had a loop, whose AID endpoint
    /// simply has nothing to offer.
    @MainActor
    func testAIDNotFoundWithNoLoopEverSeenStaysSilent() async {
        let transport = StubTransport()
        transport.enqueue(status: 200, body: glucoseBody)
        transport.enqueue(status: 404, body: "{}")
        let provider = Nocturne(
            baseURL: "https://tenant.example",
            tokenProvider: StubTokenProvider(token: accessToken),
            aidEnabled: true,
            transport: transport
        )

        await provider.fetch()

        XCTAssertEqual(provider.issueKind, .none)
        XCTAssertNil(provider.providerIssue)
        XCTAssertFalse(provider.getSafeGlucoseEntries().isEmpty)
    }

    /// A loop-bearing tenant with a persistently failing AID endpoint keeps one
    /// banner instead of flipping cleared→set around every await.
    @MainActor
    func testAIDIssueDoesNotFlickerBetweenCycles() async {
        let transport = StubTransport()
        for _ in 0..<2 {
            transport.enqueue(status: 200, body: glucoseBody)
            transport.enqueue(status: 500, body: "{}")
        }
        let provider = Nocturne(
            baseURL: "https://tenant.example",
            tokenProvider: StubTokenProvider(token: accessToken),
            aidEnabled: true,
            transport: transport
        )

        await provider.fetch()
        XCTAssertEqual(provider.issueKind, .transient, "a 500 on the AID endpoints is a recoverable outage")
        XCTAssertNotNil(provider.providerIssue)

        let recorder = IssueRecorder()
        let cancellable = provider.$providerIssue.sink { recorder.record($0) }
        defer { cancellable.cancel() }

        await provider.fetch()

        XCTAssertEqual(provider.issueKind, .transient, "a 500 on the AID endpoints is a recoverable outage")
        // The first emission is the value at subscription; nothing after it may be
        // `nil`, which would be the banner clearing before the AID stage re-set it.
        XCTAssertFalse(recorder.recorded.dropFirst().contains(where: { $0 == nil }),
                       "the banner cleared between cycles: \(recorder.recorded)")
    }
}

// MARK: - Fakes

/// A transport that answers from a queue and records what it was asked.
final class StubTransport: NocturneHTTPTransport, @unchecked Sendable {
    struct Reply {
        var status: Int
        var body: String
        var delay: Duration?
        var error: Error?
        /// When set, the delay ignores task cancellation. A response that is
        /// already on the wire arrives even though the caller cancelled, which is
        /// the case the generation guard exists for.
        var survivesCancellation: Bool = false
        /// When set, the reply is held until the test calls
        /// `releaseHeldResponses()`. Together with `survivesCancellation` this
        /// removes every timing budget from a "response lands after sign-out"
        /// test.
        var waitsRelease: Bool = false
    }

    private struct RequestWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var replies: [Reply] = []
    private var recordedRequests: [URLRequest] = []
    private var recordedPaths: [String] = []
    private var recordedBodies: [String] = []
    private var requestWaiters: [RequestWaiter] = []
    private let releaseGate = StubReleaseGate()

    func enqueue(status: Int = 200, body: String = "{}", delay: Duration? = nil, error: Error? = nil, survivesCancellation: Bool = false, waitsRelease: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        replies.append(Reply(status: status, body: body, delay: delay, error: error, survivesCancellation: survivesCancellation, waitsRelease: waitsRelease))
    }

    /// Lets every reply marked `waitsRelease` proceed. One-way, like a test gate.
    func releaseHeldResponses() {
        releaseGate.open()
    }

    /// Waits until the stub has taken at least `count` requests. Resumed from
    /// inside `take`, so there is no polling or sleeping budget.
    func waitForRequestCount(_ count: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if recordedRequests.count >= count {
                lock.unlock()
                continuation.resume()
                return
            }
            requestWaiters.append(RequestWaiter(count: count, continuation: continuation))
            lock.unlock()
        }
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.count
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedPaths
    }

    var bodies: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedBodies
    }

    func send(_ request: URLRequest) async throws -> NocturneHTTPResponse {
        let reply = take(request)
        guard let reply else {
            throw URLError(.badServerResponse)
        }
        if let delay = reply.delay {
            if reply.survivesCancellation {
                await Self.waitIgnoringCancellation(delay)
            } else {
                try await Task.sleep(for: delay)
            }
        }
        if reply.waitsRelease {
            await releaseGate.wait()
        }
        if let error = reply.error {
            throw error
        }
        return NocturneHTTPResponse(status: reply.status, data: Data(reply.body.utf8))
    }

    /// Sleeps without honouring task cancellation: `withCheckedContinuation` has
    /// no cancellation handler, so the request keeps waiting after the caller's
    /// task was cancelled and then delivers its response normally.
    private static func waitIgnoringCancellation(_ duration: Duration) async {
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                continuation.resume()
            }
        }
    }

    /// Kept synchronous so the lock is never held across an `await`. Waiters for a
    /// request count are resumed after the lock is released.
    private func take(_ request: URLRequest) -> Reply? {
        lock.lock()
        recordedRequests.append(request)
        recordedPaths.append(request.url?.path ?? "")
        recordedBodies.append(request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "")
        let reply = replies.isEmpty ? nil : replies.removeFirst()
        let ready = requestWaiters.filter { recordedRequests.count >= $0.count }
        requestWaiters.removeAll { recordedRequests.count >= $0.count }
        lock.unlock()
        for waiter in ready {
            waiter.continuation.resume()
        }
        return reply
    }
}

/// A one-way async gate: `wait()` suspends until `open()` runs, and `open()` stays
/// open. `withCheckedContinuation` has no cancellation handler, so a test can hold
/// a response across a `Task.cancel()` without a timing budget.
final class StubReleaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for continuation in pending {
            continuation.resume()
        }
    }
}

/// An in-memory `NocturneCredentialStoring`.
final class StubCredentialStore: NocturneCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var registrations: [String: NocturneClientRegistration] = [:]
    private var stored: [String: NocturneCredentials] = [:]
    private var saves = 0
    private var deletes = 0
    private var failsSaves = false

    /// Makes writes fail the way a locked keychain would, without touching what is
    /// already stored.
    func setFailsSaves(_ failing: Bool) {
        lock.lock()
        defer { lock.unlock() }
        failsSaves = failing
    }

    func seed(_ credentials: NocturneCredentials) {
        lock.lock()
        defer { lock.unlock() }
        stored[credentials.tenantURL] = credentials
    }

    var savedCredentials: NocturneCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return stored.values.first
    }

    var savedRegistration: NocturneClientRegistration? {
        lock.lock()
        defer { lock.unlock() }
        return registrations.values.first
    }

    var saveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return saves
    }

    var deleteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deletes
    }

    func registration(forTenant tenantURL: String) throws -> NocturneClientRegistration? {
        lock.lock()
        defer { lock.unlock() }
        return registrations[tenantURL]
    }

    func saveRegistration(_ registration: NocturneClientRegistration) throws {
        lock.lock()
        defer { lock.unlock() }
        registrations[registration.tenantURL] = registration
    }

    func credentials(forTenant tenantURL: String) throws -> NocturneCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return stored[tenantURL]
    }

    func saveCredentials(_ credentials: NocturneCredentials) throws {
        lock.lock()
        defer { lock.unlock() }
        if failsSaves {
            throw StubStoreError.writeFailed
        }
        saves += 1
        stored[credentials.tenantURL] = credentials
    }

    func deleteCredentials(forTenant tenantURL: String) throws {
        lock.lock()
        defer { lock.unlock() }
        deletes += 1
        stored.removeValue(forKey: tenantURL)
    }

    func deleteAllCredentials() throws {
        lock.lock()
        defer { lock.unlock() }
        deletes += 1
        stored.removeAll()
    }
}

/// Records the intervals the client asks to wait instead of actually sleeping.
final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []

    var intervals: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ seconds: TimeInterval) async throws {
        // `withLock` rather than lock/unlock: taking a plain `NSLock` in an async
        // function is unavailable in Swift 6 (and warns today).
        lock.withLock { recorded.append(seconds) }
    }
}
/// A credential-store failure a real keychain reports when it is locked.
enum StubStoreError: Error {
    case writeFailed
}

/// Hands out a fixed access token, enough to drive the provider's fetch cycle
/// against a scripted transport.
struct StubTokenProvider: NocturneTokenProvider, Sendable {
    let token: String

    func validAccessToken() async throws -> String { token }
}

/// Collects `providerIssue` emissions so a test can prove the banner never
/// flickers through `nil` between cycles.
final class IssueRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String?] = []

    func record(_ value: String?) {
        lock.withLock { values.append(value) }
    }

    var recorded: [String?] {
        lock.withLock { values }
    }
}
