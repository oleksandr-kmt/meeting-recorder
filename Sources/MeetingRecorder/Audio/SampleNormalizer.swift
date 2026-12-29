import AVFoundation
import CoreMedia

/// Приводить довільний PCM (будь-яка частота / розрядність / кількість каналів)
/// до Float32, 48 kHz, interleaved з фіксованою кількістю каналів (1 або 2).
/// Не потокобезпечний: викликати з однієї черги.
final class SampleNormalizer {
    let outChannels: Int
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var midFormat: AVAudioFormat?
    private var scratch: [Float] = []

    init(outChannels: Int) {
        precondition(outChannels == 1 || outChannels == 2)
        self.outChannels = outChannels
    }

    func process(_ sampleBuffer: CMSampleBuffer, _ body: (UnsafePointer<Float>, Int) -> Void) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let n = CMSampleBufferGetNumSamples(sampleBuffer)
        guard n > 0, let fd = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd),
              asbd.pointee.mFormatID == kAudioFormatLinearPCM,
              asbd.pointee.mChannelsPerFrame > 0 else { return }
        let inFormat = AVAudioFormat(cmAudioFormatDescription: fd)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
        pcm.frameLength = AVAudioFrameCount(n)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(n), into: pcm.mutableAudioBufferList)
        guard status == noErr else { return }
        process(pcm: pcm, body)
    }

    func process(pcm: AVAudioPCMBuffer, _ body: (UnsafePointer<Float>, Int) -> Void) {
        let inFormat = pcm.format
        var work = pcm
        let direct = inFormat.commonFormat == .pcmFormatFloat32
            && !inFormat.isInterleaved
            && inFormat.sampleRate == AudioConst.sampleRate
        if !direct {
            if converter == nil || converterInput != inFormat {
                rebuildConverter(for: inFormat)
            }
            guard let converter, let midFormat else { return }
            let ratio = AudioConst.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(pcm.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: midFormat, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, outStatus in
                if fed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                outStatus.pointee = .haveData
                return pcm
            }
            guard status != .error else {
                self.converter = nil
                return
            }
            work = out
        }

        let frames = Int(work.frameLength)
        guard frames > 0, let channels = work.floatChannelData else { return }
        let inChannels = Int(work.format.channelCount)
        let needed = frames * outChannels
        if scratch.count < needed {
            scratch = [Float](repeating: 0, count: needed * 2)
        }
        let outCh = outChannels
        scratch.withUnsafeMutableBufferPointer { buf in
            let dst = buf.baseAddress!
            let c0 = channels[0]
            if outCh == 1 {
                if inChannels >= 2 {
                    let c1 = channels[1]
                    for i in 0..<frames { dst[i] = (c0[i] + c1[i]) * 0.5 }
                } else {
                    dst.update(from: c0, count: frames)
                }
            } else {
                let c1 = inChannels >= 2 ? channels[1] : c0
                for i in 0..<frames {
                    dst[2 * i] = c0[i]
                    dst[2 * i + 1] = c1[i]
                }
            }
            body(UnsafePointer(dst), frames)
        }
    }

    private func rebuildConverter(for inFormat: AVAudioFormat) {
        converter = nil
        converterInput = nil
        let n = inFormat.channelCount
        let mid: AVAudioFormat?
        if n <= 2 {
            mid = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioConst.sampleRate,
                                channels: n, interleaved: false)
        } else {
            let layout = inFormat.channelLayout
                ?? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | n)
            mid = layout.map {
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioConst.sampleRate,
                              interleaved: false, channelLayout: $0)
            }
        }
        guard let mid, let conv = AVAudioConverter(from: inFormat, to: mid) else { return }
        midFormat = mid
        converter = conv
        converterInput = inFormat
    }
}
