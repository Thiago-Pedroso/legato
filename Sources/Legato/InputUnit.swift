import AudioToolbox
import CoreAudio
import Foundation

/// One microphone opened for input alone, through Core Audio's own input unit. Nothing in it
/// depends on the speakers, so Bluetooth headphones playing music never slow it down or stop it.
final class InputUnit {
    let device: AudioDeviceID
    /// The rate the samples come at, the microphone's own: the unit converts formats, not rates.
    private(set) var rate: Double = 0
    private let unit: AudioUnit
    private let onSamples: (UnsafeBufferPointer<Float>) -> Void
    private let onChange: () -> Void
    private let samples: UnsafeMutablePointer<Float>
    private static let capacity: UInt32 = 16_384
    private static let watched = [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate]
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange() }

    /// Opens `device`. Once started, its first channel goes to `onSamples` on the audio thread, and
    /// `onChange` hears, on another thread, that the microphone went away or changed its rate.
    init(
        device: AudioDeviceID, onSamples: @escaping (UnsafeBufferPointer<Float>) -> Void,
        onChange: @escaping () -> Void
    ) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var created: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description) else { throw Self.failure(kAudio_ParamError) }
        try Self.check(AudioComponentInstanceNew(component, &created))
        guard let created else { throw Self.failure(kAudio_ParamError) }
        unit = created
        self.device = device
        self.onSamples = onSamples
        self.onChange = onChange
        samples = .allocate(capacity: Int(Self.capacity))
        try configure()
        for selector in Self.watched {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(device, &address, nil, listener)
        }
    }

    deinit {
        for selector in Self.watched {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(device, &address, nil, listener)
        }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        samples.deallocate()
    }

    func start() throws {
        try Self.check(AudioOutputUnitStart(unit))
    }

    func stop() {
        AudioOutputUnitStop(unit)
    }

    var isRunning: Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioUnitGetProperty(
            unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size)
        return status == noErr && running != 0
    }

    /// The rate the microphone runs at now, to compare with the one the unit was set up for.
    var currentRate: Double { hardwareFormat()?.mSampleRate ?? 0 }

    private func configure() throws {
        var on: UInt32 = 1
        var off: UInt32 = 0
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, MemoryLayout<UInt32>.size)
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, MemoryLayout<UInt32>.size)
        var id = device
        try set(
            kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, MemoryLayout<AudioDeviceID>.size)
        guard let hardware = hardwareFormat(), hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else {
            throw Self.noMicrophone
        }
        var mono = AudioStreamBasicDescription(
            mSampleRate: hardware.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32,
            mReserved: 0)
        try set(
            kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &mono,
            MemoryLayout<AudioStreamBasicDescription>.size)
        var frames = Self.capacity
        try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, MemoryLayout<UInt32>.size)
        var callback = AURenderCallbackStruct(
            inputProc: Self.render, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try set(
            kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
            MemoryLayout<AURenderCallbackStruct>.size)
        try Self.check(AudioUnitInitialize(unit))
        rate = hardware.mSampleRate
    }

    private func hardwareFormat() -> AudioStreamBasicDescription? {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioUnitGetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &format, &size)
        return status == noErr ? format : nil
    }

    private func set(
        _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement,
        _ value: UnsafeRawPointer, _ size: Int
    ) throws {
        try Self.check(AudioUnitSetProperty(unit, property, scope, element, value, UInt32(size)))
    }

    // MARK: On the audio thread

    private static let render: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
        Unmanaged<InputUnit>.fromOpaque(refCon).takeUnretainedValue().pull(flags, timeStamp, bus, frames)
    }

    private func pull(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timeStamp: UnsafePointer<AudioTimeStamp>,
        _ bus: UInt32, _ frames: UInt32
    ) -> OSStatus {
        guard frames <= Self.capacity else { return kAudioUnitErr_TooManyFramesToProcess }
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: frames * UInt32(MemoryLayout<Float>.size), mData: samples))
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, &list)
        if status == noErr { onSamples(UnsafeBufferPointer(start: samples, count: Int(frames))) }
        return status
    }

    // MARK: Helpers

    /// For a device with nothing to record from, or no device at all.
    static let noMicrophone: Error = NSError(
        domain: "Legato", code: 1,
        userInfo: [NSLocalizedDescriptionKey: L.t("No microphone found", "Nenhum microfone encontrado")])

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func check(_ status: OSStatus) throws {
        guard status != noErr else { return }
        throw failure(status)
    }

    private static func failure(_ status: OSStatus) -> Error {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}
