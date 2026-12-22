# Channel avatars are not stored on the subscription row. This cache keeps the
# sidebar from asking YouTube for the same nine channels on every page.
module Invidious::ChannelAvatars
  extend self

  record Avatar, author : String, thumbnail : String

  @@mutex = Mutex.new
  @@cache = Hash(String, Avatar).new

  def fetch(ucid : String) : Avatar?
    @@mutex.synchronize do
      cached = @@cache[ucid]?
      return cached if cached
    end

    about = get_about_info(ucid)
    thumb = about.author_thumbnail
    return nil if thumb.empty?

    proxied = "/ggpht" + URI.parse(thumb).request_target
    avatar = Avatar.new(about.author, proxied)
    @@mutex.synchronize { @@cache[ucid] = avatar }
    avatar
  rescue ex
    LOGGER.warn("ChannelAvatars: #{ucid} #{ex.message}")
    nil
  end
end
