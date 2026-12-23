# Minimal App Store Connect API client used by the TestFlight workflow.
# Needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (the downloaded AuthKey_*.p8 file).
#
#   ruby tool/app_store_connect.rb ensure-app BUNDLE_ID EXTENSION_BUNDLE_ID
#   ruby tool/app_store_connect.rb revoke-certificates CERTIFICATE_ID...
#   ruby tool/app_store_connect.rb create-certificate CSR_FILE CER_OUT ID_OUT
#   ruby tool/app_store_connect.rb create-profile NAME BUNDLE_ID CERTIFICATE_ID PROFILE_OUT
#
# Results are written to the given files. Progress goes to stderr and failures are printed
# as GitHub Actions ::error annotations, so a failing step explains itself on the run page.
require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'uri'

class AppStoreConnect
  class Error < StandardError
    attr_reader :status

    def initialize(message, status = nil)
      super(message)
      @status = status
    end
  end

  def initialize
    @base = ENV.fetch('ASC_API_BASE', 'https://api.appstoreconnect.apple.com')
    @token = build_token
  end

  def ensure_app(bundle_id, extension_bundle_id)
    ensure_bundle_id(bundle_id, 'CaptureNest')
    ensure_bundle_id(extension_bundle_id, 'CaptureNest Broadcast')
    apps = request(:get, '/v1/apps', 'filter[bundleId]' => bundle_id)['data']
    return log("App Store Connect app found for #{bundle_id}.") unless apps.empty?

    raise Error, "There is no app in App Store Connect for #{bundle_id} yet. " \
                 'Open appstoreconnect.apple.com, go to Apps, press + and choose New App, ' \
                 "pick the bundle ID #{bundle_id}, then run this workflow again."
  end

  def revoke_certificates(ids)
    ids.each do |id|
      request(:delete, "/v1/certificates/#{id}")
      log("Revoked the previous CI signing certificate #{id}.")
    rescue Error => e
      raise unless e.status == 404

      log("Previous CI signing certificate #{id} was already gone.")
    end
  end

  def create_certificate(csr_file, cer_out, id_out)
    created = request(:post, '/v1/certificates', nil, data: {
      type: 'certificates',
      attributes: { certificateType: 'DISTRIBUTION', csrContent: File.read(csr_file) },
    })['data']
    File.binwrite(cer_out, Base64.decode64(created['attributes']['certificateContent']))
    File.write(id_out, "#{created['id']}\n")
    log("Created Apple Distribution certificate #{created['id']}.")
  rescue Error => e
    raise unless e.status == 409

    raise Error, "#{e.message} Your team has reached Apple's limit of distribution certificates. " \
                 'Revoke one you no longer use at developer.apple.com under Certificates, then run this workflow again.'
  end

  def create_profile(name, bundle_id, certificate_id, profile_out)
    bundle = find_bundle_id(bundle_id) or raise Error, "App ID #{bundle_id} is not registered."
    request(:get, '/v1/profiles', 'filter[name]' => name)['data'].each do |old|
      request(:delete, "/v1/profiles/#{old['id']}")
    end
    created = request(:post, '/v1/profiles', nil, data: {
      type: 'profiles',
      attributes: { name: name, profileType: 'IOS_APP_STORE' },
      relationships: {
        bundleId: { data: { type: 'bundleIds', id: bundle['id'] } },
        certificates: { data: [{ type: 'certificates', id: certificate_id }] },
      },
    })['data']
    File.binwrite(profile_out, Base64.decode64(created['attributes']['profileContent']))
    log("Created App Store profile \"#{name}\" for #{bundle_id}.")
  end

  private

  def ensure_bundle_id(identifier, name)
    return if find_bundle_id(identifier)

    request(:post, '/v1/bundleIds', nil, data: {
      type: 'bundleIds',
      attributes: { identifier: identifier, name: name, platform: 'IOS' },
    })
    log("Registered App ID #{identifier}.")
  rescue Error => e
    raise unless e.status == 409

    raise Error, "#{e.message} The bundle ID #{identifier} may already belong to another Apple developer team. " \
                 'Set a different one in the repository variable IOS_BUNDLE_ID and run this workflow again.'
  end

  def find_bundle_id(identifier)
    # The identifier filter is not an exact match, so compare the results ourselves.
    request(:get, '/v1/bundleIds', 'filter[identifier]' => identifier, 'limit' => 200)['data']
      .find { |bundle| bundle['attributes']['identifier'] == identifier }
  end

  def request(method, path, query = nil, body = nil)
    uri = URI("#{@base}#{path}")
    uri.query = URI.encode_www_form(query) if query
    request = { get: Net::HTTP::Get, post: Net::HTTP::Post, delete: Net::HTTP::Delete }.fetch(method).new(uri)
    request['Authorization'] = "Bearer #{@token}"
    request['Content-Type'] = 'application/json'
    request.body = JSON.generate(body) if body
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') { |http| http.request(request) }
    data = response.body.to_s.empty? ? {} : JSON.parse(response.body)
    return data if response.is_a?(Net::HTTPSuccess)

    details = Array(data['errors']).map { |error| error['detail'] || error['title'] }.compact.join(' ')
    raise Error.new("App Store Connect #{method.upcase} #{uri.path} failed (#{response.code}). #{details}".strip,
                    response.code.to_i)
  end

  def build_token
    key = OpenSSL::PKey.read(File.read(ENV.fetch('ASC_KEY_PATH')))
    now = Time.now.to_i
    header = { alg: 'ES256', kid: ENV.fetch('ASC_KEY_ID'), typ: 'JWT' }
    payload = { iss: ENV.fetch('ASC_ISSUER_ID'), iat: now, exp: now + 15 * 60, aud: 'appstoreconnect-v1' }
    signing_input = [header, payload].map { |part| base64url(JSON.generate(part)) }.join('.')
    # JWT wants the raw 64-byte r||s signature, OpenSSL returns it DER-encoded.
    der = key.sign(OpenSSL::Digest.new('SHA256'), signing_input)
    raw = OpenSSL::ASN1.decode(der).value.map { |part| part.value.to_s(2).rjust(32, "\x00".b) }.join
    "#{signing_input}.#{base64url(raw)}"
  end

  def base64url(data)
    Base64.urlsafe_encode64(data, padding: false)
  end

  def log(message)
    warn(message)
  end
end

if $PROGRAM_NAME == __FILE__
  usage = {
    'ensure-app' => 'BUNDLE_ID EXTENSION_BUNDLE_ID',
    'create-certificate' => 'CSR_FILE CER_OUT ID_OUT',
    'create-profile' => 'NAME BUNDLE_ID CERTIFICATE_ID PROFILE_OUT',
  }
  command, *args = ARGV
  if usage.key?(command) && args.size != usage[command].split.size
    abort("Usage: ruby #{$PROGRAM_NAME} #{command} #{usage[command]}")
  end
  begin
    client = AppStoreConnect.new
    case command
    when 'ensure-app' then client.ensure_app(*args)
    when 'revoke-certificates' then client.revoke_certificates(args)
    when 'create-certificate' then client.create_certificate(*args)
    when 'create-profile' then client.create_profile(*args)
    else abort("Unknown command: #{command.inspect}")
    end
  rescue AppStoreConnect::Error => e
    # GitHub Actions shows ::error lines as a red annotation on the run page.
    puts "::error title=App Store Connect::#{e.message}"
    exit 1
  end
end
