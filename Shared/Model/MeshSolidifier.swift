import Foundation
import CoreGraphics
import ImageIO
import simd

/// Transforma o escaneamento num sólido fechado ("watertight"), que o fatiador da impressora 3D aceita.
///
/// - **Fechar buracos** (preferido): mantém a malha e a textura originais e tapa só o que está aberto. A base
///   recortada vira um plano; os outros buracos recebem uma superfície suave.
/// - **Refazer a superfície**: para nuvens de pontos e malhas defeituosas. Marca num volume o que é lado de
///   fora, e o que sobra é o sólido. A textura vira cor por vértice.
///
/// É geometria, não um modelo generativo: o que a câmera não viu é tapado de forma lisa, não inventado.
nonisolated enum MeshSolidifier {

    struct Report: Sendable, Equatable {
        /// Arestas com um só lado: onde a malha está aberta.
        var openEdges = 0
        /// Arestas com três ou mais faces, ou com faces viradas para lados contrários.
        var badEdges = 0
        /// Volume interno (m³). Só faz sentido com a malha fechada.
        var volume: Double = 0
        var isWatertight: Bool { openEdges == 0 && badEdges == 0 && volume > 0 }
    }

    struct Result: Sendable {
        var mesh: ScanMesh
        var filledHoles: Int
        /// `true` se a superfície precisou ser refeita (perde a textura e ganha cor por vértice).
        var rebuilt: Bool
        var report: Report
    }

    enum Failure: LocalizedError {
        case empty, impossible
        var errorDescription: String? {
            switch self {
            case .empty: return "O modelo está vazio."
            case .impossible: return "Não foi possível fechar este modelo: faltam lados demais. Capture mais ângulos."
            }
        }
    }

    // MARK: Verificação

    static func check(_ mesh: ScanMesh) -> Report {
        guard !mesh.triangles.isEmpty else { return Report(openEdges: 0, badEdges: 0, volume: 0) }
        let weld = mesh.weldedVertexIDs()
        return check(triangles: mesh.triangles.map { SIMD3(weld[Int($0.x)], weld[Int($0.y)], weld[Int($0.z)]) }, positions: mesh.positions)
    }

    private static func key(_ a: Int, _ b: Int) -> UInt64 { UInt64(UInt32(a)) << 32 | UInt64(UInt32(b)) }

    private static func check(triangles: [SIMD3<Int>], positions: [SIMD3<Float>]) -> Report {
        // Cada aresta de uma malha fechada aparece exatamente uma vez em cada sentido
        var balance: [UInt64: (forward: Int32, backward: Int32)] = [:]
        balance.reserveCapacity(triangles.count * 3 / 2)
        var volume = 0.0
        for t in triangles where t.x != t.y && t.y != t.z && t.x != t.z {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] {
                if a < b { balance[key(a, b), default: (0, 0)].forward += 1 } else { balance[key(b, a), default: (0, 0)].backward += 1 }
            }
            let a = SIMD3<Double>(positions[t.x]), b = SIMD3<Double>(positions[t.y]), c = SIMD3<Double>(positions[t.z])
            volume += simd_dot(a, simd_cross(b, c)) / 6
        }
        var report = Report(volume: volume)
        for e in balance.values {
            if e.forward + e.backward == 1 { report.openEdges += 1 } else if e.forward != 1 || e.backward != 1 { report.badEdges += 1 }
        }
        return report
    }

    // MARK: Fechamento

    /// Fecha o modelo. Tenta manter a malha original; se não der, refaz a superfície.
    /// - Parameter resolution: voxels no lado maior, quando a superfície é refeita.
    static func solidify(_ mesh: ScanMesh, resolution: Int = 200) throws -> Result {
        guard !mesh.positions.isEmpty else { throw Failure.empty }
        if !mesh.isPointCloud {
            // Encostar a base num plano pode juntar vértices vizinhos; se isso atrapalhar, tenta sem
            for flat in [true, false] {
                guard let (closed, holes) = fillHoles(mesh, flattensBase: flat) else { break }
                let report = check(closed)
                if report.isWatertight { return Result(mesh: closed, filledHoles: holes, rebuilt: false, report: report) }
            }
        }
        var rebuilt = try rebuild(mesh, resolution: resolution)
        var report = check(rebuilt)
        if !report.isWatertight, let (repaired, _) = fillHoles(rebuilt, flattensBase: false) {
            // Onde duas paredes se encostam, a grade pode gerar uma aresta com quatro faces: refaz só ali
            rebuilt = repaired
            report = check(repaired)
        }
        guard report.isWatertight else { throw Failure.impossible }
        return Result(mesh: rebuilt, filledHoles: 0, rebuilt: true, report: report)
    }

    /// Tapa os buracos mantendo a malha. `nil` quando a malha é defeituosa demais para isso.
    static func fillHoles(_ source: ScanMesh, flattensBase: Bool = true) -> (ScanMesh, Int)? {
        var mesh = source
        let weld = mesh.weldedVertexIDs()

        // Só faces de verdade, sem repetição
        var seen = Set<SIMD3<Int>>()
        var kept: [Int] = []
        for (i, t) in mesh.triangles.enumerated() {
            let a = weld[Int(t.x)], b = weld[Int(t.y)], c = weld[Int(t.z)]
            guard a != b, b != c, a != c else { continue }
            let low = min(a, b, c), high = max(a, b, c)
            if seen.insert(SIMD3(low, a + b + c - low - high, high)).inserted { kept.append(i) }
        }

        // Tira as faces de arestas defeituosas (os buracos que ficam são tapados depois) e as pontas soltas
        for _ in 0..<6 {
            var uses: [UInt64: [Int32]] = [:]
            uses.reserveCapacity(kept.count * 3)
            func edges(_ i: Int) -> [(Int, Int)] {
                let t = mesh.triangles[i]
                let a = weld[Int(t.x)], b = weld[Int(t.y)], c = weld[Int(t.z)]
                return [(a, b), (b, c), (c, a)]
            }
            for i in kept { for (a, b) in edges(i) { uses[key(a, b), default: []].append(Int32(i)) } }
            var bad = Set<Int>()
            for list in uses.values where list.count > 1 { for i in list { bad.insert(Int(i)) } }
            // Face presa por uma aresta só: farrapo na borda, que deixaria o contorno do buraco serrilhado
            for i in kept where edges(i).filter({ uses[key($0.1, $0.0)] == nil }).count >= 2 { bad.insert(i) }
            if bad.isEmpty { break }
            kept.removeAll { bad.contains($0) }
        }
        guard kept.count > source.triangles.count / 2 else { return nil }
        mesh = source.keepingTriangles(kept)

        // Pedacinhos soltos viram "bolhas" ao serem fechados: ficam só as partes relevantes
        let parts = mesh.connectedComponents()
        guard let biggest = parts.first else { return nil }
        let relevant = parts.filter { $0.count * 50 >= biggest.count }
        if relevant.count < parts.count { mesh = mesh.keepingTriangles(relevant.flatMap { $0 }) }

        let ids = mesh.weldedVertexIDs()
        guard let loops = boundaryLoops(mesh, ids: ids) else { return nil }
        guard !loops.isEmpty else { return (mesh, 0) }

        // Base: o contorno grande lá embaixo é encostado num plano, para a peça ficar em pé na impressora
        let bounds = mesh.bounds, height = bounds.max.y - bounds.min.y
        var moved: [Int: SIMD3<Float>] = [:]
        for loop in loops where flattensBase {
            let ys = loop.map { mesh.positions[$0].y }
            let box = loop.reduce((SIMD3<Float>(repeating: .infinity), SIMD3<Float>(repeating: -.infinity))) {
                (simd_min($0.0, mesh.positions[$1]), simd_max($0.1, mesh.positions[$1]))
            }
            let wide = simd_length((box.1 - box.0) * SIMD3(1, 0, 1)) > simd_length((bounds.max - bounds.min) * SIMD3(1, 0, 1)) * 0.2
            guard wide, ys.max()! - bounds.min.y < height * 0.04 else { continue }
            for v in loop { moved[v] = SIMD3(mesh.positions[v].x, bounds.min.y, mesh.positions[v].z) }
        }
        if !moved.isEmpty {
            // Todas as cópias do mesmo ponto (emendas da textura) andam juntas
            for i in mesh.positions.indices { if let p = moved[ids[i]] { mesh.positions[i] = p } }
        }

        let texture = mesh.hasTexture ? mesh.textureURL.flatMap(TextureSampler.init) : nil
        for loop in loops { fill(loop, in: &mesh, texture: texture) }
        // As normais da malha original ficam; só a parte nova é calculada em `fill`
        var report = check(mesh)
        if report.volume < 0, report.openEdges == 0, report.badEdges == 0 {
            // Malha do avesso
            mesh.triangles = mesh.triangles.map { SIMD3($0.x, $0.z, $0.y) }
            mesh.normals = mesh.normals.map { -$0 }
            report = check(mesh)
        }
        return (mesh, loops.count)
    }

    /// Contornos dos buracos, no sentido em que a tampa deve ser costurada. Cada um passa uma vez por vértice.
    private static func boundaryLoops(_ mesh: ScanMesh, ids: [Int]) -> [[Int]]? {
        var directed = Set<UInt64>()
        for t in mesh.triangles {
            let a = ids[Int(t.x)], b = ids[Int(t.y)], c = ids[Int(t.z)]
            directed.insert(key(a, b)); directed.insert(key(b, c)); directed.insert(key(c, a))
        }
        // A tampa percorre a borda no sentido contrário ao da face vizinha
        var next: [Int: [Int]] = [:]
        for e in directed {
            let a = Int(e >> 32), b = Int(e & 0xFFFF_FFFF)
            if !directed.contains(key(b, a)) { next[b, default: []].append(a) }
        }
        var loops: [[Int]] = []
        for start in next.keys.sorted() {
            while let first = next[start]?.popLast() {
                var path = [start], position = [start: 0], current = first
                while true {
                    if let i = position[current] {
                        // Fechou uma volta (inteira, ou um "oito" que passa duas vezes pelo mesmo ponto)
                        loops.append(Array(path[i...]))
                        for v in path[(i + 1)...] { position[v] = nil }
                        path.removeSubrange((i + 1)...)
                        if i == 0 { break }
                    } else {
                        position[current] = path.count
                        path.append(current)
                    }
                    guard let following = next[current]?.popLast() else { return nil }
                    current = following
                }
            }
        }
        return loops.filter { $0.count >= 3 }
    }

    /// Tapa um buraco: anéis do contorno até o centro, depois alisados.
    private static func fill(_ loop: [Int], in mesh: inout ScanMesh, texture: TextureSampler?) {
        let n = loop.count
        let rim = loop.map { mesh.positions[$0] }
        // A tampa inteira usa a cor do vértice da borda mais parecido com a média: cor lisa, sem listras
        func color(_ v: Int) -> SIMD3<Float> {
            if let texture { return texture.color(mesh.uvs[v]) }
            return mesh.hasColors ? mesh.colors[v] : .zero
        }
        let mean = loop.reduce(SIMD3<Float>.zero) { $0 + color($1) } / Float(n)
        let source = loop.min { simd_distance_squared(color($0), mean) < simd_distance_squared(color($1), mean) } ?? loop[0]
        var patch: [SIMD3<Float>] = rim
        var faces: [SIMD3<Int>] = []
        if n == 3 {
            faces = [SIMD3(0, 1, 2)]
        } else {
            let center = rim.reduce(.zero, +) / Float(n)
            let perimeter = (0..<n).reduce(Float(0)) { $0 + simd_distance(rim[$1], rim[($1 + 1) % n]) }
            let radius = rim.reduce(Float(0)) { $0 + simd_distance($1, center) } / Float(n)
            let rings = min(24, max(1, Int((radius / max(perimeter / Float(n), 1e-9)).rounded())))
            for r in 1..<max(rings, 1) {
                let t = Float(r) / Float(rings)
                patch += rim.map { $0 + (center - $0) * t }
            }
            let middle = patch.count
            patch.append(center)
            for r in 0..<max(rings - 1, 0) {
                for i in 0..<n {
                    let a = r * n + i, b = r * n + (i + 1) % n
                    faces.append(SIMD3(a, b, b + n))
                    faces.append(SIMD3(a, b + n, a + n))
                }
            }
            let last = (max(rings, 1) - 1) * n
            for i in 0..<n { faces.append(SIMD3(last + i, last + (i + 1) % n, middle)) }

            // Alisa por dentro com a borda presa: vira uma película esticada, sem o bico no centro
            var neighbors = [Set<Int>](repeating: [], count: patch.count)
            for f in faces { for (a, b) in [(f.x, f.y), (f.y, f.z), (f.z, f.x)] { neighbors[a].insert(b); neighbors[b].insert(a) } }
            for _ in 0..<min(80, rings * 6) {
                var smooth = patch
                for v in n..<patch.count {
                    smooth[v] = neighbors[v].reduce(SIMD3<Float>.zero) { $0 + patch[$1] } / Float(neighbors[v].count)
                }
                patch = smooth
            }
        }

        let hasNormals = mesh.hasNormals, hasColors = mesh.hasColors, hasUVs = mesh.hasUVs
        for f in faces {
            let p = [patch[f.x], patch[f.y], patch[f.z]]
            let cross = simd_cross(p[1] - p[0], p[2] - p[0])
            let normal = simd_length(cross) > 0 ? simd_normalize(cross) : SIMD3<Float>(0, -1, 0)
            // Vértices próprios por face, todos com o mesmo ponto da textura: três pontos diferentes
            // atravessariam pedaços sem relação da imagem
            let base = UInt32(mesh.positions.count)
            mesh.positions += p
            if hasNormals { mesh.normals += [normal, normal, normal] }
            if hasColors { mesh.colors += [SIMD3<Float>](repeating: mesh.colors[source], count: 3) }
            if hasUVs { mesh.uvs += [SIMD2<Float>](repeating: mesh.uvs[source], count: 3) }
            mesh.triangles.append(SIMD3(base, base + 1, base + 2))
        }
    }

    // MARK: Superfície refeita

    private struct Sample { var p: SIMD3<Float>; var normal: SIMD3<Float>; var color: SIMD3<Float> }

    static func rebuild(_ mesh: ScanMesh, resolution: Int) throws -> ScanMesh {
        let bounds = mesh.bounds, size = bounds.max - bounds.min
        let longest = simd_reduce_max(size)
        guard longest > 0 else { throw Failure.impossible }
        let h = longest / Float(max(32, resolution))
        let samples = surfaceSamples(mesh, spacing: h * 0.7)

        // Fecha frestas cada vez maiores até o interior ficar isolado do lado de fora. Se nem assim, o que
        // falta deve ser a base (a câmera não vê o que está encostado na mesa): tapa e tenta de novo.
        let base = baseSamples(samples, bounds: bounds, spacing: h * 0.7)
        for extra in [[], base] {
            for reach in [Float(1.6), 3, 5, 8] {
                if let result = shrinkWrap(samples + extra, bounds: bounds, h: h, reach: reach, name: mesh.name) { return result }
            }
        }
        throw Failure.impossible
    }

    /// Pontos cobrindo a pegada do objeto na altura mais baixa, dentro do contorno dos pontos perto dela.
    private static func baseSamples(_ samples: [Sample], bounds: (min: SIMD3<Float>, max: SIMD3<Float>), spacing: Float) -> [Sample] {
        let floor = bounds.min.y, reach = max((bounds.max.y - floor) * 0.05, spacing * 2)
        let low = samples.filter { $0.p.y < floor + reach }
        let hull = ConvexHull.of(low.map { SIMD2($0.p.x, $0.p.z) })
        guard hull.count >= 3 else { return [] }
        let color = low.reduce(SIMD3<Float>.zero) { $0 + $1.color } / Float(low.count)
        func contains(_ q: SIMD2<Float>) -> Bool {
            hull.indices.allSatisfy { i in
                let a = hull[i], b = hull[(i + 1) % hull.count]
                return (b.x - a.x) * (q.y - a.y) - (b.y - a.y) * (q.x - a.x) >= 0
            }
        }
        var out: [Sample] = []
        for x in stride(from: bounds.min.x, through: bounds.max.x, by: spacing) {
            for z in stride(from: bounds.min.z, through: bounds.max.z, by: spacing) where contains(SIMD2(x, z)) {
                out.append(Sample(p: SIMD3(x, floor, z), normal: SIMD3(0, -1, 0), color: color))
            }
        }
        return out
    }

    private static func shrinkWrap(_ samples: [Sample], bounds: (min: SIMD3<Float>, max: SIMD3<Float>), h: Float, reach: Float,
                                   name: String) -> ScanMesh? {
        let margin = Int(reach.rounded(.up)) + 3
        let origin = bounds.min - SIMD3(repeating: Float(margin) * h)
        let extent = (bounds.max - bounds.min) / h
        let dims = SIMD3<Int>(extent.rounded(.up)) &+ (2 * margin + 1)
        let count = dims.x * dims.y * dims.z
        @inline(__always) func index(_ x: Int, _ y: Int, _ z: Int) -> Int { x + dims.x * (y + dims.y * z) }

        // Amostra mais próxima em cada voxel tocado pela superfície
        var nearest = [Int32](repeating: -1, count: count)
        var near2 = [Float](repeating: .infinity, count: count)
        for (i, s) in samples.enumerated() {
            let g = (s.p - origin) / h
            let c = SIMD3<Int>(g.rounded(.toNearestOrAwayFromZero))
            for z in (c.z - 1)...(c.z + 1) { for y in (c.y - 1)...(c.y + 1) { for x in (c.x - 1)...(c.x + 1) {
                let d = simd_distance_squared(g, SIMD3(Float(x), Float(y), Float(z)))
                let j = index(x, y, z)
                if d < near2[j] { near2[j] = d; nearest[j] = Int32(i) }
            } } }
        }

        // Lado de fora: tudo que se alcança pela borda do volume sem passar perto da superfície
        var distance = [Float](repeating: 1e12, count: count)
        for i in 0..<count where near2[i] < 3 { distance[i] = near2[i] }
        squaredDistance(&distance, dims: dims)
        let limit = reach * reach
        var outside = [Bool](repeating: false, count: count)
        var stack = [index(0, 0, 0)]
        outside[stack[0]] = true
        let steps = [1, -1, dims.x, -dims.x, dims.x * dims.y, -dims.x * dims.y]
        while let i = stack.popLast() {
            let x = i % dims.x, y = i / dims.x % dims.y, z = i / (dims.x * dims.y)
            let allowed = [x + 1 < dims.x, x > 0, y + 1 < dims.y, y > 0, z + 1 < dims.z, z > 0]
            for k in 0..<6 where allowed[k] {
                let j = i + steps[k]
                if !outside[j], distance[j] > limit {
                    outside[j] = true
                    stack.append(j)
                }
            }
        }
        // Tem miolo? Voxels longe da superfície que o lado de fora não alcançou
        let enclosed = (0..<count).reduce(0) { $0 + (!outside[$1] && distance[$1] > limit ? 1 : 0) }
        let touched = (0..<count).reduce(0) { $0 + (near2[$1] < 1 ? 1 : 0) }
        guard Double(enclosed) > max(20, Double(touched) * 0.05) else { return nil }

        // Devolve ao lado de fora a folga usada para tapar as frestas: a superfície volta ao lugar
        var toOutside = [Float](repeating: 1e12, count: count)
        for i in 0..<count where outside[i] { toOutside[i] = 0 }
        squaredDistance(&toOutside, dims: dims)
        var field = toOutside.map { reach - $0.squareRoot() } // positivo fora, negativo dentro
        blur(&field, dims: dims)

        let volume = TSDFVolume(origin: origin, voxelSize: h, dims: dims, truncation: h, tsdf: field,
                                weight: [Float](repeating: 1, count: count), color: [])
        var mesh = volume.extractMesh(name: name)
        guard !mesh.triangles.isEmpty else { return nil }
        // Só a casca externa: vazios internos não interessam para imprimir
        mesh = mesh.largestConnectedComponent()

        // Encosta cada vértice na superfície medida e pega a cor dali
        mesh.computeNormals()
        var colors = [SIMD3<Float>](repeating: SIMD3(repeating: 0.7), count: mesh.positions.count)
        var lastColor = SIMD3<Float>(repeating: 0.7)
        for i in mesh.positions.indices {
            let p = mesh.positions[i]
            let g = SIMD3<Int>(((p - origin) / h).rounded(.toNearestOrAwayFromZero))
            let j = Int(nearest[index(g.x, g.y, g.z)])
            if j >= 0 {
                let s = samples[j]
                lastColor = s.color
                let offset = simd_dot(s.p - p, mesh.normals[i])
                if abs(offset) < h * 1.2 { mesh.positions[i] = p + mesh.normals[i] * offset * 0.8 }
            }
            colors[i] = lastColor
        }
        mesh.colors = colors
        smooth(&mesh, passes: 2)
        mesh.computeNormals()
        return mesh
    }

    /// Pontos espalhados pela superfície, com cor (da textura, se houver).
    private static func surfaceSamples(_ mesh: ScanMesh, spacing: Float) -> [Sample] {
        let gray = SIMD3<Float>(repeating: 0.7)
        if mesh.isPointCloud {
            return mesh.positions.indices.map {
                Sample(p: mesh.positions[$0], normal: mesh.hasNormals ? mesh.normals[$0] : .zero, color: mesh.hasColors ? mesh.colors[$0] : gray)
            }
        }
        let texture = mesh.hasTexture ? mesh.textureURL.flatMap(TextureSampler.init) : nil
        var out: [Sample] = []
        for t in mesh.triangles {
            let i = [Int(t.x), Int(t.y), Int(t.z)]
            let a = mesh.positions[i[0]], b = mesh.positions[i[1]], c = mesh.positions[i[2]]
            let longest = max(simd_distance(a, b), simd_distance(b, c), simd_distance(c, a))
            let normal = simd_cross(b - a, c - a)
            let steps = min(200, max(1, Int((longest / spacing).rounded(.up))))
            for u in 0...steps {
                for v in 0...(steps - u) {
                    let wb = Float(u) / Float(steps), wc = Float(v) / Float(steps), wa = 1 - wb - wc
                    var color = gray
                    if let texture {
                        color = texture.color(mesh.uvs[i[0]] * wa + mesh.uvs[i[1]] * wb + mesh.uvs[i[2]] * wc)
                    } else if mesh.hasColors {
                        color = mesh.colors[i[0]] * wa + mesh.colors[i[1]] * wb + mesh.colors[i[2]] * wc
                    }
                    out.append(Sample(p: a * wa + b * wb + c * wc, normal: normal, color: color))
                }
            }
        }
        return out
    }

    /// Distância ao quadrado até o ponto marcado mais próximo (Felzenszwalb e Huttenlocher), eixo por eixo.
    private static func squaredDistance(_ f: inout [Float], dims: SIMD3<Int>) {
        let strides = [1, dims.x, dims.x * dims.y], sizes = [dims.x, dims.y, dims.z]
        f.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let data = buffer
            for axis in 0..<3 {
                let n = sizes[axis], step = strides[axis]
                let other = (0..<3).filter { $0 != axis }
                let outer = sizes[other[1]], inner = sizes[other[0]], so = strides[other[1]], si = strides[other[0]]
                DispatchQueue.concurrentPerform(iterations: outer) { o in
                    var line = [Float](repeating: 0, count: n), z = [Float](repeating: 0, count: n + 1)
                    var v = [Int](repeating: 0, count: n)
                    for i in 0..<inner {
                        let base = o * so + i * si
                        for q in 0..<n { line[q] = data[base + q * step] }
                        var k = 0
                        v[0] = 0; z[0] = -.infinity; z[1] = .infinity
                        for q in 1..<n {
                            var s: Float
                            repeat {
                                let r = v[k]
                                s = ((line[q] + Float(q * q)) - (line[r] + Float(r * r))) / Float(2 * q - 2 * r)
                                if s <= z[k], k > 0 { k -= 1 } else { break }
                            } while true
                            if s > z[k] { k += 1 }
                            v[k] = q; z[k] = k == 0 ? -.infinity : s; z[k + 1] = .infinity
                        }
                        k = 0
                        for q in 0..<n {
                            while z[k + 1] < Float(q) { k += 1 }
                            let d = Float(q - v[k])
                            data[base + q * step] = d * d + line[v[k]]
                        }
                    }
                }
            }
        }
    }

    /// Média 1-2-1 nos três eixos: tira os degraus da grade.
    private static func blur(_ f: inout [Float], dims: SIMD3<Int>) {
        for step in [1, dims.x, dims.x * dims.y] {
            let source = f
            for i in step..<(f.count - step) { f[i] = (source[i - step] + 2 * source[i] + source[i + step]) / 4 }
        }
    }

    /// Alisamento de Taubin: tira o tremor sem encolher a peça.
    private static func smooth(_ mesh: inout ScanMesh, passes: Int) {
        for _ in 0..<passes {
            for factor in [Float(0.5), -0.53] {
                var sum = [SIMD3<Float>](repeating: .zero, count: mesh.positions.count)
                var n = [Float](repeating: 0, count: mesh.positions.count)
                for t in mesh.triangles {
                    for (a, b) in [(Int(t.x), Int(t.y)), (Int(t.y), Int(t.z)), (Int(t.z), Int(t.x))] {
                        sum[a] += mesh.positions[b]; n[a] += 1
                    }
                }
                for i in mesh.positions.indices where n[i] > 0 {
                    mesh.positions[i] += (sum[i] / n[i] - mesh.positions[i]) * factor
                }
            }
        }
    }
}

/// Lê a cor de um ponto da textura.
nonisolated struct TextureSampler: Sendable {
    private let width: Int
    private let height: Int
    private let pixels: [UInt8]

    init?(_ url: URL) {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 4096]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        width = w
        height = h
        pixels = data
    }

    /// Coordenadas de textura com a origem embaixo à esquerda (as de `ScanMesh.uvs`).
    func color(_ uv: SIMD2<Float>) -> SIMD3<Float> {
        let x = min(max(Int(uv.x * Float(width)), 0), width - 1), y = min(max(Int((1 - uv.y) * Float(height)), 0), height - 1)
        let i = (y * width + x) * 4
        return SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2])) / 255
    }
}
