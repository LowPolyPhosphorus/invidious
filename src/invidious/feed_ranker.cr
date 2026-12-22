# Feed ranking: personalisation for the subscription feed, and a filter that
# drops videos which look like machine-generated filler.
#
# The subscription feed is otherwise a strict `published DESC` list, which means
# it is chronological, undifferentiated, and easy to flood: one channel that
# uploads every hour will fill the first page, and low-effort generated uploads
# sit right next to the good ones. This module addresses both.
#
# Nothing here needs new tables. The personalisation profile is derived from
# `users.watched` joined against `channel_videos`, both of which already exist,
# and the slop filter only reads fields that are already on the row.

module Invidious::FeedRanker
  extend self

  # -------------------
  #  Tuning
  # -------------------

  # How much watch history the profile is built from. Entries older than this
  # say little about what somebody wants to see today.
  PROFILE_HISTORY_SIZE = 300

  # Hours after which a video's recency contribution has halved.
  RECENCY_HALF_LIFE_HOURS = 30.0

  # How many extra rows to pull from the database when personalising. Ranking
  # has to happen after the SQL `LIMIT` for it to mean anything, so the candidate
  # pool is deliberately wider than the page.
  CANDIDATE_POOL_FACTOR = 3

  # Two videos from one channel whose titles collapse to the same token set.
  TOKEN_SIMILARITY_THRESHOLD = 0.7

  # How many near-identical titles a channel needs before the batch is treated
  # as a templated upload run.
  TEMPLATE_REPEAT_MINIMUM = 2

  # A video has to score at or above this to be hidden as likely AI slop.
  # The explicit-disclosure patterns are worth 2 on their own, so one of those
  # plus a single structural tic is enough.
  SLOP_SCORE_THRESHOLD = 3

  # Weights for the ranking terms. Deliberately lopsided: freshness dominates,
  # because a personalised feed that buries this week's uploads under last
  # month's best is just a worse chronological feed.
  WEIGHT_RECENCY = 1.0
  WEIGHT_TOPIC = 0.55
  WEIGHT_CHANNEL = 0.35
  WEIGHT_POPULARITY = 0.30

  # How much each extra video from an already-represented channel is damped.
  # 0 disables interleaving; higher values spread the feed across channels.
  CHANNEL_DAMPING = 0.55

  # Home-field boost for a channel the viewer actually subscribes to. Large
  # enough that a fresh upload beats a viral related video the viewer never
  # asked for.
  WEIGHT_SUBSCRIPTION = 0.55

  # A related video has to look at least this much like the watch history
  # before it can stand in for a missing shared word with the seed.
  HISTORY_MATCH_MIN = 0.22

  # Obvious kids programming. Applied to videos that are not from a subscribed
  # channel. One family channel does not open the rest of this category.
  KIDS_TITLE = /\b(?:nursery rhymes?|kids songs?|toddler|preschool|for kids|kids videos?|baby shark|finger family|cocomelon|peppa pig|blippi|paw patrol|bluey|sesame street|toy unboxing|unboxing toys|cartoon for children)\b/
  KIDS_CHANNEL = /\b(?:cocomelon|peppa pig|blippi|ms\.?\s*rachel|ryan'?s world|kids diana|vlad and niki|little baby bum|chu\s*chu|pinkfong|babybus|super simple songs|bounce patrol|mother goose club|disney junior|nick(?:elodeon)? jr|moonbug|toys and colors|sesame street)\b/

  # News and campaign channels. Subscribed channels still show. Everyone else
  # stays out unless this viewer actually watches the category.
  POLITICS_TITLE = /\b(?:trump|biden|harris|obama|maga|democrats?|republicans?|gop|congress|senate|white house|impeach\w*|scotus|supreme court|election|ballot|campaign trail|prime minister|parliament|breaking news|politics|political|leftist|right[- ]wing)\b/
  POLITICS_CHANNEL = /\b(?:cnn|fox news|msnbc|newsmax|bbc news|sky news|nbc news|abc news|cbs news|reuters|associated press|ben shapiro|daily wire|tim pool|steven crowder|tucker carlson|sean hannity|rachel maddow|pbs newshour|democracy now|the young turks|breaking points|washington post|new york times|vice news|nowthis|al jazeera)\b/

  # -------------------
  #  Tokenising
  # -------------------

  # Function words that appear in nearly every title and so carry no signal.
  # This is deliberately short: the rarer tokens are handled by the inverse
  # document frequency damping in `build_profile`, which does the real work.
  STOPWORDS = {
    "the" => true, "and" => true, "for" => true, "you" => true, "your" => true,
    "this" => true, "that" => true, "with" => true, "from" => true, "are" => true,
    "was" => true, "have" => true, "has" => true, "not" => true, "but" => true,
    "how" => true, "why" => true, "what" => true, "when" => true, "where" => true,
    "who" => true, "which" => true, "can" => true, "will" => true, "its" => true,
    "our" => true, "his" => true, "her" => true, "they" => true, "them" => true,
    "new" => true, "get" => true, "got" => true, "make" => true, "made" => true,
    "just" => true, "now" => true, "all" => true, "any" => true, "out" => true,
    "one" => true, "two" => true, "did" => true, "does" => true, "doing" => true,
    "part" => true, "full" => true, "video" => true, "videos" => true,
    "channel" => true, "watch" => true, "subscribe" => true, "thing" => true,
    "things" => true, "really" => true, "much" => true, "more" => true, "most" => true,
  }

  # Splits a title into comparable lowercase words. Digits are dropped because
  # serial numbers ("part 47") are noise for topic matching.
  private def tokenize(title : String) : Array(String)
    tokens = [] of String

    title.downcase.scan(/[a-z]+/) do |match|
      word = match[0]
      next if word.size < 3
      next if word.size > 24
      next if STOPWORDS[word]?

      tokens << word
    end

    tokens.uniq!
  end

  private def token_set(tokens : Array(String)) : Hash(String, Bool)
    set = Hash(String, Bool).new
    tokens.each { |token| set[token] = true }
    set
  end

  private def jaccard(a : Hash(String, Bool), b : Hash(String, Bool)) : Float64
    return 0.0 if a.empty? || b.empty?

    intersection = a.count { |token, _| b[token]? }
    union = a.size + b.size - intersection
    return 0.0 if union == 0

    intersection.to_f64 / union
  end

  # -------------------
  #  Profile
  # -------------------

  # What the viewer has been watching: which words their titles lean on, and
  # which channels they actually finish.
  record FeedProfile,
    tokens : Hash(String, Float64),
    channels : Hash(String, Float64),
    samples : Int32

  private def build_profile(user : Invidious::User) : FeedProfile
    tokens = Hash(String, Float64).new
    channels = Hash(String, Float64).new

    # `users.watched` is append-ordered, so the tail is the most recent history.
    watched = user.watched.last(PROFILE_HISTORY_SIZE)
    return FeedProfile.new(tokens, channels, 0) if watched.empty?

    rows = begin
      values = watched.map { |id| "'#{id.gsub('\'', "''")}'" }.join(",")
      PG_DB.query_all("SELECT * FROM channel_videos WHERE id IN (#{values})", as: ChannelVideo)
    rescue ex
      LOGGER.warn("FeedRanker.build_profile: could not read watch history: #{ex.message}")
      [] of ChannelVideo
    end

    return FeedProfile.new(tokens, channels, 0) if rows.empty?

    by_id = {} of String => ChannelVideo
    rows.each { |row| by_id[row.id] = row }

    # Document frequency, used to damp words that everybody's titles share.
    document_frequency = Hash(String, Int32).new
    raw = Hash(String, Float64).new
    samples = 0

    watched.each_with_index do |id, i|
      row = by_id[id]?
      next unless row

      # Newer entries count for more: full weight at the newest sample,
      # tapering to about a quarter at the oldest.
      weight = 1.0 - 0.75 * (i.to_f64 / watched.size)

      row_tokens = tokenize(row.title)
      row_tokens.each do |token|
        raw[token] = (raw[token]? || 0.0) + weight
        document_frequency[token] = (document_frequency[token]? || 0) + 1
      end

      channels[row.ucid] = (channels[row.ucid]? || 0.0) + weight
      samples += 1
    end

    return FeedProfile.new(tokens, channels, samples) if samples == 0

    # Inverse document frequency damping, so "physics" counts for far more than
    # "explained" even when both are frequent in the history.
    weighted = raw.to_h do |token, weight|
      damped = weight / (1.0 + Math.log(1.0 + document_frequency[token]))
      {token, damped}
    end

    # Normalise to 0..1 so `topic_affinity` returns a comparable number no
    # matter how much history the viewer has.
    peak = weighted.values.max? || 0.0
    tokens = peak > 0.0 ? weighted.to_h { |token, weight| {token, weight / peak} } : weighted

    channel_peak = channels.values.max? || 0.0
    channels = channel_peak > 0.0 ? channels.to_h { |ucid, weight| {ucid, weight / channel_peak} } : channels

    FeedProfile.new(tokens, channels, samples)
  end

  # -------------------
  #  Ranking
  # -------------------

  # How well a candidate's title matches the viewer's history.
  private def topic_affinity(title : String, profile : FeedProfile) : Float64
    title_tokens = tokenize(title)
    return 0.0 if title_tokens.empty?

    total = 0.0
    title_tokens.each do |token|
      total += profile.tokens[token]? || 0.0
    end

    return 0.0 if total <= 0.0

    # Dividing by the square root of the title length stops a keyword-stuffed
    # title from winning on volume alone.
    (total / Math.sqrt(title_tokens.size)).clamp(0.0, 1.0)
  end

  # How a video is doing *for its own channel*, not in absolute terms. Without
  # this the largest channels win every comparison regardless of the viewer.
  private def popularity_score(video : ChannelVideo, channel_median : Float64) : Float64
    views = (video.views || 0_i64).to_f64
    return 0.0 if views <= 0.0

    ratio = channel_median > 0.0 ? Math.log(views / channel_median + 1.0) / Math.log(100.0) : 0.0
    ratio.clamp(0.0, 1.0)
  end

  # Picks greedily by score, but damps videos from channels that already have
  # airtime on this page so one prolific uploader cannot fill it.
  private def interleave_by_channel(scored : Array(Tuple(ChannelVideo, Float64))) : Array(ChannelVideo)
    # Sorted once so ties resolve the same way on every run.
    remaining = scored.sort_by { |entry| -entry[1] }
    picked = [] of ChannelVideo
    picked_per_channel = Hash(String, Int32).new

    until remaining.empty?
      best_index = 0
      best_score = -Float64::MAX

      remaining.each_with_index do |(video, score), i|
        already = picked_per_channel[video.ucid]? || 0
        effective = score / (1.0 + CHANNEL_DAMPING * already)

        if effective > best_score
          best_score = effective
          best_index = i
        end
      end

      video, _ = remaining.delete_at(best_index)
      picked << video
      picked_per_channel[video.ucid] = (picked_per_channel[video.ucid]? || 0) + 1
    end

    picked
  end

  # Ranks `videos` for this viewer. Falls back to the input order when there is
  # no usable history yet, so a brand new account still gets a sane feed.
  def personalize(videos : Array(ChannelVideo), profile : FeedProfile) : Array(ChannelVideo)
    return videos if videos.size < 2 || profile.samples == 0

    now = Time.utc

    # Each channel's median view count becomes its own baseline.
    medians = Hash(String, Float64).new
    videos.group_by(&.ucid).each do |ucid, list|
      counts = list.compact_map(&.views).map(&.to_f64).sort
      medians[ucid] = counts.empty? ? 0.0 : counts[counts.size // 2]
    end

    scored = videos.map do |video|
      age_hours = Math.max((now - video.published).total_hours, 0.0)
      recency = Math.exp(-Math.log(2.0) * age_hours / RECENCY_HALF_LIFE_HOURS)

      score = WEIGHT_RECENCY * recency +
              WEIGHT_TOPIC * topic_affinity(video.title, profile) +
              WEIGHT_CHANNEL * (profile.channels[video.ucid]? || 0.0) +
              WEIGHT_POPULARITY * popularity_score(video, medians[video.ucid]? || 0.0)

      {video, score}
    end

    interleave_by_channel(scored)
  end

  # -------------------
  #  AI slop
  # -------------------

  # Titles that state outright that the video was produced by a generative
  # model. Unambiguous, so each match is worth two points on its own.
  SLOP_TITLE_DISCLOSURES = [
    /\b(?:ai|a\.i\.|artificial\s+intelligence|chatgpt|midjourney|dall[\s\-]?e|stable\s+diffusion|sora|runway)\s*[-–—\s]?(?:generated|created|made|produced|rendered|written|painted|illustrated)\b/,
    /\b(?:generated|created|made|produced|rendered|painted|written|illustrated)\s+(?:entirely\s+|completely\s+|wholly\s+|fully\s+|purely\s+|100%\s*)?(?:by|with|using|from)\s+(?:an?\s+)?(?:ai|a\.i\.|artificial\s+intelligence|chatgpt|midjourney|dall[\s\-]?e|stable\s+diffusion|sora|runway)\b/,
    /\b(?:this|the)\s+(?:video|clip|film|animation|art|music|song|story|picture|image|documentary|channel)\s+(?:was\s+)?(?:made|created|generated|produced|rendered)\s+(?:by|with|using)\s+(?:an?\s+)?(?:ai|a\.i\.|artificial\s+intelligence|chatgpt|midjourney|sora)\b/,
    /\bai[\s\-_]slop\b/,
    /\bwithout\s+(?:a\s+)?human\s+(?:touch|involvement|input)\b/,
  ]

  # Channels that exist only to publish generated content. The channel name is
  # the only thing being judged here, so these score on their own.
  SLOP_CHANNEL_PATTERNS = [
    /\bai\b[^a-z0-9]{0,4}(?:generated|slop|art|arts|music|songs|stories|story|shorts|short|content|compilations?|animation|videos?|hub|factory|creations?|images?|pictures?)\b/,
    /\b(?:generated|created|made|produced)\s+(?:by|with)\s+(?:an?\s+)?(?:ai|a\.i\.)\b/,
  ]

  # Titles that are mostly shouting, mostly emoji, or mostly separators. None of
  # these mean "AI" on their own, so they are only worth a point each.
  private def emoji_count(title : String) : Int32
    count = 0

    title.each_char do |char|
      code = char.ord
      if (0x1F000..0x1FAFF).covers?(code) || # emoji proper
         (0x2600..0x27BF).covers?(code) || # misc symbols and dingbats
         (0x2B00..0x2BFF).covers?(code) # arrows and stars used as decoration
        count += 1
      end
    end

    count
  end

  private def shouting_score(title : String) : Bool
    letters = title.each_char.select { |c| c.ascii_letter? }
    return false if letters.size < 10

    upper = letters.count { |c| c.ascii_uppercase? }
    upper.to_f64 / letters.size >= 0.7
  end

  private def structural_signals(title : String) : Int32
    score = 0

    # Emoji stuffing. Real titles use one occasionally; generated ones use a row.
    score += 1 if emoji_count(title) >= 4

    # "!!!", "?!?!", "..." trailing every phrase.
    punct = title.each_char.count { |c| {'!', '?', '…'}.includes?(c) }
    score += 1 if punct >= 4

    score += 1 if shouting_score(title)

    # "Topic | AI | Facts | Life | Now" style keyword soup.
    separators = title.each_char.count { |c| {'|', '#', '•', '·'}.includes?(c) }
    score += 1 if separators >= 4

    # These two are matched against a downcased copy: titles capitalise "Part"
    # and "Episode", so matching the raw string would miss almost all of them.
    lowered = title.downcase

    # "aaaaaa", "!!!!!!" runs inside the title.
    score += 1 if /(.)\1{4,}/.matches?(lowered)

    # Serial-numbered upload runs.
    score += 1 if /\b(?:part|episode|chapter|volume|vol)\s*#?\s*\d+\b/.matches?(lowered)

    score
  end

  # Videos in one channel whose titles collapse to nearly the same words are a
  # templated upload run, whatever they are about. Catches bulk generators that
  # a phrase list cannot, because only the subject word changes.
  private def template_repetition_penalty(videos : Array(ChannelVideo)) : Hash(String, Int32)
    by_channel = Hash(String, Array(ChannelVideo)).new
    videos.each { |video| (by_channel[video.ucid] ||= [] of ChannelVideo) << video }

    penalties = Hash(String, Int32).new

    by_channel.each_value do |list|
      next if list.size <= TEMPLATE_REPEAT_MINIMUM

      sets = list.map { |video| token_set(tokenize(video.title)) }

      list.each_with_index do |video, i|
        twins = 0

        sets.each_with_index do |other, j|
          next if i == j
          twins += 1 if jaccard(sets[i], other) >= TOKEN_SIMILARITY_THRESHOLD
        end

        if twins >= TEMPLATE_REPEAT_MINIMUM
          penalties[video.id] = (penalties[video.id]? || 0) + 2
        end
      end
    end

    penalties
  end

  # Kids programming, from the title or the channel name.
  def kids_content?(title : String, author : String) : Bool
    lowered_title = title.downcase
    lowered_author = author.downcase
    KIDS_TITLE.matches?(lowered_title) || KIDS_CHANNEL.matches?(lowered_author)
  end

  # Campaign and cable-news material, from the title or the channel name.
  def politics_content?(title : String, author : String) : Bool
    lowered_title = title.downcase
    lowered_author = author.downcase
    POLITICS_TITLE.matches?(lowered_title) || POLITICS_CHANNEL.matches?(lowered_author)
  end

  # True when the two titles share a distinctive word. Stops YouTube's related
  # column, which is mostly whatever is currently viral, from counting as
  # "similar" to the seed.
  def shares_topic?(left : String, right : String) : Bool
    right_set = token_set(tokenize(right))
    tokenize(left).any? { |token| token.size >= 4 && right_set[token]? }
  end

  # True when a title is close to what this viewer has actually been playing.
  def history_match?(title : String, profile : FeedProfile) : Bool
    return false if profile.samples == 0

    topic_affinity(title, profile) >= HISTORY_MATCH_MIN
  end

  # Whether similar videos and the weekly chart may include kids content, and
  # the same for politics. Subscription uploads are not gated by this: a
  # channel the viewer chose still shows up. One subscribed channel, or a
  # single watch, does not open the category.
  def offtopic_allowance(user : Invidious::User) : Tuple(Bool, Bool)
    kids_subs = 0
    politics_subs = 0

    unless user.subscriptions.empty?
      begin
        authors = PG_DB.query_all("SELECT COALESCE(author, '') FROM channels WHERE id = ANY($1)", user.subscriptions, as: String)
        authors.each do |author|
          kids_subs += 1 if kids_content?("", author)
          politics_subs += 1 if politics_content?("", author)
        end
      rescue ex
        LOGGER.warn("FeedRanker.offtopic_allowance: channels: #{ex.message}")
      end
    end

    kids_watches = 0
    politics_watches = 0
    samples = 0
    recent = user.watched.last(40)

    unless recent.empty?
      begin
        rows = PG_DB.query_all(
          "SELECT COALESCE(title, ''), COALESCE(author, '') FROM channel_videos WHERE id = ANY($1)",
          recent,
          as: {String, String}
        )
        rows.each do |title, author|
          samples += 1
          kids_watches += 1 if kids_content?(title, author)
          politics_watches += 1 if politics_content?(title, author)
        end
      rescue ex
        LOGGER.warn("FeedRanker.offtopic_allowance: history: #{ex.message}")
      end
    end

    kids_ok = kids_subs >= 2 || (samples >= 5 && kids_watches * 4 >= samples)
    politics_ok = politics_subs >= 2 || (samples >= 5 && politics_watches * 4 >= samples)
    {kids_ok, politics_ok}
  end

  # Score of how strongly a single video looks machine-generated.
  def slop_score(title : String, author : String) : Int32
    score = 0

    lowered_title = title.downcase
    lowered_author = author.downcase

    # `Regex#matches?` searches; `String#matches?` would require the pattern to
    # consume the whole title, which none of these are written to do.
    SLOP_TITLE_DISCLOSURES.each do |pattern|
      score += 2 if pattern.matches?(lowered_title)
    end

    SLOP_CHANNEL_PATTERNS.each do |pattern|
      score += 2 if pattern.matches?(lowered_author)
    end

    score + structural_signals(title)
  end

  record SlopVerdict, kept : Array(ChannelVideo), hidden : Array(ChannelVideo)

  # Whether a feed entry looks like a YouTube Short.
  #
  # The subscription feed only has RSS metadata. Shorts live on their own tab,
  # not on the channel's videos tab, so their duration lookup comes back empty
  # (0). Titles that tag themselves as shorts are caught too, and anything
  # already known to be under a minute is a short by that definition alone.
  # Live streams are never shorts, even when their length is unknown.
  def short_video?(video : ChannelVideo) : Bool
    return false if video.live_now
    return true if /#shorts?\b/i.matches?(video.title)
    video.length_seconds <= 60
  end

  def short_video?(video : SearchVideo) : Bool
    return false if video.live_now
    return true if /#shorts?\b/i.matches?(video.title)
    video.length_seconds <= 60
  end

  # Splits `videos` into the ones worth showing and the ones that look generated.
  def filter_ai_slop(videos : Array(ChannelVideo)) : SlopVerdict
    penalties = template_repetition_penalty(videos)

    kept = [] of ChannelVideo
    hidden = [] of ChannelVideo

    videos.each do |video|
      score = slop_score(video.title, video.author) + (penalties[video.id]? || 0)

      if score >= SLOP_SCORE_THRESHOLD
        hidden << video
      else
        kept << video
      end
    end

    SlopVerdict.new(kept, hidden)
  end

  # Builds a viewer's profile from their watch history. Exposed so the feed can
  # reuse it across the candidate pool rather than rebuilding per page.
  def profile_for(user : Invidious::User) : FeedProfile
    build_profile(user)
  end

  # Ranks a mixed pool of subscription uploads and similar videos.
  #
  # Freshness still leads. Topic and channel come from watch history when that
  # tracking is on, so the feed follows what this person actually plays. A
  # subscription upload gets a home-field boost so it beats a viral related
  # video. Popularity is logarithmic. Finished videos are left out before
  # scoring. Kids and politics from channels the viewer does not subscribe to
  # are left out unless their history shows they watch that. A video under 90%
  # stays eligible. Channels take turns, so one uploader cannot fill the page.
  def rank_search(videos : Array(SearchVideo), user : Invidious::User) : Array(SearchVideo)
    finished = user.preferences.finished_ids
    subscribed = user.subscriptions.to_h { |ucid| {ucid, true} }
    kids_ok, politics_ok = offtopic_allowance(user)
    unique = [] of SearchVideo
    seen = Hash(String, Bool).new
    videos.each do |video|
      next if video.id.empty? || seen[video.id]? || finished[video.id]?
      next if unwanted_offtopic?(video, subscribed, kids_ok, politics_ok)

      seen[video.id] = true
      unique << video
    end
    return unique if unique.size < 2

    use_history = user.preferences.watch_history && user.preferences.personalized_feed
    profile = use_history ? build_profile(user) : FeedProfile.new({} of String => Float64, {} of String => Float64, 0)
    now = Time.utc

    scored = unique.map do |video|
      from_sub = subscribed[video.ucid]? ? 1.0 : 0.0
      age_seconds = (now - video.published).total_seconds
      if age_seconds.abs < 90
        # Related videos with no upload date are stored as "now". That is not
        # evidence they were published this minute, so only a real subscription
        # upload keeps a middling recency. Everything else sinks.
        recency = from_sub > 0.0 ? 0.35 : 0.05
      else
        age_hours = Math.max(age_seconds / 3600.0, 0.0)
        recency = Math.exp(-Math.log(2.0) * age_hours / RECENCY_HALF_LIFE_HOURS)
      end

      topic = !use_history || profile.samples == 0 ? 0.0 : topic_affinity(video.title, profile)
      channel = use_history ? (profile.channels[video.ucid]? || 0.0) : 0.0
      views = video.views.to_f64
      popularity = views <= 0.0 ? 0.0 : (Math.log(views + 1.0) / Math.log(10.0) / 8.0).clamp(0.0, 1.0)

      score = WEIGHT_RECENCY * recency +
              0.70 * topic +
              WEIGHT_CHANNEL * channel +
              WEIGHT_SUBSCRIPTION * from_sub +
              WEIGHT_POPULARITY * popularity

      {video, score}
    end

    interleave_search(scored)
  end

  private def interleave_search(scored : Array(Tuple(SearchVideo, Float64))) : Array(SearchVideo)
    remaining = scored.sort_by { |entry| -entry[1] }
    picked = [] of SearchVideo
    picked_per_channel = Hash(String, Int32).new

    until remaining.empty?
      best_index = 0
      best_score = -Float64::MAX

      remaining.each_with_index do |(video, score), i|
        already = picked_per_channel[video.ucid]? || 0
        effective = score / (1.0 + CHANNEL_DAMPING * already)

        if effective > best_score
          best_score = effective
          best_index = i
        end
      end

      video, _ = remaining.delete_at(best_index)
      picked << video
      key = video.ucid.empty? ? video.id : video.ucid
      picked_per_channel[key] = (picked_per_channel[key]? || 0) + 1
    end

    picked
  end

  private def unwanted_offtopic?(video : SearchVideo, subscribed : Hash(String, Bool), kids_ok : Bool, politics_ok : Bool) : Bool
    return false if subscribed[video.ucid]?
    return true if !kids_ok && kids_content?(video.title, video.author)
    return true if !politics_ok && politics_content?(video.title, video.author)

    false
  end
end