import AVFoundation
import Foundation

private final class Feed: RecordingSource {
    var demand = 0
    private let lock = NSLock()
    private var rotated = false
    func rotate() { lock.withLock { rotated = true } }
    var refuse = false
    var odd = false
    var pattern = false
    var sequence: UInt64 = 0
    func beginDemand() { demand += 1 }
    func endDemand() { demand -= 1 }
    func waitForFirstFrame(seconds: TimeInterval) throws {
        if refuse { throw ServiceError("locked","locked") }
    }
    func recordingFrame() throws -> (CVPixelBuffer, UInt64) {
        let rotated = lock.withLock { self.rotated }
        let w = pattern ? 322 : (odd ? 321 : (rotated ? 200 : 320))
        let h = pattern ? 202 : (odd ? 201 : (rotated ? 320 : 200))
        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String:[:]] as CFDictionary
        precondition(CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,attributes,&pixels) == kCVReturnSuccess)
        let result = pixels!
        CVPixelBufferLockBaseAddress(result,[])
        let stride = CVPixelBufferGetBytesPerRow(result)
        for y in 0..<h {
            let row = CVPixelBufferGetBaseAddress(result)!.advanced(by:y*stride).assumingMemoryBound(to:UInt32.self)
            row.initialize(repeating:y < 24 ? 0xffff0000 : 0xff00cc00,count:w)
            if pattern {
                for x in 0..<w { row[x] = 0xff000000 | UInt32(y * w + x) }
            }
        }
        CVPixelBufferUnlockBaseAddress(result,[])
        sequence += 1
        return (result,sequence)
    }
}

@main enum RecordingTests {
    static func rejected(_ code: String, _ action: () throws -> Object) throws {
        do { _ = try action(); fatalError("expected failure: " + code) }
        catch let e as ServiceError { precondition(e.code == code, e.code) }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        try record()
        for crop in [false,true] {
            let url = root.appendingPathComponent(crop ? "partial.mov" : "exact.mov")
            let asset = AVURLAsset(url:url)
            let tracks = try await asset.loadTracks(withMediaType:.video)
            let track = tracks[0]
            let size = try await track.load(.naturalSize)
            let height = crop ? 176 : 202
            precondition(size == CGSize(width:322,height:height))
            let reader = try AVAssetReader(asset:asset)
            let output = AVAssetReaderTrackOutput(track:track,outputSettings:[
                kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
            reader.add(output)
            precondition(reader.startReading())
            var count = 0
            while let sample = output.copyNextSampleBuffer() {
                let frame = CMSampleBufferGetImageBuffer(sample)!
                CVPixelBufferLockBaseAddress(frame,.readOnly)
                defer { CVPixelBufferUnlockBaseAddress(frame,.readOnly) }
                let stride = CVPixelBufferGetBytesPerRow(frame)
                for y in 0..<height {
                    let row = CVPixelBufferGetBaseAddress(frame)!.advanced(by:y*stride).assumingMemoryBound(to:UInt32.self)
                    for x in 0..<322 {
                        precondition(row[x] == 0xff000000 | UInt32((y + 202 - height) * 322 + x))
                    }
                }
                count += 1
            }
            precondition(reader.status == .completed && count >= 2)
        }
        print("OK: uncompressed MOV, clean aperture, exact BGRA values for every frame with and without crop")
    }

    static func record() throws {
        let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let fs = FileManager.default
        let target = root.appendingPathComponent("有空格 & 中文",isDirectory:true)
        try fs.createDirectory(at:target,withIntermediateDirectories:true)
        let feed = Feed()
        let recorder = DeviceRecorder(support:root)
        let defaults = try recorder.status()
        precondition(defaults["hideTop"] as? Bool == false)
        try JSONEncoder().encode(["location":target.path]).write(to:root.appendingPathComponent("recording.json"))
        let legacy = try recorder.status()
        precondition(legacy["hideTop"] as? Bool == false && legacy["directory"] as? String == target.path)
        try rejected("recording_folder") { try recorder.configure(folder:"relative",hideTop:nil) }
        _ = try recorder.configure(folder:target.path,hideTop:nil)
        let saved = try DeviceRecorder(support:root).status()
        precondition(saved["directory"] as? String == target.path && saved["hideTop"] as? Bool == false)
        func start() throws -> Object { try recorder.start(source:feed,device:"test",family:"ipad") }
        feed.refuse = true
        try rejected("locked",start)
        precondition(feed.demand == 0)
        feed.refuse = false
        let started = try start()
        precondition(feed.demand == 1 && started["height"] as? Int == 200 && started["width"] as? Int == 320 && started["recording"] as? Bool == true)
        try rejected("recording_busy",start)
        try rejected("recording_busy") { try recorder.configure(folder:nil,hideTop:false) }
        // Cross multiple MP4 fragment boundaries and include timer jitter.
        Thread.sleep(forTimeInterval:6.4)
        let done = try recorder.stop()
        precondition(feed.demand == 0 && done["recording"] as? Bool == false && (done["frames"] as? Int ?? 0) > 100 && done["warning"] == nil)
        let full = URL(fileURLWithPath:done["file"] as! String)
        try fs.moveItem(at:full,to:root.appendingPathComponent("full.mp4"))
        _ = try recorder.stop()
        feed.odd = true
        let odd = try start()
        precondition(odd["width"] as? Int == 322 && odd["height"] as? Int == 202)
        Thread.sleep(forTimeInterval:0.35)
        _ = try recorder.stop()
        feed.odd = false
        feed.pattern = true
        for crop in [false,true] {
            _ = try recorder.configure(folder:nil,hideTop:crop)
            let raw = try recorder.start(source:feed,device:"test",family:"iphone",lossless:true)
            precondition(raw["width"] as? Int == 322 && raw["lossless"] as? Bool == true)
            Thread.sleep(forTimeInterval:0.32)
            let end = try recorder.stop()
            precondition(end["warning"] == nil && feed.demand == 0)
            try fs.moveItem(at:URL(fileURLWithPath:end["file"] as! String),
                            to:root.appendingPathComponent(crop ? "partial.mov" : "exact.mov"))
        }
        feed.pattern = false
        let optedIn = try DeviceRecorder(support:root).status()
        precondition(optedIn["hideTop"] as? Bool == true)
        let cropped = try start()
        precondition(cropped["height"] as? Int == 176 && cropped["lossless"] as? Bool == false)
        Thread.sleep(forTimeInterval:0.25)
        // Simulate a size change from the recording queue on the next frame.
        feed.rotate()
        for _ in 0..<60 {
            Thread.sleep(forTimeInterval:0.05)
            if try recorder.status()["recording"] as? Bool == false { break }
        }
        let ended = try recorder.status()
        precondition(ended["warning"] != nil && ended["recording"] as? Bool == false && feed.demand == 0)
        try fs.moveItem(at:URL(fileURLWithPath:ended["file"] as! String),to:root.appendingPathComponent("cropped.mp4"))
        try fs.moveItem(at:target,to:root.appendingPathComponent("unmounted"))
        try rejected("recording_folder",start)
        precondition(feed.demand == 0 && !fs.fileExists(atPath:target.path))
        print("OK: destination, full screen by default, odd dimensions, manual crop, start/stop, busy, failed first frame, rotation, missing disk")
    }
}
