import CryptoKit
import Foundation
import Testing
@testable import LumiApp

@Suite("App identity model resources")
struct AppIdentityModelResourcesTests {
    @Test("resource descriptors use the fixed compiled model and notice names")
    func resourceDescriptorsAreFixed() {
        #expect(AppIdentityModelResources.compiledModelExtension == "mlmodelc")
        #expect(AppIdentityModelResources.provenanceResourceName == "ModelProvenance")
        #expect(AppIdentityModelResource.sFace.rawValue == "SFace")
        #expect(AppIdentityModelResource.yuNet.rawValue == "YuNet")
        #expect(AppIdentityModelResource.sFace.noticeName == "SFace-Apache-2.0")
        #expect(AppIdentityModelResource.yuNet.noticeName == "YuNet-MIT")
    }

    @Test("missing model or notice resources fail closed")
    func missingResourcesFailClosed() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let files = try makeResourceFiles(in: temporaryDirectory)

        for omitted in ResourceKey.allCases {
            var urls = files
            urls.removeValue(forKey: omitted)
            let resolver = StubResourceResolver(urls: urls)

            #expect(throws: AppIdentityModelResourcesError.failed) {
                try AppIdentityModelResources.resolve(using: resolver)
            }
        }
    }

    @Test("malformed resource URLs fail closed without exposing paths")
    func malformedURLsFailClosed() throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let files = try makeResourceFiles(in: temporaryDirectory)
        var malformed = files
        malformed[.sFaceModel] = temporaryDirectory
            .appendingPathComponent("SFace.mlpackage")
        let resolver = StubResourceResolver(urls: malformed)

        do {
            _ = try AppIdentityModelResources.resolve(using: resolver)
            Issue.record("expected malformed resource URL to fail")
        } catch let error as AppIdentityModelResourcesError {
            #expect(error == .failed)
            #expect(String(describing: error) == "App identity model resources failed.")
            #expect(!String(reflecting: error).contains("mlpackage"))
            #expect(!String(reflecting: error).contains(temporaryDirectory.path))
        }
    }

    @Test("host app bundle contains compiled models, notices, and provenance")
    func hostBundleContainsCompiledResources() throws {
        let resources = try AppIdentityModelResources.resolve(using: Bundle.main)

        #expect(resources.sFaceModelURL.lastPathComponent == "SFace.mlmodelc")
        #expect(resources.yuNetModelURL.lastPathComponent == "YuNet.mlmodelc")
        #expect(resources.sFaceNoticeURL.lastPathComponent == "SFace-Apache-2.0.txt")
        #expect(resources.yuNetNoticeURL.lastPathComponent == "YuNet-MIT.txt")
        #expect(resources.provenanceURL.lastPathComponent == "ModelProvenance.json")
        #expect(FileManager.default.fileExists(atPath: resources.sFaceModelURL.path))
        #expect(FileManager.default.fileExists(atPath: resources.yuNetModelURL.path))
        #expect(FileManager.default.fileExists(atPath: resources.sFaceNoticeURL.path))
        #expect(FileManager.default.fileExists(atPath: resources.yuNetNoticeURL.path))
        #expect(FileManager.default.fileExists(atPath: resources.provenanceURL.path))
    }

    @Test("provenance locks source models and copied package component hashes")
    func provenanceLocksModelHashes() throws {
        let url = try #require(
            Bundle.main.url(forResource: "ModelProvenance", withExtension: "json")
        )
        let manifest = try JSONDecoder().decode(
            ProvenanceManifest.self,
            from: Data(contentsOf: url)
        )

        #expect(manifest.schemaVersion == 1)
        #expect(manifest.models["SFace"]?.package == "SFace.mlpackage")
        #expect(manifest.models["YuNet"]?.package == "YuNet.mlpackage")
        #expect(manifest.models["SFace"]?.source.bytes == 38_696_353)
        #expect(manifest.models["YuNet"]?.source.bytes == 232_589)
        #expect(
            manifest.models["SFace"]?.source.sha256
                == "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"
        )
        #expect(
            manifest.models["YuNet"]?.source.sha256
                == "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"
        )
        #expect(
            manifest.models["SFace"]?.components["Manifest.json"]?.sha256
                == "68aff1e0bfb9998c3e1c9a93a96787cad93d0182e99d2bc23c042ae43c5da60a"
        )
        #expect(
            manifest.models["SFace"]?.components["Data/com.apple.CoreML/model.mlmodel"]?.sha256
                == "e1efcb13f4da3b8704637ca4c95e86e1a51e3d33a0afe14a3a8ab29a639bbbe5"
        )
    }

    @Test("tracked package components match the provenance hashes")
    func trackedPackageComponentsMatchHashes() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let expected: [(String, String, Int)] = [
            (
                "SFace.mlpackage/Manifest.json",
                "68aff1e0bfb9998c3e1c9a93a96787cad93d0182e99d2bc23c042ae43c5da60a",
                617
            ),
            (
                "SFace.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                "e1efcb13f4da3b8704637ca4c95e86e1a51e3d33a0afe14a3a8ab29a639bbbe5",
                48_548
            ),
            (
                "SFace.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                "97b7c06ffa35068a66418e3d8df60ef511d480775cc2eb6f80cf219e56c6267a",
                19_296_256
            ),
            (
                "YuNet.mlpackage/Manifest.json",
                "c88f340f4f38c81413578e1432833e28daa013aa82a589c16ce2d1a04eab4966",
                617
            ),
            (
                "YuNet.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                "5ba3cef7d7c870a320a3ee8d857144ea77f5244901f95e9c5ccb03ead6a2bac1",
                88_562
            ),
            (
                "YuNet.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                "d6296bc3ae3048bf3815ef7df8ee934fde48018276c0b2278f93ba359556103b",
                112_020
            )
        ]

        for (relativePath, expectedHash, expectedBytes) in expected {
            let url = repositoryRoot
                .appendingPathComponent("App/LumiApp/Resources/Models")
                .appendingPathComponent(relativePath)
            let data = try Data(contentsOf: url)
            #expect(data.count == expectedBytes)
            #expect(hexDigest(data) == expectedHash)
        }
    }

    fileprivate enum ResourceKey: String, CaseIterable {
        case sFaceModel
        case yuNetModel
        case sFaceNotice
        case yuNetNotice
        case provenance
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumi-model-resource-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false
        )
        return directory
    }

    private func makeResourceFiles(in directory: URL) throws -> [ResourceKey: URL] {
        let names: [ResourceKey: String] = [
            .sFaceModel: "SFace.mlmodelc",
            .yuNetModel: "YuNet.mlmodelc",
            .sFaceNotice: "SFace-Apache-2.0.txt",
            .yuNetNotice: "YuNet-MIT.txt",
            .provenance: "ModelProvenance.json"
        ]
        var urls: [ResourceKey: URL] = [:]
        for (key, name) in names {
            let url = directory.appendingPathComponent(name)
            try Data([0]).write(to: url)
            urls[key] = url
        }
        return urls
    }
}

fileprivate struct StubResourceResolver: AppIdentityModelResourceURLResolving {
    let urls: [AppIdentityModelResourcesTests.ResourceKey: URL]

    func url(forResource name: String?, withExtension ext: String?) -> URL? {
        let key: AppIdentityModelResourcesTests.ResourceKey?
        switch "\(name ?? "").\(ext ?? "")" {
        case "SFace.mlmodelc": key = .sFaceModel
        case "YuNet.mlmodelc": key = .yuNetModel
        case "SFace-Apache-2.0.txt": key = .sFaceNotice
        case "YuNet-MIT.txt": key = .yuNetNotice
        case "ModelProvenance.json": key = .provenance
        default: key = nil
        }
        guard let key else { return nil }
        return urls[key]
    }
}

private struct ProvenanceManifest: Decodable {
    let schemaVersion: Int
    let models: [String: Model]

    struct Model: Decodable {
        let package: String
        let source: Source
        let components: [String: Component]
    }

    struct Source: Decodable {
        let bytes: Int
        let sha256: String
    }

    struct Component: Decodable {
        let bytes: Int
        let sha256: String
    }
}

private func hexDigest(_ data: Data) -> String {
    SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
}
