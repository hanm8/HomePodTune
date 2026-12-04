// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT

import Accelerate

/// Complex DFT wrapper (power-of-two sizes). Unnormalised in both directions.
public final class DFT {
    public let n: Int
    private let fwd: vDSP_DFT_Setup
    private let inv: vDSP_DFT_Setup
    private let zeros: [Float]

    public init(n: Int) {
        self.n = n
        fwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(n), .FORWARD)!
        inv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(n), .INVERSE)!
        zeros = [Float](repeating: 0, count: n)
    }

    deinit {
        vDSP_DFT_DestroySetup(fwd)
        vDSP_DFT_DestroySetup(inv)
    }

    /// Real input of length n -> complex spectrum.
    public func forward(_ x: UnsafePointer<Float>, re: inout [Float], im: inout [Float]) {
        vDSP_DFT_Execute(fwd, x, zeros, &re, &im)
    }

    /// Complex spectrum -> complex time signal (multiply by 1/n to normalise).
    public func inverse(re: [Float], im: [Float], outRe: inout [Float], outIm: inout [Float]) {
        vDSP_DFT_Execute(inv, re, im, &outRe, &outIm)
    }
}
