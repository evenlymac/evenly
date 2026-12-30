import Foundation
import CoreAudio
import AudioToolbox

/// Диагностический режим измерения: `Evenly --probe out.wav секунды`. Пишет в WAV (float32),
/// что реально уходит на устройство вывода (tap устройства, без глушения). Движок не запускается.
final class Probe {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var written = 0
    private var channels = 2
    private var rate = 44100.0

    static var requested: (path: String, seconds: Double)? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--probe") else { return nil }
        guard a.count > i + 2, let s = Double(a[i + 2]), s.isFinite, s > 0, s <= 60 else {
            FileHandle.standardError.write(Data("probe: usage: Evenly --probe out.wav seconds (0 < seconds <= 60)\n".utf8))
            exit(2)
        }
        return (a[i + 1], s)
    }

    func run(path: String, seconds: Double) {
        do {
            let outID = try AudioEngine.defaultOutputDevice()
            let uid = try AudioEngine.stringProperty(outID, kAudioDevicePropertyDeviceUID)
            let desc = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
            desc.name = "EvenlyProbe"
            desc.isPrivate = true
            desc.muteBehavior = .unmuted
            var tap = AudioObjectID(kAudioObjectUnknown)
            guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { fail("tap") }
            tapID = tap
            let dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "EvenlyProbe",
                kAudioAggregateDeviceUIDKey: "app.evenly.probe.\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: uid,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                                   kAudioSubTapUIDKey: desc.uuid.uuidString]],
            ]
            var agg = AudioObjectID(kAudioObjectUnknown)
            guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg) == noErr else { fail("aggregate") }
            aggregateID = agg
            let fmt = try AudioEngine.tapFormat(tap)
            channels = max(Int(fmt.mChannelsPerFrame), 1)
            rate = fmt.mSampleRate
            samples = [Float](repeating: 0, count: Int(rate * seconds) * channels + channels * 4)
            var proc: AudioDeviceIOProcID?
            let st = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { [weak self] _, inData, _, outData, _ in
                let out = UnsafeMutableAudioBufferListPointer(outData)
                for b in out { if let m = b.mData { memset(m, 0, Int(b.mDataByteSize)) } }
                let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                guard let b = list.first, let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
                guard let self, self.lock.try() else { return }
                defer { self.lock.unlock() }
                let n = Int(b.mDataByteSize) / 4
                let room = self.samples.count - self.written
                let copy = min(n, max(room, 0))
                if copy > 0 {
                    let offset = self.written
                    self.samples.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.advanced(by: offset).update(from: p, count: copy)
                    }
                    self.written = offset + copy
                }
            }
            guard st == noErr else { fail("ioproc") }
            procID = proc
            guard AudioDeviceStart(agg, proc) == noErr else { fail("start") }
        } catch { fail("\(error)") }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [self] in
            if let p = procID {
                AudioDeviceStop(aggregateID, p)
                AudioDeviceDestroyIOProcID(aggregateID, p)
                procID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            exit(writeWAV(path) ? 0 : 2)
        }
    }

    private func fail(_ what: String) -> Never {
        FileHandle.standardError.write(Data("probe failed: \(what)\n".utf8))
        exit(2)
    }

    @discardableResult
    private func writeWAV(_ path: String) -> Bool {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        lock.lock()
        let copy = Array(samples[..<min(written, samples.count)])
        lock.unlock()
        let bytes = UInt32(copy.count * 4)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(3); u16(UInt16(channels)); u32(UInt32(rate)); u32(UInt32(rate) * UInt32(channels) * 4)
        u16(UInt16(channels * 4)); u16(32); d.append(contentsOf: Array("data".utf8)); u32(bytes)
        copy.withUnsafeBufferPointer { d.append(UnsafeBufferPointer(start: $0.baseAddress, count: $0.count)) }
        do {
            try d.write(to: URL(fileURLWithPath: path))
            return true
        } catch {
            FileHandle.standardError.write(Data("probe failed: write \(error)\n".utf8))
            return false
        }
    }
}
