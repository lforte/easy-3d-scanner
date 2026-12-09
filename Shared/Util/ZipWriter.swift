import Foundation
import Compression

/// Gerador de arquivos ZIP mínimo (sem dependências externas).
/// Usado pelo exportador 3MF (que é um pacote ZIP) e para empacotar
/// exportações com vários arquivos (ex.: OBJ + MTL + textura).
nonisolated struct ZipWriter {

    private struct Entry {
        let name: String
        let crc: UInt32
        let compressedSize: UInt32
        let size: UInt32
        let method: UInt16
        let offset: UInt32
    }

    private var out = BinaryWriter()
    private var entries: [Entry] = []

    init() {}

    /// Adiciona um arquivo ao pacote. Comprime com DEFLATE quando isso reduzir o tamanho.
    mutating func add(path: String, data: Data) {
        let crc = CRC32.checksum(data)
        var payload = data
        var method: UInt16 = 0 // armazenado
        if data.count > 64, let deflated = Self.deflate(data), deflated.count < data.count {
            payload = deflated
            method = 8 // DEFLATE
        }
        let nameBytes = Array(path.utf8)
        let offset = UInt32(out.count)

        // Cabeçalho local
        out.u32(0x04034b50)
        out.u16(20)          // versão necessária
        out.u16(0x0800)      // flag: nomes em UTF-8
        out.u16(method)
        out.u16(0); out.u16(0x21) // hora/data fixas (1980-01-01)
        out.u32(crc)
        out.u32(UInt32(payload.count))
        out.u32(UInt32(data.count))
        out.u16(UInt16(nameBytes.count))
        out.u16(0)
        out.bytes(nameBytes)
        out.bytes(payload)

        entries.append(Entry(name: path, crc: crc, compressedSize: UInt32(payload.count),
                             size: UInt32(data.count), method: method, offset: offset))
    }

    /// Finaliza o ZIP (diretório central) e devolve os bytes.
    mutating func finalize() -> Data {
        let cdStart = UInt32(out.count)
        for e in entries {
            let nameBytes = Array(e.name.utf8)
            out.u32(0x02014b50)
            out.u16(20); out.u16(20)
            out.u16(0x0800)
            out.u16(e.method)
            out.u16(0); out.u16(0x21)
            out.u32(e.crc)
            out.u32(e.compressedSize)
            out.u32(e.size)
            out.u16(UInt16(nameBytes.count))
            out.u16(0); out.u16(0); out.u16(0); out.u16(0)
            out.u32(0)
            out.u32(e.offset)
            out.bytes(nameBytes)
        }
        let cdSize = UInt32(out.count) - cdStart
        out.u32(0x06054b50)
        out.u16(0); out.u16(0)
        out.u16(UInt16(entries.count)); out.u16(UInt16(entries.count))
        out.u32(cdSize)
        out.u32(cdStart)
        out.u16(0)
        return out.data
    }

    /// DEFLATE "cru" (sem cabeçalho zlib), exatamente o que o ZIP espera.
    private static func deflate(_ data: Data) -> Data? {
        let capacity = data.count + data.count / 10 + 1024
        var dst = [UInt8](repeating: 0, count: capacity)
        let written = data.withUnsafeBytes { src -> Int in
            guard let base = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(&dst, capacity, base, data.count, nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else { return nil }
        return Data(dst[0..<written])
    }
}

/// CRC-32 (polinômio IEEE 802.3), necessário para o formato ZIP.
nonisolated enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { buf in
            for b in buf.bindMemory(to: UInt8.self) {
                crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}
