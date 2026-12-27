import Testing
import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import simd

/// Testes do tapete-marcador: desenho, PDF, projeção/máscara, cobertura e alinhamento.
struct MatTests {

    /// Bytes RGBA de uma imagem.
    private func pixels(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }

    @Test func matImageIsDeterministicAndTextured() throws {
        let mat = ScanMat(size: .a4, design: .ring)
        let a = try #require(mat.makeImage(pixels: 512))
        let b = try #require(mat.makeImage(pixels: 512))
        let pa = pixels(a)
        #expect(pa == pixels(b), "o desenho precisa ser idêntico a cada geração")
        // Fração de pixels escuros: nem branco demais (sem textura) nem preto demais
        var dark = 0
        for i in stride(from: 0, to: pa.count, by: 4) where Int(pa[i]) + Int(pa[i + 1]) + Int(pa[i + 2]) < 300 { dark += 1 }
        let fraction = Double(dark) / Double(512 * 512)
        #expect(fraction > 0.12 && fraction < 0.6, "fração escura: \(fraction)")
        // Sem simetria de 180°: a imagem girada deve ser bem diferente
        var diff = 0
        let n = 512
        for y in 0..<n { for x in 0..<n {
            let i = (y * n + x) * 4, j = ((n - 1 - y) * n + (n - 1 - x)) * 4
            if abs(Int(pa[i]) - Int(pa[j])) > 80 { diff += 1 }
        } }
        #expect(Double(diff) / Double(n * n) > 0.1)
    }

    @Test func pdfHasRealPageSize() throws {
        for design in ScanMat.Design.allCases { for size in ScanMat.Size.allCases {
            let data = ScanMat(size: size, design: design).makePDF()
            #expect(data.starts(with: Array("%PDF".utf8)))
            let doc = try #require(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            let box = try #require(doc.page(at: 1)).getBoxRect(.mediaBox)
            #expect(abs(box.width - size.pageSize.width) < 0.5 && abs(box.height - size.pageSize.height) < 0.5)
        } }
    }

    /// Câmera a 40 cm, olhando para o centro do tapete com 45° de elevação.
    private func sampleFrame(azimuthDeg: Float = 30, elevationDeg: Float = 45) -> MatFrameInfo {
        let az = azimuthDeg * .pi / 180, el = elevationDeg * .pi / 180, d: Float = 0.4
        let eye = SIMD3<Float>(d * cos(el) * cos(az), d * sin(el), d * cos(el) * sin(az))
        let back = simd_normalize(eye)                       // a câmera olha para −Z
        let right = simd_normalize(simd_cross(SIMD3(0, 1, 0), back))
        let up = simd_cross(back, right)
        let pose = simd_float4x4(SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(eye, 1))
        let k = simd_float3x3(SIMD3(1500, 0, 0), SIMD3(0, 1500, 0), SIMD3(960, 720, 1))
        return MatFrameInfo(imageWidth: 1920, imageHeight: 1440, intrinsics: k, cameraInMat: pose, mat: ScanMat(size: .a4, design: .ring))
    }

    @Test func projectionAndMask() throws {
        let frame = sampleFrame()
        let center = try #require(frame.project(.zero))
        #expect(abs(center.x - 960) < 0.5 && abs(center.y - 720) < 0.5)
        // Um ponto acima do centro aparece mais para cima na imagem (v menor)
        let above = try #require(frame.project(SIMD3(0, 0.15, 0))) // alto o bastante para não cair sobre o tapete na imagem
        #expect(above.y < center.y)

        // Máscara de Vision vazia: só o tapete deve sobrar
        var empty: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1440, kCVPixelFormatType_OneComponent8, nil, &empty)
        CVPixelBufferLockBaseAddress(empty!, [])
        memset(CVPixelBufferGetBaseAddress(empty!), 0, CVPixelBufferGetBytesPerRow(empty!) * 1440)
        CVPixelBufferUnlockBaseAddress(empty!, [])

        let mask = try #require(frame.makeMask(visionMask: empty))
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(mask)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(mask)
        #expect(base[720 * row + 960] == 255, "centro do tapete deve estar na máscara")
        #expect(base[5 * row + 5] == 0, "canto da imagem (fundo) fora da máscara")
        #expect(base[Int(above.y) * row + Int(above.x)] == 0, "acima do tapete, sem Vision, fica de fora")

        // Sem máscara do Vision: o volume acima do tapete entra
        let full = try #require(frame.makeMask(visionMask: nil))
        CVPixelBufferLockBaseAddress(full, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(full, .readOnly) }
        let fb = CVPixelBufferGetBaseAddress(full)!.assumingMemoryBound(to: UInt8.self)
        #expect(fb[Int(above.y) * CVPixelBufferGetBytesPerRow(full) + Int(above.x)] == 255)
    }

    @Test func coverageCells() {
        let frame = sampleFrame(azimuthDeg: 100, elevationDeg: 45)
        let angles = MatCoverage.angles(cameraInMat: frame.cameraTransform)
        #expect(abs(angles.azimuth - 100) < 0.1 && abs(angles.elevation - 45) < 0.1 && abs(angles.distance - 0.4) < 0.001)
        let cell = MatCoverage.cell(for: angles)
        #expect(cell == MatCoverage.Cell(band: 2, sector: 6))

        var coverage = MatCoverage()
        for s in 0..<(MatCoverage.sectors - 2) { coverage.mark(.init(band: 0, sector: s)) }
        #expect(coverage.isBandComplete(0) && !coverage.isBandComplete(1) && coverage.completedBands == 1)
        // A faixa rente é um extra: a cobertura completa depende só das outras três
        #expect(!coverage.isComplete)
        for band in MatCoverage.requiredBands { for s in 0..<MatCoverage.sectors { coverage.mark(.init(band: band, sector: s)) } }
        #expect(coverage.isComplete)
        // Uma foto a 28° não pode mais impedir a foto a 12° no mesmo ângulo
        let low = MatCoverage.cell(for: .init(azimuth: 0, elevation: 12, distance: 0.4))
        #expect(low?.band == 0 && MatCoverage.cell(for: .init(azimuth: 0, elevation: 28, distance: 0.4))?.band == 1)
    }

    @Test func similarityRecoversKnownTransform() throws {
        var rng = SplitMix64(seed: 42)
        let source = (0..<30).map { _ in SIMD3<Float>(Float(rng.unit()), Float(rng.unit()), Float(rng.unit())) * 2 - 1 }
        let rot = simd_quatf(angle: 1.1, axis: simd_normalize(SIMD3(0.3, -0.8, 0.5)))
        let s: Float = 0.137, t = SIMD3<Float>(0.2, -0.05, 0.4)
        let target = source.map { s * rot.act($0) + t }
        let fit = try #require(MatAlignment.similarity(source: source, target: target))
        #expect(abs(fit.scale - s) < 1e-4)
        #expect(fit.rms < 1e-4)
    }

    @Test func alignmentAcceptsBothPoseConventions() throws {
        // Trajetória da câmera ao redor do tapete (duas voltas, alturas diferentes)
        let matPositions: [SIMD3<Float>] = (0..<40).map { i in
            let a = Float(i) / 20 * 2 * .pi, h: Float = i < 20 ? 0.12 : 0.3
            return SIMD3(0.35 * cos(a), h, 0.35 * sin(a))
        }
        // Modelo em outra escala/orientação: model = (mat − t) / s girado
        let rot = simd_quatf(angle: 2.0, axis: simd_normalize(SIMD3(1, 1, 0)))
        let s: Float = 3.2, t = SIMD3<Float>(0.5, 0.1, -0.3)
        let camInModel = matPositions.map { rot.inverse.act(($0 - t) / s) }

        let camToModel = camInModel.map { (rotation: simd_quatf(angle: 0.3, axis: SIMD3(0, 1, 0)), translation: $0) }
        let a = try #require(MatAlignment.estimate(modelPoses: camToModel, matPositions: matPositions))
        #expect(abs(a.scale - s) / s < 1e-3 && a.rmsError < 1e-3)

        // Mesma trajetória descrita como modelo→câmera (translação = −R·c)
        let q = simd_quatf(angle: 0.7, axis: simd_normalize(SIMD3(0, 1, 1)))
        let modelToCam = camInModel.map { (rotation: q, translation: -q.act($0)) }
        let b = try #require(MatAlignment.estimate(modelPoses: modelToCam, matPositions: matPositions))
        #expect(abs(b.scale - s) / s < 1e-3 && b.rmsError < 1e-3)

        // Dados sem relação nenhuma: deve recusar
        var rng = SplitMix64(seed: 7)
        let noise = matPositions.map { _ in (rotation: simd_quatf(angle: 0, axis: SIMD3(0, 1, 0)),
                                             translation: SIMD3<Float>(Float(rng.unit()), Float(rng.unit()), Float(rng.unit()))) }
        #expect(MatAlignment.estimate(modelPoses: noise, matPositions: matPositions) == nil)
    }

    @Test func alignedMeshRemovesFloor() {
        var mesh = ScanMesh.sampleCube(size: 0.1)
        mesh.centerOnFloor()
        // "Tapete" no modelo: quadrado plano em y = 0
        let base = UInt32(mesh.positions.count)
        mesh.positions += [SIMD3(-0.2, 0, -0.2), SIMD3(0.2, 0, -0.2), SIMD3(0.2, 0, 0.2), SIMD3(-0.2, 0, 0.2)]
        if mesh.hasNormals { mesh.normals += Array(repeating: SIMD3(0, 1, 0), count: 4) }
        if !mesh.colors.isEmpty { mesh.colors += Array(repeating: SIMD3(1, 1, 1), count: 4) }
        if !mesh.uvs.isEmpty { mesh.uvs += Array(repeating: .zero, count: 4) }
        mesh.triangles += [SIMD3(base, base + 1, base + 2), SIMD3(base, base + 2, base + 3)]
        let identity = MatAlignment(matrix: matrix_identity_float4x4.flat, scale: 1, rmsError: 0, cameraCount: 10)
        let cleaned = mesh.aligned(by: identity)
        #expect(cleaned.bounds.max.x <= 0.0501 && cleaned.bounds.min.x >= -0.0501, "o tapete (±20 cm) deve ter sumido")
    }

    /// Grava imagem e PDFs do tapete para conferência visual (só com E3DS_EXPORT_DIR definido).
    @Test func writeMatForVisualCheck() throws {
        guard let dir = ProcessInfo.processInfo.environment["E3DS_EXPORT_DIR"] else { return }
        let folder = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for design in ScanMat.Design.allCases {
            let image = try #require(ScanMat(design: design).makeImage(pixels: 1024))
            let dest = try #require(CGImageDestinationCreateWithURL(folder.appendingPathComponent("tapete-\(design.rawValue).png") as CFURL,
                                                                     UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
            for size in ScanMat.Size.allCases {
                try ScanMat(size: size, design: design).makePDF()
                    .write(to: folder.appendingPathComponent("tapete-\(design.rawValue)-\(size.rawValue).pdf"))
            }
        }
    }
}
