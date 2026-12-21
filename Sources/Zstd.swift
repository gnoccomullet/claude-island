import Foundation

/// Descompresor mínimo de Zstandard (RFC 8878), solo para leer las respuestas
/// de uso que Claude guarda en su caché. Sin diccionarios. macOS no trae zstd.
enum Zstd {
    struct Failure: Error {
        let line: Int
        init(line: Int = #line) { self.line = line }
    }

    static func decompress(_ input: Data) throws -> Data {
        let src = [UInt8](input)
        var pos = 0
        var out: [UInt8] = []
        while pos + 4 <= src.count {
            let magic = le(src, pos, 4)
            pos += 4
            if magic & 0xFFFF_FFF0 == 0x184D_2A50 {          // trama que se salta
                guard pos + 4 <= src.count else { throw Failure() }
                pos += 4 + Int(le(src, pos, 4))
                continue
            }
            guard magic == 0xFD2F_B528 else { throw Failure() }
            var frame = Frame()
            try frame.decode(src, &pos, into: &out)
        }
        return Data(out)
    }

    fileprivate static func le(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(b[at + i]) << (8 * UInt64(i)) }
        return v
    }

    fileprivate static func highBit(_ v: Int) -> Int { Int.bitWidth - 1 - v.leadingZeroBitCount }
}

// MARK: - Lectores de bits

/// Flujo de bits hacia delante (LSB primero), para las descripciones de tablas.
private struct ForwardBits {
    let d: [UInt8]
    let start: Int, end: Int
    var bit = 0

    func peek(_ n: Int) -> Int {
        var v = 0
        for k in 0..<n {
            let i = bit + k
            let byte = start + i >> 3
            if byte < end { v |= Int((d[byte] >> UInt8(i & 7)) & 1) << k }
        }
        return v
    }
    mutating func read(_ n: Int) -> Int { let v = peek(n); bit += n; return v }
    var bytesUsed: Int { (bit + 7) >> 3 }
}

/// Flujo de bits hacia atrás: se lee desde el final, tras el bit marcador.
private struct BackwardBits {
    let d: [UInt8]
    let start: Int
    var pos: Int   // bits que quedan por leer

    init(_ d: [UInt8], _ start: Int, _ end: Int) throws {
        guard end > start, d[end - 1] != 0 else { throw Zstd.Failure() }
        self.d = d
        self.start = start
        pos = (end - start - 1) * 8 + Zstd.highBit(Int(d[end - 1]))
    }

    func peek(_ n: Int) -> Int {
        var v = 0
        for k in 0..<n {
            let i = pos - n + k
            if i >= 0 { v |= Int((d[start + i >> 3] >> UInt8(i & 7)) & 1) << k }
        }
        return v
    }
    mutating func read(_ n: Int) -> Int { let v = peek(n); pos -= n; return v }
    var overflowed: Bool { pos < 0 }
}

// MARK: - FSE

private struct FSETable {
    var log = 0
    var symbol: [Int] = []
    var bits: [Int] = []
    var base: [Int] = []

    static func rle(_ s: Int) -> FSETable { FSETable(log: 0, symbol: [s], bits: [0], base: [0]) }

    init(log: Int, symbol: [Int], bits: [Int], base: [Int]) {
        self.log = log; self.symbol = symbol; self.bits = bits; self.base = base
    }

    init(probs: [Int], log: Int) throws {
        let size = 1 << log
        self.log = log
        symbol = Array(repeating: 0, count: size)
        bits = Array(repeating: 0, count: size)
        base = Array(repeating: 0, count: size)
        var next = Array(repeating: 0, count: probs.count)
        var high = size - 1
        for (s, p) in probs.enumerated() {
            if p == -1 { symbol[high] = s; high -= 1; next[s] = 1 } else { next[s] = p }
        }
        let step = (size >> 1) + (size >> 3) + 3, mask = size - 1
        var pos = 0
        for (s, p) in probs.enumerated() where p > 0 {
            for _ in 0..<p {
                symbol[pos] = s
                repeat { pos = (pos + step) & mask } while pos > high
            }
        }
        guard pos == 0 else { throw Zstd.Failure() }
        for u in 0..<size {
            let s = symbol[u]
            let n = next[s]; next[s] += 1
            let nb = log - Zstd.highBit(n)
            bits[u] = nb
            base[u] = (n << nb) - size
        }
    }

    /// Lee una descripción de probabilidades (Normalized Count).
    static func read(_ d: [UInt8], _ at: Int, _ end: Int, maxLog: Int, maxSymbol: Int) throws -> (FSETable, Int) {
        var r = ForwardBits(d: d, start: at, end: end)
        let log = r.read(4) + 5
        guard log <= maxLog else { throw Zstd.Failure() }
        var remaining = (1 << log) + 1
        var threshold = 1 << log
        var nbBits = log + 1
        var probs: [Int] = []
        var previousZero = false
        while remaining > 1 && probs.count <= maxSymbol {
            if previousZero {
                while true {
                    let rep = r.read(2)
                    probs += Array(repeating: 0, count: rep)
                    if rep != 3 { break }
                }
            }
            let max = (2 * threshold - 1) - remaining
            var count: Int
            let low = r.peek(nbBits - 1)
            if low < max {
                count = low
                r.bit += nbBits - 1
            } else {
                count = r.peek(nbBits)
                if count >= threshold { count -= max }
                r.bit += nbBits
            }
            count -= 1
            remaining -= abs(count)
            probs.append(count)
            previousZero = count == 0
            while remaining < threshold { nbBits -= 1; threshold >>= 1 }
        }
        guard remaining == 1, probs.count <= maxSymbol + 1, at + r.bytesUsed <= end else { throw Zstd.Failure() }
        return (try FSETable(probs: probs, log: log), r.bytesUsed)
    }
}

private struct FSEState {
    var state: Int
    init(_ t: FSETable, _ b: inout BackwardBits) { state = b.read(t.log) }
    func symbol(_ t: FSETable) -> Int { t.symbol[state] }
    mutating func update(_ t: FSETable, _ b: inout BackwardBits) { state = t.base[state] + b.read(t.bits[state]) }
}

// MARK: - Huffman

private struct Huffman {
    var maxBits = 0
    var symbol: [UInt8] = []
    var length: [UInt8] = []

    /// Lee la descripción del árbol; devuelve cuántos bytes ocupaba.
    static func read(_ d: [UInt8], _ at: Int, _ end: Int) throws -> (Huffman, Int) {
        guard at < end else { throw Zstd.Failure() }
        let header = Int(d[at])
        var weights: [Int] = []
        var used: Int
        if header < 128 {
            used = 1 + header
            guard at + used <= end else { throw Zstd.Failure() }
            let (table, n) = try FSETable.read(d, at + 1, at + used, maxLog: 6, maxSymbol: 255)
            var b = try BackwardBits(d, at + 1 + n, at + used)
            var s1 = FSEState(table, &b), s2 = FSEState(table, &b)
            while weights.count < 255 {
                weights.append(s1.symbol(table)); s1.update(table, &b)
                if b.overflowed { weights.append(s2.symbol(table)); break }
                weights.append(s2.symbol(table)); s2.update(table, &b)
                if b.overflowed { weights.append(s1.symbol(table)); break }
            }
        } else {
            let n = header - 127
            used = 1 + (n + 1) / 2
            guard at + used <= end else { throw Zstd.Failure() }
            for i in 0..<n {
                let byte = Int(d[at + 1 + i / 2])
                weights.append(i % 2 == 0 ? byte >> 4 : byte & 15)
            }
        }
        var total = 0
        for w in weights where w > 0 { total += 1 << (w - 1) }
        guard total > 0 else { throw Zstd.Failure() }
        let maxBits = Zstd.highBit(total) + 1
        let rest = (1 << maxBits) - total
        guard rest > 0, rest & (rest - 1) == 0 else { throw Zstd.Failure() }
        weights.append(Zstd.highBit(rest) + 1)
        guard maxBits <= 11 else { throw Zstd.Failure() }

        var h = Huffman()
        h.maxBits = maxBits
        h.symbol = Array(repeating: 0, count: 1 << maxBits)
        h.length = Array(repeating: 0, count: 1 << maxBits)
        var pos = 0
        for w in 1...maxBits {
            for (s, sw) in weights.enumerated() where sw == w {
                let count = 1 << (w - 1)
                for i in pos..<(pos + count) {
                    h.symbol[i] = UInt8(s)
                    h.length[i] = UInt8(maxBits + 1 - w)
                }
                pos += count
            }
        }
        guard pos == 1 << maxBits else { throw Zstd.Failure() }
        return (h, used)
    }

    func decode(_ d: [UInt8], _ start: Int, _ end: Int, count: Int, into out: inout [UInt8]) throws {
        var b = try BackwardBits(d, start, end)
        for _ in 0..<count {
            let i = b.peek(maxBits)
            out.append(symbol[i])
            b.pos -= Int(length[i])
        }
        guard b.pos == 0 else { throw Zstd.Failure() }
    }
}

// MARK: - Trama

private struct Frame {
    var rep = [1, 4, 8]
    var huffman: Huffman?
    var ll: FSETable?, of: FSETable?, ml: FSETable?

    mutating func decode(_ src: [UInt8], _ pos: inout Int, into out: inout [UInt8]) throws {
        guard pos < src.count else { throw Zstd.Failure() }
        let desc = Int(src[pos]); pos += 1
        let fcsFlag = desc >> 6, single = (desc >> 5) & 1 == 1, checksum = (desc >> 2) & 1 == 1
        let dictFlag = desc & 3
        guard dictFlag == 0 else { throw Zstd.Failure() }   // sin diccionarios
        if !single { pos += 1 }
        pos += [single ? 1 : 0, 2, 4, 8][fcsFlag]
        let frameStart = out.count
        while true {
            guard pos + 3 <= src.count else { throw Zstd.Failure() }
            let h = Int(Zstd.le(src, pos, 3)); pos += 3
            let last = h & 1 == 1, type = (h >> 1) & 3, size = h >> 3
            switch type {
            case 0:
                guard pos + size <= src.count else { throw Zstd.Failure() }
                out += src[pos..<(pos + size)]; pos += size
            case 1:
                guard pos < src.count else { throw Zstd.Failure() }
                out += Array(repeating: src[pos], count: size); pos += 1
            case 2:
                guard pos + size <= src.count else { throw Zstd.Failure() }
                try block(src, pos, pos + size, frameStart: frameStart, into: &out); pos += size
            default: throw Zstd.Failure()
            }
            if last { break }
        }
        if checksum { pos += 4 }
    }

    private mutating func block(_ d: [UInt8], _ start: Int, _ end: Int, frameStart: Int, into out: inout [UInt8]) throws {
        // Literales
        var p = start
        let b0 = Int(d[p])
        let litType = b0 & 3, sizeFormat = (b0 >> 2) & 3
        var literals: [UInt8] = []
        switch litType {
        case 0, 1:
            var regen: Int
            switch sizeFormat {
            case 0, 2: regen = b0 >> 3; p += 1
            case 1: regen = (b0 >> 4) + (Int(d[p + 1]) << 4); p += 2
            default: regen = (b0 >> 4) + (Int(d[p + 1]) << 4) + (Int(d[p + 2]) << 12); p += 3
            }
            if litType == 0 {
                guard p + regen <= end else { throw Zstd.Failure() }
                literals = Array(d[p..<(p + regen)]); p += regen
            } else {
                literals = Array(repeating: d[p], count: regen); p += 1
            }
        default:
            let (bytes, bits) = [(3, 10), (3, 10), (4, 14), (5, 18)][sizeFormat]
            let v = Int(Zstd.le(d, p, bytes)); p += bytes
            let mask = (1 << bits) - 1
            let regen = (v >> 4) & mask, comp = (v >> (4 + bits)) & mask
            let litEnd = p + comp
            guard litEnd <= end else { throw Zstd.Failure() }
            var q = p
            if litType == 2 {
                let (h, used) = try Huffman.read(d, q, litEnd)
                huffman = h; q += used
            }
            guard let h = huffman else { throw Zstd.Failure() }
            literals.reserveCapacity(regen)
            if sizeFormat == 0 {
                try h.decode(d, q, litEnd, count: regen, into: &literals)
            } else {
                let s1 = Int(Zstd.le(d, q, 2)), s2 = Int(Zstd.le(d, q + 2, 2)), s3 = Int(Zstd.le(d, q + 4, 2))
                var a = q + 6
                let seg = (regen + 3) / 4
                for (i, len) in [s1, s2, s3, litEnd - a - s1 - s2 - s3].enumerated() {
                    guard len >= 0, a + len <= litEnd else { throw Zstd.Failure() }
                    try h.decode(d, a, a + len, count: i < 3 ? seg : regen - 3 * seg, into: &literals)
                    a += len
                }
            }
            p = litEnd
        }

        // Secuencias
        guard p < end else { out += literals; return }
        var n = Int(d[p]); p += 1
        if n == 0 { out += literals; return }
        if n >= 128 {
            if n < 255 { n = ((n - 128) << 8) + Int(d[p]); p += 1 }
            else { n = Int(d[p]) + (Int(d[p + 1]) << 8) + 0x7F00; p += 2 }
        }
        let modes = Int(d[p]); p += 1
        ll = try table(mode: modes >> 6, d, &p, end, previous: ll, predefined: Self.llDefault, log: 6, maxLog: 9, maxSymbol: 35)
        of = try table(mode: (modes >> 4) & 3, d, &p, end, previous: of, predefined: Self.ofDefault, log: 5, maxLog: 8, maxSymbol: 31)
        ml = try table(mode: (modes >> 2) & 3, d, &p, end, previous: ml, predefined: Self.mlDefault, log: 6, maxLog: 9, maxSymbol: 52)
        guard let ll, let of, let ml else { throw Zstd.Failure() }

        var b = try BackwardBits(d, p, end)
        var sLL = FSEState(ll, &b), sOF = FSEState(of, &b), sML = FSEState(ml, &b)
        var lit = 0
        for i in 0..<n {
            let ofCode = sOF.symbol(of), llCode = sLL.symbol(ll), mlCode = sML.symbol(ml)
            guard llCode < 36, mlCode < 53, ofCode < 32 else { throw Zstd.Failure() }
            let ofValue = (1 << ofCode) + b.read(ofCode)
            let matchLen = Self.mlBase[mlCode] + b.read(Self.mlBits[mlCode])
            let litLen = Self.llBase[llCode] + b.read(Self.llBits[llCode])
            var offset: Int
            if ofValue > 3 {
                offset = ofValue - 3
                rep = [offset, rep[0], rep[1]]
            } else {
                let idx = ofValue - 1 + (litLen == 0 ? 1 : 0)
                if idx == 0 { offset = rep[0] }
                else {
                    offset = idx == 3 ? rep[0] - 1 : rep[idx]
                    rep = idx == 1 ? [offset, rep[0], rep[2]] : [offset, rep[0], rep[1]]
                }
            }
            guard lit + litLen <= literals.count else { throw Zstd.Failure() }
            out += literals[lit..<(lit + litLen)]; lit += litLen
            guard offset > 0, offset <= out.count else { throw Zstd.Failure() }
            let from = out.count - offset
            for k in 0..<matchLen { out.append(out[from + k]) }
            if i < n - 1 {
                sLL.update(ll, &b); sML.update(ml, &b); sOF.update(of, &b)
            }
        }
        guard b.pos == 0 else { throw Zstd.Failure() }
        out += literals[lit...]
    }

    private func table(mode: Int, _ d: [UInt8], _ p: inout Int, _ end: Int, previous: FSETable?,
                       predefined: [Int], log: Int, maxLog: Int, maxSymbol: Int) throws -> FSETable? {
        switch mode {
        case 0: return try FSETable(probs: predefined, log: log)
        case 1:
            guard p < end else { throw Zstd.Failure() }
            defer { p += 1 }
            return .rle(Int(d[p]))
        case 2:
            let (t, used) = try FSETable.read(d, p, end, maxLog: maxLog, maxSymbol: maxSymbol)
            p += used
            return t
        default: return previous
        }
    }

    static let llDefault = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1]
    static let mlDefault = [1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1]
    static let ofDefault = [1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1]
    static let llBase = Array(0...15) + [16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]
    static let llBits = Array(repeating: 0, count: 16) + [1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
    static let mlBase = Array(3...34) + [35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539]
    static let mlBits = Array(repeating: 0, count: 32) + [1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
}
