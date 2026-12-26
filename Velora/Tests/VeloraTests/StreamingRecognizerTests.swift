import AVFoundation
import Testing
@testable import Velora

// MARK: - Transcript assembly (mirrors pipeline.py join / clean / _xasr_feed)

@Test func endpointConfirmsSegmentAndEmitsConfirmedThenEndpoint() {
    var transcript = StreamingTranscript()

    let events = transcript.endpoint(" 所以理解了 ")

    #expect(events == [.confirmed("所以理解了"), .endpoint(seq: 1, text: "所以理解了")])
    #expect(transcript.confirmed == "所以理解了")
}

@Test func emptyEndpointEmitsNothingAndDoesNotAdvanceSequence() {
    var transcript = StreamingTranscript()
    _ = transcript.endpoint("你好")

    #expect(transcript.endpoint("   ").isEmpty)
    #expect(transcript.endpoint("").isEmpty)
    #expect(transcript.endpoint("世界") == [.confirmed("你好世界"), .endpoint(seq: 2, text: "你好世界")])
}

@Test func confirmedTextIsAppendOnly() {
    var transcript = StreamingTranscript()
    var previous = ""
    for segment in ["交易， 就理解了整个", "经济", "this is", "Velora", "。", "下一句"] {
        for case .confirmed(let text) in transcript.endpoint(segment) {
            #expect(text.hasPrefix(previous))
            previous = text
        }
    }
    #expect(previous == "交易， 就理解了整个经济 this is Velora 。下一句")
}

@Test func finishAppendsRemainderWithoutEndpointEvent() {
    var transcript = StreamingTranscript()
    _ = transcript.endpoint("Yeah, well,")

    #expect(transcript.finish("rabbits are darling.") == [.confirmed("Yeah, well, rabbits are darling.")])
    #expect(transcript.finish(" ").isEmpty)
    #expect(transcript.endpointCount == 1)
}

@Test func joinAddsSpaceOnlyAtAsciiSeams() {
    #expect(StreamingTranscript.join("你好", "世界") == "你好世界")
    #expect(StreamingTranscript.join("hello", "world") == "hello world")
    #expect(StreamingTranscript.join("开会", "Alex") == "开会 Alex")
    #expect(StreamingTranscript.join("agenda", "确认") == "agenda 确认")
    // Python str.isascii() is true for ASCII punctuation too.
    #expect(StreamingTranscript.join("结束.", "然后") == "结束. 然后")
    #expect(StreamingTranscript.join("结束。", "然后") == "结束。然后")
    #expect(StreamingTranscript.join("", "然后") == "然后")
    #expect(StreamingTranscript.join("然后", "") == "然后")
}

@Test func cleanCollapsesWhitespaceButKeepsSpaceAfterCJKPunctuation() {
    #expect(StreamingTranscript.clean("  交易，  就理解了\t整个\n经济 ") == "交易， 就理解了 整个 经济")
    #expect(StreamingTranscript.clean("交易， 就") == "交易， 就")
    #expect(StreamingTranscript.clean("a\u{3000}b") == "a b")
    #expect(StreamingTranscript.clean("   ") == "")
}

// MARK: - Resampler

private func sineBuffer(sampleRate: Double, channels: AVAudioChannelCount, seconds: Double) throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false))
    let frames = AVAudioFrameCount(sampleRate * seconds)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    for channel in 0..<Int(channels) {
        let data = try #require(buffer.floatChannelData?[channel])
        for frame in 0..<Int(frames) {
            data[frame] = 0.5 * sin(2 * .pi * 440 * Float(frame) / Float(sampleRate))
        }
    }
    return buffer
}

@Test(arguments: [48_000.0, 44_100.0, 24_000.0, 16_000.0])
func resamplerOutputsMono16kWithExpectedLength(inputRate: Double) throws {
    let input = try sineBuffer(sampleRate: inputRate, channels: 2, seconds: 1)
    let resampler = try StreamingAudioResampler(inputFormat: input.format)

    let output = try resampler.convertAll(input)

    #expect(resampler.outputFormat.sampleRate == 16_000)
    #expect(resampler.outputFormat.channelCount == 1)
    #expect(abs(output.count - 16_000) <= 32)
    // A 440 Hz sine survives resampling: peak stays near 0.5, no clipping.
    let peak = output.map(abs).max() ?? 0
    #expect(peak > 0.4 && peak < 0.6)
}

@Test func resamplerChunkedOutputMatchesWholeBufferLength() throws {
    let whole = try sineBuffer(sampleRate: 48_000, channels: 1, seconds: 1)
    let chunkFrames: AVAudioFrameCount = 2_048  // the capture tap's buffer size
    let resampler = try StreamingAudioResampler(inputFormat: whole.format)

    var chunked: [Float] = []
    var offset: AVAudioFrameCount = 0
    while offset < whole.frameLength {
        let count = min(chunkFrames, whole.frameLength - offset)
        let chunk = try #require(AVAudioPCMBuffer(pcmFormat: whole.format, frameCapacity: count))
        chunk.frameLength = count
        chunk.floatChannelData![0].update(from: whole.floatChannelData![0] + Int(offset), count: Int(count))
        chunked += try resampler.convert(chunk)
        offset += count
    }
    chunked += try resampler.flush()

    let reference = try StreamingAudioResampler(inputFormat: whole.format).convertAll(whole)
    #expect(abs(chunked.count - reference.count) <= 2)
    #expect(abs(chunked.count - 16_000) <= 32)
}
