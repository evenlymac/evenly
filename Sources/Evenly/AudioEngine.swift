import Foundation
import CoreAudio
import AudioToolbox
import EvenlyDSP
import os
import AppKit

/// Захват всего системного звука через Core Audio tap (оригинал глушится),
/// обработка нормализатором и вывод на текущее устройство по умолчанию.
final class AudioEngine {
    enum EngineError: Error { case os(String, OSStatus), noDevice, badTapFormat }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var normalizer: Normalizer?
    /// Выключатель из меню: обработка отключается без остановки захвата (звук не прерывается), нормализатор плавно уходит в обход.
    var processingEnabled = true { didSet { enabledState.withLock { $0 = processingEnabled } } }
    private let enabledState = OSAllocatedUnfairLock(initialState: true)
    private var scratchIn: UnsafeMutablePointer<Float>?
    private var scratchOut: UnsafeMutablePointer<Float>?
    private var scratchCapacity = 0

    var isRunning: Bool { procID != nil }

    // Автоперезапуск: смена устройства вывода, смена его частоты, пробуждение после сна.
    private(set) var wanted = false
    var onError: ((String?) -> Void)?
    private var listenersInstalled = false
    private var watchedDevice = AudioObjectID(kAudioObjectUnknown)
    private var wakeObserver: NSObjectProtocol?
    private var restartWork: DispatchWorkItem?
    private lazy var deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRestart("смена устройства или частоты") }
    private let slog = Logger(subsystem: "app.evenly", category: "engine")

    /// Включить и держать включённым: сам перезапускается при смене устройства, частоты, после сна.
    func enable() {
        wanted = true
        installListeners()
        restartNow()
    }

    func disable() {
        wanted = false
        restartWork?.cancel()
        stop()
        removeListeners()
        onError?(nil)
    }

    deinit {
        restartWork?.cancel()
        removeListeners()
        stop()
    }

    private func installListeners() {
        guard !listenersInstalled else { return }
        listenersInstalled = true
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, deviceListener)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRestart("пробуждение")
        }
    }

    private func removeListeners() {
        guard listenersInstalled else { return }
        listenersInstalled = false
        var sysAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &sysAddr, .main, deviceListener)
        if watchedDevice != kAudioObjectUnknown {
            var rateAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &rateAddr, .main, deviceListener)
            watchedDevice = AudioObjectID(kAudioObjectUnknown)
        }
        if let o = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            wakeObserver = nil
        }
    }

    private func watchSampleRate(of device: AudioObjectID) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        if watchedDevice != kAudioObjectUnknown, watchedDevice != device {
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &addr, .main, deviceListener)
        }
        if watchedDevice != device { AudioObjectAddPropertyListenerBlock(device, &addr, .main, deviceListener) }
        watchedDevice = device
    }

    private func scheduleRestart(_ reason: String) {
        guard wanted else { return }
        slog.notice("перезапуск: \(reason, privacy: .public)")
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.restartNow() }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
    }

    private func restartNow(attempt: Int = 0) {
        guard wanted else { return }
        stop()
        do {
            try start()
            if let d = try? Self.defaultOutputDevice() { watchSampleRate(of: d) }
            onError?(nil)
        } catch {
            onError?("\(error)")
            if attempt < 5 {  // устройство может быть ещё не готово после смены или сна
                let w = DispatchWorkItem { [weak self] in self?.restartNow(attempt: attempt + 1) }
                restartWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: w)
            }
        }
    }

    // Диагностика: пики и gain за период. Обновляются из RT-потока через неблокирующую блокировку,
    // чтобы не было гонки с таймером на другой очереди.
    private struct Levels { var peakIn: Float = 0; var peakOut: Float = 0; var gain: Float = 0 }
    private let levels = OSAllocatedUnfairLock(initialState: Levels())
    private var diagTimer: DispatchSourceTimer?
    private let log = Logger(subsystem: "app.evenly", category: "levels")

    /// Доступ к системному звуку отклонён (проверяется раз в секунду по системному статусу TCC).
    var onAccessIssue: ((Bool) -> Void)?
    private var accessIssue = false

    private func startDiagnostics() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let snapshot = self.levels.withLock { s -> Levels in
                let r = s
                s.peakIn = 0; s.peakOut = 0
                return r
            }
            self.log.notice("in=\(snapshot.peakIn, format: .fixed(precision: 4)) out=\(snapshot.peakOut, format: .fixed(precision: 4)) gain=\(snapshot.gain, format: .fixed(precision: 2))")
            let issue = Self.audioCaptureAccess() == .denied
            if issue != self.accessIssue {
                self.accessIssue = issue
                DispatchQueue.main.async { self.onAccessIssue?(issue) }
            }
        }
        t.resume()
        diagTimer = t
    }

    func start() throws {
        guard !isRunning else { return }
        let outputID = try Self.defaultOutputDevice()
        let outputUID = try Self.stringProperty(outputID, kAudioDevicePropertyDeviceUID)

        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObjects())
        desc.name = "Evenly"
        desc.isPrivate = true
        desc.muteBehavior = .muted
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), "CreateProcessTap")
        tapID = tap

        let tapUID = desc.uuid.uuidString
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Evenly",
            kAudioAggregateDeviceUIDKey: "app.evenly.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tapUID,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        do {
            try check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "CreateAggregateDevice")
        } catch { stop(); throw error }
        aggregateID = agg

        let fmt: AudioStreamBasicDescription
        do { fmt = try Self.tapFormat(tap) } catch { stop(); throw error }  // иначе заглушающий tap остаётся жить
        let channels = max(Int(fmt.mChannelsPerFrame), 1)
        let norm = Normalizer(channelCount: channels, sampleRate: fmt.mSampleRate)
        norm.enabled = processingEnabled
        normalizer = norm
        let capacity = max(8192 * channels, 8192)
        scratchIn = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        scratchOut = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        scratchCapacity = capacity

        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { [weak self] _, inData, _, outData, _ in
            self?.render(inData, outData)
        }
        if status != noErr { stop(); throw EngineError.os("CreateIOProc", status) }
        procID = proc
        startDiagnostics()
        let startStatus = AudioDeviceStart(agg, proc)
        if startStatus != noErr { stop(); throw EngineError.os("DeviceStart", startStatus) }
    }

    func stop() {
        diagTimer?.cancel(); diagTimer = nil
        if let p = procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        normalizer = nil
        scratchIn?.deallocate(); scratchIn = nil
        scratchOut?.deallocate(); scratchOut = nil
        scratchCapacity = 0
    }

    // MARK: - Реальное время

    private func render(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>) {
        guard let norm = normalizer, let scratchIn = scratchIn, let scratchOut = scratchOut else { return }
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let outList = UnsafeMutableAudioBufferListPointer(outData)
        guard let inBuf = inList.first, let outBuf = outList.first,
              let ip = inBuf.mData?.assumingMemoryBound(to: Float.self),
              let op = outBuf.mData?.assumingMemoryBound(to: Float.self) else { return }

        let inCh = Int(inBuf.mNumberChannels), outCh = Int(outBuf.mNumberChannels)
        guard inCh > 0, outCh > 0 else { return }
        let frames = Int(inBuf.mDataByteSize) / (MemoryLayout<Float>.size * inCh)
        let outFrames = Int(outBuf.mDataByteSize) / (MemoryLayout<Float>.size * outCh)
        let nc = norm.channelCount
        let n = min(min(frames, outFrames), scratchCapacity / max(nc, inCh))
        guard n > 0 else { return }
        // Гипотеза эталона: одно состояние на все каналы, цикл по interleaved-сэмплам.
        for i in 0..<n {
            for c in 0..<nc {
                scratchIn[i * nc + c] = ip[i * inCh + min(c, inCh - 1)]
            }
        }
        let enabled = enabledState.withLockIfAvailable { $0 } ?? true
        norm.process(channel: 0, input: scratchIn, output: scratchOut, count: n * nc, enabled: enabled)
        var pi: Float = 0, po: Float = 0
        for i in 0..<n {
            pi = max(pi, abs(ip[i * inCh]))
            po = max(po, abs(scratchOut[i * nc]))
        }
        let gain = norm.gain
        _ = levels.withLockIfAvailable { s in
            s.peakIn = max(s.peakIn, pi)
            s.peakOut = max(s.peakOut, po)
            s.gain = gain
        }
        for i in 0..<n {
            for c in 0..<outCh { op[i * outCh + c] = min(max(scratchOut[i * nc + min(c, nc - 1)], -1), 1) }
        }
        if n < outFrames {
            for i in n..<outFrames {
                for c in 0..<outCh { op[i * outCh + c] = 0 }
            }
        }
    }

    // MARK: - Помощники

    private func check(_ s: OSStatus, _ what: String) throws {
        if s != noErr { throw EngineError.os(what, s) }
    }

    /// Свой процесс исключаем из захвата, иначе выход Evenly попадает обратно на вход (петля).
    static func ownProcessObjects() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let s = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                           UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return s == noErr && obj != kAudioObjectUnknown ? [obj] : []
    }

    enum Access { case granted, denied, undetermined }

    /// Статус разрешения «Запись системного звука» (kTCCServiceAudioCapture). Публичного API для этого нет,
    /// как и у других приложений на Core Audio taps используется TCCAccessPreflight; если его не найти, считаем «не определено».
    static func audioCaptureAccess() -> Access {
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
        guard let h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let f = dlsym(h, "TCCAccessPreflight") else { return .undetermined }
        switch unsafeBitCast(f, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undetermined
        }
    }

    static func defaultOutputDevice() throws -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let s = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        if s != noErr || id == kAudioObjectUnknown { throw EngineError.noDevice }
        return id
    }

    static func stringProperty(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let s = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value)
        if s != noErr || value == nil { throw EngineError.os("GetProperty", s) }
        return value!.takeRetainedValue() as String
    }

    static func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let s = AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &fmt)
        if s != noErr { throw EngineError.os("TapFormat", s) }
        guard fmt.mFormatID == kAudioFormatLinearPCM,
              fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              fmt.mBitsPerChannel == 32,
              fmt.mChannelsPerFrame > 0,
              fmt.mSampleRate > 0 else {
            throw EngineError.badTapFormat
        }
        return fmt
    }
}
