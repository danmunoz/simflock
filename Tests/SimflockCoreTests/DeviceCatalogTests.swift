import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Device types and runtimes by identifier, the 18.5 floor and the `defaultDevice` rule (tier 1,
/// on the catalog recorded on Xcode 27.2).
@Suite struct DeviceCatalogTests {
    static let ios272 = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
    static let duoRuntime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"
    static let iPhone18Pro = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let duo = "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"

    @Test func defaultDeviceOnTheRecordedCatalogIsIPhone18Pro() throws {
        let catalog = try Fixture.catalog()
        #expect(catalog.automaticDefaultDevice()?.identifier == Self.iPhone18Pro)
    }

    /// Without the 18 line, model identifier alone would pick iPhone 17e (18,5) or the Air
    /// (18,4); the rule excludes both and picks iPhone 17 (18,3) over 17 Pro (18,1).
    @Test func defaultDeviceWithoutThe18LineIsIPhone17() throws {
        var catalog = try Fixture.catalog()
        catalog.deviceTypes.removeAll { $0.modelIdentifier.hasPrefix("iPhone19,") }
        #expect(catalog.automaticDefaultDevice()?.name == "iPhone 17")
    }

    @Test func defaultDeviceNeedsAUsableRuntime() throws {
        var catalog = try Fixture.catalog()
        for index in catalog.runtimes.indices { catalog.runtimes[index].isAvailable = false }
        #expect(catalog.automaticDefaultDevice() == nil)
    }

    @Test func defaultDeviceTiesBreakByName() {
        let runtime = Runtime(
            identifier: "r", name: "iOS 27.2", version: "27.2", platform: "iOS", isAvailable: true,
            supportedDeviceTypes: ["b", "a"]
        )
        let catalog = DeviceCatalog(
            deviceTypes: [
                DeviceType(identifier: "b", name: "iPhone 20 B", productFamily: "iPhone", modelIdentifier: "iPhone20,1"),
                DeviceType(identifier: "a", name: "iPhone 20 A", productFamily: "iPhone", modelIdentifier: "iPhone20,1"),
            ],
            runtimes: [runtime]
        )
        #expect(catalog.automaticDefaultDevice()?.identifier == "a")
    }

    @Test(arguments: [
        ("iPhone 18 Pro", true), ("iPhone 17", true), ("iPhone 18 Pro Max", false), ("iPhone 16 Plus", false),
        ("iPhone 13 mini", false), ("iPhone SE (3rd generation)", false), ("iPhone Duo", false), ("iPhone Fold", false),
        ("iPhone Air", false), ("iPhone 17e", false), ("iPhone 16e", false), ("iPhone 17e (2nd generation)", false),
        ("iPhone 18 Pro (2nd generation)", true), ("iPhone Sensor", true),
    ])
    func defaultDeviceNameRule(name: String, plain: Bool) {
        let catalog = DeviceCatalog(
            deviceTypes: [DeviceType(identifier: "t", name: name, productFamily: "iPhone", modelIdentifier: "iPhone30,1")],
            runtimes: [Runtime(
                identifier: "r", name: "iOS 27.2", version: "27.2", platform: "iOS", isAvailable: true,
                supportedDeviceTypes: ["t"]
            )]
        )
        #expect((catalog.automaticDefaultDevice() != nil) == plain)
    }

    @Test func theTwo27_2RuntimesStayDistinct() throws {
        let catalog = try Fixture.catalog()
        let both = catalog.runtimes(version: "27.2")
        #expect(Set(both.map(\.identifier)) == [Self.ios272, Self.duoRuntime])
        #expect(both.allSatisfy { $0.version == "27.2" && $0.name == "iOS 27.2" })
        #expect(catalog.runtimes(version: "27.2.0").count == 2)
        #expect(catalog.runtimes(supporting: Self.iPhone18Pro).map(\.identifier) == [Self.ios272])
        #expect(catalog.runtimes(supporting: Self.duo).map(\.identifier) == [Self.duoRuntime])
        #expect(catalog.runtime(identifier: Self.duoRuntime)?.supportedDeviceTypes == [Self.duo])
        #expect(catalog.deviceType(identifier: Self.iPhone18Pro)?.modelIdentifier == "iPhone19,2")
    }

    @Test func runtimesBelow18_5AreNotUsable() {
        func runtime(_ version: String, platform: String = "iOS", available: Bool = true) -> Runtime {
            Runtime(
                identifier: "com.apple.CoreSimulator.SimRuntime.\(platform)-\(version)", name: "\(platform) \(version)",
                version: version, platform: platform, isAvailable: available, supportedDeviceTypes: ["t"]
            )
        }
        let catalog = DeviceCatalog(
            deviceTypes: [],
            runtimes: [
                runtime("18.4"), runtime("18.5"), runtime("26.1"), runtime("17.5"), runtime("27.2", available: false),
                runtime("27.0", platform: "tvOS"),
            ]
        )
        #expect(catalog.usableRuntimes.map(\.version) == ["18.5", "26.1"])
        #expect(catalog.runtimesBelowFloor.map(\.version) == ["18.4", "17.5"])
        #expect(catalog.runtimes(supporting: "t").map(\.version) == ["26.1", "18.5"])
        #expect(catalog.runtimes(version: "18.4").isEmpty)
        #expect(DeviceCatalog.minimumRuntimeVersion == RuntimeVersion("18.5"))
    }

    @Test func versionsCompareNumerically() throws {
        let v = { (text: String) in try #require(RuntimeVersion(text)) }
        #expect(try v("27.2") == v("27.2.0"))
        #expect(try v("18.10") > v("18.5"))
        #expect(try v("9.3") < v("18.5"))
        #expect(RuntimeVersion("27.x") == nil)
        #expect(RuntimeVersion("") == nil)
    }
}
