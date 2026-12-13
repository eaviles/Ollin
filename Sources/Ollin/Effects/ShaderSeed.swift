import Foundation

/// A seed as a shader takes it.
///
/// A shader's hash works in single precision. That carries whole numbers only
/// to 16,777,216, and it leaves fewer and fewer digits for the hash's own
/// arithmetic on the way there: a seeded start comes out in blocks from about
/// ten million, in bars from about fifty million, and flat past a hundred
/// million, and two seeds a float cannot tell apart are one start. A date
/// typed as a seed lands in the first of those, a clock's count of seconds in
/// the last.
///
/// A seed under `limit` goes through as written, so no start made before this
/// changes, and that covers every seed a variation rolls. A larger one is
/// folded from all of its bits into that range first.
enum ShaderSeed {
    /// The first seed that is folded.
    static let limit: Double = 131_072

    /// `seed` as written while a float carries it with room to spare, and
    /// mixed down from its bits past that. Nothing finite is left out: an
    /// infinity or a NaN is the seed 0.
    static func folded(_ seed: Double) -> Double {
        guard seed.isFinite else { return 0 }
        guard seed.magnitude >= limit else { return seed }
        return mixed(seed.bitPattern)
    }

    /// A whole seed, folded from the integer's own bits: past 2^53 a `Double`
    /// no longer tells two of them apart.
    static func folded(_ seed: Int) -> Double {
        guard seed.magnitude >= UInt(limit) else { return Double(seed) }
        return mixed(UInt64(bitPattern: Int64(seed)))
    }

    /// A whole seed for a shader that keys a whole-number draw with it: a
    /// number a float holds exactly. A seed in 0 ..< 16,777,216 is itself, and
    /// any other (a negative one, a larger one) is mixed down from all of its
    /// bits, so two seeds are not one for sharing their low bits.
    static func whole(_ seed: Int) -> Float {
        if (0 ..< 1 << 24).contains(seed) { return Float(seed) }
        return Float(mixedBits(UInt64(bitPattern: Int64(seed))) >> 40)
    }

    /// A field's age for a shader that keys a draw with it or reads its
    /// parity: a whole number a float holds exactly. Up to 16,777,216 frames
    /// it is the age; past that it cycles through the upper half of that
    /// range, so it still changes every frame, keeps its parity, and never
    /// reads 0 again.
    static func age(_ age: Int) -> Float {
        let limit = 1 << 24
        guard age >= limit else { return Float(max(age, 0)) }
        return Float(limit / 2 + age % (limit / 2))
    }

    /// The generator's own mixing step, then the low seventeen bits.
    private static func mixed(_ bits: UInt64) -> Double {
        Double(mixedBits(bits) % UInt64(limit))
    }

    private static func mixedBits(_ bits: UInt64) -> UInt64 {
        var z = bits &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return z
    }
}
