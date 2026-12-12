#if os(macOS)
import Foundation
import Accelerate
import SQLite3

/// Casamento de descritores SIFT do banco do COLMAP com Accelerate (BLAS), no lugar do casamento
/// do próprio COLMAP: a versão do Homebrew (4.2.1, sem CUDA) quebra no índice do faiss e a opção
/// de força bruta dela leva ~1 s por par de fotos. Aqui o produto escalar de todos os descritores
/// das duas fotos é uma multiplicação de matrizes (~10 ms por par).
///
/// Mesmas regras do COLMAP: teste de razão de Lowe (0,8), distância máxima (0,7, descritores
/// normalizados) e verificação cruzada. As correspondências vão para o COLMAP no formato "raw"
/// (`matches_importer --match_type raw`), que faz a verificação geométrica.
nonisolated enum SiftMatcher {

    struct Parameters: Sendable {
        var maxRatio: Float = 0.8
        var maxDistance: Float = 0.7
        var crossCheck = true
        /// Pares com menos correspondências ficam de fora: quase nunca passam na verificação geométrica
        /// e são os mais lentos nela (o RANSAC vai até o máximo de iterações). Na captura real, 2/3 dos
        /// pares tinham menos de 50 e quase nenhum virou ligação útil.
        var minMatches = 40
    }

    /// Descritores de cada foto do banco (normalizados, linha a linha) e os nomes das fotos.
    struct Features {
        var names: [String]
        var descriptors: [[Float]]
        var counts: [Int]
    }

    static func readDatabase(_ path: String) -> Features? {
        var db: OpaquePointer?
        // Leitura e escrita: o banco do COLMAP usa WAL, e só leitura falha enquanto o arquivo -wal existe
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "SELECT images.name, descriptors.rows, descriptors.cols, descriptors.data FROM images JOIN descriptors ON images.image_id = descriptors.image_id ORDER BY images.name"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        var out = Features(names: [], descriptors: [], counts: [])
        while sqlite3_step(statement) == SQLITE_ROW {
            let name = String(cString: sqlite3_column_text(statement, 0))
            let rows = Int(sqlite3_column_int(statement, 1)), cols = Int(sqlite3_column_int(statement, 2))
            guard cols == 128, rows > 0, let blob = sqlite3_column_blob(statement, 3),
                  Int(sqlite3_column_bytes(statement, 3)) >= rows * cols else { continue }
            let bytes = blob.assumingMemoryBound(to: UInt8.self)
            var d = [Float](repeating: 0, count: rows * cols)
            for r in 0..<rows {
                var norm: Float = 0
                for c in 0..<cols {
                    let v = Float(bytes[r * cols + c])
                    d[r * cols + c] = v
                    norm += v * v
                }
                let inv = norm > 0 ? 1 / norm.squareRoot() : 0
                for c in 0..<cols { d[r * cols + c] *= inv }
            }
            out.names.append(name)
            out.descriptors.append(d)
            out.counts.append(rows)
        }
        return out
    }

    /// Correspondências (índice em `a`, índice em `b`) entre dois conjuntos de descritores.
    static func match(_ a: [Float], _ na: Int, _ b: [Float], _ nb: Int,
                      parameters p: Parameters = Parameters()) -> [(Int32, Int32)] {
        guard na > 1, nb > 1 else { return [] }
        // Produto escalar em blocos de linhas de `a` (limita a memória a ~16 MB por bloco)
        let block = max(1, min(na, 4_000_000 / nb))
        var bestB = [Int32](repeating: -1, count: na)
        var colBestDot = [Float](repeating: -2, count: nb)
        var colBest = [Int32](repeating: -1, count: nb)
        var dots = [Float](repeating: 0, count: block * nb)
        // Distância² = 2 − 2·dot para vetores unitários
        let maxDistanceDot = 1 - p.maxDistance * p.maxDistance / 2
        let ratio2 = p.maxRatio * p.maxRatio
        var start = 0
        while start < na {
            let rows = min(block, na - start)
            a.withUnsafeBufferPointer { ap in
                b.withUnsafeBufferPointer { bp in
                    dots.withUnsafeMutableBufferPointer { dp in
                        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(rows), Int32(nb), 128, 1,
                                    ap.baseAddress! + start * 128, 128, bp.baseAddress!, 128, 0, dp.baseAddress!, Int32(nb))
                    }
                }
            }
            dots.withUnsafeBufferPointer { dp in
                for r in 0..<rows {
                    let row = dp.baseAddress! + r * nb
                    var b1: Float = -2, b2: Float = -2, i1 = -1
                    for j in 0..<nb {
                        let v = row[j]
                        if v > b1 { b2 = b1; b1 = v; i1 = j } else if v > b2 { b2 = v }
                        if v > colBestDot[j] { colBestDot[j] = v; colBest[j] = Int32(start + r) }
                    }
                    // Razão das distâncias: d1² < razão² · d2²
                    let d1 = max(0, 2 - 2 * b1), d2 = max(0, 2 - 2 * b2)
                    if b1 >= maxDistanceDot, d1 < ratio2 * d2 { bestB[start + r] = Int32(i1) }
                }
            }
            start += rows
        }
        var out: [(Int32, Int32)] = []
        for i in 0..<na where bestB[i] >= 0 {
            let j = Int(bestB[i])
            if p.crossCheck && colBest[j] != Int32(i) { continue }
            out.append((Int32(i), Int32(j)))
        }
        return out
    }

    /// Casa todos os pares (ou só os de `pairs`) e devolve o texto para `matches_importer --match_type raw`.
    static func rawMatches(_ features: Features, pairs: [(Int, Int)]? = nil,
                           parameters: Parameters = Parameters()) -> String {
        let n = features.names.count
        let list = pairs ?? (0..<n).flatMap { i in ((i + 1)..<n).map { (i, $0) } }
        var blocks = [String](repeating: "", count: list.count)
        blocks.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: list.count) { k in
                let (i, j) = list[k]
                let m = match(features.descriptors[i], features.counts[i], features.descriptors[j], features.counts[j],
                              parameters: parameters)
                guard m.count >= parameters.minMatches else { return }
                var text = "\(features.names[i]) \(features.names[j])\n"
                text.reserveCapacity(m.count * 12)
                for (a, b) in m { text += "\(a) \(b)\n" }
                out[k] = text + "\n"
            }
        }
        return blocks.joined()
    }
}
#endif
