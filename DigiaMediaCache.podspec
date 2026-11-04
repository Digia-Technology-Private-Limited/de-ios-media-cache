Pod::Spec.new do |s|
  s.name             = 'DigiaMediaCache'
  s.version          = '1.0.0'
  s.summary          = 'Internal byte-range cache for Digia Engage iOS video playback.'
  s.homepage         = 'https://github.com/Digia-Technology-Private-Limited/de-ios-media-cache'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.authors          = { 'Digia Engineering' => 'engg@digia.tech' }
  s.source           = {
    :git => 'https://github.com/Digia-Technology-Private-Limited/de-ios-media-cache.git',
    :tag => s.version.to_s,
  }
  s.ios.deployment_target = '15.0'
  s.swift_version    = '6.0'
  s.source_files     = 'Sources/DigiaMediaCache/**/*.swift'
end
