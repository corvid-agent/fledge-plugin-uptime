import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Helpers

func normalizeURL(_ raw: String) -> String {
    if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
        return raw
    }
    return "https://\(raw)"
}

func padRight(_ s: String, _ width: Int) -> String {
    if s.count >= width { return s }
    return s + String(repeating: " ", count: width - s.count)
}

func printUsage() {
    let usage = """
    fledge-plugin-uptime — Check HTTP endpoint availability and response times

    USAGE:
      fledge uptime check <URL> [--expect <STATUS_CODE>]
      fledge uptime multi <URL1> <URL2> [URL3...]
      fledge uptime headers <URL>

    COMMANDS:
      check    Check if a URL is up and measure response time
      multi    Check multiple URLs at once
      headers  Show response headers for a URL

    OPTIONS:
      --expect <CODE>  Expected HTTP status code (default: any 2xx)
      --help, -h       Show this help message
    """
    print(usage)
}

struct CheckResult {
    let url: String
    let statusCode: Int?
    let responseTimeMs: Int?
    let error: String?

    var statusIcon: String {
        guard let code = statusCode else { return "❌" }
        switch code {
        case 200..<300: return "✅"
        case 300..<400: return "⚠️"
        default: return "❌"
        }
    }
}

func makeSession(timeout: TimeInterval) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = timeout
    // Use a dedicated delegate queue so completion handlers don't contend
    // with the calling thread's semaphore.wait().
    let delegateQueue = OperationQueue()
    delegateQueue.name = "uptime-session"
    delegateQueue.maxConcurrentOperationCount = 8
    return URLSession(configuration: config, delegate: nil, delegateQueue: delegateQueue)
}

func checkURLSync(_ urlString: String, timeout: TimeInterval = 10.0, session: URLSession) -> CheckResult {
    let normalized = normalizeURL(urlString)
    guard let url = URL(string: normalized) else {
        return CheckResult(url: normalized, statusCode: nil, responseTimeMs: nil, error: "Invalid URL")
    }

    let start = Date()

    // Try HEAD first, fall back to GET
    for method in ["HEAD", "GET"] {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout

        let sem = DispatchSemaphore(value: 0)
        var resultData: CheckResult?

        let task = session.dataTask(with: request) { _, response, error in
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            if let error = error {
                if method == "GET" {
                    resultData = CheckResult(url: normalized, statusCode: nil, responseTimeMs: elapsed, error: describeError(error))
                }
                // For HEAD, leave resultData nil to signal fallthrough to GET
            } else if let httpResponse = response as? HTTPURLResponse {
                resultData = CheckResult(url: normalized, statusCode: httpResponse.statusCode, responseTimeMs: elapsed, error: nil)
            }
            sem.signal()
        }
        task.resume()
        sem.wait()

        if let result = resultData {
            return result
        }
        // HEAD failed without a result, try GET
    }

    return CheckResult(url: normalized, statusCode: nil, responseTimeMs: nil, error: "Request failed")
}

func describeError(_ error: Error) -> String {
    let nsError = error as NSError
    switch nsError.code {
    case NSURLErrorTimedOut:
        return "Timeout (exceeded 10s)"
    case NSURLErrorCannotFindHost:
        return "Cannot resolve host"
    case NSURLErrorCannotConnectToHost:
        return "Cannot connect to host"
    case NSURLErrorNetworkConnectionLost:
        return "Connection lost"
    case NSURLErrorNotConnectedToInternet:
        return "No internet connection"
    case NSURLErrorSecureConnectionFailed:
        return "SSL/TLS connection failed"
    default:
        return error.localizedDescription
    }
}

func fetchHeadersSync(_ urlString: String, timeout: TimeInterval = 10.0, session: URLSession) -> (headers: [(String, String)]?, error: String?) {
    let normalized = normalizeURL(urlString)
    guard let url = URL(string: normalized) else {
        return (nil, "Invalid URL")
    }

    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.timeoutInterval = timeout

    let sem = DispatchSemaphore(value: 0)
    var resultHeaders: [(String, String)]?
    var resultError: String?

    let task = session.dataTask(with: request) { _, response, taskError in
        if let taskError = taskError {
            resultError = describeError(taskError)
        } else if let httpResponse = response as? HTTPURLResponse {
            resultHeaders = httpResponse.allHeaderFields.compactMap { key, value -> (String, String)? in
                guard let k = key as? String, let v = value as? String else { return nil }
                return (k, v)
            }.sorted { $0.0.lowercased() < $1.0.lowercased() }
        } else {
            resultError = "Unexpected response type"
        }
        sem.signal()
    }
    task.resume()
    sem.wait()

    return (resultHeaders, resultError)
}

// MARK: - Commands

func commandCheck(args: [String], session: URLSession) -> Int32 {
    guard !args.isEmpty else {
        print("Error: URL required")
        print("Usage: fledge uptime check <URL> [--expect <STATUS_CODE>]")
        return 1
    }

    let url = args[0]
    var expectedCode: Int? = nil

    // Parse --expect flag
    if let expectIdx = args.firstIndex(of: "--expect") {
        if expectIdx + 1 < args.count, let code = Int(args[expectIdx + 1]) {
            expectedCode = code
        } else {
            print("Error: --expect requires a numeric status code")
            return 1
        }
    }

    let result = checkURLSync(url, session: session)

    if let error = result.error {
        print("❌ \(result.url)")
        print("   Error: \(error)")
        if let ms = result.responseTimeMs {
            print("   Time:  \(ms)ms")
        }
        return 1
    }

    guard let statusCode = result.statusCode, let ms = result.responseTimeMs else {
        print("❌ \(result.url) — Unknown error")
        return 1
    }

    // Determine pass/fail
    let passed: Bool
    if let expected = expectedCode {
        passed = statusCode == expected
    } else {
        passed = statusCode >= 200 && statusCode < 300
    }

    let icon = passed ? "✅" : "❌"
    print("\(icon) \(result.url)")
    print("   Status: \(statusCode)")
    print("   Time:   \(ms)ms")

    if let expected = expectedCode, !passed {
        print("   Expected: \(expected)")
    }

    return passed ? 0 : 1
}

func commandMulti(args: [String], session: URLSession) -> Int32 {
    guard !args.isEmpty else {
        print("Error: At least one URL required")
        print("Usage: fledge uptime multi <URL1> <URL2> [URL3...]")
        return 1
    }

    // Check all URLs sequentially
    var results: [CheckResult] = []
    for url in args {
        let result = checkURLSync(url, session: session)
        results.append(result)
    }

    // Calculate column widths
    let urlWidth = max(results.map { $0.url.count }.max() ?? 3, 3)

    // Print header
    print("\(padRight("ST", 4)) \(padRight("URL", urlWidth))  \(padRight("STATUS", 6))  TIME")
    print(String(repeating: "─", count: urlWidth + 24))

    // Print results
    var anyFailed = false
    for result in results {
        if let error = result.error {
            print("\(padRight(result.statusIcon, 4)) \(padRight(result.url, urlWidth))  \(padRight("ERR", 6))  \(error)")
            anyFailed = true
        } else if let code = result.statusCode, let ms = result.responseTimeMs {
            print("\(padRight(result.statusIcon, 4)) \(padRight(result.url, urlWidth))  \(padRight("\(code)", 6))  \(ms)ms")
            if code >= 400 {
                anyFailed = true
            }
        }
    }

    // Summary
    let upCount = results.filter { $0.statusCode != nil && $0.statusCode! >= 200 && $0.statusCode! < 400 }.count
    print("\n\(upCount)/\(results.count) endpoints up")

    return anyFailed ? 1 : 0
}

func commandHeaders(args: [String], session: URLSession) -> Int32 {
    guard let url = args.first else {
        print("Error: URL required")
        print("Usage: fledge uptime headers <URL>")
        return 1
    }

    let normalized = normalizeURL(url)
    print("Headers for \(normalized)\n")

    let (headers, error) = fetchHeadersSync(url, session: session)

    if let error = error {
        print("Error: \(error)")
        return 1
    }

    guard let headers = headers else {
        print("Error: No headers received")
        return 1
    }

    let keyWidth = max(headers.map { $0.0.count }.max() ?? 0, 0)
    for (key, value) in headers {
        print("  \(padRight(key, keyWidth)) : \(value)")
    }
    return 0
}

// MARK: - Main

let cliArgs = Array(CommandLine.arguments.dropFirst())

guard let command = cliArgs.first else {
    printUsage()
    exit(0)
}

let commandArgs = Array(cliArgs.dropFirst())
let session = makeSession(timeout: 10.0)
let exitCode: Int32

switch command {
case "check":
    exitCode = commandCheck(args: commandArgs, session: session)
case "multi":
    exitCode = commandMulti(args: commandArgs, session: session)
case "headers":
    exitCode = commandHeaders(args: commandArgs, session: session)
case "--help", "-h", "help":
    printUsage()
    exitCode = 0
default:
    print("Unknown command: \(command)")
    printUsage()
    exitCode = 1
}

exit(exitCode)
