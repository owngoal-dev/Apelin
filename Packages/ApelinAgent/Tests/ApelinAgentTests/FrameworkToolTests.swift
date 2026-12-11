@testable import ApelinAgentWorker
import Foundation
import KWWKAI
import Testing

@Suite("SDK framework tools")
struct FrameworkToolTests {
    let base: URL, sdkURL: URL, tools: FrameworkTools

    init() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("apelin-framework-tests-\(UUID().uuidString)", isDirectory: true)
        let sdkURL = base.appendingPathComponent("iPhoneOS.sdk", isDirectory: true)
        self.sdkURL = sdkURL
        func write(_ relative: String, _ content: String) throws {
            let url = sdkURL.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        try write("System/Library/Frameworks/Vision.framework/Vision.tbd", Self.visionStub)
        try write("System/Library/Frameworks/Vision.framework/Headers/VNObservation.h", Self.observationHeader)
        try write("System/Library/Frameworks/Vision.framework/Headers/VNRequest.h", Self.requestHeader)
        try write("System/Library/Frameworks/UIKit.framework/UIKit.tbd", Self.stub(for: "Frameworks/UIKit"))
        try write("System/Library/PrivateFrameworks/SpringBoardHome.framework/SpringBoardHome.tbd", Self.stub(for: "PrivateFrameworks/SpringBoardHome"))
        try FileManager.default.createDirectory(at: sdkURL.appendingPathComponent("System/Library/PrivateFrameworks/SpringBoardFoundation.framework"), withIntermediateDirectories: true)

        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "@interface VNSecretObservation : VNObservation\n@end\n".write(to: outside.appendingPathComponent("Secret.h"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: sdkURL.appendingPathComponent("System/Library/Frameworks/Vision.framework/Headers/VNSecret.h").path,
            withDestinationPath: outside.appendingPathComponent("Secret.h").path,
        )
        tools = try FrameworkTools(sdk: ScopedRoot(sdkURL))
    }

    private func message(_ body: () throws -> String) -> String? {
        do { _ = try body(); return nil } catch { return error.localizedDescription }
    }

    @Test
    func `resolves Frameworks and PrivateFrameworks, respects private hint, suggests similar names, and notes missing folder`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let sb = try tools.analyze(["framework": "SpringBoardHome"])
        #expect(sb.hasPrefix("SpringBoardHome.framework (PrivateFrameworks)\n") && sb.contains("install name: /System/Library/PrivateFrameworks/SpringBoardHome.framework/SpringBoardHome") && sb.contains("  SBIconView"))
        let sbHeaders = try tools.header(["framework": "SpringBoardHome.framework"])
        #expect(sbHeaders.hasPrefix("SpringBoardHome.framework (PrivateFrameworks)\n") && sbHeaders.contains("has no headers in this SDK") && sbHeaders.contains("declare the interface you call in a local header"))

        let uikit = try tools.analyze(["framework": "UIKit", "private": true])
        #expect(uikit.hasPrefix("UIKit.framework (Frameworks; not in PrivateFrameworks)\n") && uikit.contains("install name: /System/Library/Frameworks/UIKit.framework/UIKit"))
        #expect(try tools.analyze(["framework": "SpringBoardHome", "private": false]).hasPrefix("SpringBoardHome.framework (PrivateFrameworks; not in Frameworks)\n"))
        #expect(try tools.analyze(["framework": "Vision"]).hasPrefix("Vision.framework (Frameworks)\n"))

        #expect(message { try tools.analyze(["framework": "SpringBoardHom"]) } == "No framework named SpringBoardHom in Frameworks or PrivateFrameworks of this SDK; similar: SpringBoardHome")
        #expect(message { try tools.header(["framework": "springboardfoundationkit"]) }?.hasSuffix("similar: SpringBoardFoundation") == true)
        #expect(message { try tools.analyze(["framework": "Quux"]) }?.hasSuffix("none there has a similar name") == true)

        try FileManager.default.removeItem(at: sdkURL.appendingPathComponent("System/Library/PrivateFrameworks"))
        #expect(message { try tools.analyze(["framework": "SpringBoardHome"]) }?.hasSuffix("This SDK has no PrivateFrameworks folder") == true)
    }

    @Test
    func `locates declarations by symbol or class-named header, handles multiple, missing, comments and truncation`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let byClass = try tools.header(["framework": "Vision", "header": "VNFaceObservation.h"])
        #expect(byClass.hasPrefix("Vision.framework (Frameworks)\nVNFaceObservation.h is not a header of Vision.framework; VNFaceObservation is declared in VNObservation.h:\n  7: API_AVAILABLE(ios(11.0)) @interface VNFaceObservation: VNDetectedObjectObservation\n\n") && byClass.hasSuffix(Self.observationHeader))
        #expect(try tools.header(["framework": "Vision", "header": "VNFaceObservation"]).hasPrefix("Vision.framework (Frameworks)\nVNFaceObservation is not a header of Vision.framework; VNFaceObservation is declared in VNObservation.h:"))

        let face = try tools.header(["framework": "Vision", "symbol": "VNFaceObservation"])
        #expect(face.contains("VNFaceObservation is declared in VNObservation.h:\n") && face.hasSuffix(Self.observationHeader))
        for (symbol, snippet) in [
            ("VNObservation", "VNObservation is declared in VNObservation.h:\n  4: @interface VNObservation : NSObject\n\n"),
            ("VNRequestTrackingLevel", "VNRequestTrackingLevel is declared in VNRequest.h:\n  3: typedef NS_ENUM(NSUInteger, VNRequestTrackingLevel) {\n"),
            ("VNNormalizedRectForImageRect", "declared in VNRequest.h:\n  12: VN_EXPORT CGRect VNNormalizedRectForImageRect(CGRect imageRect, size_t width);\n"),
            ("VNImageOptionProperties", "declared in VNRequest.h:\n  10: VN_EXPORT VNImageOption const VNImageOptionProperties API_AVAILABLE(ios(11.0));\n"),
            ("VNRequestCompletionHandler", "declared in VNRequest.h:\n  8: typedef void (^VNRequestCompletionHandler)(VNRequest *request, NSError *error);\n"),
            ("VNFaceObservationAccepting", "declared in VNRequest.h:\n  14: @protocol VNFaceObservationAccepting <NSObject>\n"),
            ("VNRequestTrackingLevelAccurate", "declared in VNRequest.h:\n  4: VNRequestTrackingLevelAccurate = 0,\n"),
            ("VNConfidenceAverage", "declared in VNRequest.h:\n  21: VN_EXPORT VNConfidence VN_PURE VNConfidenceAverage("),
        ] {
            #expect(try tools.header(["framework": "Vision", "symbol": .string(symbol)]).contains(snippet), "\(symbol)")
        }

        #expect(try tools.header(["framework": "Vision", "symbol": "VNRequestTrackingLevelFast"]).hasSuffix("VNRequestTrackingLevelFast is not declared in the headers of Vision.framework; apelin_sdk_analyze_framework with symbol_filter shows whether its .tbd exports it"))
        var inComment = false
        #expect(HeaderDeclarations.code(of: "int a; /* b */ int c; // d", inComment: &inComment) == "int a;   int c; ")
        #expect(HeaderDeclarations.code(of: "x /* open", inComment: &inComment) == "x  " && inComment)
        #expect(HeaderDeclarations.code(of: "still // inside", inComment: &inComment) == "")
        #expect(HeaderDeclarations.code(of: "*/ y", inComment: &inComment) == " y" && !inComment)

        #expect(try tools.header(["framework": "Vision", "symbol": "VNConfidence"]) == "Vision.framework (Frameworks)\nVNConfidence is declared in 2 headers; read one with header:\n  VNObservation.h:2: typedef float VNConfidence;\n  VNRequest.h:1: typedef float VNConfidence;")
        #expect(try tools.header(["framework": "Vision", "header": "VNMissing.h"]) == "Vision.framework (Frameworks)\nVNMissing.h is not a header of Vision.framework; its headers are:\nVNObservation.h\nVNRequest.h\nVNSecret.h")
        #expect(try tools.header(["framework": "Vision", "symbol": "VNMissing"]).hasSuffix("VNMissing is not declared in the headers of Vision.framework; apelin_sdk_analyze_framework with symbol_filter shows whether its .tbd exports it"))
        #expect(try tools.header(["framework": "Vision", "header": "VNRequest.h"]) == "Vision.framework (Frameworks)\n" + Self.requestHeader)

        let many = Array(repeating: "typedef int VNMany;", count: 45).joined(separator: "\n")
        try many.write(to: sdkURL.appendingPathComponent("System/Library/Frameworks/Vision.framework/Headers/VNMany.h"), atomically: true, encoding: .utf8)
        let truncated = try tools.header(["framework": "Vision", "symbol": "VNMany"])
        #expect(truncated.contains("VNMany is declared in VNMany.h:\n  1: typedef int VNMany;\n") && truncated.contains("\n  40: typedef int VNMany;\n  … 5 more\n\n" + many) && !truncated.contains("  41: "))
    }

    @Test
    func `refuses escaping symlink headers, invalid arguments, and parses v4 YAML and v5 JSON stubs`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(try tools.header(["framework": "Vision", "symbol": "VNSecretObservation"]).contains("VNSecretObservation is not declared in the headers of Vision.framework"))
        #expect(message { try tools.header(["framework": "Vision", "header": "VNSecret.h"]) }?.contains("is outside") == true)
        #expect(try !tools.header(["framework": "Vision", "header": "VNSecretObservation.h"]).contains("@interface VNSecretObservation"))
        #expect(message { try tools.header(["framework": "Vision", "header": "VNRequest.h", "symbol": "VNRequest"]) } == "pass header or symbol, not both")
        #expect(message { try tools.header(["framework": "Vision", "symbol": "VN.*"]) } == "symbol must be a C or Objective-C name, like VNFaceObservation")

        let v4 = TBDStub.parse(Self.stub(for: "PrivateFrameworks/SpringBoardHome"))
        #expect(v4.installName == "/System/Library/PrivateFrameworks/SpringBoardHome.framework/SpringBoardHome" && v4.currentVersion == "1.0")
        #expect(v4.targets == ["arm64-ios", "arm64e-ios"] && v4.symbols == ["_SBHIconGridSizeClassDefault", "_SBHWeakSymbol"] && v4.objcClasses == ["SBIconListView", "SBIconView"])

        let v5 = TBDStub.parse(Self.visionStub)
        #expect(v5.installName == "/System/Library/Frameworks/Vision.framework/Vision" && v5.currentVersion == "8.0.0")
        #expect(v5.targets == ["arm64-ios", "arm64e-ios"] && v5.reexports == ["/usr/lib/libVisionCore.dylib"])
        #expect(v5.symbols == ["_VNImageOptionProperties", "_VNNormalizedRectForImageRect", "_VNWeakSymbol"] && v5.objcClasses == ["VNFaceObservation", "VNObservation"])
    }

    static func stub(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return """
        --- !tapi-tbd
        tbd-version:     4
        targets:         [ arm64-ios, arm64e-ios ]
        install-name:    '/System/Library/\(path).framework/\(name)'
        current-version: 1.0
        exports:
          - targets:         [ arm64-ios, arm64e-ios ]
            symbols:         [ _SBHIconGridSizeClassDefault ]
            weak-symbols:    [ _SBHWeakSymbol ]
            objc-classes:    [ SBIconListView, SBIconView ]
        undefineds:
          - targets:         [ arm64-ios, arm64e-ios ]
            symbols:         [ _objc_msgSend ]
        ...

        """
    }

    static let visionStub = """
    {"tapi_tbd_version":5,"main_library":{
      "target_info":[{"target":"arm64-ios","min_deployment":"16.0"},{"target":"arm64e-ios","min_deployment":"16.0"}],
      "install_names":[{"name":"/System/Library/Frameworks/Vision.framework/Vision"}],"current_versions":[{"version":"8.0.0"}],
      "reexported_libraries":[{"names":["/usr/lib/libVisionCore.dylib"]}],
      "exported_symbols":[{"data":{"global":["_VNImageOptionProperties"],"objc_class":["VNFaceObservation","VNObservation"]},"text":{"global":["_VNNormalizedRectForImageRect"],"weak":["_VNWeakSymbol"]}}]
    }}
    """

    static let observationHeader = """
    #import <Foundation/Foundation.h>
    typedef float VNConfidence;
    @class VNFaceObservation;
    @interface VNObservation : NSObject
    @property (readonly) VNConfidence confidence;
    @end
    API_AVAILABLE(ios(11.0)) @interface VNFaceObservation: VNDetectedObjectObservation
    @end
    @interface VNFaceObservation (VNExtras)
    - (void)compareWith:(VNObservation *)other;
    @end

    """

    static let requestHeader = """
    typedef float VNConfidence;
    @protocol VNFaceObservationAccepting;
    typedef NS_ENUM(NSUInteger, VNRequestTrackingLevel) {
        VNRequestTrackingLevelAccurate = 0,
    };
    typedef NSString *VNImageOption NS_TYPED_ENUM;
    @class VNRequest;
    typedef void (^VNRequestCompletionHandler)(VNRequest *request, NSError *error);
    /* VNFaceObservation results come back to the handler. */
    VN_EXPORT VNImageOption const VNImageOptionProperties API_AVAILABLE(ios(11.0));
    @interface VNImageRequest : VNRequest <VNFaceObservationAccepting>
    VN_EXPORT CGRect VNNormalizedRectForImageRect(CGRect imageRect, size_t width);
    @end
    @protocol VNFaceObservationAccepting <NSObject>
    @property (copy) NSArray<VNFaceObservation *> *inputFaceObservations;
    @end
    /*!
        VNRequestTrackingLevelFast,
     */
    // VNNormalizedRectForImageRect(CGRect rect);
    VN_EXPORT VNConfidence VN_PURE VNConfidenceAverage(VNConfidence a, VNConfidence b);

    """
}
