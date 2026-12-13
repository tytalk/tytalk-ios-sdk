Pod::Spec.new do |s|
  s.name             = 'TytalkSDK'
  s.version          = ENV['TYTALK_SDK_VERSION'] || '1.2.1'
  s.summary          = 'Official native iOS WebRTC Voice & AV SDK for TyTalk Cloud (GME/Agora drop-in replacement).'
  s.homepage         = 'https://tytalk.cc/docs#mobile-sdk'
  s.license          = { :type => 'MIT' }
  s.author           = { 'TyTalk Cloud' => 'contact@tytalk.cc' }
  if ENV['TYTALK_IOS_GIT_URL'] && !ENV['TYTALK_IOS_GIT_URL'].empty?
    s.source         = { :git => ENV['TYTALK_IOS_GIT_URL'], :tag => "v#{s.version}" }
  elsif ENV['TYTALK_IOS_HTTP_URL'] && !ENV['TYTALK_IOS_HTTP_URL'].empty?
    s.source         = { :http => ENV['TYTALK_IOS_HTTP_URL'] }
  else
    s.source         = { :git => 'https://github.com/tytalk/tytalk-ios-sdk.git', :tag => "v#{s.version}" }
  end
  s.ios.deployment_target = '13.0'
  s.swift_version    = '5.9'
  s.source_files     = 'Sources/TytalkSDK/**/*.swift'
  s.frameworks       = 'AVFoundation', 'Foundation'
  # Uncomment when bundling Google WebRTC XCFramework via CocoaPods:
  # s.dependency 'GoogleWebRTC', '~> 1.1'
end
