module Trakt
  class Request
    include HTTParty
    base_uri 'https://api.trakt.tv'
    open_timeout 10
    read_timeout 10
  end
end
