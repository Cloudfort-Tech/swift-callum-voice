Pod::Spec.new do |s|
  # Name and coordinates match the published docs exactly:
  #   pod 'CloudfortCallum', '~> 0.0.1'
  s.name         = 'CloudfortCallum'
  s.version      = '0.1.0'
  s.summary      = 'Real-time voice chat SDK for Apple platforms (Callum protocol v2)'
  s.description  = <<-DESC
    Native Swift SDK for Callum voice chat: protocol v2 over an authenticated
    UDP data plane (Network.framework) with a WebSocket fallback, spatial peer
    audio via AVAudioEnvironmentNode, a transmit-side noise gate, measured RTT
    reporting, and Opus with in-band FEC through the optional libopus subspec.
    Without the Opus subspec the SDK carries PCM inside v2 framing and raises
    a degraded event rather than pretending the codec is present.
    Works on iOS, iPadOS, macOS and visionOS from one package; async/await is
    the primary API surface (see CallumClient).
  DESC
  s.homepage     = 'https://cloudfort.ir'
  s.license      = { :type => 'MIT', :file => 'LICENSE' }
  s.author       = { 'Cloudfort' => 'info@cloudfort.ir' }
  s.source       = { :git => 'https://github.com/Cloudfort-Tech/swift-callum-voice.git', :tag => '0.1.0' }

  s.ios.deployment_target = '13.0'
  s.osx.deployment_target = '11.0'
  s.visionos.deployment_target = '1.0'
  s.tvos.deployment_target = '13.0'
  s.watchos.deployment_target = '6.0'

  s.swift_version = '5.9'

  s.default_subspecs = 'Core'

  s.subspec 'Core' do |core|
    core.source_files = 'Sources/CloudfortCallum/**/*.swift'
    core.frameworks = 'AVFoundation', 'AudioToolbox', 'Network'
  end

  # Opus encode/decode. Apple exposes no public Opus encoder, so the codec is
  # a real third-party dependency. IMPORTANT: no single canonical "libopus"
  # CocoaPods spec is verified from this environment — before enabling this
  # subspec, confirm the pod name that ships opus.h for your platforms and
  # that its module imports as `libopus`, `Opus` or `COpus` (the gated
  # backend uses `#if canImport(...)` and picks any of the three). If your
  # provider exposes a different module/pod name, the ONE line to change is:
  #     opus.dependency 'libopus'        # <-- set to the verified pod name
  # If no suitable pod exists, drop this subspec, add your Opus xcframework
  # to the app target and set SWIFT_ACTIVE_COMPILATION_CONDITIONS to include
  # CALLUM_LIBOPUS yourself. Without it, builds compile the pure-Swift
  # fallback (PCM inside v2 framing) and the SDK reports this via
  # onTransportDegraded — nothing is faked.
  s.subspec 'Opus' do |opus|
    opus.dependency 'CloudfortCallum/Core'
    opus.dependency 'libopus'
    opus.pod_target_xcconfig = { 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => 'CALLUM_LIBOPUS' }
  end
end
