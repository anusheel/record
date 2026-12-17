import Accelerate
import Foundation

/// Offline reference-based Acoustic Echo Canceller using a Constrained Partitioned Block
/// Frequency-Domain Adaptive Filter (PBFDAF / MDF) with double-talk-safe step sizing and
/// an ERLE-gated residual echo post-filter.
///
/// Designed for 16 kHz mono Float32 streams where `ref` is the clean far-end (`call.wav`)
/// and `mic` is the near-end microphone (`me.wav`) that may contain delayed speaker bleed.
/// When no speaker bleed is present (e.g. headphones), weights stay near zero and `mic`
/// passes through unmodified.
final class AcousticEchoCanceller {
    let blockSize: Int       // B = 256 samples (16 ms at 16 kHz)
    let fftSize: Int         // N = 512 samples (50% overlap-save)
    let halfSize: Int        // N / 2 = 256 complex bins (DC + Nyquist packed in bin 0)
    let partitions: Int      // M = 12 partitions => 192 ms tail (-16 ms .. +176 ms with 1-block lookahead)

    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup
    private let invScale: Float

    // Reference ring buffers (time domain overlap-save + frequency domain partition history)
    private var refPrevBlock: [Float]
    private var refSpecReal: [[Float]]   // [partitions][halfSize]
    private var refSpecImag: [[Float]]   // [partitions][halfSize]
    private var refHead: Int = 0

    // Adaptive filter weights W[partition][bin]
    private var wReal: [[Float]]
    private var wImag: [[Float]]

    // Smoothed power spectral densities for optimal step-size & residual suppression
    private var pxSmooth: [Float]        // Far-end power across partitions
    private var peSmooth: [Float]        // Residual error power
    private var pdSmooth: [Float]        // Mic input power
    private var pySmooth: [Float]        // Linear echo estimate power
    private var gainSmooth: [Float]      // Smoothed post-filter gain

    // Overlap-add state for smooth post-filter output
    private var postPrevIn: [Float]
    private var postOverlapOut: [Float]
    private let hannWindow: [Float]

    // Streaming accumulation buffers (handles arbitrary chunk sizes + 1-block lookahead)
    private var micPending: [Float] = []
    private var refPending: [Float] = []
    private var pendingDrop: Int

    // Scratch buffers (reused every block to avoid heap allocations)
    private var timeBuf: [Float]
    private var tmpReal: [Float]
    private var tmpImag: [Float]
    private var yReal: [Float]
    private var yImag: [Float]
    private var eReal: [Float]
    private var eImag: [Float]
    private var dReal: [Float]
    private var dImag: [Float]
    private var gradReal: [Float]
    private var gradImag: [Float]

    init(blockSize: Int = 256, partitions: Int = 12) {
        precondition(blockSize > 0 && (blockSize & (blockSize - 1)) == 0, "blockSize must be a power of 2")
        self.blockSize = blockSize
        self.fftSize = blockSize * 2
        self.halfSize = blockSize
        self.partitions = max(2, partitions)
        self.log2n = vDSP_Length(Int(log2(Double(fftSize))))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            fatalError("Failed to create vDSP FFT setup")
        }
        self.fftSetup = setup
        // Apple vDSP_fft_zrip: forward scales by 2, inverse scales by N/2 => round-trip scale is 2*N?
        // Actually vDSP_fft_zrip(Inv(Fwd(x))) = 2 * N * x, so scale by 1 / (2 * N).
        self.invScale = 1.0 / Float(2 * fftSize)

        self.refPrevBlock = [Float](repeating: 0, count: blockSize)
        self.refSpecReal = Array(repeating: [Float](repeating: 0, count: halfSize), count: self.partitions)
        self.refSpecImag = Array(repeating: [Float](repeating: 0, count: halfSize), count: self.partitions)

        self.wReal = Array(repeating: [Float](repeating: 0, count: halfSize), count: self.partitions)
        self.wImag = Array(repeating: [Float](repeating: 0, count: halfSize), count: self.partitions)

        self.pxSmooth = [Float](repeating: 1e-6, count: halfSize)
        self.peSmooth = [Float](repeating: 1e-6, count: halfSize)
        self.pdSmooth = [Float](repeating: 1e-6, count: halfSize)
        self.pySmooth = [Float](repeating: 0, count: halfSize)
        self.gainSmooth = [Float](repeating: 1.0, count: halfSize)

        self.postPrevIn = [Float](repeating: 0, count: blockSize)
        self.postOverlapOut = [Float](repeating: 0, count: blockSize)
        var win = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&win, vDSP_Length(fftSize), Int32(vDSP_HANN_DENORM))
        self.hannWindow = win

        // 1-block mic lookahead so even slightly negative (-16 ms) clock skew is causal to the filter.
        // We prepend `blockSize` zeros to micPending and drop the first `blockSize` output samples
        // (plus post-filter 1-block overlap latency => total latency = 2 * blockSize, restored in flush()).
        self.micPending = [Float](repeating: 0, count: blockSize)
        self.pendingDrop = 2 * blockSize

        self.timeBuf = [Float](repeating: 0, count: fftSize)
        self.tmpReal = [Float](repeating: 0, count: halfSize)
        self.tmpImag = [Float](repeating: 0, count: halfSize)
        self.yReal = [Float](repeating: 0, count: halfSize)
        self.yImag = [Float](repeating: 0, count: halfSize)
        self.eReal = [Float](repeating: 0, count: halfSize)
        self.eImag = [Float](repeating: 0, count: halfSize)
        self.dReal = [Float](repeating: 0, count: halfSize)
        self.dImag = [Float](repeating: 0, count: halfSize)
        self.gradReal = [Float](repeating: 0, count: halfSize)
        self.gradImag = [Float](repeating: 0, count: halfSize)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// Processes equal-length chunks of `mic` and `ref`, returning echo-cancelled `mic` samples.
    /// Note: Because of internal lookahead + overlap-add, call `flush()` at EOF to retrieve the tail.
    func process(mic: UnsafeBufferPointer<Float>, ref: UnsafeBufferPointer<Float>, count: Int) -> [Float] {
        let n = min(count, mic.count, ref.count)
        guard n > 0 else { return [] }
        micPending.reserveCapacity(micPending.count + n)
        refPending.reserveCapacity(refPending.count + n)
        for i in 0..<n {
            let m = mic[i]
            let r = ref[i]
            micPending.append(m.isFinite ? m : 0)
            refPending.append(r.isFinite ? r : 0)
        }

        var out: [Float] = []
        let available = min(micPending.count, refPending.count)
        let blocks = available / blockSize
        guard blocks > 0 else { return out }
        out.reserveCapacity(blocks * blockSize)

        var offset = 0
        for _ in 0..<blocks {
            let blockOut = processBlock(micOffset: offset, refOffset: offset)
            if pendingDrop > 0 {
                let d = min(pendingDrop, blockOut.count)
                pendingDrop -= d
                if d < blockOut.count {
                    out.append(contentsOf: blockOut[d...])
                }
            } else {
                out.append(contentsOf: blockOut)
            }
            offset += blockSize
        }

        micPending.removeFirst(blocks * blockSize)
        refPending.removeFirst(blocks * blockSize)
        return out
    }

    /// Flushes remaining buffered samples at end-of-stream so total output length matches total input length.
    func flush(expectedRemaining: Int) -> [Float] {
        guard expectedRemaining > 0 else { return [] }
        let neededBlocks = (expectedRemaining + pendingDrop + blockSize - 1) / blockSize
        let padCount = max(blockSize, neededBlocks * blockSize - refPending.count)
        let zeros = [Float](repeating: 0, count: padCount)
        let tail = zeros.withUnsafeBufferPointer { z in
            process(mic: z, ref: z, count: padCount)
        }
        return tail.count > expectedRemaining ? Array(tail.prefix(expectedRemaining)) : tail
    }

    // MARK: - Core PBFDAF Block Processing

    private func forwardFFT(_ input: [Float], real: inout [Float], imag: inout [Float]) {
        input.withUnsafeBufferPointer { inPtr in
            real.withUnsafeMutableBufferPointer { rPtr in
                imag.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    inPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { cPtr in
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfSize))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }
        }
    }

    private func inverseFFT(real: inout [Float], imag: inout [Float], output: inout [Float]) {
        real.withUnsafeMutableBufferPointer { rPtr in
            imag.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                output.withUnsafeMutableBufferPointer { outPtr in
                    outPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { cPtr in
                        vDSP_ztoc(&split, 1, cPtr, 2, vDSP_Length(halfSize))
                    }
                }
            }
        }
        var scale = invScale
        vDSP_vsmul(output, 1, &scale, &output, 1, vDSP_Length(fftSize))
    }

    private func processBlock(micOffset: Int, refOffset: Int) -> [Float] {
        let B = blockSize
        let N = fftSize
        let H = halfSize
        let M = partitions

        // 1. Build 2B overlap-save reference block: [refPrevBlock, currentRefBlock]
        for i in 0..<B {
            timeBuf[i] = refPrevBlock[i]
            let r = refPending[refOffset + i]
            timeBuf[B + i] = r
            refPrevBlock[i] = r
        }

        // Advance ring head and FFT current reference block into refSpec[refHead]
        refHead = (refHead + M - 1) % M
        forwardFFT(timeBuf, real: &refSpecReal[refHead], imag: &refSpecImag[refHead])

        // 2. Filter: Y[k] = sum_{m=0}^{M-1} W_m[k] * X_m[k]
        for k in 0..<H {
            yReal[k] = 0
            yImag[k] = 0
        }
        for m in 0..<M {
            let idx = (refHead + m) % M
            let xr = refSpecReal[idx]
            let xi = refSpecImag[idx]
            let wr = wReal[m]
            let wi = wImag[m]
            // Bin 0 packs DC (real) and Nyquist (imag) as two independent reals
            yReal[0] += wr[0] * xr[0]
            yImag[0] += wi[0] * xi[0]
            for k in 1..<H {
                yReal[k] += wr[k] * xr[k] - wi[k] * xi[k]
                yImag[k] += wr[k] * xi[k] + wi[k] * xr[k]
            }
        }

        // 3. Inverse FFT of Y => take valid second half [B ..< 2B] as linear echo estimate y(t)
        tmpReal = yReal
        tmpImag = yImag
        inverseFFT(real: &tmpReal, imag: &tmpImag, output: &timeBuf)

        var errBlock = [Float](repeating: 0, count: B)
        var micEnergy: Float = 0
        var errEnergy: Float = 0
        var echoEnergy: Float = 0
        for i in 0..<B {
            let d = micPending[micOffset + i]
            let y = timeBuf[B + i]
            let e = d - y
            errBlock[i] = e
            micEnergy += d * d
            errEnergy += e * e
            echoEnergy += y * y
        }

        // 4. FFT of zero-padded error [0...0, errBlock] and mic [0...0, micBlock]
        for i in 0..<B {
            timeBuf[i] = 0
            timeBuf[B + i] = errBlock[i]
        }
        forwardFFT(timeBuf, real: &eReal, imag: &eImag)

        for i in 0..<B {
            timeBuf[i] = 0
            timeBuf[B + i] = micPending[micOffset + i]
        }
        forwardFFT(timeBuf, real: &dReal, imag: &dImag)

        // 5. Update smoothed per-bin power estimates (far-end, error, mic, echo)
        let alphaP: Float = 0.75
        let oneMinusAlpha: Float = 1.0 - alphaP
        var totalRefPower: Float = 0

        for k in 0..<H {
            var pxk: Float = 0
            for m in 0..<M {
                let idx = (refHead + m) % M
                if k == 0 {
                    pxk += refSpecReal[idx][0] * refSpecReal[idx][0] + refSpecImag[idx][0] * refSpecImag[idx][0]
                } else {
                    pxk += refSpecReal[idx][k] * refSpecReal[idx][k] + refSpecImag[idx][k] * refSpecImag[idx][k]
                }
            }
            totalRefPower += pxk
            let pek = eReal[k] * eReal[k] + eImag[k] * eImag[k]
            let pdk = dReal[k] * dReal[k] + dImag[k] * dImag[k]
            let pyk = yReal[k] * yReal[k] + yImag[k] * yImag[k]

            pxSmooth[k] = alphaP * pxSmooth[k] + oneMinusAlpha * pxk
            peSmooth[k] = alphaP * peSmooth[k] + oneMinusAlpha * pek
            pdSmooth[k] = alphaP * pdSmooth[k] + oneMinusAlpha * pdk
            pySmooth[k] = alphaP * pySmooth[k] + oneMinusAlpha * pyk
        }

        // 6. Adaptive weight update with double-talk protection.
        // Only adapt when far-end has meaningful energy (avoids drifting on silence).
        let refActiveThreshold: Float = 1e-4 * Float(N) * Float(M)
        if totalRefPower > refActiveThreshold {
            // Optimal variable step size: mu / (P_x[k] + beta * P_e[k] + eps)
            // When near-end speaks (double-talk or headphones), P_e[k] spikes and freezes adaptation.
            let muBase: Float = 0.45
            let betaDT: Float = 8.0
            let eps: Float = 1e-4 * Float(N)
            let leak: Float = 0.9995

            for m in 0..<M {
                let idx = (refHead + m) % M
                let xr = refSpecReal[idx]
                let xi = refSpecImag[idx]

                // Compute un-constrained gradient conj(X_m[k]) * E[k] * step[k]
                let step0 = muBase / (pxSmooth[0] + betaDT * peSmooth[0] + eps)
                gradReal[0] = step0 * xr[0] * eReal[0]
                gradImag[0] = step0 * xi[0] * eImag[0]
                for k in 1..<H {
                    let step = muBase / (pxSmooth[k] + betaDT * peSmooth[k] + eps)
                    // conj(xr + i*xi) * (er + i*ei) = (xr*er + xi*ei) + i*(xr*ei - xi*er)
                    gradReal[k] = step * (xr[k] * eReal[k] + xi[k] * eImag[k])
                    gradImag[k] = step * (xr[k] * eImag[k] - xi[k] * eReal[k])
                }

                // Gradient constraint: IFFT -> zero second half [B ..< 2B] -> FFT
                // Prevents circular convolution wrap-around in the filter impulse response.
                inverseFFT(real: &gradReal, imag: &gradImag, output: &timeBuf)
                for i in B..<N {
                    timeBuf[i] = 0
                }
                forwardFFT(timeBuf, real: &gradReal, imag: &gradImag)

                for k in 0..<H {
                    wReal[m][k] = leak * wReal[m][k] + gradReal[k]
                    wImag[m][k] = leak * wImag[m][k] + gradImag[k]
                }
            }
        }

        // 7. Output selection + ERLE-gated residual echo post-filter (overlap-add with Hann window).
        // If linear subtraction did not actually reduce energy (e.g. headphones / zero bleed),
        // pass raw mic through untouched so uncorrelated far-end noise is never injected.
        let useCleanLinear = (errEnergy < micEnergy)
        let postInBlock: [Float] = useCleanLinear ? errBlock : (0..<B).map { micPending[micOffset + $0] }

        // Only engage the residual echo post-filter when linear subtraction already cancelled >55%
        // of the mic energy (far-end-dominated echo, not near-end double-talk).
        let echoDetected = useCleanLinear && (micEnergy > 1e-7) && (echoEnergy > 0.15 * micEnergy) && (errEnergy < 0.45 * micEnergy)

        // Build windowed 2B frame from [postPrevIn, postInBlock]
        for i in 0..<B {
            timeBuf[i] = postPrevIn[i] * hannWindow[i]
            timeBuf[B + i] = postInBlock[i] * hannWindow[B + i]
            postPrevIn[i] = postInBlock[i]
        }
        forwardFFT(timeBuf, real: &tmpReal, imag: &tmpImag)

        for k in 0..<H {
            let targetGain: Float
            if echoDetected {
                let resEcho = 0.75 * pySmooth[k]
                let pe = peSmooth[k]
                // Wiener suppression: attenuates residual echo bins while preserving near-end speech bins.
                let g = pe / (pe + resEcho + 1e-8)
                targetGain = max(0.08, min(1.0, g))
            } else {
                targetGain = 1.0
            }
            // Fast release (preserve speech onsets), moderate attack (avoid musical noise)
            let smoothAlpha: Float = targetGain > gainSmooth[k] ? 0.35 : 0.65
            gainSmooth[k] = smoothAlpha * gainSmooth[k] + (1.0 - smoothAlpha) * targetGain

            tmpReal[k] *= gainSmooth[k]
            tmpImag[k] *= gainSmooth[k]
        }

        inverseFFT(real: &tmpReal, imag: &tmpImag, output: &timeBuf)

        var outBlock = [Float](repeating: 0, count: B)
        for i in 0..<B {
            outBlock[i] = postOverlapOut[i] + timeBuf[i]
            postOverlapOut[i] = timeBuf[B + i]
        }
        return outBlock
    }
}
