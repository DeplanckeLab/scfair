# GET a JSON API with a generous timeout and retries. Source APIs (CELLxGENE, Bgee) can
# take close to a minute to answer from our server, and connections sometimes time out.
module ApiClient
  class Error < StandardError; end

  NETWORK_ERRORS = [Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNRESET, Errno::ECONNREFUSED,
                    Errno::EHOSTUNREACH, SocketError, OpenSSL::SSL::SSLError].freeze

  def self.get_json(url, attempts: 3, timeout: 180, wait: 10, **options)
    attempts.times do |attempt|
      response = HTTParty.get(url, timeout: timeout, **options)
      unless response.code == 200 && response.headers["content-type"].to_s.include?("json")
        raise Error, "#{url}: HTTP #{response.code} #{response.headers['content-type']} (expected JSON)"
      end

      return JSON.parse(response.body, symbolize_names: true)
    rescue *NETWORK_ERRORS => e
      raise Error, "#{url}: #{e.class}: #{e.message} (after #{attempts} attempts)" if attempt + 1 >= attempts

      sleep wait
    end
  end
end
