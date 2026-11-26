import CoreMedia

/// Minimaler MPEG-TS-Muxer für genau einen Videostrom (HEVC oder H.264).
/// Ausgabe: TS-Pakete à 188 Byte, bereit für SRT.
final class TSMuxer {
    enum Codec: String, CaseIterable, Identifiable {
        case hevc = "HEVC"
        case h264 = "H.264"

        var id: String { rawValue }

        /// stream_type laut ISO/IEC 13818-1
        var streamType: UInt8 { self == .hevc ? 0x24 : 0x1B }
    }

    private static let packetSize = 188
    private static let pmtPID: UInt16 = 0x1000
    private static let videoPID: UInt16 = 0x0100

    let codec: Codec

    private var ccPAT: UInt8 = 0
    private var ccPMT: UInt8 = 0
    private var ccVideo: UInt8 = 0
    private var basePTS: CMTime?

    init(codec: Codec) {
        self.codec = codec
    }

    /// Verpackt eine Access Unit (Annex B, mit Startcodes) in TS-Pakete.
    func mux(accessUnit: [UInt8], pts: CMTime, isKeyframe: Bool) -> [UInt8] {
        if basePTS == nil { basePTS = pts }
        let relative = CMTimeSubtract(pts, basePTS ?? pts)
        let ticks = max(0, CMTimeConvertScale(relative, timescale: 90_000, method: .roundHalfAwayFromZero).value)
        // 1 s Vorlauf, damit PCR/PTS nie negativ werden; 33-Bit-Überlauf beachten.
        let pts90k = UInt64(ticks + 90_000) & 0x1_FFFF_FFFF

        var out = [UInt8]()
        out.reserveCapacity(accessUnit.count + accessUnit.count / 184 * 4 + 3 * TSMuxer.packetSize)
        if isKeyframe {
            out += psiPacket(pid: 0, section: patSection(), cc: &ccPAT)
            out += psiPacket(pid: TSMuxer.pmtPID, section: pmtSection(), cc: &ccPMT)
        }
        appendPES(accessUnit: accessUnit, pts90k: pts90k, isKeyframe: isKeyframe, to: &out)
        return out
    }

    // MARK: - PSI

    private func patSection() -> [UInt8] {
        var s: [UInt8] = [
            0x00,             // table_id
            0xB0, 0x0D,       // section_syntax_indicator, section_length = 13
            0x00, 0x01,       // transport_stream_id
            0xC1,             // version 0, current_next 1
            0x00, 0x00,       // section_number, last_section_number
            0x00, 0x01,       // program_number 1
            0xE0 | UInt8(TSMuxer.pmtPID >> 8), UInt8(TSMuxer.pmtPID & 0xFF)
        ]
        s += TSMuxer.crc32Bytes(s)
        return s
    }

    private func pmtSection() -> [UInt8] {
        let pid = TSMuxer.videoPID
        var s: [UInt8] = [
            0x02,             // table_id
            0xB0, 0x12,       // section_length = 18
            0x00, 0x01,       // program_number
            0xC1,
            0x00, 0x00,
            0xE0 | UInt8(pid >> 8), UInt8(pid & 0xFF),   // PCR_PID
            0xF0, 0x00,       // program_info_length = 0
            codec.streamType,
            0xE0 | UInt8(pid >> 8), UInt8(pid & 0xFF),
            0xF0, 0x00        // ES_info_length = 0
        ]
        s += TSMuxer.crc32Bytes(s)
        return s
    }

    private func psiPacket(pid: UInt16, section: [UInt8], cc: inout UInt8) -> [UInt8] {
        var packet = [UInt8](repeating: 0xFF, count: TSMuxer.packetSize)
        packet[0] = 0x47
        packet[1] = 0x40 | UInt8(pid >> 8)
        packet[2] = UInt8(pid & 0xFF)
        packet[3] = 0x10 | cc
        cc = (cc + 1) & 0x0F
        packet[4] = 0x00 // pointer_field
        for (i, byte) in section.enumerated() { packet[5 + i] = byte }
        return packet
    }

    // MARK: - PES

    private func appendPES(accessUnit: [UInt8], pts90k: UInt64, isKeyframe: Bool, to out: inout [UInt8]) {
        // Keine B-Frames, daher nur PTS (DTS == PTS).
        var pes: [UInt8] = [
            0x00, 0x00, 0x01, 0xE0,  // start code, stream_id Video
            0x00, 0x00,              // PES_packet_length 0 = unbegrenzt
            0x80,                    // '10', keine Verschlüsselung
            0x80,                    // PTS vorhanden
            0x05                     // header_data_length
        ]
        pes += [
            0x20 | UInt8((pts90k >> 29) & 0x0E) | 0x01,
            UInt8((pts90k >> 22) & 0xFF),
            UInt8((pts90k >> 14) & 0xFE) | 0x01,
            UInt8((pts90k >> 7) & 0xFF),
            UInt8((pts90k << 1) & 0xFE) | 0x01
        ]
        pes += accessUnit

        let pid = TSMuxer.videoPID
        var offset = 0
        var first = true
        while offset < pes.count {
            let remaining = pes.count - offset
            var adaptation: [UInt8] = []   // inkl. Längenbyte

            if first {
                // PCR (und Random-Access-Flag bei Keyframes) im ersten Paket.
                let flags: UInt8 = 0x10 | (isKeyframe ? 0x40 : 0x00)
                let base = pts90k
                let pcr: [UInt8] = [
                    UInt8((base >> 25) & 0xFF),
                    UInt8((base >> 17) & 0xFF),
                    UInt8((base >> 9) & 0xFF),
                    UInt8((base >> 1) & 0xFF),
                    UInt8((base & 0x01) << 7) | 0x7E,
                    0x00
                ]
                let body = [flags] + pcr
                let space = 184 - (body.count + 1)
                let stuffing = max(0, space - remaining)
                adaptation = [UInt8(body.count + stuffing)] + body + [UInt8](repeating: 0xFF, count: stuffing)
            } else if remaining < 184 {
                let space = 184 - remaining
                if space == 1 {
                    adaptation = [0x00]
                } else {
                    adaptation = [UInt8(space - 1), 0x00] + [UInt8](repeating: 0xFF, count: space - 2)
                }
            }

            let payloadLength = min(remaining, 184 - adaptation.count)
            out.append(0x47)
            out.append((first ? 0x40 : 0x00) | UInt8(pid >> 8))
            out.append(UInt8(pid & 0xFF))
            out.append((adaptation.isEmpty ? 0x10 : 0x30) | ccVideo)
            ccVideo = (ccVideo + 1) & 0x0F
            out += adaptation
            out += pes[offset..<(offset + payloadLength)]

            offset += payloadLength
            first = false
        }
    }

    // MARK: - CRC32 (MPEG-2)

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var crc = UInt32(i) << 24
        for _ in 0..<8 {
            crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1
        }
        return crc
    }

    private static func crc32Bytes(_ data: [UInt8]) -> [UInt8] {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = (crc << 8) ^ crcTable[Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)]
        }
        return [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
    }
}
