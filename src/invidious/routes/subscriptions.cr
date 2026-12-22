module Invidious::Routes::Subscriptions
  # Card-menu actions: mute a creator, or flag a video as AI-generated.
  #
  # Both are viewer judgements rather than moderation, so they are stored on the
  # user and applied by the feed ranker when it builds the subscriptions feed and
  # the trending feed. `json` is the default so the menu can call this with
  # `?redirect=0` style handling; `redirect=true` falls back to the referer for
  # the no-JS case.
  def self.feed_action(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env, "/")

    if !user
      return error_json(403, "Not signed in")
    end

    user = user.as(User)
    sid = sid.as(String)

    begin
      validate_request(env.params.body["csrf_token"]?, sid, env.request, HMAC_KEY, locale)
    rescue ex
      return error_json(400, ex.message || "Invalid CSRF token")
    end

    action = env.params.body["action"]?.try &.as(String)
    ucid = env.params.body["ucid"]?.try &.as(String)
    vid = env.params.body["vid"]?.try &.as(String)

    updated = false

    case action
    when "mute_channel"
      if ucid && !ucid.empty?
        updated = true unless user.preferences.muted_channels.includes?(ucid)
        user.preferences.muted_channels << ucid
        # Bounded for the same reason as AI flags: the card menu can be spammed.
        if user.preferences.muted_channels.size > 1000
          user.preferences.muted_channels = user.preferences.muted_channels.last(1000)
        end
      end
    when "unmute_channel"
      if ucid && !ucid.empty?
        updated = true if user.preferences.muted_channels.includes?(ucid)
        user.preferences.muted_channels.reject! { |id| id == ucid }
      end
    when "mark_ai"
      if vid && !vid.empty?
        updated = true unless user.preferences.ai_flagged_videos.includes?(vid)
        user.preferences.ai_flagged_videos << vid
        if user.preferences.ai_flagged_videos.size > Preferences::MAX_FLAGGED_VIDEOS
          user.preferences.ai_flagged_videos = user.preferences.ai_flagged_videos.last(Preferences::MAX_FLAGGED_VIDEOS)
        end
      end
    when "unmark_ai"
      if vid && !vid.empty?
        updated = true if user.preferences.ai_flagged_videos.includes?(vid)
        user.preferences.ai_flagged_videos.reject! { |id| id == vid }
      end
    when "replace"
      raw = env.params.body["exclude"]?.try &.as(String) || ""
      exclude = [] of String
      raw.split(',').each do |part|
        break if exclude.size >= 80
        id = part.strip
        next if id.empty?
        next unless validate_video_id(id)
        exclude << id unless exclude.includes?(id)
      end

      html = ""
      if video = next_feed_video(user, exclude)
        item = video
        html = rendered "components/item"
      end

      env.response.content_type = "application/json"
      return JSON.build do |json|
        json.object do
          json.field "ok", true
          json.field "html", html
        end
      end
    else
      return error_json(400, "Unsupported action #{action.inspect}")
    end

    Invidious::Database::Users.update_preferences(user) if updated

    env.response.content_type = "application/json"
    JSON.build do |json|
      json.object do
        json.field "ok", true
        json.field "action", action
        json.field "changed", updated
        json.field "muted_channels", user.preferences.muted_channels.size
        json.field "ai_flagged_videos", user.preferences.ai_flagged_videos.size
      end
    end
  end

  def self.toggle_subscription(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env, "/")

    redirect = env.params.query["redirect"]?
    redirect ||= "true"
    redirect = redirect == "true"

    if !user
      if redirect
        return env.redirect referer
      else
        return error_json(403, "No such user")
      end
    end

    user = user.as(User)
    sid = sid.as(String)
    token = env.params.body["csrf_token"]?

    begin
      validate_request(token, sid, env.request, HMAC_KEY, locale)
    rescue ex
      if redirect
        return error_template(400, ex)
      else
        return error_json(400, ex)
      end
    end

    channel_id = env.params.query["c"]?
    channel_id ||= ""

    case action = env.params.query["action"]?
    when "create_subscription_to_channel"
      if !user.subscriptions.includes? channel_id
        # Warm the channel cache so the subscription shows an author name in
        # the feed sidebar / subscription manager. This is best-effort: the
        # upstream lookup can fail (rate limiting, RSS 404s, network issues)
        # and must not prevent the subscription itself from being recorded.
        begin
          get_channel(channel_id)
        rescue ex
          LOGGER.warn("toggle_subscription: could not fetch channel #{channel_id}: #{ex.message}")
        end

        Invidious::Database::Users.subscribe_channel(user, channel_id)
      end
    when "remove_subscriptions"
      Invidious::Database::Users.unsubscribe_channel(user, channel_id)
    else
      return error_json(400, "Unsupported action #{action}")
    end

    if redirect
      env.redirect referer
    else
      env.response.content_type = "application/json"
      "{}"
    end
  end

  def self.subscription_manager(env)
    locale = env.get("preferences").as(Preferences).locale

    user = env.get? "user"
    sid = env.get? "sid"
    referer = get_referer(env)

    if !user
      return env.redirect referer
    end

    user = user.as(User)
    sid = sid.as(String)

    action_takeout = env.params.query["action_takeout"]?.try &.to_i?
    action_takeout ||= 0
    action_takeout = action_takeout == 1

    format = env.params.query["format"]?
    format ||= "rss"

    # Build a map of cached channels for quick lookup
    cached_channels = {} of String => InvidiousChannel
    begin
      cached = Invidious::Database::Channels.select(user.subscriptions)
      cached.each do |ch|
        cached_channels[ch.id] = ch
      end
    rescue
      # If DB query fails, continue with empty cache
    end

    # Use all subscription IDs from user record (like sidebar does)
    all_subscription_ids = user.subscriptions

    if action_takeout
      if format == "json"
        env.response.content_type = "application/json"
        env.response.headers["content-disposition"] = "attachment"

        return Invidious::User::Export.to_invidious(user)
      else
        env.response.content_type = "application/xml"
        env.response.headers["content-disposition"] = "attachment"
        export = XML.build do |xml|
          xml.element("opml", version: "1.1") do
            xml.element("body") do
              if format == "newpipe"
                title = "YouTube Subscriptions"
              else
                title = "Invidious Subscriptions"
              end

              xml.element("outline", text: title, title: title) do
                all_subscription_ids.each do |ucid|
                  channel = cached_channels[ucid]?
                  author = channel.try(&.author) || "Channel #{ucid[2..9] || ucid}"
                  if format == "newpipe"
                    xml_url = "https://www.youtube.com/feeds/videos.xml?channel_id=#{ucid}"
                  else
                    xml_url = "#{HOST_URL}/feed/channel/#{ucid}"
                  end

                  xml.element("outline", text: author, title: author,
                    "type": "rss", xmlUrl: xml_url)
                end
              end
            end
          end
        end

        return export.gsub(%(<?xml version="1.0"?>\n), "")
      end
    end

    # Pass user and let template do the lookup (like sidebar does)
    templated "user/subscription_manager"
  end
end
