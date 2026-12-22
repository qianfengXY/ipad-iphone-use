import AVFoundation
import CoreImage
import Foundation

// Never capture the Mac desktop. Hold one USB source independently of preview, control and host switches.
protocol RecordingSource: AnyObject {
    func beginDemand()
    func endDemand()
    func waitForFirstFrame(seconds: TimeInterval) throws
    func recordingFrame() throws -> (CVPixelBuffer, UInt64)
    func setAudioSink(_ sink: ((CMSampleBuffer) -> Void)?)
}

extension RecordingSource {
    func setAudioSink(_ sink: ((CMSampleBuffer) -> Void)?) {}
}

private struct RecordingPreferences: Codable {
    var location: String?
    var hideTop = false
    var deviceAudio = false

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:CodingKeys.self)
        location = try values.decodeIfPresent(String.self,forKey:.location)
        hideTop = try values.decodeIfPresent(Bool.self,forKey:.hideTop) ?? false
        deviceAudio = try values.decodeIfPresent(Bool.self,forKey:.deviceAudio) ?? false
    }

    var directory: URL {
        if let location { return URL(fileURLWithPath:location,isDirectory:true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/iPad & iPhone Use",isDirectory:true)
    }

    func validate(reserve: Int64 = 0) throws {
        let fs = FileManager.default
        if location == nil {
            try fs.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        }
        var folder: ObjCBool = false
        guard fs.fileExists(atPath:directory.path,isDirectory:&folder), folder.boolValue,
              fs.isWritableFile(atPath:directory.path) else {
            throw ServiceError("recording_folder","保存位置不可用。请连接磁盘或重新选择录屏文件夹。")
        }
        let attributes = try fs.attributesOfFileSystem(forPath:directory.path)
        if let free = attributes[.systemFreeSize] as? NSNumber, free.int64Value < 64 * 1024 * 1024 + reserve {
            throw ServiceError("recording_full","录屏磁盘剩余空间不足，请更换保存位置。")
        }
    }
}

// QuickTime aligns BGRA rows to 64 bytes. Other readers use the coded width.
// Make both strides identical and mark only the source pixels as visible.
private struct LosslessFrames {
    let pool: CVPixelBufferPool
    let width: Int, height: Int, codedWidth: Int
    var reserve: Int64 { Int64(codedWidth * height) * 4 * 30 * 5 }

    init(width: Int, height: Int) throws {
        self.width = width
        self.height = height
        codedWidth = (width + 15) & ~15
        let attrs: [String:Any] = [
            kCVPixelBufferWidthKey as String:codedWidth,
            kCVPixelBufferHeightKey as String:height,
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferBytesPerRowAlignmentKey as String:64
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil,nil,attrs as CFDictionary,&pool) == kCVReturnSuccess, let pool else {
            throw ServiceError("recording_buffer","无法创建无损录屏缓冲池。")
        }
        self.pool = pool
    }

    func copy(_ frame: CVPixelBuffer) throws -> CVPixelBuffer {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA else {
            throw ServiceError("recording_codec","当前设备未提供 BGRA 原始帧，请使用高清 MP4 录屏。")
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer) == kCVReturnSuccess, let buffer,
              CVPixelBufferGetBytesPerRow(buffer) == codedWidth * 4,
              CVPixelBufferLockBaseAddress(buffer,[]) == kCVReturnSuccess else {
            throw ServiceError("recording_buffer","无法分配无损视频帧。")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
        guard CVPixelBufferLockBaseAddress(frame,.readOnly) == kCVReturnSuccess else {
            throw ServiceError("recording_buffer","无法读取原始视频帧。")
        }
        defer { CVPixelBufferUnlockBaseAddress(frame,.readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(frame)
        let top = CVPixelBufferGetHeight(frame) - height
        guard let src = CVPixelBufferGetBaseAddress(frame), let dst = CVPixelBufferGetBaseAddress(buffer),
              stride >= width * 4, top >= 0 else { throw ServiceError("recording_buffer","无效的视频帧。") }
        for row in 0..<height {
            let target = dst.advanced(by:row * codedWidth * 4)
            memcpy(target,src.advanced(by:(row + top) * stride),width * 4)
            memset(target.advanced(by:width * 4),0,(codedWidth - width) * 4)
        }
        CVBufferPropagateAttachments(frame,buffer)
        let aperture: [String:Any] = [
            kCVImageBufferCleanApertureWidthKey as String:width,
            kCVImageBufferCleanApertureHeightKey as String:height,
            kCVImageBufferCleanApertureHorizontalOffsetKey as String:Double(width - codedWidth) / 2,
            kCVImageBufferCleanApertureVerticalOffsetKey as String:0
        ]
        CVBufferSetAttachment(buffer,kCVImageBufferCleanApertureKey,aperture as CFDictionary,.shouldPropagate)
        return buffer
    }
}

private final class ScreenMovie {
    let source: RecordingSource
    let device: String
    let destination: URL
    private let temporary: URL
    private let input: AVAssetWriterInput
    private let writer: AVAssetWriter
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private var audioStart: Double?
    private var audioSamples: Int64 = 0
    private var audioEnd = 0.0
    var hasAudio: Bool { audioInput != nil }
    private let raw: LosslessFrames?
    var reserve: Int64 { raw?.reserve ?? 0 }
    private let context = CIContext(options:[.cacheIntermediates:false])
    private let space = CGColorSpaceCreateDeviceRGB()
    let width: Int, height: Int
    private let sourceWidth: Int, sourceHeight: Int
    private(set) var frames = 0
    private var lastSequence: UInt64?
    private var lastWrite = -1.0
    private var lastTick: CMTimeValue = -1
    private let began: TimeInterval
    var seconds: Double { ProcessInfo.processInfo.systemUptime - began }
    var info: Object { ["file":destination.path,"device":device,"width":width,"height":height,"frames":frames,"seconds":seconds,
                        "lossless":raw != nil,"audio":audioInput != nil,"audioSeconds":audioEnd] }

    init(source: RecordingSource, device: String, family: String, settings: RecordingPreferences, lossless: Bool) throws {
        self.source = source
        self.device = device
        let (first, sequence) = try source.recordingFrame()
        sourceWidth = CVPixelBufferGetWidth(first)
        sourceHeight = CVPixelBufferGetHeight(first)
        // H.264 needs even dimensions. Extend the last edge of an odd-sized
        // display by one pixel instead of removing part of a system toolbar.
        width = lossless ? sourceWidth : (sourceWidth + 1) & ~1
        height = settings.hideTop ? (sourceHeight * 88 / 100) & ~1 : (lossless ? sourceHeight : (sourceHeight + 1) & ~1)
        raw = lossless ? try LosslessFrames(width:width,height:height) : nil
        if let raw { try settings.validate(reserve:raw.reserve) }
        let clock = DateFormatter()
        clock.locale = Locale(identifier:"en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let id = String(UUID().uuidString.prefix(8))
        let title = (family == "iphone" ? "iPhone" : "iPad") + " " + clock.string(from:Date()) + " " + id
        let suffix = lossless ? ".mov" : ".mp4"
        destination = settings.directory.appendingPathComponent(title + suffix)
        temporary = settings.directory.appendingPathComponent("." + title + ".recording" + suffix)
        writer = try AVAssetWriter(outputURL:temporary,fileType:lossless ? .mov : .mp4)
        writer.movieFragmentInterval = CMTime(seconds:lossless ? 1 : 2,preferredTimescale:600)
        var initial: CVPixelBuffer?
        if let raw {
            let frame = try raw.copy(first)
            var hint: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:frame,
                  formatDescriptionOut:&hint) == noErr, let hint else {
                throw ServiceError("recording_codec","无法创建原始视频格式。")
            }
            input = AVAssetWriterInput(mediaType:.video,outputSettings:nil,sourceFormatHint:hint)
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:nil)
            initial = frame
        } else {
            let encoding: [String:Any] = [
                AVVideoCodecKey:AVVideoCodecType.h264, AVVideoWidthKey:width, AVVideoHeightKey:height,
                // Fragment boundaries must have monotonically increasing decode and presentation times.
                AVVideoCompressionPropertiesKey:[AVVideoAllowFrameReorderingKey:false,
                                                 AVVideoProfileLevelKey:AVVideoProfileLevelH264HighAutoLevel,
                                                 AVVideoAverageBitRateKey:min(80_000_000,max(2_000_000,width*height*10)),
                                                 AVVideoExpectedSourceFrameRateKey:30, AVVideoMaxKeyFrameIntervalKey:60]
            ]
            input = AVAssetWriterInput(mediaType:.video,outputSettings:encoding)
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
                kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height,
                kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String:[:]
            ])
        }
        input.expectsMediaDataInRealTime = true
        input.mediaTimeScale = 600
        guard writer.canAdd(input) else { throw ServiceError("recording_codec","设备画面的尺寸不支持所选录屏格式。") }
        writer.add(input)
        // Without permission to read sound the movie is still made, with picture only.
        if settings.deviceAudio, AVCaptureDevice.authorizationStatus(for:.audio) == .authorized {
            let sound = AVAssetWriterInput(mediaType:.audio,outputSettings:[
                AVFormatIDKey:kAudioFormatMPEG4AAC, AVSampleRateKey:48_000, AVNumberOfChannelsKey:2,
                AVEncoderBitRateKey:160_000])
            sound.expectsMediaDataInRealTime = true
            if writer.canAdd(sound) {
                writer.add(sound)
                audioInput = sound
            } else { audioInput = nil }
        } else { audioInput = nil }
        guard writer.startWriting() else {
            throw writer.error ?? ServiceError("recording_start","无法创建录屏，请检查磁盘是否可写。")
        }
        try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:temporary.path)
        writer.startSession(atSourceTime:.zero)
        began = ProcessInfo.processInfo.systemUptime
        do {
            try append(first,sequence,at:0,initial:initial)
            guard frames > 0 else { throw ServiceError("recording_start","没有收到可编码的首帧。") }
        } catch {
            writer.cancelWriting()
            throw error
        }
    }

    // Sound arrives in the device's own time. Put the first buffer on this movie's
    // clock, then count samples so that uneven arrival opens no gaps.
    func appendAudio(_ sample: CMSampleBuffer) {
        guard let audioInput, writer.status == .writing, audioInput.isReadyForMoreMediaData else { return }
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0, let format = CMSampleBufferGetFormatDescription(sample),
              let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              basic.mSampleRate >= 8000 else { return }
        let rate = basic.mSampleRate
        let arrived = max(0,seconds - Double(count) / rate)
        var start = audioStart ?? arrived
        // After an interruption continue from the clock. Never move backwards.
        if arrived - (start + Double(audioSamples) / rate) > 0.25 { start = arrived - Double(audioSamples) / rate }
        audioStart = start
        let scale = CMTimeScale(rate.rounded())
        var timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:scale),
                                        presentationTimeStamp:CMTime(value:CMTimeValue((start * rate).rounded()) + audioSamples,
                                                                     timescale:scale),
                                        decodeTimeStamp:.invalid)
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator:kCFAllocatorDefault,sampleBuffer:sample,
                                                    sampleTimingEntryCount:1,sampleTimingArray:&timing,
                                                    sampleBufferOut:&copy) == noErr, let copy else { return }
        guard audioInput.append(copy) else { return }
        audioSamples += Int64(count)
        audioEnd = start + Double(audioSamples) / rate
    }

    func tick() throws {
        let (frame,seq) = try source.recordingFrame()
        try append(frame,seq,at:seconds)
    }

    private func append(_ frame: CVPixelBuffer, _ seq: UInt64, at time: Double, initial: CVPixelBuffer? = nil) throws {
        guard CVPixelBufferGetWidth(frame) == sourceWidth, CVPixelBufferGetHeight(frame) == sourceHeight else {
            throw ServiceError("recording_rotated","画面尺寸发生变化，已结束本段。请按新方向重新开始录屏。")
        }
        guard writer.status == .writing, time - lastWrite < 5 else {
            throw writer.error ?? ServiceError("recording_stall","录屏写入中断，请检查磁盘。")
        }
        // Keep the host clock (including genuine gaps) on a 30 Hz grid. A delayed timer may fire
        // twice in a single slot. Retain only one frame so that timestamps never repeat.
        let tick = CMTimeValue((time * 30).rounded())
        guard tick > lastTick, seq != lastSequence || time - lastWrite >= 1 else { return }
        guard input.isReadyForMoreMediaData else { return }
        let output: CVPixelBuffer
        if let raw {
            output = try initial ?? raw.copy(frame)
        } else if width == sourceWidth, height == sourceHeight,
                  CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA {
            output = frame
        } else {
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer) == kCVReturnSuccess, let buffer else { return }
            output = buffer
            // Core Image starts at the lower left. Only an explicit crop removes top rows.
            let image = CIImage(cvPixelBuffer:frame)
            let renderImage = width > sourceWidth || height > sourceHeight ? image.clampedToExtent() : image
            context.render(renderImage,to:output,bounds:CGRect(x:0,y:0,width:width,height:height),colorSpace:space)
        }
        guard adaptor.append(output,withPresentationTime:CMTime(value:tick,timescale:30)) else {
            throw writer.error ?? ServiceError("recording_append","未能写入录屏文件。")
        }
        lastTick = tick
        lastWrite = time
        lastSequence = seq
        frames += 1
    }

    func finish() throws {
        defer { source.endDemand() }
        guard writer.status == .writing else { throw writer.error ?? ServiceError("recording_write","录屏未能完成。") }
        let endTick = max(lastTick+1,CMTimeValue((seconds * 30).rounded()))
        writer.endSession(atSourceTime:CMTime(value:endTick,timescale:30))
        input.markAsFinished()
        audioInput?.markAsFinished()
        let done = DispatchSemaphore(value:0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout:.now()+12) == .success, writer.status == .completed else {
            throw writer.error ?? ServiceError("recording_finish","录屏封装失败，未完成的片段保留在录屏目录。")
        }
        try FileManager.default.moveItem(at:temporary,to:destination)
        // The selected volume may not implement POSIX permissions (e.g. exFAT).
        try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:destination.path)
    }
}

final class DeviceRecorder {
    private let queue = DispatchQueue(label:"local.ipaduse.recording",qos:.userInitiated)
    private let config: URL
    private var movie: ScreenMovie?
    private var timer: DispatchSourceTimer?
    private var last: Object = [:]
    private var nextCheck = 0.0

    init(support: URL) { config = support.appendingPathComponent("recording.json") }

    private func settings() throws -> RecordingPreferences {
        do { return try JSONDecoder().decode(RecordingPreferences.self,from:Data(contentsOf:config)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return RecordingPreferences() }
    }

    private func snapshot(_ prefs: RecordingPreferences) -> Object {
        var result = movie?.info ?? last
        result["recording"] = movie != nil
        result["directory"] = prefs.directory.path
        result["hideTop"] = prefs.hideTop
        result["deviceAudio"] = prefs.deviceAudio
        // The setting can outlive the permission, for example after the app is replaced.
        result["audioAllowed"] = AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        return result
    }

    func status() throws -> Object { try queue.sync { snapshot(try settings()) } }

    func configure(folder: String?, hideTop: Bool?, deviceAudio: Bool? = nil) throws -> Object {
        try queue.sync {
            guard movie == nil else { throw ServiceError("recording_busy","请先结束当前录屏。") }
            var prefs = try settings()
            if let folder {
                guard folder.hasPrefix("/") else { throw ServiceError("recording_folder","请选择有效的保存文件夹。") }
                prefs.location = URL(fileURLWithPath:folder,isDirectory:true).standardizedFileURL.path
            }
            if let hideTop { prefs.hideTop = hideTop }
            if let deviceAudio { prefs.deviceAudio = deviceAudio }
            try prefs.validate()
            try JSONEncoder().encode(prefs).write(to:config,options:.atomic)
            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:config.path)
            return snapshot(prefs)
        }
    }

    func start(source: RecordingSource, device: String, family: String, lossless: Bool = false) throws -> Object {
        try queue.sync {
            guard movie == nil else { throw ServiceError("recording_busy","已在录屏，请先停止当前录屏。") }
            let prefs = try settings()
            try prefs.validate()
            source.beginDemand()
            do {
                try source.waitForFirstFrame(seconds:22)
                movie = try ScreenMovie(source:source,device:device,family:family,settings:prefs,lossless:lossless)
            } catch { source.endDemand(); throw error }
            if movie?.hasAudio == true {
                source.setAudioSink { [weak self] sample in
                    self?.queue.async { self?.movie?.appendAudio(sample) }
                }
            }
            last = [:]
            nextCheck = 2
            let clock = DispatchSource.makeTimerSource(queue:queue)
            clock.schedule(deadline:.now()+0.033,repeating:1/30.0,leeway:.milliseconds(3))
            clock.setEventHandler { [weak self] in
                guard let self, let movie = self.movie else { return }
                autoreleasepool {
                    do {
                        if movie.seconds >= self.nextCheck {
                            try prefs.validate(reserve:movie.reserve)
                            self.nextCheck += 2
                        }
                        try movie.tick()
                    } catch { try? self.close(reason:error.localizedDescription) }
                }
            }
            timer = clock
            clock.resume()
            return snapshot(prefs)
        }
    }

    private func close(reason: String?) throws {
        timer?.cancel()
        timer = nil
        guard let current = movie else { return }
        if current.hasAudio { current.source.setAudioSink(nil) }
        movie = nil
        last = current.info
        do { try current.finish() }
        catch {
            last.removeValue(forKey:"file")
            let failure = error as NSError
            let code = (failure.userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? failure.code
            let message = "录屏未能完整保存（错误 \(code)）。请检查存储空间，已写入的临时片段保留在录屏目录。"
            last["warning"] = message
            throw ServiceError("recording_write",message)
        }
        if let reason { last["warning"] = reason }
    }

    func stop() throws -> Object {
        try queue.sync {
            try close(reason:nil)
            return snapshot(try settings())
        }
    }
}
