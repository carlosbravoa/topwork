import Compression
import Foundation

/// Converts a qcow2 image (the format of Ubuntu cloud images) to a raw disk image.
///
/// This replaces `qemu-img convert`, so the app needs no external tool. It reads what cloud
/// images use: qcow2 version 2 or 3, plain and zlib-compressed clusters, no backing file, no
/// encryption, no extended L2 entries. Anything else is refused.
enum QCOW2 {
    static func convert(
        _ source: URL, toRaw destination: URL, progress: (Double) -> Void = { _ in }
    ) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        func read(at offset: UInt64, count: Int) throws -> Data {
            try input.seek(toOffset: offset)
            guard let data = try input.read(upToCount: count), data.count == count else {
                throw TopworkError("\(source.lastPathComponent) is truncated")
            }
            return data
        }

        let header = try read(at: 0, count: 112)
        guard header.be(UInt32.self, 0) == 0x5146_49fb else {
            throw TopworkError("\(source.lastPathComponent) is not a qcow2 image")
        }
        let version = header.be(UInt32.self, 4)
        let clusterBits = Int(header.be(UInt32.self, 20))
        let virtualSize = header.be(UInt64.self, 24)
        let l1Size = Int(header.be(UInt32.self, 36))
        let l1Offset = header.be(UInt64.self, 40)
        guard version == 2 || version == 3, (9...21).contains(clusterBits) else {
            throw TopworkError("Unsupported qcow2 image (version \(version), cluster bits \(clusterBits))")
        }
        guard header.be(UInt64.self, 8) == 0 else {
            throw TopworkError("qcow2 images with a backing file are not supported")
        }
        guard header.be(UInt32.self, 32) == 0 else {
            throw TopworkError("Encrypted qcow2 images are not supported")
        }
        if version == 3 {
            // Incompatible feature bits: 0 dirty, 1 corrupt, 2 external data, 3 compression
            // type, 4 extended L2. Only "compression type" with zlib is acceptable.
            let incompatible = header.be(UInt64.self, 72)
            let headerLength = header.be(UInt32.self, 100)
            let compressionType = headerLength > 104 ? header[header.startIndex + 104] : 0
            guard incompatible & ~UInt64(1 << 3) == 0, compressionType == 0 else {
                throw TopworkError("This qcow2 image uses features that are not supported")
            }
        }

        let clusterSize = 1 << clusterBits
        let l2Entries = clusterSize / 8
        let offsetMask: UInt64 = 0x00ff_ffff_ffff_fe00
        // Compressed entries pack the host offset and the sector count into one field.
        let offsetBits = UInt64(62 - (clusterBits - 8))
        let sectorMask = (UInt64(1) << UInt64(clusterBits - 8)) - 1

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try output.truncate(atOffset: virtualSize)

        let l1 = try read(at: l1Offset, count: l1Size * 8)
        var cluster = [UInt8](repeating: 0, count: clusterSize)
        let zeroCluster = Data(count: clusterSize)

        for l1Index in 0..<l1Size {
            progress(Double(l1Index) / Double(max(l1Size, 1)))
            let l2Offset = l1.be(UInt64.self, l1Index * 8) & offsetMask
            guard l2Offset != 0 else { continue }
            let l2 = try read(at: l2Offset, count: clusterSize)

            for l2Index in 0..<l2Entries {
                let entry = l2.be(UInt64.self, l2Index * 8)
                let guestOffset = (UInt64(l1Index) * UInt64(l2Entries) + UInt64(l2Index))
                    << UInt64(clusterBits)
                guard guestOffset < virtualSize, entry != 0 else { continue }
                let length = Int(min(UInt64(clusterSize), virtualSize - guestOffset))

                var data: Data
                if entry & (1 << 62) != 0 {
                    let hostOffset = entry & ((UInt64(1) << offsetBits) - 1)
                    let sectors = ((entry >> offsetBits) & sectorMask) + 1
                    let compressedSize = Int(sectors * 512 - (hostOffset & 511))
                    // The last compressed cluster can end at the end of the file.
                    try input.seek(toOffset: hostOffset)
                    let compressed = try input.read(upToCount: compressedSize) ?? Data()
                    let decoded = compressed.withUnsafeBytes { source in
                        compression_decode_buffer(
                            &cluster, clusterSize,
                            source.bindMemory(to: UInt8.self).baseAddress!, source.count,
                            nil, COMPRESSION_ZLIB)
                    }
                    guard decoded == clusterSize else {
                        throw TopworkError(
                            "Could not decompress a cluster of \(source.lastPathComponent)")
                    }
                    data = Data(cluster)
                } else {
                    // Bit 0 marks a cluster that reads as zeros.
                    let hostOffset = entry & offsetMask
                    guard entry & 1 == 0, hostOffset != 0 else { continue }
                    data = try read(at: hostOffset, count: clusterSize)
                }
                // Leaving zero clusters unwritten keeps the raw file sparse.
                guard data != zeroCluster else { continue }
                try output.seek(toOffset: guestOffset)
                try output.write(contentsOf: data.prefix(length))
            }
        }
        progress(1)
    }
}

extension Data {
    fileprivate func be<T: FixedWidthInteger>(_ type: T.Type, _ offset: Int) -> T {
        var value: T = 0
        Swift.withUnsafeMutableBytes(of: &value) { buffer in
            _ = copyBytes(to: buffer, from: (startIndex + offset)..<(startIndex + offset + buffer.count))
        }
        return T(bigEndian: value)
    }
}
