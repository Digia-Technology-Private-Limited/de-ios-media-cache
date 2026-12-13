Pod::Spec.new do |s|
  s.name             = 'DigiaVideoEngine'
  s.version          = '1.0.1'
  s.summary          = 'Internal video engine (range cache, player pool, story download plan) for Digia Engage iOS.'
  s.homepage         = 'https://github.com/Digia-Technology-Private-Limited/de-ios-media-cache'
  s.license          = { :type => 'BUSL-1.1', :file => 'LICENSE' }
  s.authors          = { 'Digia Engineering' => 'engg@digia.tech' }
  s.source           = {
    :git => 'https://github.com/Digia-Technology-Private-Limited/de-ios-media-cache.git',
    :tag => "video-engine-#{s.version}",
  }
  s.ios.deployment_target = '15.0'
  s.swift_version    = '6.0'
  s.source_files     = 'Sources/DigiaVideoEngine/**/*.swift'
  # Declares the required-reason APIs the engine calls (file timestamps, system uptime).
  s.resource_bundles = { 'DigiaVideoEngine_privacy' => ['Sources/DigiaVideoEngine/PrivacyInfo.xcprivacy'] }
end
