import Testing
import Foundation
import ImageIO

/// Máscara "Só a cabeça" do TrueDepth no Mac: corte em metros, igual de frente, de perfil e de costas.
struct HeadMaskTests {

    /// Pessoa "em pé" de 80×100 a ~0,45 m, com focal de 92 pixels (1 pixel ≈ 5 mm):
    /// cabeça de 24 × 18 cm, pescoço, tronco e parede a 1,2 m.
    private func uprightDepth(_ x: Int, _ y: Int) -> Float {
        if x == 40, y == 30 { return .nan }                 // buraco sem medida no rosto
        let dx = Float(x - 40) / 18, dy = Float(y - 32) / 24
        if dx * dx + dy * dy <= 1 { return 0.45 }           // cabeça: y 8…56
        if x >= 32, x < 48, y >= 50, y < 68 { return 0.46 } // pescoço
        if x >= 8, x < 72, y >= 68 { return 0.42 }          // tronco, mais perto que a cabeça
        return 1.2
    }

    @Test(arguments: [CGImagePropertyOrientation.up, .right, .leftMirrored])
    func keepsWholeHeadAndDropsTorso(_ orientation: CGImagePropertyOrientation) throws {
        let uw = 80, uh = 100
        let w = orientation.transposes ? uh : uw, h = orientation.transposes ? uw : uh
        // Índice no mapa do sensor do ponto (ux, uy) da imagem em pé
        func index(_ ux: Int, _ uy: Int) -> Int {
            switch orientation {
            case .right: return (h - 1 - ux) * w + uy
            case .leftMirrored: return ux * w + uy
            default: return uy * w + ux
            }
        }
        var depth = [Float](repeating: 0, count: w * h)
        for y in 0..<uh { for x in 0..<uw { depth[index(x, y)] = uprightDepth(x, y) } }
        let mask = try #require(HeadMask.make(depth: depth, width: w, height: h, orientation: orientation, dilation: 0))
        #expect(mask[index(40, 32)] == 255) // centro da cabeça
        #expect(mask[index(40, 30)] == 255) // buraco preenchido
        #expect(mask[index(24, 32)] == 255) // lado esquerdo (a nuca, de perfil)
        #expect(mask[index(56, 32)] == 255) // lado direito
        #expect(mask[index(40, 85)] == 0)   // tronco, mesmo mais perto que a cabeça
        #expect(mask[index(3, 5)] == 0)     // parede
    }

    /// O recorte maior (usado quando as costas não se alinham) inclui os ombros.
    @Test func tallerCropKeepsShoulders() throws {
        let w = 80, h = 100
        var depth = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { depth[y * w + x] = uprightDepth(x, y) } }
        func mask(_ height: Float) throws -> [UInt8] {
            try #require(HeadMask.make(depth: depth, width: w, height: h, orientation: .up, keeping: height, dilation: 0))
        }
        #expect(try mask(HeadMask.headHeight)[75 * w + 20] == 0)
        #expect(try mask(HeadMask.bustHeight)[75 * w + 20] == 255)
    }

    @Test func noDepthMeansNoMask() {
        #expect(HeadMask.make(depth: [Float](repeating: 0, count: 64 * 48), width: 64, height: 48, orientation: .up) == nil)
    }

    /// Pedidos de versões antigas (iPhone desatualizado ou trabalho já gravado no Mac) não trazem `headOnly`.
    @Test func oldRequestsStillDecode() throws {
        let old = Data(#"{"mode":"trueDepth","quality":"full","highFeatureSensitivity":false}"#.utf8)
        let request = try JSONDecoder().decode(ReconstructionRequest.self, from: old)
        #expect(!request.usesHeadMask)
        #expect(ReconstructionRequest(mode: .trueDepth, headOnly: true).usesHeadMask)
        #expect(!ReconstructionRequest(mode: .turntable, headOnly: true).usesHeadMask)
    }
}
