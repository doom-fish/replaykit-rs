import Foundation

// MARK: - Status codes

let RK_OK: Int32 = 0
let RK_INVALID_ARGUMENT: Int32 = -1
let RK_TIMED_OUT: Int32 = -2
let RK_NOT_SUPPORTED: Int32 = -3
let RK_FRAMEWORK_ERROR: Int32 = -4
let RK_MAIN_THREAD_REQUIRED: Int32 = -5
let RK_UNKNOWN: Int32 = -99

// MARK: - C-string helpers

@inline(__always)
func rkCString(_ string: String) -> UnsafeMutablePointer<CChar>? {
    string.withCString { strdup($0) }
}

@_cdecl("rk_string_free")
public func rk_string_free(_ ptr: UnsafeMutablePointer<CChar>?) {
    free(ptr)
}

// MARK: - Raw-pointer retain / release / borrow helpers

public typealias RKContextCallback = @convention(c) (UnsafeMutableRawPointer?) -> Void

@inline(__always)
func rk_retain<T: AnyObject>(_ object: T) -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(object).toOpaque()
}

@inline(__always)
func rk_borrow<T: AnyObject>(_ ptr: UnsafeMutableRawPointer, as _: T.Type = T.self) -> T {
    Unmanaged<T>.fromOpaque(ptr).takeUnretainedValue()
}

@inline(__always)
func rk_release(_ ptr: UnsafeMutableRawPointer) {
    Unmanaged<AnyObject>.fromOpaque(ptr).release()
}

@_cdecl("rk_object_retain")
public func rk_object_retain(_ ptr: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
    Unmanaged<AnyObject>.fromOpaque(ptr).retain().toOpaque()
}

@_cdecl("rk_object_release")
public func rk_object_release(_ ptr: UnsafeMutableRawPointer) {
    rk_release(ptr)
}

@_cdecl("rk_object_release_on_main_thread")
public func rk_object_release_on_main_thread(_ ptr: UnsafeMutableRawPointer) {
    let object = Unmanaged<AnyObject>.fromOpaque(ptr)
    rkOnMainThread { object.release() }
}

func rkOnMainThread(_ body: @escaping () -> Void) {
    if Thread.isMainThread {
        body()
    } else {
        DispatchQueue.main.async(execute: body)
    }
}

@_cdecl("rk_object_class_name")
public func rk_object_class_name(_ ptr: UnsafeMutableRawPointer) -> UnsafeMutablePointer<CChar>? {
    let object = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
    return rkCString(NSStringFromClass(type(of: object)))
}

// MARK: - Error helpers

enum RKBridgeError: Error, CustomStringConvertible {
    case invalidArgument(String)
    case timedOut(String)
    case notSupported(String)
    case mainThreadRequired(String)
    case unknown(String)

    var statusCode: Int32 {
        switch self {
        case .invalidArgument: return RK_INVALID_ARGUMENT
        case .timedOut: return RK_TIMED_OUT
        case .notSupported: return RK_NOT_SUPPORTED
        case .mainThreadRequired: return RK_MAIN_THREAD_REQUIRED
        case .unknown: return RK_UNKNOWN
        }
    }

    var description: String {
        switch self {
        case .invalidArgument(let msg),
             .timedOut(let msg),
             .notSupported(let msg),
             .mainThreadRequired(let msg),
             .unknown(let msg):
            return msg
        }
    }
}

struct RKFrameworkErrorPayload: Encodable {
    let kind = "framework"
    let domain: String
    let code: Int
    let localizedDescription: String
}

func rkStatus(for error: Error) -> Int32 {
    if let bridgeError = error as? RKBridgeError {
        return bridgeError.statusCode
    }
    return RK_FRAMEWORK_ERROR
}

func rkEncodeJSON<T: Encodable>(_ value: T) throws -> String {
    let data = try JSONEncoder().encode(value)
    guard let string = String(data: data, encoding: .utf8) else {
        throw RKBridgeError.unknown("failed to encode JSON as UTF-8")
    }
    return string
}

func rkErrorMessage(_ error: Error) -> String {
    if let bridgeError = error as? RKBridgeError {
        return bridgeError.description
    }
    let nsError = error as NSError
    let payload = RKFrameworkErrorPayload(
        domain: nsError.domain,
        code: nsError.code,
        localizedDescription: nsError.localizedDescription
    )
    return (try? rkEncodeJSON(payload)) ?? nsError.localizedDescription
}

func rkOwnedErrorCString(_ error: Error) -> UnsafeMutablePointer<CChar>? {
    rkCString(rkErrorMessage(error))
}

func rkPopulateError(
    _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
    with error: Error
) {
    outError?.pointee = rkOwnedErrorCString(error)
}

@discardableResult
func rkReturnBridgeError(
    _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
    _ error: RKBridgeError
) -> Int32 {
    rkPopulateError(outError, with: error)
    return error.statusCode
}

func rkRequireMainThread(
    _ operation: String,
    _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
) -> Bool {
    guard Thread.isMainThread else {
        rkReturnBridgeError(outError, .mainThreadRequired("\(operation) requires the main thread"))
        return false
    }
    return true
}

// MARK: - JSON helpers

func rkJSONCompatibleObject(_ value: Any) -> Any {
    switch value {
    case let string as String:
        return string
    case let number as NSNumber:
        return number
    case let url as URL:
        return url.absoluteString
    case let data as Data:
        return data.base64EncodedString()
    case let date as Date:
        return ISO8601DateFormatter().string(from: date)
    case let array as [Any]:
        return array.map(rkJSONCompatibleObject)
    case let set as NSSet:
        return set.allObjects.map(rkJSONCompatibleObject)
    case let dict as [AnyHashable: Any]:
        var mapped: [String: Any] = [:]
        for (key, value) in dict {
            mapped[String(describing: key)] = rkJSONCompatibleObject(value)
        }
        return mapped
    case let dict as NSDictionary:
        var mapped: [String: Any] = [:]
        dict.forEach { key, value in
            mapped[String(describing: key)] = rkJSONCompatibleObject(value)
        }
        return mapped
    case is NSNull:
        return NSNull()
    default:
        return String(describing: value)
    }
}

func rkJSONString(fromJSONObject object: Any) -> String? {
    guard JSONSerialization.isValidJSONObject(object) else {
        return nil
    }
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        return nil
    }
    return String(data: data, encoding: .utf8)
}

func rkServiceInfoJSON(_ serviceInfo: Any?) -> String? {
    guard let serviceInfo else { return nil }
    return rkJSONString(fromJSONObject: rkJSONCompatibleObject(serviceInfo))
}

func rkFileURL(from pathCString: UnsafePointer<CChar>?) throws -> URL {
    guard let pathCString else {
        throw RKBridgeError.invalidArgument("missing file-system path")
    }
    return URL(fileURLWithPath: String(cString: pathCString))
}

func rkURL(from cString: UnsafePointer<CChar>?, context: String) throws -> URL {
    guard let cString else {
        throw RKBridgeError.invalidArgument("missing \(context)")
    }
    let string = String(cString: cString)
    guard let url = URL(string: string) else {
        throw RKBridgeError.invalidArgument("invalid \(context): \(string)")
    }
    return url
}

func rkNSCodingObject(fromJSONValue value: Any, context: String) throws -> NSObject & NSCoding {
    switch value {
    case let string as String:
        return NSString(string: string)
    case let number as NSNumber:
        return number
    case let array as [Any]:
        let bridged = try array.map { try rkNSCodingObject(fromJSONValue: $0, context: context) }
        return NSArray(array: bridged)
    case let dict as [String: Any]:
        let bridged = try dict.map { key, value in
            (key, try rkNSCodingObject(fromJSONValue: value, context: context))
        }
        return NSDictionary(dictionary: Dictionary(uniqueKeysWithValues: bridged))
    case is NSNull:
        return NSNull()
    default:
        throw RKBridgeError.invalidArgument("\(context) contains unsupported JSON value: \(value)")
    }
}

func rkDictionaryFromJSON(
    _ jsonCString: UnsafePointer<CChar>?,
    context: String
) throws -> [String: NSObject & NSCoding]? {
    guard let jsonCString else { return nil }
    let data = Data(String(cString: jsonCString).utf8)
    let object = try JSONSerialization.jsonObject(with: data)
    guard let dict = object as? [String: Any] else {
        throw RKBridgeError.invalidArgument("\(context) must encode a JSON object")
    }
    var result: [String: NSObject & NSCoding] = [:]
    for (key, value) in dict {
        result[key] = try rkNSCodingObject(fromJSONValue: value, context: context)
    }
    return result
}

private final class RKBlockingCall<T>: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private let onAbandon: (() -> Void)?
    private let onLateOutcome: ((Result<T, Error>) -> Void)?
    private var outcome: Result<T, Error>?
    private var finished = false
    private var abandoned = false

    init(onAbandon: (() -> Void)?, onLateOutcome: ((Result<T, Error>) -> Void)?) {
        self.onAbandon = onAbandon
        self.onLateOutcome = onLateOutcome
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        guard !abandoned else {
            lock.unlock()
            onLateOutcome?(result)
            return
        }
        outcome = result
        lock.unlock()
        semaphore.signal()
    }

    func wait(timeoutSeconds: Int) -> Result<T, Error>? {
        _ = semaphore.wait(timeout: .now() + .seconds(timeoutSeconds))
        lock.lock()
        defer { lock.unlock() }
        if outcome == nil {
            abandoned = true
            onAbandon?()
        }
        return outcome
    }
}

func rkVoidResult(_ error: Error?) -> Result<Void, Error> {
    error.map { .failure($0) } ?? .success(())
}

func rkBlockOnCompletion<T>(
    timeoutSeconds: Int = 30,
    start: @escaping (@escaping (Result<T, Error>) -> Void) -> Void,
    onAbandon: (() -> Void)? = nil,
    onLateOutcome: ((Result<T, Error>) -> Void)? = nil,
    onSuccess: (T) -> Void = { _ in },
    onError: (Error) -> Void
) -> Int32 {
    let call = RKBlockingCall<T>(onAbandon: onAbandon, onLateOutcome: onLateOutcome)
    let queue = DispatchQueue.global()
    queue.async {
        start { result in
            queue.async {
                withExtendedLifetime(start) {
                    call.finish(result)
                }
            }
        }
    }

    guard let outcome = call.wait(timeoutSeconds: timeoutSeconds) else {
        onError(RKBridgeError.timedOut("ReplayKit operation timed out after \(timeoutSeconds) seconds"))
        return RK_TIMED_OUT
    }

    switch outcome {
    case .success(let value):
        onSuccess(value)
        return RK_OK
    case .failure(let error):
        onError(error)
        return rkStatus(for: error)
    }
}
