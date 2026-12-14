Pod::Spec.new do |s|
  s.name             = 'Vedulo'
  s.version          = '0.1.0'
  s.summary          = 'Product analytics for iOS apps that sends only what your app passes in.'
  s.description      = <<-DESC
    Vedulo for iOS: track, screen, identify and group, with an offline queue on disk, batching, retries and opt-in
    app-lifecycle events. It never reads the screen, views, text fields or touches, and never uses the advertising id.
  DESC
  s.homepage         = 'https://vedulo.com'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.author           = { 'Vedulo' => 'hello@vedulo.com' }
  # Published from the public mirror of sdk/ios, tagged with the bare version (see .github/workflows/release-ios.yml).
  s.source           = { :git => 'https://github.com/vedulo/vedulo-swift.git', :tag => s.version.to_s }
  s.ios.deployment_target = '14.0'
  s.tvos.deployment_target = '14.0'
  s.osx.deployment_target = '11.0'
  s.swift_versions   = ['5.9', '6.0']
  s.source_files     = 'Sources/Vedulo/**/*.swift'
  s.resource_bundles = { 'Vedulo' => ['Sources/Vedulo/PrivacyInfo.xcprivacy'] }
  s.frameworks       = 'Foundation', 'Network'
  s.ios.frameworks   = 'UIKit'
  s.tvos.frameworks  = 'UIKit'
end
