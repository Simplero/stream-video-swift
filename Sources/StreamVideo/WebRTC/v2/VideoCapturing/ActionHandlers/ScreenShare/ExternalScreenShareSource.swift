//
// Copyright © 2026 Stream.io Inc. All rights reserved.
//

import CoreMedia
import CoreVideo
import Foundation
import StreamWebRTC

/// Frames for a screen share the app captures itself (``ScreensharingType/external``).
///
/// Start the share with `call.startScreensharing(type: .external)`, then call
/// ``push(_:timeStampNs:)`` for every captured frame. Frames pushed while no
/// external share runs are dropped.
///
/// With `includeAudio: true` the share also sends sound as its own
/// screen share audio track (`TrackType.screenShareAudio`, what a browser
/// sends with `getDisplayMedia({ audio: true })`). Call ``pushAudio(_:)`` with
/// each captured audio sample buffer. The call's audio device module then
/// renders without the microphone or the speakers (manual rendering), so the
/// session that shares never opens the mic and never plays the call.
public final class ExternalScreenShareSource: @unchecked Sendable {
    public static let shared = ExternalScreenShareSource()

    private struct Session {
        var videoCapturer: RTCVideoCapturer
        var videoCapturerDelegate: RTCVideoCapturerDelegate
        /// Set when the share sends sound.
        var audioDeviceModule: AudioDeviceModule?
    }

    private let lock = NSLock()
    private var session: Session?

    init() {}

    /// Whether a call is sending the frames pushed now.
    public var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return session != nil
    }

    /// Sends one frame. `timeStampNs` is the capture time in nanoseconds.
    public func push(_ pixelBuffer: CVPixelBuffer, timeStampNs: Int64) {
        lock.lock()
        let session = self.session
        lock.unlock()
        guard let session else { return }
        let frame = RTCVideoFrame(
            buffer: RTCCVPixelBuffer(pixelBuffer: pixelBuffer),
            rotation: ._0,
            timeStampNs: timeStampNs
        )
        session.videoCapturerDelegate.capturer(session.videoCapturer, didCapture: frame)
    }

    /// Whether the running share sends the sound pushed with ``pushAudio(_:)``.
    public var sendsAudio: Bool {
        lock.lock(); defer { lock.unlock() }
        return session?.audioDeviceModule != nil
    }

    /// Sends captured sound (linear PCM, any rate and channel count) with the
    /// share. Dropped when no share with sound runs.
    public func pushAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let audioDeviceModule = session?.audioDeviceModule
        lock.unlock()
        audioDeviceModule?.enqueue(sampleBuffer)
    }

    /// Sends one frame from a capture sample buffer (its presentation time is the time stamp).
    public func push(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        push(pixelBuffer, timeStampNs: Int64(CMTimeGetSeconds(time) * Double(NSEC_PER_SEC)))
    }

    func start(
        videoCapturer: RTCVideoCapturer,
        videoCapturerDelegate: RTCVideoCapturerDelegate,
        audioDeviceModule: AudioDeviceModule? = nil
    ) {
        lock.lock(); defer { lock.unlock() }
        session = .init(
            videoCapturer: videoCapturer,
            videoCapturerDelegate: videoCapturerDelegate,
            audioDeviceModule: audioDeviceModule
        )
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        session = nil
    }
}

/// Connects ``ExternalScreenShareSource`` to the screen share capturer.
final class ExternalScreenShareCaptureHandler: StreamVideoCapturerActionHandler, @unchecked Sendable {
    private let source: ExternalScreenShareSource
    private let includeAudio: Bool
    private var recordingModule: AudioDeviceModule?

    init(source: ExternalScreenShareSource, includeAudio: Bool = false) {
        self.source = source
        self.includeAudio = includeAudio
    }

    func handle(_ action: StreamVideoCapturer.Action) async throws {
        switch action {
        case let .startCapture(_, _, _, _, videoCapturer, videoCapturerDelegate, audioDeviceModule):
            var soundModule: AudioDeviceModule?
            if includeAudio {
                do {
                    try audioDeviceModule.startExternalScreenShareAudio()
                    soundModule = audioDeviceModule
                    recordingModule = audioDeviceModule
                } catch {
                    // The picture still goes out; the share has no sound.
                    log.error(error, subsystems: .videoCapturer)
                }
            }
            source.start(
                videoCapturer: videoCapturer,
                videoCapturerDelegate: videoCapturerDelegate,
                audioDeviceModule: soundModule
            )
        case .stopCapture:
            source.stop()
            if let recordingModule {
                self.recordingModule = nil
                recordingModule.stopExternalScreenShareAudio()
            }
        default:
            break
        }
    }
}
