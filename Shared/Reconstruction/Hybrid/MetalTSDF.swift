import Foundation
import Metal
import simd

/// Fusão TSDF na GPU (Metal): a mesma conta de `TSDFVolume.integrate`, com uma thread por voxel.
///
/// O volume fica em buffers compartilhados (CPU/GPU) durante toda a fusão; no fim é copiado para um
/// `TSDFVolume`, que extrai a malha (Surface Nets). A cor de cada voxel fica em 4 bytes (RGB + número
/// de medidas, até 255), para caber no iPhone: 12 bytes por voxel no total.
///
/// O kernel é compilado do código-fonte na primeira vez (`makeLibrary(source:)`), então não depende
/// de como o alvo empacota arquivos `.metal`: funciona igual no app do Mac, no do iPhone e nos testes.
nonisolated final class MetalTSDFIntegrator {

    enum Failure: LocalizedError {
        case noDevice
        case compile(String)
        case allocation

        var errorDescription: String? {
            switch self {
            case .noDevice: return "Este aparelho não tem GPU com suporte a Metal."
            case .compile(let message): return "Falha ao compilar o kernel de fusão: \(message)"
            case .allocation: return "Memória insuficiente para o volume de fusão."
            }
        }
    }

    let origin: SIMD3<Float>
    let voxelSize: Float
    let dims: SIMD3<Int>
    let truncation: Float
    var maxWeight: Float = 64

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let tsdf: MTLBuffer
    private let weight: MTLBuffer
    private let color: MTLBuffer
    /// Comandos enviados e ainda não concluídos (espera de tempos em tempos para não acumular buffers).
    private var pending: [MTLCommandBuffer] = []

    /// Parâmetros do kernel. A ordem e os tipos casam com `Params` do código Metal (144 bytes).
    private struct Params {
        var worldToCamera: simd_float4x4
        var intrinsics: SIMD4<Float>      // fx, fy, cx, cy
        var originVoxel: SIMD4<Float>     // origem (xyz) e tamanho do voxel (w)
        var dims: SIMD4<UInt32>
        var size: SIMD2<UInt32>
        var truncation: Float
        var maxWeight: Float
        var hasColor: UInt32
    }

    /// Cria um volume vazio com a mesma geometria de `layout` (use `TSDFVolume.fitting` para escolhê-la).
    init(layout: TSDFVolume) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw Failure.noDevice
        }
        self.device = device
        self.queue = queue
        origin = layout.origin
        voxelSize = layout.voxelSize
        dims = layout.dims
        truncation = layout.truncation
        pipeline = try Self.makePipeline(device: device)

        let count = layout.voxelCount
        guard let t = device.makeBuffer(length: count * 4, options: .storageModeShared),
              let w = device.makeBuffer(length: count * 4, options: .storageModeShared),
              let c = device.makeBuffer(length: count * 4, options: .storageModeShared) else {
            throw Failure.allocation
        }
        // TSDF começa em +1 (espaço livre) e peso/cor em 0
        let tp = t.contents().bindMemory(to: Float.self, capacity: count)
        for i in 0..<count { tp[i] = 1 }
        memset(w.contents(), 0, count * 4)
        memset(c.contents(), 0, count * 4)
        tsdf = t
        weight = w
        color = c
    }

    /// Envia a fusão de um quadro para a GPU (assíncrono; `finish()` espera tudo terminar).
    func integrate(_ frame: DepthFrame, cameraToWorld: simd_float4x4) throws {
        let n = frame.width * frame.height
        guard let depthBuffer = frame.depth.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: n * 4, options: .storageModeShared) }) else {
            throw Failure.allocation
        }
        let hasColor = frame.rgb.count == n
        var packed = [UInt8](repeating: 0, count: hasColor ? n * 4 : 4)
        if hasColor {
            for i in 0..<n {
                let c = frame.rgb[i]
                packed[i * 4] = c.x
                packed[i * 4 + 1] = c.y
                packed[i * 4 + 2] = c.z
                packed[i * 4 + 3] = 255
            }
        }
        guard let rgbBuffer = packed.withUnsafeBytes({
                  device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { throw Failure.allocation }

        let k = frame.intrinsics
        var params = Params(worldToCamera: cameraToWorld.rigidInverse,
                            intrinsics: SIMD4(k.fx, k.fy, k.cx, k.cy),
                            originVoxel: SIMD4(origin, voxelSize),
                            dims: SIMD4(UInt32(dims.x), UInt32(dims.y), UInt32(dims.z), 0),
                            size: SIMD2(UInt32(frame.width), UInt32(frame.height)),
                            truncation: truncation, maxWeight: maxWeight, hasColor: hasColor ? 1 : 0)
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(tsdf, offset: 0, index: 0)
        encoder.setBuffer(weight, offset: 0, index: 1)
        encoder.setBuffer(color, offset: 0, index: 2)
        encoder.setBuffer(depthBuffer, offset: 0, index: 3)
        encoder.setBuffer(rgbBuffer, offset: 0, index: 4)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 5)
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w / 4)
        encoder.dispatchThreads(MTLSize(width: dims.x, height: dims.y, depth: dims.z),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 4))
        encoder.endEncoding()
        commands.commit()
        // Os quadros escrevem no mesmo volume: a fila serializa os comandos, na ordem de envio
        pending.append(commands)
        if pending.count >= 8 { finish() }
    }

    /// Espera a GPU terminar os quadros enviados.
    func finish() {
        pending.last?.waitUntilCompleted()
        pending.removeAll()
    }

    /// Copia o volume da GPU para um `TSDFVolume` (para extrair a malha na CPU).
    func makeVolume() -> TSDFVolume {
        finish()
        let count = dims.x * dims.y * dims.z
        let t = Array(UnsafeBufferPointer(start: tsdf.contents().bindMemory(to: Float.self, capacity: count), count: count))
        let w = Array(UnsafeBufferPointer(start: weight.contents().bindMemory(to: Float.self, capacity: count), count: count))
        let raw = color.contents().bindMemory(to: SIMD4<UInt8>.self, capacity: count)
        var c = [SIMD4<Float>](repeating: .zero, count: count)
        for i in 0..<count {
            let v = raw[i]
            c[i] = SIMD4(Float(v.x) / 255, Float(v.y) / 255, Float(v.z) / 255, Float(v.w))
        }
        return TSDFVolume(origin: origin, voxelSize: voxelSize, dims: dims, truncation: truncation,
                          tsdf: t, weight: w, color: c)
    }

    // MARK: - Kernel

    nonisolated(unsafe) private static var cachedPipeline: [ObjectIdentifier: MTLComputePipelineState] = [:]
    private static let cacheLock = NSLock()

    private static func makePipeline(device: MTLDevice) throws -> MTLComputePipelineState {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let p = cachedPipeline[ObjectIdentifier(device)] { return p }
        do {
            let library = try device.makeLibrary(source: kernelSource, options: nil)
            guard let function = library.makeFunction(name: "tsdfIntegrate") else { throw Failure.compile("função ausente") }
            let p = try device.makeComputePipelineState(function: function)
            cachedPipeline[ObjectIdentifier(device)] = p
            return p
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.compile(error.localizedDescription)
        }
    }

    /// Mesma regra da versão em CPU (`TSDFVolume.integrate`): projeção pelo pixel mais próximo, média
    /// ponderada com peso limitado e cor só perto da superfície.
    private static let kernelSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        float4x4 worldToCamera;
        float4 intrinsics;
        float4 originVoxel;
        uint4 dims;
        uint2 size;
        float truncation;
        float maxWeight;
        uint hasColor;
    };

    kernel void tsdfIntegrate(device float *tsdf [[buffer(0)]],
                              device float *weight [[buffer(1)]],
                              device uchar4 *color [[buffer(2)]],
                              const device float *depth [[buffer(3)]],
                              const device uchar4 *rgb [[buffer(4)]],
                              constant Params &p [[buffer(5)]],
                              uint3 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.dims.x || gid.y >= p.dims.y || gid.z >= p.dims.z) return;
        float3 world = p.originVoxel.xyz + float3(gid) * p.originVoxel.w;
        float3 pc = (p.worldToCamera * float4(world, 1.0)).xyz;
        if (pc.z <= 0.05) return;
        int u = int(round(p.intrinsics.x * pc.x / pc.z + p.intrinsics.z));
        int v = int(round(p.intrinsics.y * pc.y / pc.z + p.intrinsics.w));
        if (u < 0 || v < 0 || u >= int(p.size.x) || v >= int(p.size.y)) return;
        uint pixel = uint(v) * p.size.x + uint(u);
        float d = depth[pixel];
        if (d <= 0.0) return;
        float sdf = d - pc.z;
        if (sdf <= -p.truncation) return;
        float value = min(1.0, sdf / p.truncation);
        uint i = gid.x + p.dims.x * (gid.y + p.dims.y * gid.z);
        float w0 = weight[i];
        tsdf[i] = (tsdf[i] * w0 + value) / (w0 + 1.0);
        weight[i] = min(w0 + 1.0, p.maxWeight);
        if (p.hasColor != 0 && sdf < p.truncation) {
            uchar4 old = color[i];
            float cw = float(old.w);
            float3 mixed = (float3(old.xyz) * cw + float3(rgb[pixel].xyz)) / (cw + 1.0);
            color[i] = uchar4(uchar3(clamp(round(mixed), 0.0, 255.0)), uchar(min(cw + 1.0, min(p.maxWeight, 255.0))));
        }
    }
    """
}
