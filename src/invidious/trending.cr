# YouTube retired the aggregated trending page, and the home feed is no longer
# filled from `curated-creators.txt`.
#
# `/feed/recommended` (the homepage) is the personal feed. A signed-in viewer
# with more than `SUBSCRIPTION_SIGNAL_MIN` subscriptions gets videos from those
# subscriptions mixed with videos similar to them and to videos they have
# watched. A similar video has to share a distinctive word with its seed, or
# match the watch history. Kids and politics stay out of that mix, and out of
# the weekly homepage fallback, unless the viewer's own subscriptions or
# history show they watch that category. Subscription uploads are never dropped
# for those words. Ranking uses recency, watch-history topics, channel
# affinity, and view count. Muted channels, flagged videos, and the AI-slop
# filter still apply.
#
# `/feed/trending` is this week's most-watched videos on YouTube, unfiltered.
# Gaming and Livestreams stay on the browse pages. Guests, and accounts with
# five subscriptions or fewer, see the weekly list on the homepage too.
SUBSCRIPTION_SIGNAL_MIN = 5

# How many videos the home feed will render.
FEED_PAGE_LIMIT = 60

# How many recent subscription uploads to ask for related videos.
SIMILAR_SEED_COUNT = 6

# How many concurrent upstream requests are made at once.
SIMILAR_CONCURRENCY = 4

# How many channels to ask YouTube about when `channel_videos` is thin.
CHANNEL_FETCH_LIMIT = 26

CHANNEL_FETCH_CONCURRENCY = 10

# One channel and its uploads for the current request.
record ChannelUploads, ucid : String, author : String, videos : Array(SearchVideo)

# Pull each channel's most recent uploads concurrently, in batches.
# Livestreams are dropped here so a thin database does not turn the page
# into a livestream wall. The caller still applies the viewer's own filters.
def fetch_recent_videos(channels : Array(Tuple(String, String)), *, filter_slop : Bool = CONFIG.default_user_preferences.filter_ai_slop) : Array(ChannelUploads)
  collected = [] of ChannelUploads

  # Each batch uses a *buffered* channel sized to the batch: an unbuffered
  # channel would deadlock here, since the workers would block on `send` while
  # this loop is still spawning.
  channels.each_slice(CHANNEL_FETCH_CONCURRENCY) do |batch|
    results = Channel(Array(SearchVideo)).new(batch.size)

    batch.each do |ucid, author|
      spawn do
        videos = [] of SearchVideo
        begin
          items, _ = IV::Channel::Tabs.get_videos(author, ucid, sort_by: "newest")
          videos = items.select(SearchVideo).reject do |video|
            video.badges.includes?(VideoBadges::LiveNow)
          end

          if filter_slop
            videos = videos.reject do |video|
              Invidious::FeedRanker.slop_score(video.title, video.author) >= Invidious::FeedRanker::SLOP_SCORE_THRESHOLD
            end
          end
        rescue ex
          # One unreachable channel must not blank the whole page.
          LOGGER.warn("fetch_recent_videos: #{author} (#{ucid}) failed: #{ex.message}")
        ensure
          results.send(videos)
        end
      end
    end

    batch.size.times do |i|
      collected << ChannelUploads.new(batch[i][0], batch[i][1], results.receive)
    end
  end

  collected.reject(&.videos.empty?)
end

# Short-lived so a refresh is not six YouTube searches, and a restart does not
# serve yesterday's chart.
module WeeklyTrendingCache
  extend self

  @@mutex = Mutex.new
  @@entries = Hash(String, Tuple(Time, Array(SearchVideo))).new

  def read(region : String) : Array(SearchVideo)?
    @@mutex.synchronize do
      cached = @@entries[region]?
      return nil if cached.nil?

      at, videos = cached
      return nil if videos.empty?
      return nil if Time.utc - at > 15.minutes

      videos
    end
  end

  def write(region : String, videos : Array(SearchVideo))
    return if videos.empty?

    @@mutex.synchronize do
      @@entries[region] = {Time.utc, videos}
    end
  end
end

def fetch_trending(trending_type, region, locale, _user : Invidious::User? = nil)
  region ||= "US"
  region = region.upcase

  case trending_type.try &.downcase
  when "gaming"
    return fetch_trending_browse("UCOpNcN46UbXVtpKMrmU4Abg", "Egh0cmVuZGluZw%3D%3D", region)
  when "livestreams"
    return fetch_trending_browse("UC4R8DWoMoI7CAwX8_LjQHig", "EgdsaXZldGFikgEDCKEK", region)
  else
    if cached = WeeklyTrendingCache.read(region)
      return {cached, nil}
    end

    begin
      videos = fetch_weekly_popular(region)
      WeeklyTrendingCache.write(region, videos)
      return {videos, nil} unless videos.empty?
      LOGGER.warn("fetch_trending: weekly popular empty, falling back to browse")
    rescue ex
      LOGGER.warn("fetch_trending: weekly popular failed (#{ex.message}), falling back to browse")
    end

    return fetch_trending_browse("UC4R8DWoMoI7CAwX8_LjQHig", "EgdsaXZldGFikgEDCKEK", region)
  end
end

# Homepage feed. Personal when there is enough subscription signal, otherwise
# the same weekly chart as Trending.
def fetch_recommended_feed(user : Invidious::User?, region : String?) : Array(SearchVideo)
  videos = [] of SearchVideo

  if viewer = user
    if viewer.preferences.recommend_subscriptions && viewer.subscriptions.size > SUBSCRIPTION_SIGNAL_MIN
      begin
        videos = build_subscription_feed(viewer)
        LOGGER.warn("fetch_recommended_feed: subscription feed empty, using weekly chart") if videos.empty?
      rescue ex
        LOGGER.warn("fetch_recommended_feed: #{ex.message}")
      end
    end
  end

  if videos.empty?
    chart, _ = fetch_trending(nil, region, nil)
    videos = chart.select(SearchVideo)
  end

  reject_offtopic(reject_finished(videos, user), user)
end

# Most-watched uploads from the last week. YouTube has no single "this week"
# chart anymore, so this searches several very common tokens with the week
# and view-count filters, then keeps the highest view counts.
private def fetch_weekly_popular(region : String) : Array(SearchVideo)
  filters = Invidious::Search::Filters.new(
    date: Invidious::Search::Filters::Date::Week,
    type: Invidious::Search::Filters::Type::Video,
    sort: Invidious::Search::Filters::Sort::Views,
  )
  client_config = YoutubeAPI::ClientConfig.new(region: region)
  queries = [{"a", 1}, {"the", 1}, {"i", 1}, {"video", 1}, {"a", 2}, {"the", 2}]
  collected = [] of Array(SearchVideo)

  queries.each_slice(3) do |batch|
    results = Channel(Array(SearchVideo)).new(batch.size)

    batch.each do |query, page|
      spawn do
        videos = [] of SearchVideo
        begin
          data = YoutubeAPI.search(query, filters.to_yt_params(page: page), client_config: client_config)
          videos = search_result_videos(data)
        rescue ex
          LOGGER.warn("fetch_weekly_popular: #{query} page #{page} failed: #{ex.message}")
        ensure
          results.send(videos)
        end
      end
    end

    batch.size.times { collected << results.receive }
  end

  merged = [] of SearchVideo
  seen = Hash(String, Bool).new

  collected.each do |group|
    group.each do |video|
      next if video.id.empty? || seen[video.id]?
      # A stamp of "right now" means the date was missing, not that the upload
      # is eight days old. Drop only dates that are clearly outside the week.
      age = Time.utc - video.published
      next if age > 8.days && age.total_seconds > 120

      seen[video.id] = true
      merged << video
    end
  end

  merged.sort_by! { |video| -video.views }
  merged.first(FEED_PAGE_LIMIT)
end

private def search_result_videos(initial_data) : Array(SearchVideo)
  items, _ = extract_items(initial_data)
  found = [] of SearchVideo

  items.each do |item|
    case item
    when SearchVideo
      found << item
    when Category
      item.contents.each do |entry|
        found << entry if entry.is_a?(SearchVideo)
      end
    end
  end

  found
end

private def fetch_trending_browse(browse_id, params, region)
  client_config = YoutubeAPI::ClientConfig.new(region: region)
  initial_data = YoutubeAPI.browse(browse_id, params: params, client_config: client_config)

  items, _ = extract_items(initial_data)

  extracted = [] of SearchItem

  deduplicate = items.size > 1

  items.each do |itm|
    if itm.is_a?(Category)
      # Ignore the smaller categories, as they generally contain a sponsored
      # channel, which brings a lot of noise on the trending page.
      # See: https://github.com/iv-org/invidious/issues/2989
      next if (itm.contents.size < 24 && deduplicate)

      extracted.concat itm.contents.select(SearchItem)
    else
      extracted << itm
    end
  end

  videos = extracted.select(SearchVideo | ProblematicTimelineItem).uniq!(&.id)
  {videos, nil}
end

# Videos similar to the viewer's subscriptions, for the strip on the
# subscriptions page. Only produced once they have more than
# `SUBSCRIPTION_SIGNAL_MIN` subscriptions. `rotation` moves which uploads are
# used as seeds so the strip is not identical on every reload.
def fetch_recommended_videos(user : Invidious::User, rotation : Int32, limit : Int32) : Array(SearchVideo)
  return [] of SearchVideo if user.subscriptions.size <= SUBSCRIPTION_SIGNAL_MIN

  own = subscription_uploads(user)
  seeds = seed_videos(own, SIMILAR_SEED_COUNT)
  return [] of SearchVideo if seeds.empty?

  offset = rotation.abs % seeds.size
  seeds = seeds.rotate(offset) unless offset == 0

  picked = fetch_similar_videos(seeds, user)
  return [] of SearchVideo if picked.empty?

  Invidious::FeedRanker.rank_search(picked, user).first(limit)
end

# Recent uploads from the viewer's subscriptions. The database is preferred.
# Channels it has not stored yet are fetched directly, up to a cap, so a
# subscription is not invisible until the refresh job runs.
private def subscription_uploads(user : Invidious::User) : Array(SearchVideo)
  muted = user.preferences.muted_channels.to_h { |ucid| {ucid, true} }
  flagged = user.preferences.ai_flagged_videos.to_h { |id| {id, true} }
  finished = user.preferences.finished_ids
  slop = user.preferences.filter_ai_slop

  active = user.subscriptions.reject { |ucid| muted[ucid]? }
  return [] of SearchVideo if active.empty?

  videos = [] of SearchVideo

  begin
    rows = PG_DB.query_all(
      "SELECT * FROM channel_videos WHERE ucid = ANY($1) ORDER BY published DESC LIMIT $2",
      active, FEED_PAGE_LIMIT * 2, as: ChannelVideo
    )
    videos.concat rows.map { |row| channel_video_to_search(row) }
  rescue ex
    LOGGER.warn("subscription_uploads: database read failed: #{ex.message}")
  end

  # Channels with nothing stored yet are fetched directly, up to a cap, so a
  # subscription is not invisible until the refresh job runs.
  have = videos.map(&.ucid).to_h { |ucid| {ucid, true} }
  missing = active.reject { |ucid| have[ucid]? }
  loaded = Invidious::Database::Channels.select(missing)
  channels = loaded.nil? ? [] of InvidiousChannel : loaded.not_nil!
  pairs = channels.first(CHANNEL_FETCH_LIMIT).map { |ch| {ch.id, ch.author} }

  unless pairs.empty?
    fetch_recent_videos(pairs, filter_slop: slop).each do |group|
      videos.concat group.videos
    end
  end

  videos.reject! { |video| !acceptable_video?(video, muted, flagged, slop, finished) }
  videos.uniq!(&.id)
  videos.sort_by! { |video| -video.published.to_unix }
  videos
end

# Newest upload from each subscribed channel, capped, used as the related-video
# seeds. One seed per channel keeps a single creator from defining "similar".
private def seed_videos(videos : Array(SearchVideo), limit : Int32) : Array(SearchVideo)
  seen = Hash(String, Bool).new
  seeds = [] of SearchVideo

  videos.each do |video|
    break if seeds.size >= limit
    next if video.ucid.empty? || seen[video.ucid]?

    seen[video.ucid] = true
    seeds << video
  end

  seeds
end

private def build_subscription_feed(user : Invidious::User) : Array(SearchVideo)
  own = subscription_uploads(user)
  seeds = seed_videos(own, 4)

  seen_ids = Hash(String, Bool).new
  seeds.each { |video| seen_ids[video.id] = true }

  # Recent watches pull similar videos toward what was actually played,
  # not only toward whichever channel uploaded most recently. Off when history
  # or personalized recommendations are disabled.
  if user.preferences.watch_history && user.preferences.personalized_feed
    user.watched.reverse_each do |id|
      break if seeds.size >= 8
      next if id.empty? || seen_ids[id]?

      seen_ids[id] = true
      seeds << search_seed(id)
    end
  end

  similar = fetch_similar_videos(seeds, user)
  pool = [] of SearchVideo
  pool.concat(own)
  pool.concat(similar)

  Invidious::FeedRanker.rank_search(pool, user).first(FEED_PAGE_LIMIT)
end

private def search_seed(id : String) : SearchVideo
  SearchVideo.new({
    title:              id,
    id:                 id,
    author:             "",
    ucid:               "",
    published:          Time.utc,
    views:              0_i64,
    description_html:   "",
    length_seconds:     0,
    premiere_timestamp: nil.as(Time?),
    author_verified:    false,
    author_thumbnail:   nil.as(String?),
    badges:             VideoBadges::None,
  })
end

# History cards, in the same order as `ids`. Missing rows are fetched once and
# stored so the next visit does not ask YouTube again.
def history_videos(ids : Array(String)) : Array(SearchVideo)
  return [] of SearchVideo if ids.empty?

  by_id = {} of String => ChannelVideo
  begin
    Invidious::Database::ChannelVideos.select(ids).each do |row|
      by_id[row.id] = row
    end
  rescue ex
    LOGGER.warn("history_videos: database read failed: #{ex.message}")
  end

  missing = ids.reject { |id| by_id[id]? }
  missing.each_slice(4) do |batch|
    results = Channel(ChannelVideo?).new(batch.size)

    batch.each do |id|
      spawn do
        row = nil.as(ChannelVideo?)
        begin
          video = get_video(id)
          record_watch_snapshot(video)
          row = ChannelVideo.new({
            id:                 video.id,
            title:              video.title,
            published:          video.published,
            updated:            Time.utc,
            ucid:               video.ucid,
            author:             video.author,
            length_seconds:     video.length_seconds,
            live_now:           video.live_now,
            premiere_timestamp: video.premiere_timestamp,
            views:              video.views,
          })
        rescue ex
          LOGGER.warn("history_videos: #{id} #{ex.message}")
        ensure
          results.send(row)
        end
      end
    end

    batch.size.times do
      if row = results.receive
        by_id[row.id] = row
      end
    end
  end

  ids.compact_map do |id|
    row = by_id[id]?
    next unless row
    channel_video_to_search(row)
  end
end

# Two subscription videos, then one similar video, repeating. Exact duplicates
# are dropped. An empty side just lets the other side fill the page.
private def mix_feed(own : Array(SearchVideo), similar : Array(SearchVideo), limit : Int32) : Array(SearchVideo)
  picked = [] of SearchVideo
  seen = Hash(String, Bool).new
  own_index = 0
  similar_index = 0

  while picked.size < limit && (own_index < own.size || similar_index < similar.size)
    2.times do
      break if picked.size >= limit || own_index >= own.size

      video = own[own_index]
      own_index += 1
      next if seen[video.id]?

      seen[video.id] = true
      picked << video
    end

    if similar_index < similar.size && picked.size < limit
      video = similar[similar_index]
      similar_index += 1
      next if seen[video.id]?

      seen[video.id] = true
      picked << video
    end
  end

  picked
end

private def fetch_similar_videos(seeds : Array(SearchVideo), user : Invidious::User) : Array(SearchVideo)
  return [] of SearchVideo if seeds.empty?

  muted = user.preferences.muted_channels.to_h { |ucid| {ucid, true} }
  flagged = user.preferences.ai_flagged_videos.to_h { |id| {id, true} }
  finished = user.preferences.finished_ids
  slop = user.preferences.filter_ai_slop
  subscribed = user.subscriptions.to_h { |ucid| {ucid, true} }
  kids_ok, politics_ok = Invidious::FeedRanker.offtopic_allowance(user)
  use_history = user.preferences.watch_history && user.preferences.personalized_feed
  profile = use_history ? Invidious::FeedRanker.profile_for(user) : Invidious::FeedRanker::FeedProfile.new({} of String => Float64, {} of String => Float64, 0)

  collected = [] of Array(SearchVideo)

  seeds.each_slice(SIMILAR_CONCURRENCY) do |batch|
    results = Channel(Array(SearchVideo)).new(batch.size)

    batch.each do |seed|
      spawn do
        videos = [] of SearchVideo
        begin
          videos = similar_videos_for(seed.id).select do |video|
            keep_similar?(video, seed, kids_ok, politics_ok, profile)
          end
        rescue ex
          LOGGER.warn("fetch_similar_videos: #{seed.id} failed: #{ex.message}")
        ensure
          results.send(videos)
        end
      end
    end

    batch.size.times { collected << results.receive }
  end

  picked = [] of SearchVideo
  seen = Hash(String, Bool).new
  seeds.each { |seed| seen[seed.id] = true }

  longest_count = collected.max_of?(&.size)
  longest = longest_count.nil? ? 0 : longest_count.not_nil!
  longest.times do |step|
    collected.each do |group|
      video = group[step]?
      next unless video
      next if seen[video.id]?
      # Own uploads are already the subscription half of the feed.
      next if subscribed[video.ucid]?
      next unless acceptable_video?(video, muted, flagged, slop, finished)

      seen[video.id] = true
      picked << video
    end
  end

  picked
end

private def similar_videos_for(video_id : String) : Array(SearchVideo)
  # Same parser the watch page uses. A bare /next reply does not carry the
  # related column in the shape that page reads.
  video = get_video(video_id)
  found = [] of SearchVideo

  video.related_videos.each do |item|
    if search = related_strings_to_search(item)
      found << search
    end
  end

  if found.empty?
    LOGGER.warn("similar_videos_for: #{video_id} yielded nothing")
  end

  found
end

private def related_strings_to_search(item : Hash(String, String)) : SearchVideo?
  id = item["id"]?
  return nil if id.nil? || id.empty?

  title = item["title"]?.to_s
  return nil if title.empty?

  view_text = item["short_view_count"]?.to_s
  view_text = "0" if view_text.empty?
  length_text = item["length_seconds"]?.to_s
  parsed_length = length_text.to_i?
  length_seconds = parsed_length.nil? ? 0 : parsed_length.not_nil!

  published = Time.utc
  if raw = item["published"]?
    unless raw.empty?
      begin
        published = Time.parse_rfc3339(raw)
      rescue
      end
    end
  end

  premiere = nil.as(Time?)
  thumbnail = nil.as(String?)

  SearchVideo.new({
    title:              title,
    id:                 id,
    author:             item["author"]?.to_s,
    ucid:               item["ucid"]?.to_s,
    published:          published,
    views:              short_text_to_number(view_text),
    description_html:   "",
    length_seconds:     length_seconds,
    premiere_timestamp: premiere,
    author_verified:    item["author_verified"]? == "true",
    author_thumbnail:   thumbnail,
    badges:             VideoBadges::None,
  })
end

private def channel_video_to_search(video : ChannelVideo) : SearchVideo
  raw_views = video.views
  view_count = raw_views.nil? ? 0_i64 : raw_views.not_nil!

  SearchVideo.new({
    title:              video.title,
    id:                 video.id,
    author:             video.author,
    ucid:               video.ucid,
    published:          video.published,
    views:              view_count,
    description_html:   "",
    length_seconds:     video.length_seconds,
    premiere_timestamp: video.premiere_timestamp,
    author_verified:    false,
    author_thumbnail:   nil.as(String?),
    badges:             video.live_now ? VideoBadges::LiveNow : VideoBadges::None,
  })
end

private def acceptable_video?(video : SearchVideo, muted : Hash(String, Bool), flagged : Hash(String, Bool), slop : Bool, finished : Hash(String, Bool) = {} of String => Bool) : Bool
  return false if video.id.empty?
  return false if muted[video.ucid]? || flagged[video.id]? || finished[video.id]?

  if slop && Invidious::FeedRanker.slop_score(video.title, video.author) >= Invidious::FeedRanker::SLOP_SCORE_THRESHOLD
    return false
  end

  true
end

# A related video only stays if it shares a distinctive word with the seed, or
# matches watch history. Bare seeds are watch-history ids, so their title is
# the id and must not be tokenised. Kids and politics stay out unless this
# viewer actually watches that category.
private def keep_similar?(video : SearchVideo, seed : SearchVideo, kids_ok : Bool, politics_ok : Bool, profile : Invidious::FeedRanker::FeedProfile) : Bool
  if !kids_ok && Invidious::FeedRanker.kids_content?(video.title, video.author)
    return false
  end
  if !politics_ok && Invidious::FeedRanker.politics_content?(video.title, video.author)
    return false
  end

  if seed.author.empty?
    return Invidious::FeedRanker.history_match?(video.title, profile)
  end

  Invidious::FeedRanker.shares_topic?(seed.title, video.title) || Invidious::FeedRanker.history_match?(video.title, profile)
end

# Drops kids and politics that are not from a subscribed channel, unless this
# viewer actually watches that category. Guests pass through. The Trending
# page does not use this; only the homepage fallback does.
private def reject_offtopic(videos : Array(SearchVideo), user : Invidious::User?) : Array(SearchVideo)
  viewer = user
  return videos unless viewer

  kids_ok, politics_ok = Invidious::FeedRanker.offtopic_allowance(viewer)
  return videos if kids_ok && politics_ok

  subscribed = viewer.subscriptions.to_h { |ucid| {ucid, true} }
  videos.reject do |video|
    next false if subscribed[video.ucid]?

    (!kids_ok && Invidious::FeedRanker.kids_content?(video.title, video.author)) ||
      (!politics_ok && Invidious::FeedRanker.politics_content?(video.title, video.author))
  end
end

# Drops videos this viewer has finished. Guests and an empty map pass through.
def reject_finished(videos : Array(SearchVideo), user : Invidious::User?) : Array(SearchVideo)
  viewer = user
  return videos unless viewer

  finished = viewer.preferences.finished_ids
  return videos if finished.empty?

  videos.reject { |video| finished[video.id]? }
end

# One more card for a dismissed slot. Subscription uploads when that signal is
# on, otherwise the newest stored videos. Skips ids already on the page, plus
# muted, flagged, and finished videos.
def next_feed_video(user : Invidious::User, exclude : Array(String)) : SearchVideo?
  blocked = exclude.to_h { |id| {id, true} }
  muted = user.preferences.muted_channels.to_h { |ucid| {ucid, true} }
  flagged = user.preferences.ai_flagged_videos.to_h { |id| {id, true} }
  finished = user.preferences.finished_ids
  slop = user.preferences.filter_ai_slop

  kids_ok, politics_ok = Invidious::FeedRanker.offtopic_allowance(user)
  subscribed = user.subscriptions.to_h { |ucid| {ucid, true} }

  candidates = [] of SearchVideo
  if user.preferences.recommend_subscriptions && !user.subscriptions.empty?
    candidates = subscription_uploads(user)
  end

  if candidates.empty?
    begin
      rows = PG_DB.query_all("SELECT * FROM channel_videos ORDER BY published DESC LIMIT 60", as: ChannelVideo)
      candidates = rows.map { |row| channel_video_to_search(row) }
    rescue ex
      LOGGER.warn("next_feed_video: #{ex.message}")
    end
  end

  candidates.each do |video|
    next if blocked[video.id]?
    next unless acceptable_video?(video, muted, flagged, slop, finished)
    next if !subscribed[video.ucid]? && (
      (!kids_ok && Invidious::FeedRanker.kids_content?(video.title, video.author)) ||
        (!politics_ok && Invidious::FeedRanker.politics_content?(video.title, video.author))
    )
    return video
  end

  nil
end
