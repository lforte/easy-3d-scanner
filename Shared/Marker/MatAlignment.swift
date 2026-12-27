import Foundation
import simd

/// Transformação de semelhança (escala + rotação + translação) que leva o modelo reconstruído para o
/// referencial do tapete: metros reais, Y para cima, origem no centro do tapete, piso em Y = 0.
///
/// É calculada comparando as posições de câmera que a fotogrametria estimou (`PhotogrammetrySession`,
/// pedido `.poses`) com as posições medidas pelo ARKit em relação ao tapete na hora de cada foto.
nonisolated struct MatAlignment: Codable, Sendable, Equatable {
    /// Matriz 4×4 (colunas) modelo → tapete.
    var matrix: [Float]
    var scale: Float
    /// Erro médio (RMS) das posições de câmera depois do alinhamento, em metros.
    var rmsError: Float
    var cameraCount: Int
    /// `false` quando é só a correção de "em pé" pela gravidade (sem tapete: não há piso a remover).
    /// Arquivos antigos não têm o campo e são do tapete.
    var removesFloor: Bool?

    var transform: simd_float4x4 { simd_float4x4(flat: matrix) }

    /// Altura (m) abaixo da qual a geometria é considerada tapete/piso e removida.
    static let floorThickness: Float = 0.0015

    // MARK: Arquivo ao lado do modelo

    static func url(forModel model: URL) -> URL {
        model.deletingPathExtension().appendingPathExtension("alinhamento.json")
    }

    static func load(forModel model: URL) -> MatAlignment? {
        guard let data = try? Data(contentsOf: url(forModel: model)) else { return nil }
        return try? JSONDecoder().decode(MatAlignment.self, from: data)
    }

    func save(forModel model: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.url(forModel: model), options: .atomic)
    }

    // MARK: Cálculo

    /// Estima o alinhamento a partir de pares (posição de câmera no modelo, posição de câmera no tapete).
    /// `modelPoses` traz rotação e translação como a fotogrametria devolve. Como a documentação não diz se
    /// a pose é câmera→modelo ou modelo→câmera, testamos as duas interpretações e ficamos com a de menor erro.
    /// Retorna `nil` se houver poucos pares ou se o erro for alto demais para confiar.
    static func estimate(modelPoses: [(rotation: simd_quatf, translation: SIMD3<Float>)],
                         matPositions: [SIMD3<Float>]) -> MatAlignment? {
        guard modelPoses.count == matPositions.count, modelPoses.count >= 4 else { return nil }

        // Se o ARKit devolveu a normal do tapete para baixo, gira 180° em X para o Y ficar para cima.
        let meanY = matPositions.map(\.y).reduce(0, +) / Float(matPositions.count)
        let flip = meanY < 0 ? simd_float4x4(diagonal: SIMD4(1, -1, -1, 1)) : matrix_identity_float4x4
        let target = matPositions.map { (flip * SIMD4($0, 1)).xyz }

        let asCameraToModel = modelPoses.map(\.translation)
        let asModelToCamera = modelPoses.map { -($0.rotation.inverse.act($0.translation)) }

        let candidates = [asCameraToModel, asModelToCamera].compactMap { robustFit(source: $0, target: target) }
        guard let best = candidates.min(by: { $0.rms < $1.rms }) else { return nil }

        // Aceita só se o erro for pequeno em relação ao tamanho da trajetória da câmera.
        let centroid = target.reduce(.zero, +) / Float(target.count)
        let spread = (target.map { simd_length_squared($0 - centroid) }.reduce(0, +) / Float(target.count)).squareRoot()
        guard spread > 0.01, best.rms < spread * 0.12 else { return nil }

        return MatAlignment(matrix: best.transform.flat, scale: best.scale, rmsError: best.rms, cameraCount: best.inliers)
    }

    struct Fit { var transform: simd_float4x4; var scale: Float; var rms: Float; var inliers: Int }

    /// Ajuste com uma rodada de rejeição de pontos ruins (> 3× a mediana do erro).
    static func robustFit(source: [SIMD3<Float>], target: [SIMD3<Float>]) -> Fit? {
        guard var fit = similarity(source: source, target: target) else { return nil }
        let residuals = zip(source, target).map { simd_length((fit.transform * SIMD4($0, 1)).xyz - $1) }
        let median = residuals.sorted()[residuals.count / 2]
        let keep = residuals.indices.filter { residuals[$0] <= max(median * 3, 0.002) }
        if keep.count >= 4 && keep.count < source.count,
           let refit = similarity(source: keep.map { source[$0] }, target: keep.map { target[$0] }) {
            fit = refit
        }
        return fit
    }

    /// Semelhança de mínimos quadrados (método de Horn com quatérnios): target ≈ s·R·source + t.
    static func similarity(source: [SIMD3<Float>], target: [SIMD3<Float>]) -> Fit? {
        let n = source.count
        guard n >= 3, n == target.count else { return nil }
        let a = source.map { SIMD3<Double>($0) }, b = target.map { SIMD3<Double>($0) }
        let ca = a.reduce(.zero, +) / Double(n), cb = b.reduce(.zero, +) / Double(n)
        let a0 = a.map { $0 - ca }, b0 = b.map { $0 - cb }

        var S = [[Double]](repeating: [0, 0, 0], count: 3)
        for i in 0..<n {
            let p = [a0[i].x, a0[i].y, a0[i].z], q = [b0[i].x, b0[i].y, b0[i].z]
            for r in 0..<3 { for c in 0..<3 { S[r][c] += p[r] * q[c] } }
        }
        let (xx, xy, xz) = (S[0][0], S[0][1], S[0][2])
        let (yx, yy, yz) = (S[1][0], S[1][1], S[1][2])
        let (zx, zy, zz) = (S[2][0], S[2][1], S[2][2])
        let N: [[Double]] = [
            [xx + yy + zz, yz - zy, zx - xz, xy - yx],
            [yz - zy, xx - yy - zz, xy + yx, zx + xz],
            [zx - xz, xy + yx, -xx + yy - zz, yz + zy],
            [xy - yx, zx + xz, yz + zy, -xx - yy + zz],
        ]
        let q = largestEigenvector(N)
        let rot = simd_quatd(ix: q[1], iy: q[2], iz: q[3], r: q[0]).normalized

        let denom = a0.map { simd_length_squared($0) }.reduce(0, +)
        guard denom > 1e-12 else { return nil }
        let num = zip(a0, b0).map { simd_dot($1, rot.act($0)) }.reduce(0, +)
        let s = num / denom
        guard s > 0, s.isFinite else { return nil }
        let t = cb - s * rot.act(ca)

        let R = simd_double3x3(rot)
        let m = simd_float4x4(
            SIMD4<Float>(SIMD3<Float>(R.columns.0 * s), 0),
            SIMD4<Float>(SIMD3<Float>(R.columns.1 * s), 0),
            SIMD4<Float>(SIMD3<Float>(R.columns.2 * s), 0),
            SIMD4<Float>(SIMD3<Float>(t), 1))
        let sq = zip(a, b).map { simd_length_squared(s * rot.act($0) + t - $1) }.reduce(0, +)
        return Fit(transform: m, scale: Float(s), rms: Float((sq / Double(n)).squareRoot()), inliers: n)
    }

    /// Autovetor do maior autovalor de uma matriz simétrica 4×4 (método de Jacobi).
    static func largestEigenvector(_ input: [[Double]]) -> [Double] {
        var a = input
        var v: [[Double]] = (0..<4).map { i in (0..<4).map { $0 == i ? 1 : 0 } }
        for _ in 0..<60 {
            var off = 0.0
            for p in 0..<4 { for q in (p + 1)..<4 { off += a[p][q] * a[p][q] } }
            if off < 1e-20 { break }
            for p in 0..<4 {
                for q in (p + 1)..<4 where abs(a[p][q]) > 1e-15 {
                    let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
                    let t = (theta >= 0 ? 1 : -1) / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot(), s = t * c
                    for k in 0..<4 {
                        let akp = a[k][p], akq = a[k][q]
                        a[k][p] = c * akp - s * akq
                        a[k][q] = s * akp + c * akq
                    }
                    for k in 0..<4 {
                        let apk = a[p][k], aqk = a[q][k]
                        a[p][k] = c * apk - s * aqk
                        a[q][k] = s * apk + c * aqk
                    }
                    for k in 0..<4 {
                        let vkp = v[k][p], vkq = v[k][q]
                        v[k][p] = c * vkp - s * vkq
                        v[k][q] = s * vkp + c * vkq
                    }
                }
            }
        }
        let best = (0..<4).max { a[$0][$0] < a[$1][$1] }!
        return (0..<4).map { v[$0][best] }
    }
}

/// De onde vem o tamanho do modelo.
nonisolated enum ScaleSource {
    /// Texto para o editor. Com fotos comuns, sem tapete e sem sensor de profundidade, o tamanho é só um palpite.
    static func note(model: URL, mode: ScanMode, images: [URL]) -> String {
        if let alignment = MatAlignment.load(forModel: model), alignment.removesFloor ?? true { return "Escala real, medida pelo tapete." }
        if mode == .lidar { return "Escala real, medida pelo LiDAR." }
        if mode == .trueDepth { return "Escala real, medida pelo TrueDepth." }
        if images.prefix(3).contains(where: { CaptureFrameIO.depthData(from: $0) != nil }) { return "Escala medida pela profundidade das fotos." }
        return "Tamanho estimado: use \"Definir escala\" para informar uma medida real."
    }
}

nonisolated extension ScanMesh {
    /// Leva o modelo para o referencial do tapete (escala real, Y para cima) e remove o tapete/piso.
    func aligned(by alignment: MatAlignment) -> ScanMesh {
        var m = self
        m.apply(transform: alignment.transform)
        guard alignment.removesFloor ?? true else { return m }
        let cut = m.removingGeometry(below: MatAlignment.floorThickness)
        return cut.positions.isEmpty ? m : cut
    }
}
