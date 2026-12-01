import Foundation

/// Device types and runtimes the fake serves: `devicetypes.json` and `runtimes.json` in its
/// folder when present (tests copy the recorded ones there), else a small built-in catalog in
/// simctl's own shape.
struct FakeCatalog {
    let deviceTypesJSON: Data
    let runtimesJSON: Data
    let deviceTypes: Set<String>
    /// Runtime identifier to its name.
    let runtimes: [String: String]

    init(world: FakeWorld) {
        deviceTypesJSON = (try? Data(contentsOf: world.home.appending(path: "devicetypes.json")))
            ?? Data(Self.builtInDeviceTypes.utf8)
        runtimesJSON = (try? Data(contentsOf: world.home.appending(path: "runtimes.json")))
            ?? Data(Self.builtInRuntimes.utf8)
        let types = (try? JSONSerialization.jsonObject(with: deviceTypesJSON) as? [String: Any])?["devicetypes"]
            as? [[String: Any]] ?? []
        deviceTypes = Set(types.compactMap { $0["identifier"] as? String })
        let runtimeList = (try? JSONSerialization.jsonObject(with: runtimesJSON) as? [String: Any])?["runtimes"]
            as? [[String: Any]] ?? []
        var runtimes: [String: String] = [:]
        for runtime in runtimeList {
            if let identifier = runtime["identifier"] as? String { runtimes[identifier] = runtime["name"] as? String ?? "" }
        }
        self.runtimes = runtimes
    }

    static let builtInDeviceTypes = """
    {
      "devicetypes" : [
        {
          "productFamily" : "iPhone",
          "bundlePath" : "\\/Library\\/Developer\\/CoreSimulator\\/Profiles\\/DeviceTypes\\/iPhone 18 Pro.simdevicetype",
          "maxRuntimeVersion" : 4294967295,
          "maxRuntimeVersionString" : "65535.255.255",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
          "modelIdentifier" : "iPhone19,2",
          "minRuntimeVersionString" : "27.0.0",
          "minRuntimeVersion" : 1769472,
          "name" : "iPhone 18 Pro"
        },
        {
          "productFamily" : "iPhone",
          "bundlePath" : "\\/Library\\/Developer\\/CoreSimulator\\/Profiles\\/DeviceTypes\\/iPhone 17.simdevicetype",
          "maxRuntimeVersion" : 4294967295,
          "maxRuntimeVersionString" : "65535.255.255",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
          "modelIdentifier" : "iPhone18,3",
          "minRuntimeVersionString" : "26.0.0",
          "minRuntimeVersion" : 1703936,
          "name" : "iPhone 17"
        },
        {
          "productFamily" : "iPhone",
          "bundlePath" : "\\/Library\\/Developer\\/CoreSimulator\\/Profiles\\/DeviceTypes\\/iPhone Duo.simdevicetype",
          "maxRuntimeVersion" : 4294967295,
          "maxRuntimeVersionString" : "65535.255.255",
          "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
          "modelIdentifier" : "iPhone19,4",
          "minRuntimeVersionString" : "27.1.0",
          "minRuntimeVersion" : 1769728,
          "name" : "iPhone Duo"
        }
      ]
    }
    """

    static let builtInRuntimes = """
    {
      "runtimes" : [
        {
          "isAvailable" : true,
          "version" : "27.2",
          "isInternal" : false,
          "buildversion" : "24B91016s",
          "supportedArchitectures" : ["arm64"],
          "supportedDeviceTypes" : [
            {"name" : "iPhone Duo", "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"}
          ],
          "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4",
          "platform" : "iOS",
          "name" : "iOS 27.2"
        },
        {
          "isAvailable" : true,
          "version" : "27.2",
          "isInternal" : false,
          "buildversion" : "24B114",
          "supportedArchitectures" : ["arm64"],
          "supportedDeviceTypes" : [
            {"name" : "iPhone 18 Pro", "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"},
            {"name" : "iPhone 17", "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17"}
          ],
          "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
          "platform" : "iOS",
          "name" : "iOS 27.2"
        }
      ]
    }
    """
}
