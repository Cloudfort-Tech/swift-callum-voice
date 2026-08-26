// Copyright Cloudfort. All Rights Reserved.

import Foundation
import AVFoundation

/// Audio engine for iOS/macOS using AVAudioEngine
public class AudioEngine {
    private let sampleRate: Int
    private var audioEngine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var outputNode: AVAudioOutputNode?
    
    private var captureRunning = false
    private var playbackRunning = false
    
    private var peerQueues: [String: PeerRing] = [:]
    private let peerQueueLock = NSLock()
    
    private var volume: Float = 1.0
    
    /// Callback for captured audio
    public var onAudioCaptured: (([Int16]) -> Void)?
    
    /// Callback for errors
    public var onError: ((String) -> Void)?
    
    /// Ring buffer for peer audio
    private class PeerRing {
        private var buffer: [Int16]
        private var writePos = 0
        private var length = 0
        private let lock = NSLock()
        
        init(capacity: Int = 96000) {
            buffer = [Int16](repeating: 0, count: capacity)
        }
        
        func enqueue(_ samples: [Int16]) {
            lock.lock()
            defer { lock.unlock() }
            
            if length + samples.count > buffer.count {
                let drop = length + samples.count - buffer.count
                length -= drop
            }
            
            for i in 0..<samples.count {
                buffer[(writePos + i) % buffer.count] = samples[i]
            }
            writePos = (writePos + samples.count) % buffer.count
            length += samples.count
        }
        
        func read(maxSamples: Int) -> [Int16] {
            lock.lock()
            defer { lock.unlock() }
            
            let count = min(length, maxSamples)
            var result = [Int16](repeating: 0, count: count)
            let start = (writePos - length + buffer.count) % buffer.count
            
            for i in 0..<count {
                result[i] = buffer[(start + i) % buffer.count]
            }
            
            length -= count
            return result
        }
        
        var available: Int {
            lock.lock()
            defer { lock.unlock() }
            return length
        }
        
        func clear() {
            lock.lock()
            defer { lock.unlock() }
            writePos = 0
            length = 0
        }
    }
    
    public init(sampleRate: Int = 48000) {
        self.sampleRate = sampleRate
    }
    
    public func getSampleRate() -> Int {
        return sampleRate
    }
    
    /// Start capturing audio from microphone
    public func startCapture() {
        if captureRunning { return }
        
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
        } catch {
            onError?("Failed to configure audio session: \(error.localizedDescription)")
            return
        }
        #endif
        
        audioEngine = AVAudioEngine()
        guard let engine = audioEngine else { return }
        
        inputNode = engine.inputNode
        let inputFormat = inputNode?.outputFormat(forBus: 0)
        
        inputNode?.installTap(onBus: 0, bufferSize: 960, format: inputFormat) { [weak self] buffer, time in
            guard let self = self, let onAudioCaptured = self.onAudioCaptured else { return }
            
            buffer.frameLength = UInt32(min(buffer.frameLength, 960))
            let samples = self.bufferToSamples(buffer)
            onAudioCaptured(samples)
        }
        
        do {
            try engine.start()
            captureRunning = true
        } catch {
            onError?("Failed to start audio engine: \(error.localizedDescription)")
        }
    }
    
    /// Stop capturing audio
    public func stopCapture() {
        if !captureRunning { return }
        
        inputNode?.removeTap(onBus: 0)
        audioEngine?.stop()
        captureRunning = false
    }
    
    /// Start playback engine
    public func startPlayback() {
        if playbackRunning { return }
        playbackRunning = true
    }
    
    /// Stop playback engine
    public func stopPlayback() {
        playbackRunning = false
        clearPeers()
    }
    
    /// Enqueue audio data from a remote peer
    public func enqueuePeerAudio(peerId: String, samples: [Int16]) {
        peerQueueLock.lock()
        defer { peerQueueLock.unlock() }
        
        if peerQueues[peerId] == nil {
            peerQueues[peerId] = PeerRing()
        }
        peerQueues[peerId]?.enqueue(samples)
    }
    
    /// Remove a peer's audio buffers
    public func removePeer(peerId: String) {
        peerQueueLock.lock()
        defer { peerQueueLock.unlock() }
        
        peerQueues[peerId]?.clear()
        peerQueues.removeValue(forKey: peerId)
    }
    
    /// Clear all peer audio buffers
    public func clearPeers() {
        peerQueueLock.lock()
        defer { peerQueueLock.unlock() }
        
        for (_, ring) in peerQueues {
            ring.clear()
        }
        peerQueues.removeAll()
    }
    
    /// Set playback volume (0.0 to 2.0)
    public func setPlaybackVolume(_ volume: Float) {
        self.volume = min(max(volume, 0.0), 2.0)
        audioEngine?.mainMixerNode.outputVolume = self.volume
    }
    
    /// Route audio to speaker or earpiece
    public func setSpeakerphoneOn(_ on: Bool) {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.overrideOutputAudioPort(on ? .speaker : .none)
        } catch {
            onError?("Failed to set speakerphone: \(error.localizedDescription)")
        }
        #endif
    }
    
    /// Keep screen awake
    public func keepScreenAwake() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
    }
    
    /// Release screen awake
    public func releaseScreenAwake() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }
    
    /// Dispose and release all resources
    public func dispose() {
        stopCapture()
        stopPlayback()
        releaseScreenAwake()
        clearPeers()
        
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false)
        #endif
    }
    
    // MARK: - Private Helpers
    
    private func bufferToSamples(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        guard let channelData = buffer.int16ChannelData else { return [] }
        let frameLength = Int(buffer.frameLength)
        let channelDataPointer = channelData[0]
        return Array(UnsafeBufferPointer(start: channelDataPointer, count: frameLength))
    }
}

#if os(iOS)
import UIKit
#endif
