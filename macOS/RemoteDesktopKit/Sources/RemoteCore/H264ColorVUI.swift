import Foundation

/// Writes the shared display's colour description into H.264 sequence parameter sets.
///
/// VideoToolbox ignores a pixel buffer's colour attachments and, for video-range input, writes no VUI at all,
/// so the stream says nothing about its colours (docs/video-color-pipeline.md). Rewriting each SPS lets the
/// controller decode with the right matrix: BT.709 primaries and matrix with the sRGB transfer function, which
/// is what the host captures. An existing `video_full_range_flag` is kept; without one the stream is video range,
/// the H.264 default and what `420v` capture produces. libwebrtc's own SPS rewriter keeps these fields.
enum H264ColorVUI {
    static let primaries: UInt8 = 1 // BT.709, the same primaries as sRGB
    static let transfer: UInt8 = 13 // IEC 61966-2-1 sRGB
    static let matrix: UInt8 = 1 // BT.709

    struct Description: Equatable {
        let fullRange: Bool
        let primaries: UInt8
        let transfer: UInt8
        let matrix: UInt8
    }

    /// Returns the Annex B access unit with every SPS carrying the colour description; other NAL units are
    /// unchanged. An SPS this parser does not understand is left as it was.
    static func rewriting(_ accessUnit: Data) -> Data {
        let units = nalUnits(in: accessUnit)
        guard units.contains(where: { $0.type == 7 }) else { return accessUnit }
        var result = Data()
        result.reserveCapacity(accessUnit.count + 8)
        for unit in units {
            result.append(contentsOf: [0, 0, 0, 1])
            if unit.type == 7, let rewritten = rewriteSPS(unit.payload) {
                result.append(rewritten)
            } else {
                result.append(unit.payload)
            }
        }
        return result
    }

    /// The colour description of the first SPS in an Annex B access unit, for tests and diagnostics.
    /// `nil` without an SPS or a video_signal_type; unspecified colour fields read as 2, as in H.264.
    static func description(in accessUnit: Data) -> Description? {
        guard let sps = nalUnits(in: accessUnit).first(where: { $0.type == 7 }),
              let signal = (try? SPS(nal: sps.payload))?.vui?.signalType else { return nil }
        return Description(fullRange: signal.fullRange, primaries: signal.colour?.primaries ?? 2,
                           transfer: signal.colour?.transfer ?? 2, matrix: signal.colour?.matrix ?? 2)
    }

    // MARK: - NAL units

    struct NALUnit {
        let payload: Data // header byte included, emulation prevention still in place
        var type: UInt8 { payload.first.map { $0 & 0x1F } ?? 0 }
    }

    static func nalUnits(in data: Data) -> [NALUnit] {
        let bytes = [UInt8](data)
        var starts: [(code: Int, payload: Int)] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                let code = index > 0 && bytes[index - 1] == 0 ? index - 1 : index
                starts.append((code, index + 3))
                index += 3
            } else {
                index += 1
            }
        }
        return starts.enumerated().compactMap { offset, start in
            let end = offset + 1 < starts.count ? starts[offset + 1].code : bytes.count
            guard end > start.payload else { return nil }
            return NALUnit(payload: Data(bytes[start.payload..<end]))
        }
    }

    private static func rewriteSPS(_ nal: Data) -> Data? {
        guard var sps = try? SPS(nal: nal) else { return nil }
        let fullRange = sps.vui?.signalType?.fullRange ?? false
        let signal = VUI.SignalType(
            videoFormat: sps.vui?.signalType?.videoFormat ?? 5, fullRange: fullRange,
            colour: .init(primaries: primaries, transfer: transfer, matrix: matrix)
        )
        if sps.vui == nil {
            sps.vui = VUI(aspectRatio: nil, overscan: nil, signalType: signal, remainder: Self.emptyVUIRemainder)
        } else {
            sps.vui?.signalType = signal
        }
        return sps.encoded()
    }

    /// chroma_loc_info, timing_info, nal_hrd, vcl_hrd, pic_struct and bitstream_restriction flags, all absent.
    private static let emptyVUIRemainder = BitString(bits: [false, false, false, false, false, false])

    // MARK: - SPS

    enum ParseError: Error { case truncated, unsupported }

    private struct VUI {
        struct SignalType {
            struct Colour { let primaries: UInt8, transfer: UInt8, matrix: UInt8 }
            let videoFormat: UInt8
            let fullRange: Bool
            let colour: Colour?
        }

        var aspectRatio: BitString?
        var overscan: BitString?
        var signalType: SignalType?
        /// Every VUI field after the signal type, copied bit for bit.
        var remainder: BitString
    }

    private struct SPS {
        let header: UInt8
        /// Everything before vui_parameters_present_flag, copied bit for bit.
        let prefix: BitString
        var vui: VUI?

        init(nal: Data) throws {
            guard let header = nal.first else { throw ParseError.truncated }
            self.header = header
            var reader = BitReader(rbsp: removingEmulationPrevention(nal.dropFirst()))
            let start = reader.position
            let profile = try reader.bits(8)
            _ = try reader.bits(16) // constraint flags, level_idc
            _ = try reader.ue() // seq_parameter_set_id
            if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
                let chromaFormat = try reader.ue()
                if chromaFormat == 3 { _ = try reader.bits(1) }
                _ = try reader.ue() // bit_depth_luma_minus8
                _ = try reader.ue() // bit_depth_chroma_minus8
                _ = try reader.bits(1) // qpprime_y_zero_transform_bypass_flag
                if try reader.bits(1) == 1 { // seq_scaling_matrix_present_flag
                    for list in 0..<(chromaFormat == 3 ? 12 : 8) where try reader.bits(1) == 1 {
                        try reader.skipScalingList(size: list < 6 ? 16 : 64)
                    }
                }
            }
            _ = try reader.ue() // log2_max_frame_num_minus4
            switch try reader.ue() { // pic_order_cnt_type
            case 0: _ = try reader.ue()
            case 1:
                _ = try reader.bits(1)
                _ = try reader.se()
                _ = try reader.se()
                for _ in 0..<(try reader.ue()) { _ = try reader.se() }
            default: break
            }
            _ = try reader.ue() // max_num_ref_frames
            _ = try reader.bits(1) // gaps_in_frame_num_value_allowed_flag
            _ = try reader.ue() // pic_width_in_mbs_minus1
            _ = try reader.ue() // pic_height_in_map_units_minus1
            if try reader.bits(1) == 0 { _ = try reader.bits(1) } // frame_mbs_only_flag, mb_adaptive_frame_field_flag
            _ = try reader.bits(1) // direct_8x8_inference_flag
            if try reader.bits(1) == 1 { for _ in 0..<4 { _ = try reader.ue() } } // frame_cropping
            prefix = reader.slice(from: start)
            guard try reader.bits(1) == 1 else {
                guard reader.onlyTrailingBitsRemain else { throw ParseError.unsupported }
                vui = nil
                return
            }
            var vui = VUI(aspectRatio: nil, overscan: nil, signalType: nil, remainder: BitString(bits: []))
            if try reader.bits(1) == 1 {
                let field = reader.position
                if try reader.bits(8) == 255 { _ = try reader.bits(32) } // Extended_SAR
                vui.aspectRatio = reader.slice(from: field)
            }
            if try reader.bits(1) == 1 {
                let field = reader.position
                _ = try reader.bits(1)
                vui.overscan = reader.slice(from: field)
            }
            if try reader.bits(1) == 1 {
                let format = UInt8(try reader.bits(3))
                let fullRange = try reader.bits(1) == 1
                var colour: VUI.SignalType.Colour?
                if try reader.bits(1) == 1 {
                    colour = .init(primaries: UInt8(try reader.bits(8)), transfer: UInt8(try reader.bits(8)),
                                   matrix: UInt8(try reader.bits(8)))
                }
                vui.signalType = .init(videoFormat: format, fullRange: fullRange, colour: colour)
            }
            vui.remainder = try reader.payloadBeforeTrailingBits()
            self.vui = vui
        }

        func encoded() -> Data {
            var writer = BitWriter()
            writer.append(prefix)
            if let vui {
                writer.write(1, bits: 1)
                writer.write(vui.aspectRatio == nil ? 0 : 1, bits: 1)
                if let aspect = vui.aspectRatio { writer.append(aspect) }
                writer.write(vui.overscan == nil ? 0 : 1, bits: 1)
                if let overscan = vui.overscan { writer.append(overscan) }
                if let signal = vui.signalType {
                    writer.write(1, bits: 1)
                    writer.write(UInt32(signal.videoFormat), bits: 3)
                    writer.write(signal.fullRange ? 1 : 0, bits: 1)
                    if let colour = signal.colour {
                        writer.write(1, bits: 1)
                        writer.write(UInt32(colour.primaries), bits: 8)
                        writer.write(UInt32(colour.transfer), bits: 8)
                        writer.write(UInt32(colour.matrix), bits: 8)
                    } else {
                        writer.write(0, bits: 1)
                    }
                } else {
                    writer.write(0, bits: 1)
                }
                writer.append(vui.remainder)
            } else {
                writer.write(0, bits: 1)
            }
            writer.write(1, bits: 1) // rbsp_stop_one_bit
            var result = Data([header])
            result.append(addingEmulationPrevention(writer.bytes))
            return result
        }
    }

    // MARK: - Bits

    struct BitString {
        var bits: [Bool]
    }

    private struct BitReader {
        private let bytes: [UInt8]
        private(set) var position = 0

        init(rbsp: [UInt8]) { bytes = rbsp }

        mutating func bits(_ count: Int) throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0..<count { value = value << 1 | (try bit() ? 1 : 0) }
            return value
        }

        private mutating func bit() throws -> Bool {
            guard position < bytes.count * 8 else { throw ParseError.truncated }
            defer { position += 1 }
            return bytes[position / 8] >> (7 - UInt8(position % 8)) & 1 == 1
        }

        mutating func ue() throws -> UInt32 {
            var zeros = 0
            while try !bit() {
                zeros += 1
                guard zeros < 32 else { throw ParseError.unsupported }
            }
            return (UInt32(1) << zeros) - 1 + (try bits(zeros))
        }

        mutating func se() throws -> Int32 {
            let code = try ue()
            return code % 2 == 1 ? Int32((code + 1) / 2) : -Int32(code / 2)
        }

        mutating func skipScalingList(size: Int) throws {
            var last: Int32 = 8, next: Int32 = 8
            for _ in 0..<size where next != 0 {
                next = (last + (try se()) + 256) % 256
                last = next == 0 ? last : next
            }
        }

        func slice(from start: Int) -> BitString {
            BitString(bits: (start..<position).map { bytes[$0 / 8] >> (7 - UInt8($0 % 8)) & 1 == 1 })
        }

        private var stopBit: Int? {
            for index in stride(from: bytes.count * 8 - 1, through: 0, by: -1)
            where bytes[index / 8] >> (7 - UInt8(index % 8)) & 1 == 1 {
                return index
            }
            return nil
        }

        var onlyTrailingBitsRemain: Bool { stopBit == position }

        mutating func payloadBeforeTrailingBits() throws -> BitString {
            guard let stop = stopBit, stop >= position else { throw ParseError.truncated }
            let start = position
            position = stop
            return slice(from: start)
        }
    }

    private struct BitWriter {
        private(set) var bytes: [UInt8] = []
        private var count = 0

        mutating func write(_ value: UInt32, bits: Int) {
            for shift in stride(from: bits - 1, through: 0, by: -1) { append(value >> UInt32(shift) & 1 == 1) }
        }

        mutating func append(_ string: BitString) {
            for bit in string.bits { append(bit) }
        }

        private mutating func append(_ bit: Bool) {
            if count % 8 == 0 { bytes.append(0) }
            if bit { bytes[bytes.count - 1] |= 1 << (7 - UInt8(count % 8)) }
            count += 1
        }
    }

    private static func removingEmulationPrevention(_ data: Data.SubSequence) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(data.count)
        var zeros = 0
        for byte in data {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            result.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return result
    }

    private static func addingEmulationPrevention(_ rbsp: [UInt8]) -> Data {
        var result = Data()
        result.reserveCapacity(rbsp.count + 4)
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2, byte <= 3 {
                result.append(3)
                zeros = 0
            }
            result.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return result
    }
}
