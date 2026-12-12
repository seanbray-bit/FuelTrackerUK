// swift-tools-version: 5.9
import PackageDescription

// Test-only package: compile the real model/service sources, not copies or stubs.
let package = Package(
    name: "FuelRegression",
    platforms: [.iOS(.v17), .macOS(.v14)],
    targets: [
        .target(
            name: "FuelRegressionCore",
            path: "FuelApp",
            exclude: ["Assets.xcassets", "Info.plist", "FuelAppApp.swift",
                      "ContentView.swift", "Views", "Services/SubscriptionManager.swift"],
            sources: ["Models/FuelStation.swift", "Models/FuelType.swift",
                      "ViewModels/FuelViewModel.swift", "ViewModels/LocationManager.swift",
                      "Services/FuelAPIService.swift"]
        ),
        .testTarget(
            name: "FuelRegressionTests",
            dependencies: ["FuelRegressionCore"],
            path: "RegressionTests"
        )
    ]
)
