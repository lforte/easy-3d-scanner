import Foundation
import CoreImage
import ImageIO
import Metal
import MetalPerformanceShaders
import UniformTypeIdentifiers
import Vision

/// Empilhamento de foco: junta fotos do mesmo ângulo, cada uma focada numa distância, numa só foto toda nítida.
///
/// 1. Alinha cada foto à do meio (mudar o foco muda um pouco o tamanho da imagem).
/// 2. Mede, em cada região, qual foto tem mais detalhe fino.
/// 3. Monta o resultado pegando cada região da foto mais nítida, com transição suave.
/// As fotos passam uma de cada vez pela placa de vídeo, para caber na memória do iPhone.
nonisolated enum FocusStacker {

    enum Failure: LocalizedError {
        case unavailable, misaligned
        var errorDescription: String? {
            switch self {
            case .unavailable: return "Não foi possível empilhar o foco neste aparelho."
            case .misaligned: return "O iPhone se mexeu durante o empilhamento de foco."
            }
        }
    }

    /// - Parameter images: fotos do mesmo tamanho. A referência é a do meio.
    static func fuse(_ images: [CIImage]) throws -> CIImage {
        guard let first = images.first else { throw Failure.unavailable }
        guard images.count > 1 else { return first }
        guard let gpu = GPU.shared else { throw Failure.unavailable }
        let reference = images[images.count / 2]
        let aligned = try images.enumerated().map { index, image in
            index == images.count / 2 ? image : try align(image, to: reference)
        }
        return try gpu.fuse(aligned, extent: reference.extent)
    }

    /// Grava a foto empilhada com os metadados (lente, orientação) e a profundidade da foto de referência.
    static func write(_ image: CIImage, copyingFrom reference: Data?, to url: URL) throws {
        let context = CIContext()
        guard let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)
        else { throw Failure.unavailable }
        var properties: [CFString: Any] = [:]
        let source = reference.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
        if let source, let copied = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] { properties = copied }
        properties[kCGImageDestinationLossyCompressionQuality] = 0.9
        CGImageDestinationAddImage(destination, cg, properties as CFDictionary)
        if let source {
            for type in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity] {
                if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) {
                    CGImageDestinationAddAuxiliaryDataInfo(destination, type, info)
                }
            }
        }
        guard CGImageDestinationFinalize(destination) else { throw Failure.unavailable }
    }

    // MARK: Alinhamento

    /// Ajusta posição e tamanho. Recusa deformações que a troca de foco não explica (o iPhone ou o objeto se mexeu).
    private static func align(_ image: CIImage, to reference: CIImage) throws -> CIImage {
        // Numa versão reduzida: bem mais rápido, e a precisão continua abaixo de 1 pixel
        let scale = min(1, 1600 / max(reference.extent.width, reference.extent.height))
        let small = CGAffineTransform(scaleX: scale, y: scale)
        let request = VNHomographicImageRegistrationRequest(targetedCIImage: image.transformed(by: small))
        try VNImageRequestHandler(ciImage: reference.transformed(by: small)).perform([request])
        guard let warp = request.results?.first?.warpTransform else { throw Failure.misaligned }
        // Leva a transformação para o tamanho original
        let s = Float(scale)
        let up = simd_float3x3(diagonal: SIMD3(1 / s, 1 / s, 1)), down = simd_float3x3(diagonal: SIMD3(s, s, 1))
        let full = up * warp * down
        let e = reference.extent
        func move(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let p = full * SIMD3(Float(x), Float(y), 1)
            return CGPoint(x: CGFloat(p.x / p.z), y: CGFloat(p.y / p.z))
        }
        let corners = [CGPoint(x: 0, y: e.height), CGPoint(x: e.width, y: e.height), CGPoint(x: e.width, y: 0), .zero]
        let moved = corners.map { move($0.x, $0.y) }
        let limit = max(e.width, e.height) * 0.06
        for (a, b) in zip(corners, moved) where !(hypot(a.x - b.x, a.y - b.y) < limit) { throw Failure.misaligned }
        // `clamped`: sem isso a borda da foto ampliada ficaria transparente
        let aligned = image.clampedToExtent().cropped(to: e.insetBy(dx: -limit, dy: -limit))
            .applyingFilter("CIPerspectiveTransformWithExtent", parameters: [
                "inputExtent": CIVector(cgRect: e),
                "inputTopLeft": CIVector(cgPoint: moved[0]), "inputTopRight": CIVector(cgPoint: moved[1]),
                "inputBottomRight": CIVector(cgPoint: moved[2]), "inputBottomLeft": CIVector(cgPoint: moved[3]),
            ])
            .composited(over: image.clampedToExtent())
            .cropped(to: e)
        guard mismatch(aligned, reference) < 0.35 else { throw Failure.misaligned }
        return aligned
    }

    /// Quanto duas fotos diferem vistas de longe (miniatura), em relação ao contraste da cena. Na miniatura o
    /// foco quase não conta: sobra a diferença de posição. 0 = iguais; perto de 1 = cenas diferentes.
    static func mismatch(_ a: CIImage, _ b: CIImage) -> Double {
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        func thumbnail(_ image: CIImage) -> [UInt8] {
            let side = 96
            let e = image.extent
            let small = image.clampedToExtent().applyingGaussianBlur(sigma: max(e.width, e.height) / 160)
                .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .transformed(by: CGAffineTransform(scaleX: CGFloat(side) / e.width, y: CGFloat(side) / e.height))
            var rgba = [UInt8](repeating: 0, count: side * side * 4)
            context.render(small, toBitmap: &rgba, rowBytes: side * 4, bounds: CGRect(x: 0, y: 0, width: side, height: side),
                           format: .RGBA8, colorSpace: nil)
            return stride(from: 1, to: rgba.count, by: 4).map { rgba[$0] }
        }
        let p = thumbnail(a), q = thumbnail(b)
        let mean = q.reduce(0) { $0 + Double($1) } / Double(q.count)
        let contrast = q.reduce(0) { $0 + abs(Double($1) - mean) } / Double(q.count)
        let difference = zip(p, q).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(q.count)
        return difference / max(contrast, 2)
    }

    // MARK: Fusão na placa de vídeo

    private final class GPU: @unchecked Sendable {
        static let shared = GPU()

        private let device: MTLDevice
        private let queue: MTLCommandQueue
        private let context: CIContext
        private let measure: MTLComputePipelineState
        private let choose: MTLComputePipelineState
        private let weigh: MTLComputePipelineState
        private let add: MTLComputePipelineState
        private let finish: MTLComputePipelineState

        private init?() {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: Self.source, options: nil) else { return nil }
            func pipeline(_ name: String) -> MTLComputePipelineState? {
                library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
            }
            guard let measure = pipeline("measure"), let choose = pipeline("choose"), let weigh = pipeline("weigh"),
                  let add = pipeline("add"), let finish = pipeline("finish") else { return nil }
            self.device = device
            self.queue = queue
            self.context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
            self.measure = measure
            self.choose = choose
            self.weigh = weigh
            self.add = add
            self.finish = finish
        }

        func fuse(_ images: [CIImage], extent: CGRect) throws -> CIImage {
            let w = Int(extent.width), h = Int(extent.height), hw = max(1, w / 2), hh = max(1, h / 2)
            func texture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) throws -> MTLTexture {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
                d.usage = [.shaderRead, .shaderWrite]
                d.storageMode = .private
                guard let t = device.makeTexture(descriptor: d) else { throw Failure.unavailable }
                return t
            }
            let photo = try texture(.rgba8Unorm, w, h)
            let raw = try texture(.r16Float, hw, hh), fine = try texture(.r16Float, hw, hh), coarse = try texture(.r16Float, hw, hh)
            // (melhor nota, número da foto)
            var best = try texture(.rg16Float, hw, hh), nextBest = try texture(.rg16Float, hw, hh)
            var sum = try texture(.rgba16Float, w, h), nextSum = try texture(.rgba16Float, w, h)
            let scale = Float(max(w, h)) / 4032
            // Duas escalas: a fina acompanha o contorno; a larga decide nas áreas lisas, onde só há ruído
            let fineBlur = MPSImageGaussianBlur(device: device, sigma: max(1.5, 5 * scale))
            let coarseBlur = MPSImageGaussianBlur(device: device, sigma: max(6, 28 * scale))
            let weightBlur = MPSImageGaussianBlur(device: device, sigma: max(1, 4 * scale))
            for blur in [fineBlur, coarseBlur, weightBlur] { blur.edgeMode = .clamp }
            let space = CGColorSpace(name: CGColorSpace.displayP3)!

            func commands(_ body: (MTLCommandBuffer) throws -> Void) throws {
                guard let buffer = queue.makeCommandBuffer() else { throw Failure.unavailable }
                try body(buffer)
                buffer.commit()
                buffer.waitUntilCompleted()
                if buffer.error != nil { throw Failure.unavailable }
            }
            func run(_ state: MTLComputePipelineState, _ textures: [MTLTexture], index: Float = 0, size: (Int, Int), in buffer: MTLCommandBuffer) {
                guard let encoder = buffer.makeComputeCommandEncoder() else { return }
                encoder.setComputePipelineState(state)
                for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
                var index = index
                encoder.setBytes(&index, length: 4, index: 0)
                encoder.dispatchThreads(MTLSize(width: size.0, height: size.1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: state.threadExecutionWidth, height: 8, depth: 1))
                encoder.endEncoding()
            }
            func load(_ image: CIImage, in buffer: MTLCommandBuffer) {
                context.render(image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)), to: photo,
                               commandBuffer: buffer, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: space)
            }

            // 1ª passada: a foto mais nítida em cada ponto
            for (i, image) in images.enumerated() {
                try commands { buffer in
                    load(image, in: buffer)
                    run(measure, [photo, raw], size: (hw, hh), in: buffer)
                    fineBlur.encode(commandBuffer: buffer, sourceTexture: raw, destinationTexture: fine)
                    coarseBlur.encode(commandBuffer: buffer, sourceTexture: raw, destinationTexture: coarse)
                    run(choose, [fine, coarse, best, nextBest], index: Float(i), size: (hw, hh), in: buffer)
                }
                swap(&best, &nextBest)
            }
            // 2ª passada: soma ponderada, com as fronteiras suavizadas
            for (i, image) in images.enumerated() {
                try commands { buffer in
                    load(image, in: buffer)
                    run(weigh, [best, raw], index: Float(i), size: (hw, hh), in: buffer)
                    weightBlur.encode(commandBuffer: buffer, sourceTexture: raw, destinationTexture: fine)
                    run(add, [photo, fine, sum, nextSum], index: Float(i), size: (w, h), in: buffer)
                }
                swap(&sum, &nextSum)
            }
            try commands { run(finish, [sum, photo], size: (w, h), in: $0) }
            guard let result = CIImage(mtlTexture: photo, options: [.colorSpace: space]) else { throw Failure.unavailable }
            // As texturas do Metal têm a origem em cima; as do Core Image, embaixo. A ida já espelhou, então a volta anula.
            return result.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        }

        private static let source = """
        #include <metal_stdlib>
        using namespace metal;
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);

        // Laplaciano modificado: soma dos detalhes finos na horizontal e na vertical
        kernel void measure(texture2d<float> photo [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                            uint2 id [[thread_position_in_grid]]) {
            float2 px = 1.0 / float2(photo.get_width(), photo.get_height());
            float2 c = (float2(id) * 2.0 + 1.0) * px;
            const float3 luma = float3(0.299, 0.587, 0.114);
            float m = dot(photo.sample(smooth, c).rgb, luma), total = 0;
            for (int s = 1; s <= 2; s++) {
                float2 d = px * 2.0 * s;
                float l = dot(photo.sample(smooth, c - float2(d.x, 0)).rgb, luma), r = dot(photo.sample(smooth, c + float2(d.x, 0)).rgb, luma);
                float u = dot(photo.sample(smooth, c - float2(0, d.y)).rgb, luma), b = dot(photo.sample(smooth, c + float2(0, d.y)).rgb, luma);
                total += abs(2 * m - l - r) + abs(2 * m - u - b);
            }
            out.write(float4(total * 16), id);
        }

        kernel void choose(texture2d<float, access::read> fine [[texture(0)]], texture2d<float, access::read> coarse [[texture(1)]],
                           texture2d<float, access::read> best [[texture(2)]], texture2d<float, access::write> out [[texture(3)]],
                           constant float &index [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            float score = fine.read(id).r + 0.35 * coarse.read(id).r;
            float2 old = index == 0 ? float2(-1, 0) : best.read(id).rg;
            out.write(float4(score > old.x ? float2(score, index) : old, 0, 0), id);
        }

        kernel void weigh(texture2d<float, access::read> best [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                          constant float &index [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            out.write(float4(abs(best.read(id).g - index) < 0.5 ? 1.0 : 0.0), id);
        }

        kernel void add(texture2d<float, access::read> photo [[texture(0)]], texture2d<float> weight [[texture(1)]],
                        texture2d<float, access::read> sum [[texture(2)]], texture2d<float, access::write> out [[texture(3)]],
                        constant float &index [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            float w = weight.sample(smooth, (float2(id) + 0.5) / float2(photo.get_width(), photo.get_height())).r;
            float4 old = index == 0 ? float4(0) : sum.read(id);
            out.write(old + float4(photo.read(id).rgb * w, w), id);
        }

        kernel void finish(texture2d<float, access::read> sum [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                           uint2 id [[thread_position_in_grid]]) {
            float4 v = sum.read(id);
            out.write(float4(v.rgb / max(v.a, 1e-4), 1), id);
        }
        """
    }
}
