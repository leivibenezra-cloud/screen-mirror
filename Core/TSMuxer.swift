import Foundation

/// Minimal MPEG-TS muxer for H.264 video + AAC audio: the format DLNA TVs play from a live URL.
final class TSMuxer {
    private let pmtPID: UInt16 = 0x1000
    private let videoPID: UInt16 = 0x0100
    private let audioPID: UInt16 = 0x0101
    private var continuity: [UInt16: UInt8] = [:]
    /// Presentation time is set this far after the clock reference, so the TV has a small buffer.
    private let ptsDelay: UInt64 = 45_000 // 0.5 s at 90 kHz

    /// One H.264 access unit (Annex B). `time90k` is the capture time in 90 kHz ticks.
    func mux(_ es: Data, time90k: UInt64, isKey: Bool) -> Data {
        var out = Data()
        out.reserveCapacity(es.count + es.count / 184 * 4 + 600)
        if isKey {
            out.append(contentsOf: psiPacket(pid: 0, section: pat()))
            out.append(contentsOf: psiPacket(pid: pmtPID, section: pmt()))
        }
        out.append(contentsOf: pes(pid: videoPID, streamID: 0xE0, es: [UInt8](es), time90k: time90k,
                                   withPCR: true, randomAccess: isKey, bounded: false))
        return out
    }

    /// One or more ADTS AAC frames.
    func muxAudio(_ adts: Data, time90k: UInt64) -> Data {
        Data(pes(pid: audioPID, streamID: 0xC0, es: [UInt8](adts), time90k: time90k,
                 withPCR: false, randomAccess: false, bounded: true))
    }

    private func pes(pid: UInt16, streamID: UInt8, es: [UInt8], time90k: UInt64,
                     withPCR: Bool, randomAccess: Bool, bounded: Bool) -> [UInt8] {
        let pcr = time90k & 0x1_FFFF_FFFF
        let pts = (time90k + ptsDelay) & 0x1_FFFF_FFFF
        let pesLength = bounded && es.count + 8 <= 0xFFFF ? es.count + 8 : 0
        var payload: [UInt8] = [0x00, 0x00, 0x01, streamID, UInt8(pesLength >> 8), UInt8(pesLength & 0xFF),
                                0x80, 0x80, 0x05]
        payload += Self.timestamp(pts, prefix: 0x2)
        payload += es

        var out: [UInt8] = []
        out.reserveCapacity((payload.count / 184 + 1) * 188)
        var offset = 0
        var first = true
        while offset < payload.count {
            var pkt = [UInt8](repeating: 0xFF, count: 188)
            pkt[0] = 0x47
            pkt[1] = (first ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F)
            pkt[2] = UInt8(pid & 0xFF)

            var af: [UInt8]? = nil // adaptation field contents, without its length byte
            if first && (withPCR || randomAccess) {
                var flags: UInt8 = 0
                if randomAccess { flags |= 0x40 }
                if withPCR { flags |= 0x10 }
                af = [flags] + (withPCR ? Self.pcr(pcr) : [])
            }

            let remaining = payload.count - offset
            var space = 184 - (af.map { $0.count + 1 } ?? 0)
            if remaining < space {
                let stuffing = space - remaining
                if var existing = af {
                    existing += [UInt8](repeating: 0xFF, count: stuffing)
                    af = existing
                } else if stuffing == 1 {
                    af = [] // just the length byte (0)
                } else {
                    af = [0x00] + [UInt8](repeating: 0xFF, count: stuffing - 2)
                }
                space = remaining
            }

            pkt[3] = (af != nil ? 0x30 : 0x10) | nextCC(pid)
            var p = 4
            if let af {
                pkt[p] = UInt8(af.count); p += 1
                for b in af { pkt[p] = b; p += 1 }
            }
            let n = min(space, remaining)
            pkt.replaceSubrange(p..<(p + n), with: payload[offset..<(offset + n)])
            offset += n
            first = false
            out += pkt
        }
        return out
    }

    private func nextCC(_ pid: UInt16) -> UInt8 {
        let c = continuity[pid, default: 0]
        continuity[pid] = (c + 1) & 0x0F
        return c
    }

    private func psiPacket(pid: UInt16, section: [UInt8]) -> [UInt8] {
        var pkt = [UInt8](repeating: 0xFF, count: 188)
        pkt[0] = 0x47
        pkt[1] = 0x40 | UInt8((pid >> 8) & 0x1F)
        pkt[2] = UInt8(pid & 0xFF)
        pkt[3] = 0x10 | nextCC(pid)
        pkt[4] = 0x00 // pointer field
        for (i, b) in section.enumerated() { pkt[5 + i] = b }
        return pkt
    }

    private func pat() -> [UInt8] {
        var s: [UInt8] = [0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
                          0x00, 0x01, 0xE0 | UInt8(pmtPID >> 8), UInt8(pmtPID & 0xFF)]
        s += Self.crc32(s)
        return s
    }

    private func pmt() -> [UInt8] {
        let vhi = 0xE0 | UInt8(videoPID >> 8), vlo = UInt8(videoPID & 0xFF)
        let ahi = 0xE0 | UInt8(audioPID >> 8), alo = UInt8(audioPID & 0xFF)
        var s: [UInt8] = [0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00,
                          vhi, vlo, 0xF0, 0x00,
                          0x1B, vhi, vlo, 0xF0, 0x00,   // H.264 video
                          0x0F, ahi, alo, 0xF0, 0x00]   // AAC audio (ADTS)
        s += Self.crc32(s)
        return s
    }

    static func timestamp(_ v: UInt64, prefix: UInt8) -> [UInt8] {
        [
            (prefix << 4) | UInt8((v >> 29) & 0x0E) | 0x01,
            UInt8((v >> 22) & 0xFF),
            UInt8((v >> 14) & 0xFE) | 0x01,
            UInt8((v >> 7) & 0xFF),
            UInt8((v << 1) & 0xFE) | 0x01,
        ]
    }

    static func pcr(_ base: UInt64) -> [UInt8] {
        [
            UInt8((base >> 25) & 0xFF),
            UInt8((base >> 17) & 0xFF),
            UInt8((base >> 9) & 0xFF),
            UInt8((base >> 1) & 0xFF),
            UInt8(((base & 1) << 7) | 0x7E),
            0x00,
        ]
    }

    static func crc32(_ data: [UInt8]) -> [UInt8] {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1
            }
        }
        return [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
    }
}
