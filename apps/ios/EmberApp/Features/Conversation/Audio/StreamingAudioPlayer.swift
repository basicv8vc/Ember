import AudioToolbox
import AVFoundation
import Foundation

/// Real-time progressive audio player built on `AudioFileStream` + `AVAudioConverter` + `AVAudioEngine`.
/// Decodes and plays incoming MP3 (or WAV) chunks as they arrive over HTTP without waiting for the
/// full file, guaranteeing single-voice continuity and low Time-To-First-Audio.
@MainActor
final class AVStreamingAudioPlayer: NSObject, ConversationAudioPlaying, AVAudioPlayerDelegate {
    var onFinished: (@MainActor () -> Void)?
    var onPlaybackStarted: (@MainActor () -> Void)?

    // Buffered fallback player (used for instant cached replays & WAV fallback).
    private var bufferedPlayer: AVAudioPlayer?
    private var tempFileURL: URL?

    // Real-time streaming engine state.
    private var audioFileStreamID: AudioFileStreamID?
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var sourceFormat: AVAudioFormat?
    private var pcmFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var streamGeneration: Int = 0
    private var scheduledBufferCount: Int = 0
    private var isStreamEnded: Bool = false
    private var hasStartedPlayback: Bool = false
    private var hasReceivedAudio: Bool = false
    private var streamParseError: Error?

    // MARK: - Buffered Playback (Cached Replays / Fallback)

    func play(data: Data) throws {
        stop()

        guard !data.isEmpty else {
            throw EmberAudioError.emptyAudio
        }

        try activatePlaybackSession()

        let format = Self.inferAudioFormat(from: data)
        let audioPlayer: AVAudioPlayer
        if let inMemoryPlayer = try? AVAudioPlayer(data: data, fileTypeHint: format.fileTypeHint) {
            audioPlayer = inMemoryPlayer
        } else {
            do {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ember-tts-\(UUID().uuidString).\(format.fileExtension)")
                try data.write(to: url, options: .atomic)
                tempFileURL = url
                audioPlayer = try AVAudioPlayer(contentsOf: url, fileTypeHint: format.fileTypeHint)
            } catch {
                cleanupTempFile()
                let nsError = error as NSError
                throw EmberAudioError.playbackFailedWithReason("解码失败 \(nsError.code)")
            }
        }

        audioPlayer.delegate = self
        guard audioPlayer.prepareToPlay(), audioPlayer.play() else {
            cleanupTempFile()
            throw EmberAudioError.playbackFailed
        }
        bufferedPlayer = audioPlayer
        onPlaybackStarted?()
    }

    // MARK: - Progressive Streaming Playback

    func beginStream(fileTypeHint: AudioFileTypeID = kAudioFileMP3Type) throws {
        stop()
        try activatePlaybackSession()

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var streamID: AudioFileStreamID?
        let status = AudioFileStreamOpen(
            selfPtr,
            Self.propertyListenerCallback,
            Self.packetsCallback,
            fileTypeHint,
            &streamID
        )
        guard status == noErr, let streamID else {
            throw EmberAudioError.playbackFailedWithReason("流初始化失败 \(status)")
        }

        audioFileStreamID = streamID
        isStreamEnded = false
        scheduledBufferCount = 0
        hasStartedPlayback = false
        hasReceivedAudio = false
        streamParseError = nil
    }

    func appendStreamChunk(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard let streamID = audioFileStreamID else {
            throw EmberAudioError.playbackFailedWithReason("音频流未初始化")
        }

        let status: OSStatus = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return noErr }
            return AudioFileStreamParseBytes(
                streamID,
                UInt32(data.count),
                baseAddress,
                []
            )
        }

        if let parseError = streamParseError {
            throw parseError
        }
        if status != noErr {
            throw EmberAudioError.playbackFailedWithReason("流解析失败 \(status)")
        }
    }

    func finishStream() throws {
        if let streamID = audioFileStreamID {
            AudioFileStreamClose(streamID)
            audioFileStreamID = nil
        }

        if let parseError = streamParseError {
            throw parseError
        }

        isStreamEnded = true
        guard hasReceivedAudio else {
            throw EmberAudioError.emptyAudio
        }

        if scheduledBufferCount == 0 {
            let currentGen = streamGeneration
            teardownStreamingEngine()
            if streamGeneration == currentGen {
                onFinished?()
            }
        }
    }

    func stop() {
        streamGeneration &+= 1
        bufferedPlayer?.stop()
        bufferedPlayer = nil
        cleanupTempFile()
        teardownStreamingEngine()
    }

    // MARK: - Helpers

    private func activatePlaybackSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            let nsError = error as NSError
            throw EmberAudioError.playbackFailedWithReason("音频会话异常 \(nsError.code)")
        }
    }

    private func teardownStreamingEngine() {
        if let streamID = audioFileStreamID {
            AudioFileStreamClose(streamID)
            audioFileStreamID = nil
        }
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        converter = nil
        sourceFormat = nil
        pcmFormat = nil
        scheduledBufferCount = 0
        isStreamEnded = false
        hasStartedPlayback = false
        hasReceivedAudio = false
        streamParseError = nil
    }

    private func cleanupTempFile() {
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
            tempFileURL = nil
        }
    }

    static func inferAudioFormat(from data: Data) -> (fileTypeHint: String, fileExtension: String) {
        if data.count >= 4,
           data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46 { // "RIFF"
            return (AVFileType.wav.rawValue, "wav")
        }
        return (AVFileType.mp3.rawValue, "mp3")
    }

    // MARK: - AudioFileStream Callbacks (invoked synchronously on caller thread = @MainActor)

    private static let propertyListenerCallback: AudioFileStream_PropertyListenerProc = {
        clientData, audioFileStream, propertyID, _ in
        let player = Unmanaged<AVStreamingAudioPlayer>.fromOpaque(clientData).takeUnretainedValue()
        MainActor.assumeIsolated {
            player.handleStreamProperty(audioFileStream, propertyID: propertyID)
        }
    }

    private static let packetsCallback: AudioFileStream_PacketsProc = {
        clientData, numberBytes, numberPackets, inputData, packetDescriptions in
        let player = Unmanaged<AVStreamingAudioPlayer>.fromOpaque(clientData).takeUnretainedValue()
        MainActor.assumeIsolated {
            player.handleStreamPackets(
                numberBytes: numberBytes,
                numberPackets: numberPackets,
                inputData: inputData,
                packetDescriptions: packetDescriptions
            )
        }
    }

    private func handleStreamProperty(
        _ streamID: AudioFileStreamID,
        propertyID: AudioFileStreamPropertyID
    ) {
        guard propertyID == kAudioFileStreamProperty_DataFormat else { return }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioFileStreamGetProperty(
            streamID,
            kAudioFileStreamProperty_DataFormat,
            &size,
            &asbd
        )
        guard status == noErr else {
            streamParseError = EmberAudioError.playbackFailedWithReason("读取音频格式失败 \(status)")
            return
        }

        guard let srcFormat = AVAudioFormat(streamDescription: &asbd),
              let outFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: srcFormat.sampleRate,
                  channels: srcFormat.channelCount,
                  interleaved: false
              ),
              let audioConverter = AVAudioConverter(from: srcFormat, to: outFormat)
        else {
            streamParseError = EmberAudioError.playbackFailedWithReason("不支持的音频格式")
            return
        }

        let audioEngine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: outFormat)

        do {
            try audioEngine.start()
        } catch {
            let nsError = error as NSError
            streamParseError = EmberAudioError.playbackFailedWithReason("音频引擎启动失败 \(nsError.code)")
            return
        }

        sourceFormat = srcFormat
        pcmFormat = outFormat
        converter = audioConverter
        engine = audioEngine
        playerNode = node
    }

    private func handleStreamPackets(
        numberBytes: UInt32,
        numberPackets: UInt32,
        inputData: UnsafeRawPointer,
        packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard numberBytes > 0,
              let srcFormat = sourceFormat,
              let outFormat = pcmFormat,
              let audioConverter = converter,
              let node = playerNode
        else { return }

        hasReceivedAudio = true

        if let packetDescriptions, numberPackets > 0 {
            // Compressed stream (e.g. MP3): wrap packets in AVAudioCompressedBuffer and decode.
            let maxPacketSize = max(Int(numberBytes), 1)
            let compressed = AVAudioCompressedBuffer(
                format: srcFormat,
                packetCapacity: numberPackets,
                maximumPacketSize: maxPacketSize
            )
            compressed.byteLength = numberBytes
            compressed.packetCount = numberPackets
            memcpy(compressed.data, inputData, Int(numberBytes))
            if let destDesc = compressed.packetDescriptions {
                memcpy(
                    destDesc,
                    packetDescriptions,
                    Int(numberPackets) * MemoryLayout<AudioStreamPacketDescription>.size
                )
            }

            let framesPerPacket = max(srcFormat.streamDescription.pointee.mFramesPerPacket, 1152)
            let frameCapacity = AVAudioFrameCount(max(UInt32(framesPerPacket) * numberPackets, 4096))
            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: frameCapacity) else {
                return
            }

            var providedInput = false
            var convertError: NSError?
            let status = audioConverter.convert(to: pcmBuffer, error: &convertError) { _, outStatus in
                if providedInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                providedInput = true
                outStatus.pointee = .haveData
                return compressed
            }

            if status == .error, let convertError {
                streamParseError = EmberAudioError.playbackFailedWithReason("解码异常 \(convertError.code)")
                return
            }
            if pcmBuffer.frameLength > 0 {
                schedulePCMBuffer(pcmBuffer, on: node)
            }
        } else {
            // Uncompressed PCM stream (e.g. WAV).
            let bytesPerFrame = max(Int(srcFormat.streamDescription.pointee.mBytesPerFrame), 1)
            let frameCount = AVAudioFrameCount(Int(numberBytes) / bytesPerFrame)
            guard frameCount > 0,
                  let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount),
                  let pcmBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: frameCount)
            else { return }

            srcBuffer.frameLength = frameCount
            if let mData = srcBuffer.audioBufferList.pointee.mBuffers.mData {
                memcpy(mData, inputData, Int(numberBytes))
            }

            var providedInput = false
            var convertError: NSError?
            let status = audioConverter.convert(to: pcmBuffer, error: &convertError) { _, outStatus in
                if providedInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                providedInput = true
                outStatus.pointee = .haveData
                return srcBuffer
            }

            if status == .error, let convertError {
                streamParseError = EmberAudioError.playbackFailedWithReason("解码异常 \(convertError.code)")
                return
            }
            if pcmBuffer.frameLength > 0 {
                schedulePCMBuffer(pcmBuffer, on: node)
            }
        }
    }

    private func schedulePCMBuffer(_ buffer: AVAudioPCMBuffer, on node: AVAudioPlayerNode) {
        let generation = streamGeneration
        scheduledBufferCount += 1

        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.streamGeneration == generation else { return }
                self.scheduledBufferCount = max(0, self.scheduledBufferCount - 1)
                if self.isStreamEnded && self.scheduledBufferCount == 0 {
                    self.teardownStreamingEngine()
                    self.onFinished?()
                }
            }
        }

        if !hasStartedPlayback {
            hasStartedPlayback = true
            node.play()
            onPlaybackStarted?()
        }
    }

    // MARK: - AVAudioPlayerDelegate (Buffered Fallback)

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.bufferedPlayer = nil
            self.cleanupTempFile()
            self.onFinished?()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.bufferedPlayer = nil
            self.cleanupTempFile()
            self.onFinished?()
        }
    }
}
