import AVFoundation
import Combine
import Foundation

/// Standalone crossbar test for a real Bluetooth HFP headset.
///
/// dualRoute gives four global output channels: the built-in speaker pair
/// first, then the HFP headset pair. Input is [built-in mic, headset mic].
/// The player stream is [iPhone mic, headset mic]; the crossbar map sends
/// source 1 to the speaker and source 0 to the headset.
///
/// This exists to validate the crossbar without the Digit in the path. If it
/// works here, the same engine/map is correct for the relay call.
final class HeadsetLoopback: ObservableObject {
    static let shared = HeadsetLoopback()

    @Published private(set) var running = false
    @Published private(set) var status = "Stopped"
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var headsetMicLevel: Float = 0
    @Published private(set) var mapText = ""
    @Published private(set) var swapped = false
    /// Isolate the two directions: if muting the app's HFP output does not
    /// stop the delayed voice in the headset, the headset is doing sidetone.
    @Published var muteToHeadset = false
    @Published var muteToSpeaker = false
    /// -1 off, 0 = source 0 only, 1 = source 1 only. Objective routing test:
    /// the tone is not a microphone, so its destination is unambiguous.
    @Published private(set) var tone = -1
    /// Diagnostic: -1 off, 2 or 3 = play the tone on that built-in output
    /// channel only and silence the other built-in channel + the HFP pair.
    @Published private(set) var builtInChannel = -1
    private var tonePhase: Double = 0

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var stereoFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var tapInstalled = false
    private var tapCount = 0
    private var lastTapAt: Date?
    private var watchdog: Timer?

    private init() {}

    func start() {
        stop()
        let session = AVAudioSession.sharedInstance()
        if #available(iOS 26.2, *) {
            let mode = AVAudioSession.Mode(rawValue: "AVAudioSessionModeDualRoute")
            try? session.setCategory(.multiRoute, mode: mode, options: [.allowBluetooth])
        } else {
            try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        }
        try? session.setActive(true)

        let inputs = session.currentRoute.inputs
        let outputs = session.currentRoute.outputs
        let hasHfpIn = inputs.contains { $0.portType == .bluetoothHFP }
        let hasMicIn = inputs.contains { $0.portType == .builtInMic }
        let hasHfpOut = outputs.contains { $0.portType == .bluetoothHFP }
        let hasSpkOut = outputs.contains { $0.portType == .builtInSpeaker }
        guard hasHfpIn, hasMicIn, hasHfpOut, hasSpkOut else {
            status = "Connect a Bluetooth headset with a microphone, then retry. Route: \(routeText(session))"
            return
        }

        let engine = AVAudioEngine()
        let outFormat = engine.outputNode.outputFormat(forBus: 0)
        guard outFormat.channelCount >= 4 else {
            status = "dualRoute output is \(outFormat.channelCount)ch, not 4. Headset is not in HFP mode."
            return
        }
        let total = Int(outFormat.channelCount)
        let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: outFormat.sampleRate,
                                   channels: 2, interleaved: false)!
        let player = AVAudioPlayerNode()
        engine.attach(player)
        // Bypass mainMixerNode: it upmixes the stereo player to both device
        // pairs, which made every source appear in both the speaker and the
        // headset regardless of the channel map.
        engine.connect(player, to: engine.outputNode, format: stereo)
        self.engine = engine
        self.player = player
        self.stereoFormat = stereo
        installTap(engine: engine, player: player, stereo: stereo, reason: "start")

        do {
            try engine.start()
            applyMap(engine: engine, total: total)
            player.play()
            running = true
            status = "Running. iPhone mic → headset speaker, headset mic → iPhone speaker."
            startWatchdog()
        } catch {
            status = "Audio start failed: \(error.localizedDescription)"
            stop()
        }
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        if tapInstalled, let engine {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        stereoFormat = nil
        converter = nil
        lastTapAt = nil
        tone = -1
        builtInChannel = -1
        micLevel = 0
        headsetMicLevel = 0
        mapText = ""
        if running {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        running = false
        status = "Stopped"
    }

    func setSwapped(_ on: Bool) {
        swapped = on
        guard running, let engine else { return }
        applyMap(engine: engine, total: Int(engine.outputNode.outputFormat(forBus: 0).channelCount))
    }

    var toneLabel: String {
        switch tone {
        case 0: return "Tone A (source 0) — tap for B"
        case 1: return "Tone B (source 1) — tap for off"
        default: return "Play routing tone test"
        }
    }

    func cycleTone() {
        builtInChannel = -1
        tone = tone == -1 ? 0 : (tone == 0 ? 1 : -1)
        tonePhase = 0
        if let engine {
            applyMap(engine: engine, total: Int(engine.outputNode.outputFormat(forBus: 0).channelCount))
        }
    }

    /// Play the tone on a single built-in output channel. Channel 2/3 are the
    /// two built-in channels in the dualRoute global layout; muting the other
    /// one tells us whether the earpiece is independently addressable.
    func testBuiltInChannel(_ channel: Int) {
        guard running, channel == 2 || channel == 3 else { return }
        if builtInChannel == channel {
            stopBuiltInChannel()
            return
        }
        builtInChannel = channel
        tone = 1 // tone lives on source 1, which the map sends to the channel
        tonePhase = 0
        if let engine {
            applyMap(engine: engine, total: Int(engine.outputNode.outputFormat(forBus: 0).channelCount))
        }
        status = "Tone on built-in channel \(channel) only; the other built-in channel and the HFP pair are silenced."
    }

    func stopBuiltInChannel() {
        builtInChannel = -1
        tone = -1
        if let engine {
            applyMap(engine: engine, total: Int(engine.outputNode.outputFormat(forBus: 0).channelCount))
        }
        status = "Built-in channel test stopped."
    }

    var builtInLabel: String {
        builtInChannel == -1 ? "Built-in channel test off" : "Tone on built-in channel \(builtInChannel)"
    }

    private func routeText(_ session: AVAudioSession) -> String {
        let i = session.currentRoute.inputs.map { "\($0.portType.rawValue)x\($0.channels?.count ?? -1)" }.joined(separator: ",")
        let o = session.currentRoute.outputs.map { "\($0.portType.rawValue)x\($0.channels?.count ?? -1)" }.joined(separator: ",")
        return "in=[\(i)] out=[\(o)]"
    }

    private func inputMap() -> [Int32]? {
        let session = AVAudioSession.sharedInstance()
        let hw = max(Int(session.maximumInputNumberOfChannels),
                     Int(session.currentRoute.inputs.compactMap { $0.channels?.count }.max() ?? 0))
        var raw: [Int] = []
        for port in session.currentRoute.inputs { raw.append(contentsOf: (port.channels ?? []).map { $0.channelNumber }) }
        let base = raw.contains(0) ? 0 : (raw.min() == 1 ? 1 : 0)
        var chMic: Int32?
        var chHfp: Int32?
        for port in session.currentRoute.inputs {
            let nums = (port.channels ?? []).map { $0.channelNumber - base }.filter { $0 >= 0 && (hw == 0 || $0 < hw) }
            if port.portType == .builtInMic, chMic == nil, let n = nums.first { chMic = Int32(n) }
            if port.portType == .bluetoothHFP, chHfp == nil, let n = nums.first { chHfp = Int32(n) }
        }
        if let mic = chMic, let hfp = chHfp, mic != hfp { return [mic, hfp] }
        var offset = 0
        var mic: Int32?
        var hfp: Int32?
        for port in session.currentRoute.inputs {
            let count = port.channels?.count ?? 1
            if port.portType == .builtInMic { mic = Int32(offset) }
            if port.portType == .bluetoothHFP { hfp = Int32(offset) }
            offset += count
        }
        guard let mic, let hfp else { return nil }
        return [mic, hfp]
    }

    private func setInputMap(_ au: AudioUnit, _ map: [Int32], reason: String) {
        let st = map.withUnsafeBufferPointer { buf in
            AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                 kAudioUnitScope_Input, 1,
                                 buf.baseAddress,
                                 UInt32(buf.count * MemoryLayout<Int32>.size))
        }
        status = "input map \(map) st=\(st) (\(reason))"
    }

    private func installTap(engine: AVAudioEngine, player: AVAudioPlayerNode,
                            stereo: AVAudioFormat, reason: String) {
        let input = engine.inputNode
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        guard let inMap = inputMap(), let au = input.audioUnit else {
            status = "Input map: built-in mic/HFP headset mic not both present."
            return
        }
        setInputMap(au, inMap, reason: reason)
        let hw = input.inputFormat(forBus: 0)
        guard hw.sampleRate > 0 else {
            status = "Input has no sample rate."
            return
        }
        let tapFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: hw.sampleRate,
                                      channels: 2, interleaved: false)!
        let converter = AVAudioConverter(from: tapFormat, to: stereo)
        tapCount = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self] buffer, _ in
            guard let self, let converter else { return }
            if self.tapCount % 50 == 0, let data = buffer.floatChannelData {
                let n = Int(buffer.frameLength)
                var s0: Float = 0, s1: Float = 0
                var count = 0
                var i = 0
                while i < n {
                    s0 += abs(data[0][i])
                    if buffer.format.channelCount > 1 { s1 += abs(data[1][i]) }
                    count += 1
                    i += 8
                }
                let c = Float(max(count, 1))
                let r0 = s0 / c, r1 = s1 / c
                DispatchQueue.main.async {
                    self.micLevel = r0
                    self.headsetMicLevel = r1
                    self.lastTapAt = Date()
                }
            }
            self.tapCount += 1

            if buffer.format.sampleRate == stereo.sampleRate {
                self.schedule(buffer, player: player, format: stereo)
                return
            }
            let ratio = stereo.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let mid = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: capacity) else { return }
            var supplied = false
            var error: NSError?
            let block: AVAudioConverterInputBlock = { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            converter.convert(to: mid, error: &error, withInputFrom: block)
            guard error == nil, mid.frameLength > 0 else { return }
            self.schedule(mid, player: player, format: stereo)
        }
        tapInstalled = true
        self.converter = converter
        lastTapAt = Date()
        status = "Tap installed (\(reason)) in=\(hw.sampleRate)Hz/\(hw.channelCount)ch map=\(inMap)"
    }

    private func schedule(_ src: AVAudioPCMBuffer, player: AVAudioPlayerNode, format: AVAudioFormat) {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: src.frameLength),
              let s = src.floatChannelData, let d = out.floatChannelData else { return }
        out.frameLength = src.frameLength
        let n = Int(src.frameLength)
        let hasHeadset = src.format.channelCount > 1
        if tone >= 0 {
            let step = 2.0 * Double.pi * 440.0 / format.sampleRate
            for i in 0..<n {
                let v = Float(sin(tonePhase)) * 0.20
                tonePhase += step
                if tonePhase > 2.0 * Double.pi { tonePhase -= 2.0 * Double.pi }
                d[0][i] = tone == 0 ? v : 0
                d[1][i] = tone == 1 ? v : 0
            }
        } else {
            for i in 0..<n {
                d[0][i] = muteToHeadset ? 0 : s[0][i]                 // iPhone mic → HFP via map
                d[1][i] = (hasHeadset && !muteToSpeaker) ? s[1][i] : 0 // headset mic → speaker via map
            }
        }
        player.scheduleBuffer(out)
    }

    /// Default: speaker(0/1) ← source 1 (headset mic); HFP(2/3) ← source 0
    /// (iPhone mic). Swapped tests the opposite channel order.
    private func routeChannelIndices(total: Int) -> (hfp: [Int], builtIn: [Int]) {
        let session = AVAudioSession.sharedInstance()
        var rawNums: [Int] = []
        for port in session.currentRoute.outputs { rawNums.append(contentsOf: (port.channels ?? []).map { $0.channelNumber }) }
        let base = rawNums.contains(0) ? 0 : (rawNums.min() == 1 ? 1 : 0)
        var hfp: [Int] = []
        var builtIn: [Int] = []
        for port in session.currentRoute.outputs {
            let nums = (port.channels ?? []).map { $0.channelNumber - base }.filter { $0 >= 0 && $0 < total }
            if port.portType == .bluetoothHFP { hfp.append(contentsOf: nums) }
            else if port.portType == .builtInSpeaker || port.portType == .builtInReceiver { builtIn.append(contentsOf: nums) }
        }
        if hfp.isEmpty || builtIn.isEmpty {
            hfp = total > 1 ? [0, 1] : (total > 0 ? [0] : [])
            builtIn = total > 3 ? [2, 3] : (total > 2 ? [2] : [])
        }
        return (hfp, builtIn)
    }

    private func applyMap(engine: AVAudioEngine, total: Int) {
        guard let au = engine.outputNode.audioUnit else { return }
        var map = [Int32](repeating: -1, count: total)
        // Channel indices come from the route's own channel numbers so a
        // forget/re-pair that flips the pair order still maps correctly.
        let idx = routeChannelIndices(total: total)
        if builtInChannel == 2 || builtInChannel == 3 {
            // Channel 2/3 refers to the first/second built-in channel in the
            // route's own layout (2/3 under the original order, 0/1 if flipped).
            let sel = idx.builtIn[min(builtInChannel == 2 ? 0 : 1, max(idx.builtIn.count - 1, 0))]
            for c in idx.builtIn where c < total { map[c] = (c == sel) ? 1 : -1 }
        } else {
            let hfpSource: Int32 = swapped ? 1 : 0
            let speakerSource: Int32 = swapped ? 0 : 1
            for c in idx.hfp where c < total { map[c] = hfpSource }
            for c in idx.builtIn where c < total { map[c] = speakerSource }
        }
        func apply(_ scope: AudioUnitScope, _ label: String) -> String {
            var setMap = map
            let st = setMap.withUnsafeMutableBufferPointer { buf in
                AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                     scope, 0,
                                     buf.baseAddress,
                                     UInt32(buf.count * MemoryLayout<Int32>.size))
            }
            var read = [Int32](repeating: -2, count: total)
            var size = UInt32(total * MemoryLayout<Int32>.size)
            let gst = read.withUnsafeMutableBufferPointer { buf in
                AudioUnitGetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                     scope, 0,
                                     buf.baseAddress!, &size)
            }
            return "\(label) st=\(st) get=\(gst) read=\(read)"
        }
        let outTxt = apply(kAudioUnitScope_Output, "out")
        let globTxt = apply(kAudioUnitScope_Global, "glob")
        // The AUAudioUnit property is the other API AVAudioEngine may honour.
        engine.outputNode.auAudioUnit.channelMap = map.map { NSNumber(value: $0) }
        let auMap = engine.outputNode.auAudioUnit.channelMap?.map { $0.intValue } ?? []
        mapText = "map \(map) \(outTxt) \(globTxt) au=\(auMap)"
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func tick() {
        guard running else { return }
        guard let last = lastTapAt, Date().timeIntervalSince(last) < 5.0 else {
            // Keep the test alive until Stop is pressed. The headset SCO can
            // hiccup; rebuild only the tap and never auto-stop.
            if let engine, let player, let stereo = stereoFormat {
                status = "No input frames; rebuilding the tap (still running)."
                installTap(engine: engine, player: player, stereo: stereo, reason: "watchdog")
            }
            return
        }
    }
}
