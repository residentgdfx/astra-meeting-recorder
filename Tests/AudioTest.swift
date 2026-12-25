import AVFoundation

@main struct AudioTest {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let src = URL(fileURLWithPath: CommandLine.arguments[2])
        let input = try AVAudioFile(forReading: src)
        let original = try pcm(Int(input.length))
        try input.read(into: original)
        let url = folder.appendingPathComponent("完整录音.wav")
        let writer = try RecordingWriter(url)
        let offset = Int(input.length) + 16000
        for (rate,ch,begin) in [(48000,2,0),(44100,1,offset)] {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(ch))!
            let converted = try pcm(Int(input.length)*3+1024,format:fmt)
            let converter = AVAudioConverter(from:mono,to:fmt)!
            var sent=false
            var err: NSError?
            _ = converter.convert(to:converted,error:&err) { _,status in
                if sent { status.pointee = .endOfStream; return nil }
                sent=true; status.pointee = .haveData; return original
            }
            if let err { throw err }
            let track = Track(writer)
            var pos = 0
            while pos < converted.frameLength {
                let n = min(512, Int(converted.frameLength)-pos)
                let buf = try pcm(n,format:fmt)
                buf.frameLength = AVAudioFrameCount(n)
                for c in 0..<ch {
                    buf.floatChannelData![c].update(from:converted.floatChannelData![c]+pos,count:n)
                }
                var sample: CMSampleBuffer?
                let time=CMTime(value:Int64(pos),timescale:Int32(rate)) + CMTime(value:Int64(begin),timescale:16000)
                var timing = CMSampleTimingInfo(duration: CMTime(value:1,timescale:Int32(rate)),
                    presentationTimeStamp:time, decodeTimeStamp:.invalid)
                let code = CMSampleBufferCreate(allocator:nil,dataBuffer:nil,dataReady:false,
                    makeDataReadyCallback:nil,refcon:nil,formatDescription:fmt.formatDescription,
                    sampleCount:n,sampleTimingEntryCount:1,sampleTimingArray:&timing,
                    sampleSizeEntryCount:0,sampleSizeArray:nil,sampleBufferOut:&sample)
                precondition(code == noErr)
                let ret = CMSampleBufferSetDataBufferFromAudioBufferList(sample!,blockBufferAllocator:nil,
                    blockBufferMemoryAllocator:nil,flags:0,bufferList:buf.audioBufferList)
                precondition(ret == noErr)
                CMSampleBufferSetDataReady(sample!)
                try track.accept(sample!,elapsed:time.seconds,origin:0)
                pos += n
            }
            print(rate,track.frames,track.level)
            precondition(abs(track.frames-begin-Int(input.length))<500 && track.hasSound)
        }
        // Overlap, reversed callback order, a long gap and a final silent tail.
        let end = offset*2 + 128000
        let part = try pcm(600)
        part.frameLength = 600
        part.floatChannelData![0].initialize(repeating:0.25,count:600)
        try writer.add(part,at:end+300)
        try writer.add(part,at:end)
        try writer.finish(to:end+1200)
        let files = try FileManager.default.contentsOfDirectory(atPath:folder.path)
        precondition(files == ["完整录音.wav"])
        let file = try AVAudioFile(forReading:url)
        precondition(file.length == end+1200)
        let read = try pcm(Int(file.length))
        try file.read(into:read)
        let samples = read.floatChannelData![0]
        for start in [0,offset] {
            precondition((start..<(start+Int(input.length))).contains {abs(samples[$0])>0.01})
        }
        for (i,expected) in [(-1,0.0),(0,0.25),(350,0.5),(601,0.25),(901,0)] {
            precondition(abs(Double(samples[end+i])-expected)<0.001)
        }
        print("单文件混音、延迟到达、静音和末尾对齐通过")
    }
}
