import Foundation

/// Os quatro modos de escaneamento do Easy 3D Scanner.
nonisolated enum ScanMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Usuário anda ao redor do objeto parado (câmera traseira, guiada pelo Object Capture quando há LiDAR).
    case photogrammetry
    /// Câmera frontal TrueDepth: malha do rosto (ARKit) ou fotos com profundidade para fotogrametria.
    case trueDepth
    /// Sensor LiDAR: malha em tempo real de ambientes e objetos grandes (carros, móveis, pessoas).
    case lidar
    /// iPhone parado num tripé; o objeto gira sobre um prato giratório.
    case turntable

    var id: String { rawValue }

    var title: String {
        switch self {
        case .photogrammetry: return "Fotogrametria"
        case .trueDepth: return "TrueDepth"
        case .lidar: return "LiDAR"
        case .turntable: return "Turntable"
        }
    }

    var subtitle: String {
        switch self {
        case .photogrammetry: return "Ande ao redor do objeto. Maior qualidade e textura realista."
        case .trueDepth: return "Câmera frontal com profundidade. Ideal para rostos e bustos."
        case .lidar: return "Escaneamento instantâneo de ambientes, carros e pessoas."
        case .turntable: return "iPhone parado, objeto girando. Ótimo para peças pequenas."
        }
    }

    var systemImage: String {
        switch self {
        case .photogrammetry: return "camera.viewfinder"
        case .trueDepth: return "faceid"
        case .lidar: return "sensor.tag.radiowaves.forward"
        case .turntable: return "arrow.triangle.2.circlepath.camera"
        }
    }

    /// Modos que geram fotos e dependem da reconstrução por fotogrametria.
    var usesPhotogrammetry: Bool { self != .lidar }
}
