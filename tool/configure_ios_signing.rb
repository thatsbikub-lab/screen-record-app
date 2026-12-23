# Switches the generated iOS runner's Release build to manual App Store signing.
# Used by the TestFlight workflow after it has installed the certificate and profiles:
#   ruby tool/configure_ios_signing.rb TEAM_ID APP_PROFILE_NAME EXTENSION_PROFILE_NAME
require 'xcodeproj'

team_id, app_profile, extension_profile = ARGV
abort('Usage: ruby tool/configure_ios_signing.rb TEAM_ID APP_PROFILE_NAME EXTENSION_PROFILE_NAME') unless ARGV.size == 3

project = Xcodeproj::Project.open(File.expand_path('../ios/Runner.xcodeproj', __dir__))
target_attributes = project.root_object.attributes['TargetAttributes'] ||= {}

{ 'Runner' => app_profile, 'CaptureNestBroadcast' => extension_profile }.each do |name, profile|
  target = project.targets.find { |candidate| candidate.name == name } or abort("Xcode target #{name} not found.")
  release = target.build_configurations.find { |config| config.name == 'Release' }
  release.build_settings.merge!(
    'CODE_SIGN_STYLE' => 'Manual',
    'DEVELOPMENT_TEAM' => team_id,
    'CODE_SIGN_IDENTITY' => 'Apple Distribution',
    'CODE_SIGN_IDENTITY[sdk=iphoneos*]' => 'Apple Distribution',
    'PROVISIONING_PROFILE_SPECIFIER' => profile,
  )
  (target_attributes[target.uuid] ||= {}).merge!('DevelopmentTeam' => team_id, 'ProvisioningStyle' => 'Manual')
end

project.save
puts "Configured manual App Store signing for team #{team_id}."
