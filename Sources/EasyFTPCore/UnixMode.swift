import Foundation

/// The nine rwx permission bits, read from and written to the forms people see:
/// `rwxr-xr-x`, `drwxr-xr-x` and octal `755`.
public struct UnixMode: Equatable, Sendable {
    public var bits: UInt32

    public init(bits: UInt32) { self.bits = bits & 0o777 }

    /// From a listing string: 9 characters, or 10 with the type letter first. Unknown
    /// characters count as "not set"; `s`/`t` count as execute set.
    public init?(symbolic: String) {
        var chars = Array(symbolic)
        if chars.count == 10 { chars.removeFirst() }
        guard chars.count == 9 else { return nil }
        var m: UInt32 = 0
        for (i, c) in chars.enumerated() {
            let bit: UInt32 = 1 << UInt32(8 - i)
            switch (i % 3, c) {
            case (0, "r"), (1, "w"), (2, "x"), (2, "s"), (2, "t"): m |= bit
            default: break
            }
        }
        bits = m
    }

    /// From three octal digits ("644", "0755" and "755" are accepted).
    public init?(octal: String) {
        let t = octal.trimmingCharacters(in: .whitespaces)
        let digits = t.count == 4 && t.hasPrefix("0") ? String(t.dropFirst()) : t
        guard digits.count == 3, digits.allSatisfy({ ("0"..."7").contains($0) }), let v = UInt32(digits, radix: 8) else { return nil }
        bits = v
    }

    public var octal: String { String(format: "%03o", bits) }
    public var symbolic: String { String(permissionString(bits, kind: .file).dropFirst()) }

    public enum Who: Int, CaseIterable, Sendable { case owner = 0, group = 1, others = 2 }
    public enum Access: Int, CaseIterable, Sendable { case read = 0, write = 1, execute = 2 }

    private static func bit(_ who: Who, _ what: Access) -> UInt32 { 1 << UInt32(8 - (who.rawValue * 3 + what.rawValue)) }

    public func has(_ who: Who, _ what: Access) -> Bool { bits & Self.bit(who, what) != 0 }

    public mutating func set(_ who: Who, _ what: Access, _ on: Bool) {
        if on { bits |= Self.bit(who, what) } else { bits &= ~Self.bit(who, what) }
    }
}
