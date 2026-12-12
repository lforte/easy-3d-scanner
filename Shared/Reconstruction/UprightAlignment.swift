import Foundation
import CryptoKit
import simd

/// Direção da gravidade no momento de uma foto, medida pelo acelerômetro do iPhone
/// (arquivo `IMG_0001.gravity.json` ao lado da foto). Usada para deixar o modelo "em pé".
nonisolated struct GravityInfo: Codable, Sendable {
    /// Gravidade no referencial do aparelho (CMDeviceMotion.gravity, em g).
    var x: Double
    var y: Double
    var z: Double

    var vector: SIMD3<Float> { SIMD3(Float(x), Float(y), Float(z)) }

    static func sidecarURL(forImage image: URL) -> URL {
        image.deletingPathExtension().appendingPathExtension("gravity.json")
    }

    static func load(forImage image: URL) -> GravityInfo? {
        guard let data = try? Data(contentsOf: sidecarURL(forImage: image)) else { return nil }
        return try? JSONDecoder().decode(GravityInfo.self, from: data)
    }

    func save(forImage image: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.sidecarURL(forImage: image), options: .atomic)
    }
}

/// Arquivos auxiliares gravados ao lado das fotos (tapete, gravidade e máscara do filtro de profundidade),
/// que também vão para o Mac.
nonisolated enum CaptureSidecars {
    static let suffixes = [".mat.json", ".gravity.json", DepthMask.sidecarSuffix]

    static func isSidecar(_ name: String) -> Bool { suffixes.contains { name.hasSuffix($0) } }

    static func all(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { isSidecar($0.lastPathComponent) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// Calcula a rotação que deixa o modelo com o "para cima" real na vertical, a partir das poses de câmera
/// da fotogrametria e da gravidade medida em cada foto.
///
/// A fotogrametria devolve o modelo numa orientação arbitrária. Para cada foto sabemos onde a câmera estava
/// (pose no modelo) e para onde apontava a gravidade (no referencial do aparelho). A documentação não diz
/// exatamente como os eixos do aparelho correspondem aos da câmera (retrato/paisagem, espelhamento da câmera
/// frontal), então testamos todas as combinações de eixos e ficamos com a que dá o mesmo "para cima" em
/// todas as fotos. A combinação errada espalha as direções conforme a câmera gira em volta do objeto.
nonisolated enum UprightEstimator {

    struct Result {
        var rotation: simd_quatf
        /// Espalhamento das direções (0 = todas iguais).
        var spread: Float
        var cameraCount: Int
    }

    /// As 48 matrizes de troca de eixos com sinais (inclui espelhamentos: a câmera frontal espelha a imagem).
    static let axisCandidates: [simd_float3x3] = {
        let perms = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        var out: [simd_float3x3] = []
        for p in perms {
            for signs in 0..<8 {
                var cols = [SIMD3<Float>](repeating: .zero, count: 3)
                for i in 0..<3 {
                    var c = SIMD3<Float>.zero
                    c[p[i]] = (signs >> i) & 1 == 0 ? 1 : -1
                    cols[i] = c
                }
                out.append(simd_float3x3(columns: (cols[0], cols[1], cols[2])))
            }
        }
        return out
    }()

    /// - Parameters:
    ///   - rotations: rotação de cada pose de câmera (como a fotogrametria devolve).
    ///   - translations: translação de cada pose, na mesma ordem.
    ///   - gravity: gravidade no referencial do aparelho, na mesma ordem.
    static func estimate(rotations: [simd_quatf], translations: [SIMD3<Float>], gravity: [SIMD3<Float>]) -> Result? {
        guard rotations.count == gravity.count, rotations.count == translations.count, rotations.count >= 5 else { return nil }
        let ups = gravity.map { simd_normalize(-$0) }

        // Se as câmeras quase não giraram, qualquer combinação "concorda" e não há como decidir.
        let axes = rotations.map { $0.act(SIMD3<Float>(0, 0, 1)) }
        let meanAxis = simd_length(axes.reduce(.zero, +) / Float(axes.count))
        guard meanAxis < 0.985 else { return nil }

        struct Candidate { var up: SIMD3<Float>; var spread: Float; var inverse: Bool }
        var candidates: [Candidate] = []
        for inverse in [false, true] {
            for q in axisCandidates {
                var sum = SIMD3<Float>.zero
                for (r, u) in zip(rotations, ups) {
                    sum += (inverse ? r.inverse : r).act(q * u)
                }
                let mean = sum / Float(ups.count)
                let length = simd_length(mean)
                guard length > 1e-4 else { continue }
                candidates.append(Candidate(up: mean / length, spread: 1 - length, inverse: inverse))
            }
        }
        candidates.sort { $0.spread < $1.spread }
        guard let best = candidates.first, best.spread < 0.06 else { return nil }
        // Direções quase tão consistentes quanto a melhor. Quando o celular só inclina para frente e para trás
        // (sem girar de lado), "para cima" e "para baixo" empatam: o sinal é decidido pela altura das câmeras.
        let tied = candidates.filter { $0.spread < best.spread + 0.01 }
        guard tied.allSatisfy({ abs(simd_dot($0.up, best.up)) > 0.9 }) else { return nil }

        var up = best.up
        if tied.contains(where: { simd_dot($0.up, best.up) < 0 }) {
            let height = cameraHeight(rotations: rotations, translations: translations, inverse: best.inverse, up: up)
            // As câmeras ficam no nível do objeto ou acima dele (fotos de baixo para cima são raras)
            if height < 0 { up = -up }
        }
        return Result(rotation: simd_quatf(from: up, to: SIMD3(0, 1, 0)), spread: best.spread, cameraCount: ups.count)
    }

    /// Altura média das câmeras em relação ao ponto que todas olham (o objeto), na direção `up`.
    /// O ponto é o mais próximo de todos os eixos ópticos; a reta do eixo não depende de a câmera
    /// olhar para +Z ou −Z, então essa convenção não importa aqui.
    static func cameraHeight(rotations: [simd_quatf], translations: [SIMD3<Float>], inverse: Bool, up: SIMD3<Float>) -> Float {
        var positions: [SIMD3<Float>] = []
        var directions: [SIMD3<Float>] = []
        for (r, t) in zip(rotations, translations) {
            if inverse {
                // Pose modelo → câmera: centro da câmera = −R⁻¹·t
                positions.append(-r.inverse.act(t))
                directions.append(r.inverse.act(SIMD3(0, 0, 1)))
            } else {
                positions.append(t)
                directions.append(r.act(SIMD3(0, 0, 1)))
            }
        }
        var a = simd_float3x3()
        var b = SIMD3<Float>.zero
        for (c, d) in zip(positions, directions) {
            let p = matrix_identity_float3x3 - simd_float3x3(columns: (d * d.x, d * d.y, d * d.z))
            a += p
            b += p * c
        }
        let center = abs(a.determinant) > 1e-6 ? a.inverse * b : positions.reduce(.zero, +) / Float(positions.count)
        return positions.map { simd_dot($0 - center, up) }.reduce(0, +) / Float(positions.count)
    }
}


/// Impressão digital de uma captura: SHA-256 da lista "nome:tamanho" das fotos.
/// O Mac guarda as fotos com o mesmo nome e conteúdo que o iPhone enviou, então a impressão é igual
/// nos dois lados. Serve para religar trabalhos antigos (de antes do código único) aos projetos do iPhone.
nonisolated enum CaptureFingerprint {
    static func make(imagesFolder: URL) -> String? {
        let images = PhotogrammetryEngine.imageURLs(in: imagesFolder)
        guard !images.isEmpty else { return nil }
        let lines = images.map { url -> String in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return "\(url.lastPathComponent):\(size)"
        }
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
