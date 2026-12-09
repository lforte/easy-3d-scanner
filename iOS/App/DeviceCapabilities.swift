import Foundation
import ARKit
import AVFoundation
import RealityKit
import SwiftUI // ObjectCaptureSession vem do overlay RealityKit+SwiftUI

/// Detecta quais recursos de escaneamento o aparelho oferece, para habilitar/desabilitar modos.
struct DeviceCapabilities {
    /// Sensor LiDAR (iPhone 12 Pro ou mais novo, iPad Pro 2020+).
    let hasLiDAR: Bool
    /// Câmera frontal TrueDepth (Face ID).
    let hasTrueDepth: Bool
    /// Captura guiada do Object Capture (exige LiDAR + chip A14 ou mais novo).
    let supportsGuidedCapture: Bool
    /// Reconstrução por fotogrametria no próprio aparelho.
    let supportsOnDeviceReconstruction: Bool

    static let current: DeviceCapabilities = {
        #if targetEnvironment(simulator)
        return DeviceCapabilities(hasLiDAR: false, hasTrueDepth: false,
                                  supportsGuidedCapture: false, supportsOnDeviceReconstruction: false)
        #else
        return DeviceCapabilities(
            hasLiDAR: ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification),
            hasTrueDepth: ARFaceTrackingConfiguration.isSupported,
            supportsGuidedCapture: ObjectCaptureSession.isSupported,
            supportsOnDeviceReconstruction: PhotogrammetryEngine.isSupported
        )
        #endif
    }()

    /// Se o modo pode ser usado neste aparelho.
    func isAvailable(_ mode: ScanMode) -> Bool {
        switch mode {
        case .photogrammetry, .turntable: return true // qualquer câmera serve; reconstrução pode ir para o Mac
        case .trueDepth: return hasTrueDepth
        case .lidar: return hasLiDAR
        }
    }

    /// Motivo para um modo indisponível.
    func unavailableReason(_ mode: ScanMode) -> String? {
        guard !isAvailable(mode) else { return nil }
        switch mode {
        case .trueDepth: return "Requer câmera frontal TrueDepth (Face ID)."
        case .lidar: return "Requer sensor LiDAR (modelos Pro)."
        default: return nil
        }
    }
}
