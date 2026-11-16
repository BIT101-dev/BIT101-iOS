import ClientCore
import CoreTransferable
import Foundation
import MediaKit
import PhotosUI
import StorageCore
import SwiftUI
import TransportCore

/// 应用侧组合传输提示和诊断记录。
private struct AppHTTPClientObserver: HTTPClientObserving, Sendable {
    let warningCenter: NetworkMagicWarningCenter?
    let storage: LoginStorage
    let diagnostics: NetworkDiagnosticStore
    let requestID = UUID()
    var identity: SchoolSessionIdentity? = nil

    func forRequest() -> any HTTPClientObserving {
        AppHTTPClientObserver(
            warningCenter: warningCenter, storage: storage, diagnostics: diagnostics,
            identity: storage.schoolSessionIdentity)
    }

    func willSend(_ request: URLRequest) async throws {
        if let url = request.url, let warningCenter {
            _ = await warningCenter.consider(url: url)
        }
        guard identity == storage.schoolSessionIdentity else { throw CancellationError() }
    }

    func didFinish(
        request: URLRequest,
        finalRequest: URLRequest?,
        data: Data?,
        response: URLResponse?,
        error: Error?,
        elapsed: TimeInterval
    ) async {
        guard let identity else { return }
        await diagnostics.record(
            owner: identity, id: requestID, request: request, finalRequest: finalRequest,
            data: data, response: response, error: error, elapsed: elapsed
        )
    }
}

extension HTTPClient {
    static func makeDefaultNetworkWarningCenter(isolated: Bool) -> NetworkMagicWarningCenter? {
        isolated ? nil : .shared
    }

    #if DEBUG
    static let defaultNetworkWarningCenter: NetworkMagicWarningCenter? =
        makeDefaultNetworkWarningCenter(
            isolated: AppFileDirectories.isRunningIsolatedUnitTest
                || (AppFileDirectories.isRunningUITest
                    && !AppUITestBootstrap.usesProductionComposition)
        )
    #else
    static let defaultNetworkWarningCenter: NetworkMagicWarningCenter? =
        makeDefaultNetworkWarningCenter(isolated: false)
    #endif

    static var appObserver: any HTTPClientObserving & Sendable {
        AppHTTPClientObserver(
            warningCenter: defaultNetworkWarningCenter,
            storage: AppAccountSession.storage, diagnostics: .shared)
    }

    init(
        transport: any HTTPTransport,
        networkWarningCenter: NetworkMagicWarningCenter? = HTTPClient.defaultNetworkWarningCenter,
        storage: LoginStorage = AppAccountSession.storage,
        diagnostics: NetworkDiagnosticStore? = nil
    ) {
        let selectedDiagnostics =
            diagnostics
            ?? (storage === AppAccountSession.storage
                ? .shared
                : NetworkDiagnosticStore(currentIdentity: { storage.schoolSessionIdentity }))
        self.init(
            transport: Self.appTransport(transport),
            observer: AppHTTPClientObserver(
                warningCenter: networkWarningCenter, storage: storage,
                diagnostics: selectedDiagnostics))
    }

    private static func appTransport(_ production: any HTTPTransport) -> any HTTPTransport {
        #if DEBUG
        if AppFileDirectories.isRunningUITest { return UITestHTTPTransport() }
        #endif
        return production
    }

    static let community = HTTPClient(transport: NetworkSessionPool.community)
    static let shared = HTTPClient(transport: NetworkSessionPool.shared)
}

final class SchoolCookieTransport: HTTPTransport {
    private let state: TeachingCenterSessionState
    private let make: (HTTPCookieStorage) -> any HTTPTransport
    private var selectedCookies: HTTPCookieStorage?
    private var selectedClient: HTTPClient?

    init(
        state: TeachingCenterSessionState, make: @escaping (HTTPCookieStorage) -> any HTTPTransport
    ) {
        self.state = state
        self.make = make
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request, maximumBytes: nil)
    }

    func data(for request: URLRequest, maximumBytes: Int?) async throws -> (Data, URLResponse) {
        let cookies = state.cookieStorage
        if selectedCookies !== cookies {
            selectedCookies = cookies
            selectedClient = HTTPClient(transport: make(cookies), observer: nil)
        }
        guard let client = selectedClient else { throw HTTPClientError.invalidResponse }
        let response = try await client.send(
            request, accepting: 100..<600, maximumBytes: maximumBytes)
        return (response.data, response.response)
    }
}

enum NetworkSessionPool {
    static func make(
        configuration: URLSessionConfiguration, followsRedirects: Bool = true,
        productionPolicy: Bool = false
    ) -> any HTTPTransport {
        configuration.timeoutIntervalForResource = min(configuration.timeoutIntervalForResource, 90)
        #if DEBUG
        if AppFileDirectories.isRunningNetworkSmoke, !productionPolicy {
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            return UncachedHTTPTransport(
                base: URLSessionTransport.make(
                    configuration: configuration, followsRedirects: followsRedirects,
                    storesResponsesOnDisk: false))
        }
        #endif
        let transport = URLSessionTransport.make(
            configuration: configuration, followsRedirects: followsRedirects,
            storesResponsesOnDisk: false)
        #if DEBUG
        if AppFileDirectories.isRunningIsolatedUnitTest {
            return AutomatedTestHTTPTransport(base: transport)
        }
        #endif
        return transport
    }

    static let productionCommunity = communityTransport(productionPolicy: true)
    static let productionSchoolCAS = schoolCASTransport(
        state: AppSchoolSession.teachingCenter, followsRedirects: true, productionPolicy: true)
    static let productionSchoolCASManualRedirects = schoolCASTransport(
        state: AppSchoolSession.teachingCenter, followsRedirects: false, productionPolicy: true)
    static let productionTeachingCenter = teachingCenter(
        state: AppSchoolSession.teachingCenter, productionPolicy: true)

    static let shared: any HTTPTransport = {
        let configuration = URLSessionConfiguration.default
        return make(configuration: configuration)
    }()

    static let appLinkAssociation = make(configuration: .ephemeral, followsRedirects: false)

    /// 社区服务共享连接池与内存响应缓存；认证请求由会话快照提供凭据。
    static let community = communityTransport(productionPolicy: false)

    private static func communityTransport(productionPolicy: Bool) -> any HTTPTransport {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieAcceptPolicy = .always
        return make(configuration: configuration, productionPolicy: productionPolicy)
    }

    static let scoreAuthentication = scoreAuthTransport(state: AppSchoolSession.teachingCenter)

    static func scoreAuthTransport(
        state: TeachingCenterSessionState, productionPolicy: Bool = false
    ) -> any HTTPTransport {
        SchoolCookieTransport(state: state) { cookies in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = cookies
            configuration.timeoutIntervalForRequest = 25
            configuration.timeoutIntervalForResource = 90
            configuration.waitsForConnectivity = true
            return make(configuration: configuration, productionPolicy: productionPolicy)
        }
    }

    /// 可信成绩单图片使用内存态 ephemeral 会话，并与共享磁盘缓存隔离。
    static let sensitiveDownloads: any HTTPTransport = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 90
        configuration.waitsForConnectivity = true
        return make(configuration: configuration)
    }()

    static let schoolCAS = schoolCASTransport(followsRedirects: true)
    static let schoolCASManualRedirects = schoolCASTransport(followsRedirects: false)

    private static func schoolCASTransport(followsRedirects: Bool) -> any HTTPTransport {
        schoolCASTransport(
            state: AppSchoolSession.teachingCenter, followsRedirects: followsRedirects)
    }

    static func schoolCASTransport(
        state: TeachingCenterSessionState, followsRedirects: Bool, productionPolicy: Bool = false
    ) -> any HTTPTransport {
        SchoolCookieTransport(state: state) { cookies in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieAcceptPolicy = .always
            configuration.httpCookieStorage = cookies
            configuration.httpAdditionalHeaders = ["User-Agent": BIT101APIClient.browserUserAgent]
            return make(
                configuration: configuration, followsRedirects: followsRedirects,
                productionPolicy: productionPolicy)
        }
    }

    static func teachingCenter(state: TeachingCenterSessionState, productionPolicy: Bool = false)
        -> any HTTPTransport
    {
        SchoolCookieTransport(state: state) {
            teachingCenter(cookieStorage: $0, productionPolicy: productionPolicy)
        }
    }

    static func teachingCenter(cookieStorage: HTTPCookieStorage, productionPolicy: Bool = false)
        -> any HTTPTransport
    {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .always
        configuration.httpCookieStorage = cookieStorage
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return make(configuration: configuration, productionPolicy: productionPolicy)
    }
}

#if DEBUG
private struct AutomatedTestHTTPTransport: HTTPTransport {
    let base: any HTTPTransport
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request, maximumBytes: nil)
    }
    func data(for request: URLRequest, maximumBytes: Int?) async throws -> (Data, URLResponse) {
        guard let host = request.url?.host?.lowercased(),
            ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        else { throw URLError(.notConnectedToInternet) }
        let result = try await HTTPClient(transport: base, observer: nil).send(
            request, accepting: 100..<600, maximumBytes: maximumBytes)
        return (result.data, result.response)
    }
}
#endif

enum AppNetworkPath {
    static func makeState(isolated: Bool) -> NetworkPathState {
        isolated
            ? NetworkPathState(snapshot: NetworkPathSnapshot(status: .connected))
            : NetworkPathState()
    }

    #if DEBUG
    static let state: NetworkPathState = makeState(
        isolated: AppFileDirectories.isRunningIsolatedUnitTest
            || AppFileDirectories.isRunningUITest)
    #else
    static let state: NetworkPathState = makeState(isolated: false)
    #endif
}

nonisolated struct PickedImageData: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            Self(data: try await readFile(at: received.file, using: AppFileSystem.files))
        }
    }
    @concurrent static func readFile(at url: URL, using files: any AppFileService) async throws
        -> Data
    {
        try Task.checkCancellation()
        let data: Data
        do {
            data = try files.readData(
                at: url, maximumBytes: RemoteImageResourceLimits.maximumEncodedBytes)
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            throw ImportError.tooLarge
        }
        try Task.checkCancellation()
        return data
    }
    nonisolated enum ImportError: LocalizedError {
        case tooLarge
        var errorDescription: String? { "图片过大，请选择较小的图片。" }
    }
}

/// 媒体缓存与下载在应用入口共用同一配置。
enum AppMedia {
    private static let previewStorage = MediaPreviewStorage(files: AppFileDirectories.files)
    static let environment = makeEnvironment(
        previewStorage: previewStorage, networkPath: AppNetworkPath.state)
    static func makeEnvironment(
        files: (any AppFileService)? = nil,
        previewStorage: MediaPreviewStorage,
        defaults: UserDefaults = AppFileDirectories.defaults,
        loadPickedImage: @escaping @Sendable (PhotosPickerItem) async throws -> Data? = {
            #if DEBUG
            if AppFileDirectories.isRunningUITest,
                AppUITestBootstrap.environment["BIT101_UI_TEST_IMAGE_IMPORT_HOLD"] == "1"
            {
                await AppUITestBootstrap.holdRequest("image-import")
            }
            #endif
            return try await $0.loadTransferable(type: PickedImageData.self)?.data
        },
        imageHTTPClient: HTTPClient = .community,
        avatarHTTPClient: HTTPClient = .shared,
        networkPath: NetworkPathState? = nil
    ) -> MediaEnvironment {
        MediaEnvironment(
            files: files, previewStorage: previewStorage, defaults: defaults,
            loadPickedImage: loadPickedImage, imageHTTPClient: imageHTTPClient,
            avatarHTTPClient: avatarHTTPClient, networkPath: networkPath)
    }
}

/// 学校会话的生产实例在应用组合入口选择。
enum AppSchoolSession {
    static let teachingCenter = isolatedState()

    static func isolatedState() -> TeachingCenterSessionState {
        TeachingCenterSessionState(cookieStorage: makeCookieStorage())
    }

    static func clearSchoolCookies(
        _ reason: SchoolCookieResetReason = .identityChanged,
        state: TeachingCenterSessionState = teachingCenter
    ) {
        state.clearSchoolCookies()
        state.replaceCookieStorage(
            with: makeCookieStorage(), preservingAuthentication: reason == .passwordChanged)
    }

    private static func makeCookieStorage() -> HTTPCookieStorage {
        guard let storage = URLSessionConfiguration.ephemeral.httpCookieStorage else {
            preconditionFailure("School sessions require an ephemeral cookie container")
        }
        return storage
    }
}
