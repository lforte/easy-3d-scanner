import Foundation
import simd

/// Volume TSDF (função de distância truncada com sinal), a técnica do KinectFusion.
///
/// Cada voxel guarda a distância até a superfície mais próxima ao longo do raio da câmera,
/// truncada em ±`truncation` e normalizada para −1...1: positivo na frente da superfície (espaço
/// livre), negativo atrás (dentro do objeto). Cada mapa de profundidade é "fundido" fazendo a média
/// ponderada com o que já havia, o que cancela o ruído do sensor. A malha é a superfície onde o valor
/// passa por zero.
nonisolated struct TSDFVolume: Sendable {
    /// Canto mínimo do volume (metros).
    let origin: SIMD3<Float>
    let voxelSize: Float
    /// Número de voxels em cada eixo.
    let dims: SIMD3<Int>
    let truncation: Float
    private(set) var tsdf: [Float]
    private(set) var weight: [Float]
    /// Cor média (RGB 0...1) e, em `w`, o peso acumulado da cor.
    private(set) var color: [SIMD4<Float>]

    init(origin: SIMD3<Float>, voxelSize: Float, dims: SIMD3<Int>, truncation: Float) {
        precondition(voxelSize > 0 && dims.x > 1 && dims.y > 1 && dims.z > 1)
        self.origin = origin
        self.voxelSize = voxelSize
        self.dims = dims
        self.truncation = truncation
        let count = dims.x * dims.y * dims.z
        tsdf = [Float](repeating: 1, count: count)
        weight = [Float](repeating: 0, count: count)
        color = [SIMD4<Float>](repeating: .zero, count: count)
    }

    /// Volume já preenchido (ex.: lido de volta da GPU por `MetalTSDFIntegrator`).
    init(origin: SIMD3<Float>, voxelSize: Float, dims: SIMD3<Int>, truncation: Float,
         tsdf: [Float], weight: [Float], color: [SIMD4<Float>]) {
        let count = dims.x * dims.y * dims.z
        precondition(tsdf.count == count && weight.count == count && (color.count == count || color.isEmpty))
        self.origin = origin
        self.voxelSize = voxelSize
        self.dims = dims
        self.truncation = truncation
        self.tsdf = tsdf
        self.weight = weight
        self.color = color.isEmpty ? [SIMD4<Float>](repeating: .zero, count: count) : color
    }

    /// Volume que cobre a caixa informada com no máximo `maxVoxels` voxels.
    /// - Parameters:
    ///   - minVoxelSize: menor voxel aceito (abaixo disso o ruído do sensor domina).
    ///   - truncationVoxels: truncamento em número de voxels.
    static func fitting(min lo: SIMD3<Float>, max hi: SIMD3<Float>, maxVoxels: Int,
                        minVoxelSize: Float, truncationVoxels: Float = 4, minTruncation: Float = 0.004) -> TSDFVolume {
        let size = simd_max(hi - lo, SIMD3(repeating: minVoxelSize * 4))
        var voxel = max(minVoxelSize, cbrt(size.x * size.y * size.z / Float(max(8, maxVoxels))))
        // Arredondamentos podem passar um pouco do limite: aumenta o voxel até caber
        while true {
            let d = SIMD3<Int>((size / voxel).rounded(.up)) &+ 1
            if d.x * d.y * d.z <= maxVoxels || voxel > 1 { break }
            voxel *= 1.02
        }
        let dims = simd_max(SIMD3<Int>((size / voxel).rounded(.up)) &+ 1, SIMD3(repeating: 2))
        let truncation = max(minTruncation, voxel * truncationVoxels)
        return TSDFVolume(origin: lo, voxelSize: voxel, dims: dims, truncation: truncation)
    }

    var voxelCount: Int { dims.x * dims.y * dims.z }

    @inline(__always) func index(_ x: Int, _ y: Int, _ z: Int) -> Int { x + dims.x * (y + dims.y * z) }

    /// Centro do voxel (x, y, z) em metros.
    @inline(__always) func position(_ x: Int, _ y: Int, _ z: Int) -> SIMD3<Float> {
        origin + SIMD3(Float(x), Float(y), Float(z)) * voxelSize
    }

    /// Valor TSDF e peso do voxel (para testes e depuração).
    func sample(_ x: Int, _ y: Int, _ z: Int) -> (tsdf: Float, weight: Float) {
        let i = index(x, y, z)
        return (tsdf[i], weight[i])
    }

    /// Funde um mapa de profundidade, visto pela câmera em `cameraToWorld`.
    mutating func integrate(_ frame: DepthFrame, cameraToWorld: simd_float4x4, maxWeight: Float = 64) {
        let worldToCamera = cameraToWorld.rigidInverse
        let r = worldToCamera.upperLeft3x3
        let t = worldToCamera.translation
        let k = frame.intrinsics
        let width = frame.width, height = frame.height
        let depth = frame.depth, rgb = frame.rgb
        let hasColor = !rgb.isEmpty
        let nx = dims.x, ny = dims.y, nz = dims.z
        let origin = origin, voxel = voxelSize, trunc = truncation
        // Ponto do voxel (0,0,z) e passos ao andar em x/y, já no referencial da câmera
        let stepX = r * SIMD3(voxel, 0, 0), stepY = r * SIMD3(0, voxel, 0), stepZ = r * SIMD3(0, 0, voxel)
        let base = r * origin + t

        // Tira os arrays de `self` para poder escrevê-los em paralelo sem cópias
        var tsdfValues = tsdf, weights = weight, colors = color
        tsdf = []
        weight = []
        color = []
        defer {
            tsdf = tsdfValues
            weight = weights
            color = colors
        }

        tsdfValues.withUnsafeMutableBufferPointer { tBuf in
            weights.withUnsafeMutableBufferPointer { wBuf in
                colors.withUnsafeMutableBufferPointer { cBuf in
                    // Cada fatia z é escrita por uma única thread: sem disputa entre threads.
                    nonisolated(unsafe) let tOut = tBuf
                    nonisolated(unsafe) let wOut = wBuf
                    nonisolated(unsafe) let cOut = cBuf
                    DispatchQueue.concurrentPerform(iterations: nz) { z in
                        let pz = base + stepZ * Float(z)
                        for y in 0..<ny {
                            var pc = pz + stepY * Float(y)
                            var i = nx * (y + ny * z)
                            for _ in 0..<nx {
                                defer {
                                    pc += stepX
                                    i += 1
                                }
                                guard pc.z > 0.05 else { continue }
                                let u = Int((k.fx * pc.x / pc.z + k.cx).rounded())
                                let v = Int((k.fy * pc.y / pc.z + k.cy).rounded())
                                guard u >= 0, v >= 0, u < width, v < height else { continue }
                                let pixel = v * width + u
                                let d = depth[pixel]
                                guard d > 0 else { continue }
                                let sdf = d - pc.z
                                guard sdf > -trunc else { continue }
                                let value = min(1, sdf / trunc)
                                let w0 = wOut[i]
                                tOut[i] = (tOut[i] * w0 + value) / (w0 + 1)
                                wOut[i] = min(w0 + 1, maxWeight)
                                if hasColor && sdf < trunc {
                                    let c = rgb[pixel]
                                    let rgbValue = SIMD3(Float(c.x), Float(c.y), Float(c.z)) / 255
                                    let old = cOut[i]
                                    let cw = old.w
                                    let mixed = (SIMD3(old.x, old.y, old.z) * cw + rgbValue) / (cw + 1)
                                    cOut[i] = SIMD4(mixed, min(cw + 1, maxWeight))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Extrai a superfície de nível zero com "Surface Nets" (variante dual do marching cubes):
    /// um vértice por célula cruzada pela superfície (média dos cruzamentos nas arestas) e um
    /// quadrilátero por aresta da grade com troca de sinal. Gera uma malha já soldada, mais leve que
    /// o marching cubes clássico, com triângulos orientados para fora (lado positivo do TSDF).
    /// - Parameter minWeight: peso mínimo para um voxel ser considerado observado.
    func extractMesh(name: String = "scan", minWeight: Float = 1) -> ScanMesh {
        let nx = dims.x, ny = dims.y, nz = dims.z
        let cx = nx - 1, cy = ny - 1, cz = nz - 1
        var cellVertex = [Int32](repeating: -1, count: cx * cy * cz)
        var positions: [SIMD3<Float>] = []
        var vertexColors: [SIMD3<Float>] = []
        let gray = SIMD3<Float>(repeating: 0.6)

        // Os 8 cantos de uma célula (bit 0 = x, bit 1 = y, bit 2 = z) e as 12 arestas entre eles
        let corners: [SIMD3<Int>] = (0..<8).map { SIMD3($0 & 1, ($0 >> 1) & 1, ($0 >> 2) & 1) }
        var edges: [(Int, Int)] = []
        for a in 0..<8 {
            for bit in [1, 2, 4] where a & bit == 0 { edges.append((a, a | bit)) }
        }
        let cornerOffsets = corners.map { index($0.x, $0.y, $0.z) }

        var values = [Float](repeating: 0, count: 8)
        for z in 0..<cz {
            for y in 0..<cy {
                for x in 0..<cx {
                    let i0 = index(x, y, z)
                    var observed = true
                    var inside = 0
                    for c in 0..<8 {
                        let i = i0 + cornerOffsets[c]
                        if weight[i] < minWeight { observed = false; break }
                        values[c] = tsdf[i]
                        if values[c] < 0 { inside += 1 }
                    }
                    guard observed, inside > 0, inside < 8 else { continue }
                    var sum = SIMD3<Float>.zero
                    var colorSum = SIMD3<Float>.zero
                    var colorCount: Float = 0
                    var crossings: Float = 0
                    for (a, b) in edges {
                        let va = values[a], vb = values[b]
                        guard (va < 0) != (vb < 0) else { continue }
                        let s = va / (va - vb)
                        let pa = SIMD3<Float>(corners[a]), pb = SIMD3<Float>(corners[b])
                        sum += pa + (pb - pa) * s
                        crossings += 1
                        let ca = color[i0 + cornerOffsets[a]], cb = color[i0 + cornerOffsets[b]]
                        if ca.w > 0 && cb.w > 0 {
                            colorSum += SIMD3(ca.x, ca.y, ca.z) * (1 - s) + SIMD3(cb.x, cb.y, cb.z) * s
                            colorCount += 1
                        } else if ca.w > 0 || cb.w > 0 {
                            let c = ca.w > 0 ? ca : cb
                            colorSum += SIMD3(c.x, c.y, c.z)
                            colorCount += 1
                        }
                    }
                    let local = sum / crossings
                    cellVertex[x + cx * (y + cy * z)] = Int32(positions.count)
                    positions.append(origin + (SIMD3(Float(x), Float(y), Float(z)) + local) * voxelSize)
                    vertexColors.append(colorCount > 0 ? colorSum / colorCount : gray)
                }
            }
        }

        // Um quadrilátero por aresta da grade com troca de sinal, ligando as 4 células em volta dela
        func cell(_ x: Int, _ y: Int, _ z: Int) -> Int32 {
            guard x >= 0, y >= 0, z >= 0, x < cx, y < cy, z < cz else { return -1 }
            return cellVertex[x + cx * (y + cy * z)]
        }
        var triangles: [SIMD3<UInt32>] = []
        for z in 0..<nz {
            for y in 0..<ny {
                for x in 0..<nx {
                    let ia = index(x, y, z)
                    guard weight[ia] >= minWeight else { continue }
                    let va = tsdf[ia]
                    for axis in 0..<3 {
                        let b: SIMD3<Int>
                        switch axis {
                        case 0: b = SIMD3(x + 1, y, z)
                        case 1: b = SIMD3(x, y + 1, z)
                        default: b = SIMD3(x, y, z + 1)
                        }
                        guard b.x < nx, b.y < ny, b.z < nz else { continue }
                        let ib = index(b.x, b.y, b.z)
                        guard weight[ib] >= minWeight, (va < 0) != (tsdf[ib] < 0) else { continue }
                        // Células em ordem anti-horária vistas do lado +eixo (normal = +eixo)
                        let quad: [Int32]
                        switch axis {
                        case 0: quad = [cell(x, y - 1, z - 1), cell(x, y, z - 1), cell(x, y, z), cell(x, y - 1, z)]
                        case 1: quad = [cell(x - 1, y, z - 1), cell(x - 1, y, z), cell(x, y, z), cell(x, y, z - 1)]
                        default: quad = [cell(x - 1, y - 1, z), cell(x, y - 1, z), cell(x, y, z), cell(x - 1, y, z)]
                        }
                        guard quad.allSatisfy({ $0 >= 0 }) else { continue }
                        let q = quad.map { UInt32($0) }
                        // Dentro em `a` e fora em `b`: a normal aponta para +eixo; senão inverte
                        if va < 0 {
                            triangles.append(SIMD3(q[0], q[1], q[2]))
                            triangles.append(SIMD3(q[0], q[2], q[3]))
                        } else {
                            triangles.append(SIMD3(q[0], q[2], q[1]))
                            triangles.append(SIMD3(q[0], q[3], q[2]))
                        }
                    }
                }
            }
        }

        var mesh = ScanMesh(name: name, positions: positions, colors: vertexColors, triangles: triangles)
        mesh.computeNormals()
        return mesh
    }
}
