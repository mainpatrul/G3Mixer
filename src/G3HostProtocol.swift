import Foundation

// Restrict the helper to lifecycle commands and the G3 display registers.
enum G3HostProtocol {
    static let enter: [(UInt16, UInt16)] = [(0x100b, 1), (0x2102, 0), (0x2103, 0)]
    static let restore: [(UInt16, UInt16)] = [(0x2102, 100), (0x2103, 100), (0x100b, 0)]
    static func display(_ address: UInt16, _ value: UInt16) -> Bool {
        switch address {
        case 0x2027,0x2029,0x2028,0x203b,0x203c,0x2049,0x204c,0x204f,0x2052: return value < 8
        case 0x2022,0x2056,0x205b: return value <= 1
        case 0x2024: return value <= 10
        case 0x204a,0x204d,0x2050,0x2053: return value <= 2
        case 0x2023: return value <= 100
        case 0x202a: return (1...3).contains(value)
        case 0x202d, 0x2030, 0x2033, 0x2036: return value <= 100
        case 0x203e, 0x2041, 0x2044, 0x2047: return value == 1 || value == 2
        default: return false
        }
    }
    static func control(_ address: UInt16, _ value: UInt16) -> Bool {
        (address == 0x2058 && value <= 1) || (address == 0x205e && value <= 2)
    }
    static func report(_ address: UInt16, _ value: UInt16) -> [UInt8] {
        precondition(display(address, value) || control(address,value) || (enter + restore).contains { $0 == address && $1 == value })
        var bytes: [UInt8] = [0xc4, 11, 0, 0, 3, UInt8(address & 255), UInt8(address >> 8), UInt8(value & 255), UInt8(value >> 8)]
        let checksum = UInt16(truncatingIfNeeded: -bytes.reduce(0) { $0 + Int($1) })
        bytes += [UInt8(checksum & 255), UInt8(checksum >> 8)]
        return bytes + [UInt8](repeating: 0, count: 64 - bytes.count)
    }
}
