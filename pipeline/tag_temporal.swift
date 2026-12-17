// Remux an HEVC .mov (encoded with x265 temporal layers) through AVAssetWriter,
// attaching HEVC temporal-level info to every sample so the writer emits the
// 'tscl' / 'tsas' / 'sdtp' sample tables that macOS Aerial wallpapers need for
// their slow-motion ramp-down.
//
// Usage: tag_temporal <input.mov> <output.mov>
import AVFoundation
import CoreMedia
import Foundation

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 3 else { fail("usage: tag_temporal <input.mov> <output.mov>") }
let src = URL(fileURLWithPath: args[1])
let dst = URL(fileURLWithPath: args[2])

struct Profile {
    let space: Int, tier: Int, idc: Int, level: Int
    let compat: Data, constraint: Data
    let nalLengthSize: Int
}

func parseHvcC(_ fmt: CMFormatDescription) -> Profile {
    guard let atoms = CMFormatDescriptionGetExtension(
            fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
          let hvcC = atoms["hvcC"] as? Data, hvcC.count >= 23 else { fail("no hvcC in input") }
    let b = [UInt8](hvcC)
    return Profile(space: Int(b[1] >> 6), tier: Int((b[1] >> 5) & 1), idc: Int(b[1] & 0x1f),
                   level: Int(b[12]), compat: Data(b[2..<6]), constraint: Data(b[6..<12]),
                   nalLengthSize: Int(b[21] & 3) + 1)
}

/// Returns (nal_unit_type, temporal_id) of the first VCL NAL unit in the sample.
func firstVCL(_ sb: CMSampleBuffer, lengthSize: Int) -> (Int, Int)? {
    guard let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }
    let len = CMBlockBufferGetDataLength(bb)
    var bytes = [UInt8](repeating: 0, count: len)
    guard CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: &bytes) == noErr else { return nil }
    var pos = 0
    while pos + lengthSize + 2 <= len {
        var n = 0
        for i in 0..<lengthSize { n = (n << 8) | Int(bytes[pos + i]) }
        let h0 = bytes[pos + lengthSize], h1 = bytes[pos + lengthSize + 1]
        let type = Int((h0 >> 1) & 0x3f), tid = Int(h1 & 7) - 1
        if type < 32 { return (type, tid) }
        pos += lengthSize + n
    }
    return nil
}

let sem = DispatchSemaphore(value: 0)
Task {
    do {
        let asset = AVURLAsset(url: src)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { fail("no video track") }
        let fmt = try await track.load(.formatDescriptions)[0]
        let profile = parseHvcC(fmt)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { fail("reader: \(String(describing: reader.error))") }

        try? FileManager.default.removeItem(at: dst)
        let writer = try AVAssetWriter(outputURL: dst, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fmt)
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = 240000
        input.transform = try await track.load(.preferredTransform)
        writer.add(input)
        writer.shouldOptimizeForNetworkUse = false  // true leaves .sb-* temp files behind
        guard writer.startWriting() else { fail("writer: \(String(describing: writer.error))") }

        // Shift the timeline so the first decoded picture (the IDR) is shown at 0,
        // like Apple's aerials, instead of following ffmpeg's edit list.
        var offset: CMTime? = nil
        var levels = [Int: Int]()
        while let raw = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(raw) == 0 { continue }
            var timing = CMSampleTimingInfo()
            guard CMSampleBufferGetSampleTimingInfo(raw, at: 0, timingInfoOut: &timing) == noErr else { fail("timing") }
            if offset == nil {
                offset = timing.presentationTimeStamp
                writer.startSession(atSourceTime: .zero)
            }
            timing.presentationTimeStamp = CMTimeConvertScale(
                CMTimeSubtract(timing.presentationTimeStamp, offset!), timescale: 240000, method: .roundHalfAwayFromZero)
            if timing.decodeTimeStamp.isValid {
                timing.decodeTimeStamp = CMTimeConvertScale(
                    CMTimeSubtract(timing.decodeTimeStamp, offset!), timescale: 240000, method: .roundHalfAwayFromZero)
            }
            var copy: CMSampleBuffer?
            guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: raw, sampleTimingEntryCount: 1,
                                                        sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr,
                  let sb = copy else { fail("retime") }
            if let (type, tid) = firstVCL(sb, lengthSize: profile.nalLengthSize),
               let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
               CFArrayGetCount(arr) > 0 {
                let att = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
                let info: [String: Any] = [
                    kCMHEVCTemporalLevelInfoKey_TemporalLevel as String: tid,
                    kCMHEVCTemporalLevelInfoKey_ProfileSpace as String: profile.space,
                    kCMHEVCTemporalLevelInfoKey_TierFlag as String: profile.tier,
                    kCMHEVCTemporalLevelInfoKey_ProfileIndex as String: profile.idc,
                    kCMHEVCTemporalLevelInfoKey_ProfileCompatibilityFlags as String: profile.compat,
                    kCMHEVCTemporalLevelInfoKey_ConstraintIndicatorFlags as String: profile.constraint,
                    kCMHEVCTemporalLevelInfoKey_LevelIndex as String: profile.level,
                ]
                func set(_ key: CFString, _ value: Any) {
                    CFDictionarySetValue(att, Unmanaged.passUnretained(key).toOpaque(),
                                         Unmanaged.passUnretained(value as AnyObject).toOpaque())
                }
                CFDictionaryRemoveValue(att, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque())
                set(kCMSampleAttachmentKey_HEVCTemporalLevelInfo, info as NSDictionary)
                set(kCMSampleAttachmentKey_EarlierDisplayTimesAllowed, kCFBooleanFalse!)
                if type == 2 || type == 3 { set(kCMSampleAttachmentKey_HEVCTemporalSubLayerAccess, kCFBooleanTrue!) }
                if type == 4 || type == 5 { set(kCMSampleAttachmentKey_HEVCStepwiseTemporalSubLayerAccess, kCFBooleanTrue!) }
                // Sub-layer non-reference pictures (TRAIL_N, TSA_N, STSA_N, RADL_N, RASL_N).
                if type < 16 && type % 2 == 0 { set(kCMSampleAttachmentKey_IsDependedOnByOthers, kCFBooleanFalse!) }
                levels[tid, default: 0] += 1
            }
            while !input.isReadyForMoreMediaData { usleep(500) }
            guard input.append(sb) else { fail("append failed: \(String(describing: writer.error))") }
        }
        if reader.status == .failed { fail("reader failed: \(String(describing: reader.error))") }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { fail("writer failed: \(String(describing: writer.error))") }
        print("ok levels:", levels.sorted { $0.key < $1.key }.map { "L\($0.key)=\($0.value)" }.joined(separator: " "))
    } catch {
        fail("error: \(error)")
    }
    sem.signal()
}
sem.wait()
