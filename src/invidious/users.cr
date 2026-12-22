require "crypto/bcrypt/password"

# Materialized views may not be defined using bound parameters (`$1` as used elsewhere)
MATERIALIZED_VIEW_SQL = ->(email : String) { "SELECT cv.* FROM channel_videos cv WHERE EXISTS (SELECT subscriptions FROM users u WHERE cv.ucid = ANY (u.subscriptions) AND u.email = E'#{email.gsub({'\'' => "\\'", '\\' => "\\\\"})}') ORDER BY published DESC" }

def create_user(sid, email, password)
  password = Crypto::Bcrypt::Password.create(password, cost: 10)
  token = Base64.urlsafe_encode(Random::Secure.random_bytes(32))

  user = Invidious::User.new({
    updated:           Time.utc,
    notifications:     [] of String,
    subscriptions:     [] of String,
    email:             email,
    preferences:       Preferences.new(CONFIG.default_user_preferences.to_tuple),
    password:          password.to_s,
    token:             token,
    watched:           [] of String,
    feed_needs_update: true,
  })

  return user, sid
end

def get_subscription_feed(user, max_results = 40, page = 1, slop_enabled = true, personalised_enabled = true)
  limit = max_results.clamp(0, MAX_ITEMS_PER_PAGE)
  offset = (page - 1) * limit

  notifications = Invidious::Database::Users.select_notifications(user)
  view_name = "subscriptions_#{sha256(user.email)}"

  # Personalisation re-orders the feed in Ruby, so it has to see more rows than
  # the page needs. Only the plain chronological branches get a wider pool:
  # `latest_only` and `notifications_only` already return a bounded set.
  pool_limit = limit
  pool_offset = offset
  poolable = false

  if user.preferences.notifications_only && !notifications.empty?
    # Only show notifications
    notifications = Invidious::Database::ChannelVideos.select(notifications)
    videos = [] of ChannelVideo

    notifications.sort_by!(&.published).reverse!

    case user.preferences.sort
    when "alphabetically"
      notifications.sort_by!(&.title)
    when "alphabetically - reverse"
      notifications.sort_by!(&.title).reverse!
    when "channel name"
      notifications.sort_by!(&.author)
    when "channel name - reverse"
      notifications.sort_by!(&.author).reverse!
    else nil # Ignore
    end

    # The viewer explicitly asked for their notifications and nothing else, so
    # neither ranking nor the slop filter applies here.
    return {videos, notifications, 0_i32, false}
  else
    if user.preferences.latest_only
      if user.preferences.unseen_only
        # Show latest video from a channel that a user hasn't watched
        # "unseen_only" isn't really correct here, more accurate would be "unwatched_only"

        if user.watched.empty?
          values = "'{}'"
        else
          values = "VALUES #{user.watched.map { |id| %(('#{id}')) }.join(",")}"
        end
        videos = PG_DB.query_all("SELECT DISTINCT ON (ucid) * FROM #{view_name} WHERE NOT id = ANY (#{values}) ORDER BY ucid, published DESC", as: ChannelVideo)
      else
        # Show latest video from each channel

        videos = PG_DB.query_all("SELECT DISTINCT ON (ucid) * FROM #{view_name} ORDER BY ucid, published DESC", as: ChannelVideo)
      end

      videos.sort_by!(&.published).reverse!
    else
      # An explicit sort is the viewer telling us what they want, so only the
      # default chronological view gets re-ranked.
      rankable = personalised_enabled && user.preferences.sort == "published"

      if rankable
        pool_limit = Math.min(limit * Invidious::FeedRanker::CANDIDATE_POOL_FACTOR, MAX_ITEMS_PER_PAGE)
        pool_offset = 0
        poolable = true
      end

      filter_clause = ""

      if user.preferences.unseen_only
        # Only show unwatched

        if user.watched.empty?
          values = "'{}'"
        else
          values = "VALUES #{user.watched.map { |id| %(('#{id}')) }.join(",")}"
        end

        filter_clause = "WHERE NOT id = ANY (#{values})"
      end

      videos = PG_DB.query_all("SELECT * FROM #{view_name} #{filter_clause} ORDER BY published DESC LIMIT $1 OFFSET $2", pool_limit, pool_offset, as: ChannelVideo)
    end

    case user.preferences.sort
    when "published - reverse"
      videos.sort_by!(&.published)
    when "alphabetically"
      videos.sort_by!(&.title)
    when "alphabetically - reverse"
      videos.sort_by!(&.title).reverse!
    when "channel name"
      videos.sort_by!(&.author)
    when "channel name - reverse"
      videos.sort_by!(&.author).reverse!
    else nil # Ignore
    end

    notifications = Invidious::Database::Users.select_notifications(user)
    notifications = videos.select { |v| notifications.includes? v.id }
    videos = videos - notifications
  end

  hidden = [] of ChannelVideo
  personalised = false

  # Viewer judgements from the card menu always apply, in either ranking mode:
  # a muted creator and a personally-flagged video are not wanted in the feed at
  # all, which is a stronger statement than any scoring preference.
  muted = user.preferences.muted_channels.to_h { |ucid| {ucid, true} }
  flagged = user.preferences.ai_flagged_videos.to_h { |vid| {vid, true} }

  unless muted.empty?
    videos.reject! { |video| muted[video.ucid]? }
    notifications.reject! { |video| muted[video.ucid]? }
  end

  unless flagged.empty?
    videos.reject! { |video| flagged[video.id]? }
    notifications.reject! { |video| flagged[video.id]? }
  end

  finished = user.preferences.finished_ids
  unless finished.empty?
    videos.reject! { |video| finished[video.id]? }
    notifications.reject! { |video| finished[video.id]? }
  end

  if user.preferences.hide_shorts
    videos.reject! { |video| Invidious::FeedRanker.short_video?(video) }
    notifications.reject! { |video| Invidious::FeedRanker.short_video?(video) }
  end

  if slop_enabled
    verdict = Invidious::FeedRanker.filter_ai_slop(videos)
    videos = verdict.kept
    hidden = verdict.hidden
  end

  if poolable && user.preferences.watch_history
    videos = Invidious::FeedRanker.personalize(videos, Invidious::FeedRanker.profile_for(user))
    personalised = true

    # Slice the re-ranked pool down to this page. Notifications were pulled out
    # above, so only the page window needs trimming.
    videos = videos[offset, limit] || [] of ChannelVideo
  end

  {videos, notifications, hidden.size, personalised}
end
