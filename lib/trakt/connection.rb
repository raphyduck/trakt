module Trakt
  module Connection
    REFRESH_RETRY_INTERVAL = 60
    DEVICE_POLL_MAX_INTERVAL = 60
    DEVICE_DEFINITIVE_ERRORS = [404, 409, 410, 418].freeze

    def initialize(trakt)
      @trakt = trakt
      @ainit = false
      @last_refresh_attempt = nil
      @headers = {
        'Content-Type' => 'application/json',
        'trakt-api-version' => '2',
        'trakt-api-key' => trakt.client_id,
      }
    end

    def get_access_token
      token = @trakt&.token
      if token_usable?(token)
        unless @ainit
          speak("Existing token created on #{Time.at(token['created_at'].to_i)}, valid until #{token_valid_until(token)}")
          @ainit = true
        end
        return token
      end

      if refresh_token_present?(token)
        refreshed, status = refresh_access_token(token)
        return refreshed if refreshed
        # Transient failure (network, 429, 5xx, throttled): keep the current
        # token and retry later instead of forcing a new device authorization.
        return token unless status == :invalid_grant
      end

      unless interactive?
        speak('Trakt authorization required but interactive device flow is disabled; a new device authorization must be performed manually.')
        return nil
      end

      device_auth!
    end

    def refresh_access_token(token = @trakt&.token)
      return nil, :no_refresh_token unless refresh_token_present?(token)
      if @last_refresh_attempt && Time.now - @last_refresh_attempt < REFRESH_RETRY_INTERVAL
        return nil, :throttled
      end

      @last_refresh_attempt = Time.now
      data = {
        client_id: @trakt.client_id,
        client_secret: @trakt.client_secret,
        refresh_token: token['refresh_token'],
        redirect_uri: 'urn:ietf:wg:oauth:2.0:oob',
        grant_type: 'refresh_token',
      }
      code, body = post_token('/oauth/token', data)
      case code
      when 200
        if body.is_a?(Hash) && body['access_token']
          @trakt.token = body
          @last_refresh_attempt = nil
          speak("Trakt access token refreshed, valid until #{token_valid_until(body)}")
          return body, :ok
        end
        speak('Trakt token refresh returned an unexpected payload; will retry later')
        return nil, :transient
      when 400, 401, 403
        speak("Trakt refresh token rejected (HTTP #{code}); a new device authorization is required")
        return nil, :invalid_grant
      else
        speak("Trakt token refresh failed (HTTP #{code || 'network error'}); will retry later")
        return nil, :transient
      end
    end

    def device_auth!
      code, r = post_token('/oauth/device/code', { client_id: @trakt.client_id })
      unless code == 200 && r.is_a?(Hash) && r['device_code']
        speak("Failed to start Trakt device authorization (HTTP #{code || 'network error'})")
        return nil
      end

      user_code = r['user_code']
      expires_in = r['expires_in'].to_i
      interval = [r['interval'].to_i, 1].max
      speak("Please visit #{r['verification_url']} and authorize your app. Your user code is #{user_code} . Your code expires in #{expires_in / 60.0} minutes.")
      poll_data = {
        client_id: @trakt.client_id,
        client_secret: @trakt.client_secret,
        code: r['device_code'],
      }
      end_time = Time.now + expires_in
      wait = interval
      while Time.now < end_time
        sleep(wait)
        status, body = post_token('/oauth/device/token', poll_data)
        case status
        when 200
          if body.is_a?(Hash) && body['access_token']
            @trakt.token = body
            speak('Trakt device authorization successful')
            return body
          end
          wait = [wait * 2, DEVICE_POLL_MAX_INTERVAL].min
        when 400
          # Authorization pending: keep polling at the nominal interval.
          wait = interval
        when *DEVICE_DEFINITIVE_ERRORS
          speak("Trakt device authorization failed definitively (HTTP #{status})")
          return nil
        else
          # 429 rate limit, 5xx or network error: back off but keep polling
          # until the device code expires.
          wait = [wait * 2, DEVICE_POLL_MAX_INTERVAL].min
        end
      end
      speak('Trakt device authorization expired without approval')
      nil
    end

    def request_token(url, data)
      data[:client_secret] = @trakt.client_secret unless data[:client_secret]
      code, body = post_token(url, data)
      case code
      when 200
        return 1, body
      when 400
        return 0, nil
      else
        speak("Error, received status code #{code || 'network error'} for request to url '#{url}'")
        return -1, nil
      end
    end

    def require_settings(required)
      required.each do |setting|
        raise "Required setting #{setting} is missing." unless @trakt.send(setting)
      end
    end

    def prepare_connection
      access_token = get_access_token['access_token'] rescue access_token = nil
      @headers.merge!({ 'Authorization' => "Bearer #{access_token}" }) if access_token
    end

    def post_token(url, data)
      response = Request.post(url, { :body => TraktUtils.recursive_typify_keys(data, 0) })
      body = JSON.load(response.body) rescue nil
      [response.code, body]
    rescue StandardError => e
      speak("Trakt request to #{url} failed: #{e}")
      [nil, nil]
    end

    def token_usable?(token)
      return false unless token.is_a?(Hash) && token['created_at'] && token['expires_in']
      valid_until = token_valid_until(token)
      valid_until && Time.now < valid_until
    rescue StandardError
      false
    end

    def token_valid_until(token)
      expires_in = token['expires_in'].to_i
      created_at = token['created_at'].to_i
      return nil if expires_in <= 0 || created_at <= 0
      margin = [300, (expires_in * 0.1).to_i].min
      margin = [margin, [expires_in - 60, 0].max].min
      Time.at(created_at + expires_in) - margin
    rescue StandardError
      nil
    end

    def refresh_token_present?(token)
      token.is_a?(Hash) && !token['refresh_token'].to_s.empty?
    end

    def interactive?
      !(@trakt.respond_to?(:interactive) && @trakt.interactive == false)
    end

    def speak(msg)
      speaker = @trakt.respond_to?(:speaker) ? @trakt.speaker : nil
      if speaker && speaker.respond_to?(:speak_up)
        speaker.speak_up(msg, 0)
      else
        puts msg
      end
    rescue StandardError
      nil
    end

    def post(path, body = {})
      prepare_connection
      result = Request.post(clean_path(path), { :body => body.to_json, :headers => @headers })
      parse(result)
    end

    def parse(result)
      parsed = JSON.parse result.body
      if parsed.kind_of? Hash and parsed['status'] and parsed['status'] == 'failure'
        raise Error.new(parsed['error'])
      end
      return parsed
    end

    def clean_query(query)
      query.gsub(/[()]/, '').
        gsub(' ', '+').
        gsub('&', 'and').
        gsub('!', '').
        chomp
    end

    def clean_path(path)
      path << '/' unless path[-1] == '/' || path.include?('?')
      path = '/' + path unless path[0] == '/'
      path
    end

    def get(path, query, c_headers = {})
      prepare_connection
      full_path = File.join(path, query)
      result = Request.get(clean_path(full_path), { :headers => @headers.merge(c_headers) })
      parse(result)
    rescue => e
      { 'error' => e.to_s }
    end

    def get_with_args(path, *args)
      prepare_connection
      require_settings %w|account_id|
      arg_path = *args.compact.map { |t| t.to_s }
      get(clean_path(path), File.join(arg_path))
    end

    private :get_with_args, :get, :post, :parse, :clean_query, :require
  end
end
