import Foundation
import XCTest
@testable import Umbra

final class IDETelemetryExceptionsTests: XCTestCase {
    func testASymbolLineBecomesAFrame() throws {
        let frame = try XCTUnwrap(IDETelemetryExceptions.frame(
            fromSymbolLine: "3   Umbra                               0x0000000100a1b2c4 someFunction + 180"
        ))
        XCTAssertEqual(frame.function, "someFunction")
        XCTAssertEqual(frame.module, "Umbra")
        XCTAssertTrue(frame.inApp)
        XCTAssertTrue(frame.resolved)
    }

    func testAnUnknownSymbolKeepsItsModuleAndAddress() throws {
        let frame = try XCTUnwrap(IDETelemetryExceptions.frame(fromSymbolLine: "0   libsystem_kernel.dylib   0x00000001 ??? + 0"))
        XCTAssertFalse(frame.resolved)
        XCTAssertFalse(frame.inApp)
        XCTAssertEqual(frame.function, "libsystem_kernel.dylib 0x00000001")
    }

    func testFramesAreInnermostLastAndSkipTheReporter() {
        let frames = IDETelemetryExceptions.frames(fromCallStackSymbols: [
            "0   Umbra   0x1 reporter + 1",
            "1   Umbra   0x2 inner + 1",
            "2   AppKit  0x3 outer + 1",
        ], dropping: 1)
        XCTAssertEqual(frames.map(\.function), ["outer", "inner"])
    }

    func testMetricKitTreeFollowsTheAttributedThread() throws {
        let tree: [String: Any] = [
            "callStackPerThread": true,
            "callStacks": [
                ["threadAttributed": false, "callStackRootFrames": [["binaryName": "Other", "offsetIntoBinaryTextSegment": 1]]],
                [
                    "threadAttributed": true,
                    "callStackRootFrames": [[
                        "binaryName": "Umbra", "offsetIntoBinaryTextSegment": 255, "address": 4096,
                        "subFrames": [["binaryName": "AppKit", "offsetIntoBinaryTextSegment": 16]],
                    ]],
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: tree)
        let frames = IDETelemetryExceptions.frames(fromMetricKitCallStackTree: data)
        XCTAssertEqual(frames.map(\.function), ["AppKit + 0x10", "Umbra + 0xff"])
        XCTAssertEqual(frames.last?.inApp, true)
        XCTAssertEqual(frames.last?.resolved, false)
    }

    func testExceptionPropertiesFollowPostHogsShape() throws {
        let properties = IDETelemetryExceptions.properties(
            type: "SIGSEGV", value: "Umbra crashed",
            frames: [IDETelemetryFrame(function: "f", module: "Umbra", inApp: true, resolved: true)],
            handled: false, level: .fatal, source: "MetricKit"
        )
        XCTAssertEqual(properties["$exception_level"], "fatal")
        let exception = try XCTUnwrap(properties["$exception_list"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(exception["type"], "SIGSEGV")
        XCTAssertEqual(exception["mechanism"]?.objectValue?["handled"], false)
        let stacktrace = try XCTUnwrap(exception["stacktrace"]?.objectValue)
        XCTAssertEqual(stacktrace["type"], "raw")
        let frame = try XCTUnwrap(stacktrace["frames"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(frame["platform"], "custom")
        XCTAssertEqual(frame["lang"], "swift")
        XCTAssertEqual(frame["in_app"], true)
    }

    func testSignalNames() {
        XCTAssertEqual(IDETelemetryExceptions.signalName(11), "SIGSEGV")
        XCTAssertEqual(IDETelemetryExceptions.signalName(99), "signal 99")
    }

    func testTheCrashStoreKeepsTheNewestFiveAndDeletesWhatItReturns() {
        let store = IDECrashReportStore(directory: TelemetryTestSupport.temporaryDirectory())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        for index in 0..<7 {
            store.write(IDEPendingCrash(
                type: "T\(index)", value: "", frames: [],
                date: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)), appVersion: "1", source: "NSException"
            ))
        }
        XCTAssertEqual(store.count, IDECrashReportStore.capacity)
        XCTAssertEqual(store.takeAll().map(\.type), ["T2", "T3", "T4", "T5", "T6"])
        XCTAssertEqual(store.count, 0)
    }
}
