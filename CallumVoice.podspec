Pod::Spec.new do |s|
  s.name         = 'CallumVoice'
  s.version      = '0.0.1'
  s.summary      = 'Real-time voice chat SDK for Apple platforms'
  s.homepage     = 'https://cloudfort.ir'
  s.license      = { :type => 'MIT', :file => 'LICENSE' }
  s.author       = { 'Cloudfort' => 'info@cloudfort.ir' }
  s.source       = { :git => 'https://github.com/cloudfort/callum-voice-swift.git', :tag => s.version.to_s }

  s.ios.deployment_target = '13.0'
  s.osx.deployment_target = '10.15'
  s.tvos.deployment_target = '13.0'
  s.watchos.deployment_target = '6.0'

  s.swift_version = '5.5'
  s.source_files = 'Sources/CallumVoice/**/*.swift'

  s.frameworks = 'AVFoundation', 'AudioToolbox'
end
