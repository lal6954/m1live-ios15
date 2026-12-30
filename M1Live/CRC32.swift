import Foundation

/// 标准 IEEE CRC32（多项式 0xEDB88320），与相机 BLE session 校验一致。
enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    static func checksum(_ string: String) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in string.utf8 {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = table[index] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }
}
