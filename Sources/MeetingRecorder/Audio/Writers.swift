import AVFoundation
import CoreMedia
import UniformTypeIdentifiers

struct RecorderError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

protocol RecordingWriter: AnyObject {
    /// Кількість байтів, уже скинутих на диск.
    var bytesWritten: Int64 { get }
    func write(_ interleaved: UnsafePointer<Float>, frames: Int) throws
    func finish() throws
}

// MARK: - WAV

/// Потоковий WAV (PCM 16 біт). Заголовок оновлюється кожні ~2 с,
/// тож після збою файл читається до останнього оновлення.
final class WAVWriter: RecordingWriter {
    private let handle: FileHandle
    private let channels: Int
    private var dataBytes: Int64 = 0
    private var framesSinceHeader = 0
    private var scratch: [Int16] = []
    private let lock = NSLock()
    private var _bytes: Int64 = 0

    var bytesWritten: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _bytes
    }

    init(url: URL, channels: Int) throws {
        self.channels = channels
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw RecorderError("Не вдалося створити файл: \(url.path)")
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: header())
        setBytes(44)
    }

    private func setBytes(_ v: Int64) {
        lock.lock(); _bytes = v; lock.unlock()
    }

    private func header() -> Data {
        var d = Data(capacity: 44)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let size = UInt32(clamping: dataBytes)
        let blockAlign = UInt16(channels * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(clamping: dataBytes + 36))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(UInt16(channels))
        u32(UInt32(AudioConst.sampleRate)); u32(UInt32(AudioConst.sampleRate) * UInt32(blockAlign))
        u16(blockAlign); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(size)
        return d
    }

    private func updateHeader() throws {
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header())
        try handle.seekToEnd()
    }

    func write(_ interleaved: UnsafePointer<Float>, frames: Int) throws {
        let n = frames * channels
        if scratch.count < n { scratch = [Int16](repeating: 0, count: n) }
        for i in 0..<n {
            scratch[i] = Int16(max(-1, min(1, interleaved[i])) * 32767)
        }
        let data = scratch.withUnsafeBufferPointer { Data(buffer: UnsafeBufferPointer(rebasing: $0[0..<n])) }
        try handle.write(contentsOf: data)
        dataBytes += Int64(data.count)
        setBytes(dataBytes + 44)
        framesSinceHeader += frames
        if framesSinceHeader >= Int(AudioConst.sampleRate) * 2 {
            framesSinceHeader = 0
            try updateHeader()
        }
    }

    func finish() throws {
        try updateHeader()
        try handle.synchronize()
        try handle.close()
    }
}

// MARK: - M4A (фрагментований MP4)

/// Потоковий AAC у фрагментованому MP4: кожні 2 с на диск дописується
/// самодостатній фрагмент (moof+mdat). Файл читається в будь-який момент,
/// навіть після аварійного завершення, а зупинка запису миттєва.
final class M4AWriter: NSObject, RecordingWriter, AVAssetWriterDelegate, @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let handle: FileHandle
    private let formatDescription: CMAudioFormatDescription
    private let channels: Int
    private var pts: Int64 = 0
    private let lock = NSLock()
    private var _bytes: Int64 = 0
    private var ioError: Error?

    var bytesWritten: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _bytes
    }

    init(url: URL, channels: Int, bitrate: Int) throws {
        self.channels = channels
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw RecorderError("Не вдалося створити файл: \(url.path)")
        }
        handle = try FileHandle(forWritingTo: url)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: AudioConst.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0)
        var fd: CMAudioFormatDescription?
        let st = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
        guard st == noErr, let fd else { throw RecorderError("Помилка формату аудіо (\(st))") }
        formatDescription = fd

        writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 2, preferredTimescale: 1)
        writer.initialSegmentStartTime = .zero

        // AAC-LC моно має нижчу стелю бітрейту
        let effectiveBitrate = channels == 1 ? min(bitrate, 128_000) : bitrate
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioConst.sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: effectiveBitrate,
        ]
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: fd)
        input.expectsMediaDataInRealTime = true
        super.init()

        writer.delegate = self
        guard writer.canAdd(input) else { throw RecorderError("Кодер AAC недоступний") }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? RecorderError("Не вдалося запустити запис AAC")
        }
        writer.startSession(atSourceTime: .zero)
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        lock.lock(); defer { lock.unlock() }
        guard ioError == nil else { return }
        do {
            try handle.write(contentsOf: segmentData)
            _bytes += Int64(segmentData.count)
        } catch {
            ioError = error
        }
    }

    private func checkIOError() throws {
        lock.lock(); defer { lock.unlock() }
        if let ioError { throw ioError }
    }

    func write(_ interleaved: UnsafePointer<Float>, frames: Int) throws {
        try checkIOError()
        let byteCount = frames * channels * 4
        var block: CMBlockBuffer?
        var st = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard st == noErr, let block else { throw RecorderError("CMBlockBuffer (\(st))") }
        st = CMBlockBufferReplaceDataBytes(with: interleaved, blockBuffer: block,
                                           offsetIntoDestination: 0, dataLength: byteCount)
        guard st == noErr else { throw RecorderError("CMBlockBuffer copy (\(st))") }
        var sample: CMSampleBuffer?
        st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: frames,
            presentationTimeStamp: CMTime(value: pts, timescale: CMTimeScale(AudioConst.sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sample)
        guard st == noErr, let sample else { throw RecorderError("CMSampleBuffer (\(st))") }

        var waited = 0
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing, waited < 3_000 else {
                throw writer.error ?? RecorderError("Кодер AAC не приймає дані")
            }
            usleep(2_000)
            waited += 2
        }
        if waited >= 500 {
            recorderLog.warning("Кодер AAC не приймав дані \(waited) мс")
        }
        guard input.append(sample) else {
            throw writer.error ?? RecorderError("Помилка запису AAC")
        }
        pts += Int64(frames)
    }

    func finish() throws {
        if writer.status == .writing {
            input.markAsFinished()
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
        }
        lock.lock()
        let pendingError = ioError
        lock.unlock()
        try? handle.synchronize()
        try? handle.close()
        if let pendingError { throw pendingError }
        if writer.status == .failed, let error = writer.error { throw error }
    }
}

// MARK: - Оптимізація після зупинки

enum M4AOptimizer {
    /// Перепаковує фрагментований файл у звичайний M4A (без перекодування, секунди навіть для 3 год).
    /// Оригінал замінюється лише якщо результат має ту саму тривалість; інакше лишається як є.
    static func defragment(url: URL) async -> Bool {
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).tmp.m4a")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let asset = AVURLAsset(url: url)
        guard let original = try? await asset.load(.duration),
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough)
        else { return false }
        session.outputURL = tmp
        session.outputFileType = .m4a
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        guard session.status == .completed,
              let result = try? await AVURLAsset(url: tmp).load(.duration),
              abs(result.seconds - original.seconds) < 0.25 else { return false }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            return true
        } catch {
            return false
        }
    }
}
