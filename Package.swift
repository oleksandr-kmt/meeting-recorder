// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MeetingRecorder",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0"),
    ],
    targets: [
        .executableTarget(
            name: "MeetingRecorder",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                // Діаризація (хто говорить): той самий пакет, моделі pyannote — CC-BY-4.0
                .product(name: "SpeakerKit", package: "WhisperKit"),
            ],
            path: "Sources/MeetingRecorder"
        )
    ]
)
