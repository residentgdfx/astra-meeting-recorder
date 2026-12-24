import AVFoundation

@main struct AudioTest {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let src = URL(fileURLWithPath: CommandLine.arguments[2])
        let input = try AVAudioFile(forReading: src)
        let original = try pcm(Int(input.length))
        try input.read(into: original)
        for (rate,ch,name) in [(48000,2,"会议声音.wav"),(44100,1,"麦克风.wav")] {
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
            let track = try Track(folder.appendingPathComponent(name))
            var pos = 0
            while pos < converted.frameLength {
                let n = min(512, Int(converted.frameLength)-pos)
                let buf = try pcm(n,format:fmt)
                buf.frameLength = AVAudioFrameCount(n)
                for c in 0..<ch {
                    buf.floatChannelData![c].update(from:converted.floatChannelData![c]+pos,count:n)
                }
                var sample: CMSampleBuffer?
                let time=CMTime(value:Int64(pos),timescale:Int32(rate))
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
            print(name,track.frames,track.level)
            precondition(abs(track.frames-Int(input.length))<500 && track.hasSound)
            try track.pad(to:Int(input.length)+1600)
            track.close()
        }
        try mix(folder)
    }
}
