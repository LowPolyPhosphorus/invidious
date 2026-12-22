# Channel avatars are not stored on the subscription row. This cache keeps the
# sidebar from asking YouTube for the same nine channels on every page.
module Invidious::ChannelAvatars
  extend self

  record Avatar, author : String, thumbnail : String

  # How long a failed lookup is remembered. A removed or unavailable channel
  # would otherwise be retried on every single page load.
  MISSING_TTL = 1.hour

  # Upper bound on remembered failures, so the negative cache cannot grow
  # without limit on an instance with many dead subscriptions.
  MAX_MISSING = 1000

  @@mutex = Mutex.new
  @@cache = Hash(String, Avatar).new
  @@missing = Hash(String, Time).new

  def fetch(ucid : String) : Avatar?
    @@mutex.synchronize do
      cached = @@cache[ucid]?
      return cached if cached

      missing_at = @@missing[ucid]?
      return nil if missing_at && (Time.utc - missing_at) < MISSING_TTL
    end

    about = get_about_info(ucid)
    thumb = about.author_thumbnail
    return nil if thumb.empty?

    proxied = "/ggpht" + URI.parse(thumb).request_target
    avatar = Avatar.new(about.author, proxied)
    @@mutex.synchronize do
      @@cache[ucid] = avatar
      @@missing.delete(ucid)
    end
    avatar
  rescue ex
    @@mutex.synchronize do
      @@missing.clear if @@missing.size >= MAX_MISSING
      @@missing[ucid] = Time.utc
    end

    # A channel that YouTube removed is expected, not a bug worth warning
    # about on every page load.
    if ex.message.try(&.includes?("removed"))
      LOGGER.debug("ChannelAvatars: #{ucid} #{ex.message}")
    else
      LOGGER.warn("ChannelAvatars: #{ucid} #{ex.message}")
    end
    nil
  end
end
