import Foundation

@main
struct WidgetRefreshTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = WidgetStorage(directory: directory)
        let auth = ChatGPTAuthTokens(accessToken: "fake-token", accountId: "a", planType: "plus")
        let other = ChatGPTAuthTokens(accessToken: "other-token", accountId: "b", planType: "plus")

        func sync(_ auth: ChatGPTAuthTokens, manual: Bool, expected: Int?) throws {
            let status = try storage.syncAuth(auth, updatedAt: Date(), manual: manual)
            precondition(status == expected)
        }

        func readPaused(_ code: Int) -> CodexLimits {
            let result = CodexLimitsReader.read(storage: WidgetStorage(directory: directory)) { _ in
                fatalError("Polling resumed without a manual refresh")
            }
            precondition(result.authFailure?.status == code && result.authFailure?.isPaused == true && result.error == nil)
            return result
        }

        let defaultRetries = try storage.automaticRetries()
        precondition(!defaultRetries)
        try sync(auth, manual: false, expected: nil)
        let cold = CodexLimitsReader.read(storage: storage) { _ in
            throw CodexLimitsReader.serverFailure(["code": -32603, "data": ["statusCode": 403]])
        }
        precondition(cold.authFailure?.status == 403 && cold.updatedAt == nil && cold.primary == nil)
        try sync(auth, manual: false, expected: 403)
        precondition(readPaused(403).updatedAt == nil)

        try sync(auth, manual: true, expected: nil)
        let success = CodexLimitsReader.read(storage: storage) { _ in .placeholder }
        precondition(success.updatedAt != nil && success.authFailure?.status == nil)
        let cache = try String(contentsOf: storage.cacheURL, encoding: .utf8)
        precondition(!cache.contains(auth.accessToken))

        for message in ["HTTP 500", "request id 401", "status 4030", "HTTP 429"] {
            let result = CodexLimitsReader.read(storage: storage) { _ in
                throw CodexLimitsReader.serverFailure(["message": message])
            }
            precondition(result.error == message && result.authFailure?.status == nil)
        }

        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let result = CodexLimitsReader.read(storage: storage) { _ in
                let marker = directory.appendingPathComponent("called")
                try Data().write(to: marker, options: .withoutOverwriting)
                throw CodexLimitsReader.serverFailure(["message": "unexpected status 401 Unauthorized"])
            }
            precondition(result.authFailure?.status == 401 && result.updatedAt == success.updatedAt)
        }
        try sync(auth, manual: false, expected: 401)
        let paused = readPaused(401)
        precondition(paused.primary?.usedPercent == success.primary?.usedPercent)
        precondition(paused.secondary?.resetDate == success.secondary?.resetDate)
        precondition(paused.credits?.balance == success.credits?.balance && paused.plan == success.plan)

        try sync(other, manual: false, expected: 401)
        precondition(readPaused(401).updatedAt == nil)
        try sync(auth, manual: true, expected: nil)
        let denied = CodexLimitsReader.read(storage: storage) { _ in
            throw CodexLimitsReader.serverFailure(["message": "HTTP/2 403 Forbidden"])
        }
        precondition(denied.authFailure?.status == 403 && readPaused(403).updatedAt == success.updatedAt)
        try sync(auth, manual: true, expected: nil)
        let recovered = CodexLimitsReader.read(storage: storage) { _ in .placeholder }
        precondition(recovered.error == nil && recovered.authFailure?.status == nil && recovered.updatedAt != nil)
        try sync(auth, manual: true, expected: nil)
        // An existing pause is lifted by opting into retries, including after relaunch.
        let prior = CodexLimitsReader.read(storage: storage) { _ in throw WidgetError.authorization(401) }
        precondition(prior.authFailure?.isPaused == true)
        let previousCode = try storage.setAutomaticRetries(true)
        precondition(previousCode == 401)
        let reopened = WidgetStorage(directory: directory)
        let persisted = try reopened.automaticRetries()
        precondition(persisted)
        try sync(auth, manual: false, expected: nil)
        var requests = 0
        for code in [401, 403] {
            let failure = CodexLimitsReader.read(storage: reopened) { _ in
                requests += 1
                throw WidgetError.authorization(code)
            }
            precondition(failure.authFailure?.status == code && failure.authFailure?.isPaused == false)
            precondition(failure.updatedAt == recovered.updatedAt && failure.error == nil)
        }
        precondition(requests == 2)

        // Switching retries off after a failure must not require one more request.
        let disabledAt = try storage.setAutomaticRetries(false)
        precondition(disabledAt == 403 && readPaused(403).updatedAt == recovered.updatedAt)
        try sync(auth, manual: false, expected: 403)
        _ = try storage.setAutomaticRetries(true)
        let fresh = CodexLimitsReader.read(storage: reopened) { _ in .placeholder }
        precondition(fresh.authFailure == nil && fresh.error == nil)
        let cleared = try storage.setAutomaticRetries(false)
        precondition(cleared == nil)
        let next = CodexLimitsReader.read(storage: storage) { _ in throw WidgetError.authorization(401) }
        precondition(next.authFailure?.isPaused == true)
        try sync(auth, manual: true, expected: nil)
        let afterManual = try reopened.automaticRetries()
        precondition(!afterManual)
        print("Widget refresh tests passed")
    }
}
