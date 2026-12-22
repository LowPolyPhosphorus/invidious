# Kept so an existing `curated-creators.txt` still parses, but the home feed
# and the subscriptions recommendation strip no longer read it. Those are
# built from the viewer's own subscriptions. See `src/invidious/trending.cr`.
#
# The hand-picked creator roster. Nothing in the feed calls this module.
#
# The roster lives in `curated-creators.txt` at the application root rather than
# in code so it can be edited without a rebuild. That file is gitignored: it is
# personal data, not part of the instance.
#
# Format is one creator per line:
#
#   @handle | UCxxxxxxxxxxxxxxxxxxxxxx | tag,tag,tag
#
# Blank lines and `#` comments are ignored. A row with no channel id stays in the
# file but is skipped here, so a creator can be listed while its id is unknown.
#
# If the file is missing — a fresh clone, or a container without the bind mount —
# the built-in roster below is used instead.

module Invidious::FeedRoster
  extend self

  CREATORS_PATH = "curated-creators.txt"

  # How long a parsed roster is reused before the file is re-read. Long enough
  # that a page with 60 cards does not stat the file 60 times, short enough that
  # editing it and reloading the page just works.
  RESCAN_SECONDS = 5.0

  # A viewer with more subscriptions than this has enough signal of their own
  # that the feed stops being tilted toward the roster and starts recommending
  # from it instead. See `recommendations`.
  TILT_SUBSCRIPTION_LIMIT = 6

  # How many roster channels to pull per request when topping up the
  # subscriptions feed.
  MAX_RECOMMENDED_CHANNELS = 8

  record Creator, handle : String, ucid : String, tags : Array(String)

  @@mutex = Mutex.new
  @@creators : Array(Creator)? = nil
  @@loaded_at = Time.unix(0)

  # The parsed roster, re-read when the file changes.
  def creators : Array(Creator)
    @@mutex.synchronize do
      cached = @@creators

      if cached && (Time.utc.to_unix - @@loaded_at.to_unix) < RESCAN_SECONDS.to_i
        next cached
      end

      # A local, so the compiler can narrow the type: class variables are not
      # narrowed across assignments.
      parsed = parse(read_file)

      if parsed.empty?
        LOGGER.warn("FeedRoster: #{CREATORS_PATH} yielded no usable rows; using the built-in roster")
        parsed = default_creators
      end

      @@creators = parsed
      @@loaded_at = Time.utc

      next parsed
    end
  end

  # Forces the next call to `creators` to re-read the file. Used by tests.
  def reload!
    @@mutex.synchronize do
      @@creators = nil
      @@loaded_at = Time.unix(0)
    end
  end

  private def read_file : String?
    unless File.exists?(CREATORS_PATH)
      LOGGER.info("FeedRoster: #{CREATORS_PATH} not found; using the built-in roster")
      return nil
    end

    File.read(CREATORS_PATH)
  rescue ex
    LOGGER.warn("FeedRoster: could not read #{CREATORS_PATH}: #{ex.message}")
    nil
  end

  private def parse(text : String?) : Array(Creator)
    return [] of Creator if text.nil?

    rows = [] of Creator

    text.each_line do |raw_line|
      # Trailing "# Name (subs)" comments are documentation, not data.
      line = raw_line.split('#', 2)[0]
      next if line.strip.empty?

      fields = line.split('|').map(&.strip)
      next if fields.size < 3

      handle = fields[0]
      ucid = fields[1]
      tags = fields[2].split(',').map(&.strip.downcase).reject(&.empty?)

      # Without a channel id there is nothing to fetch, so skip the row rather
      # than guessing at a lookalike channel.
      next if ucid.size != 24 || !ucid.starts_with?("UC")

      rows << Creator.new(handle, ucid, tags)
    end

    rows
  end

  # -------------------
  #  Recommendations
  # -------------------

  # Which kind of top-up the viewer should get, and which channels.
  #
  # With few subscriptions there is not enough personal signal to work from, so
  # the roster *is* the recommendation and the feed is tilted straight at it.
  # Past the limit the viewer already has plenty of signal, so the feed stops
  # tilting and only surfaces roster channels whose tags overlap what they
  # already watch.
  record Plan, mode : String, creators : Array(Creator)

  def plan(subscribed : Array(String), muted : Array(String), rotation : Int32) : Plan
    have = subscribed.to_h { |ucid| {ucid, true} }
    skip = muted.to_h { |ucid| {ucid, true} }
    candidates = creators.reject { |c| have[c.ucid]? || skip[c.ucid]? }
    candidates = candidates.reject(&.tags.empty?)

    if subscribed.size <= TILT_SUBSCRIPTION_LIMIT
      # Tilt: rotate through the whole roster so every channel comes up in turn.
      return Plan.new("tilt", rotate(candidates, rotation, MAX_RECOMMENDED_CHANNELS))
    end

    # Recommend: score by tag overlap with the channels already subscribed.
    wanted = Hash(String, Int32).new
    subscribed.each do |ucid|
      entry = creators.find { |c| c.ucid == ucid }
      entry.try &.tags.each { |tag| wanted[tag] = (wanted[tag]? || 0) + 1 }
    end

    return Plan.new("recommend", [] of Creator) if wanted.empty?

    scored = candidates.map do |creator|
      overlap = creator.tags.sum { |tag| wanted[tag]? || 0 }
      # Dividing by the creator's own tag count stops a channel that lists
      # twenty tags from beating a focused one that shares the same three.
      {creator, overlap / Math.sqrt(creator.tags.size)}
    end

    scored.reject! { |entry| entry[1] <= 0.0 }
    return Plan.new("recommend", [] of Creator) if scored.empty?

    # Highest overlap first, then rotated so equal candidates shuffle.
    scored.sort_by! { |entry| -entry[1] }
    top = scored.map(&.[0])
    Plan.new("recommend", rotate(top, rotation, MAX_RECOMMENDED_CHANNELS))
  end

  # Deterministic rotation: the same `rotation` always yields the same window,
  # so pagination is stable while consecutive requests move on.
  private def rotate(list : Array(Creator), rotation : Int32, limit : Int32) : Array(Creator)
    return [] of Creator if list.empty? || limit <= 0
    return list.first(limit) if list.size <= limit

    out = [] of Creator
    size = list.size
    limit.times do |i|
      out << list[(rotation + i) % size]
    end
    out.uniq!
  end

  # -------------------
  #  Built-in fallback
  # -------------------

  # Used when `curated-creators.txt` is not present. Every id here was resolved
  # through channel search and checked against the live channel page.
  private def default_creators : Array(Creator)
    [
      {"@SciShow", "UCZYTClx2T1of7BRZ86-8fow", "science"},
      {"@SciShowPsych", "UCUdettijNYvLAm4AixZv4RA", "science,psychology"},
      {"@hankschannel", "UCOT2iLov0V7Re7ku_3UBtcQ", "science,vlog"},
      {"@Veritasium", "UCHnyfMqiRRG1u-2MsSQLbXA", "science,physics,engineering"},
      {"@Vsauce", "UC6nSFpj9HTCZ5t-N3Rm3-HA", "science,education"},
      {"@kurzgesagt", "UCsXVk37bltHxD1rDPwtNM8Q", "science,animation"},
      {"@minutephysics", "UCUHW94eEFW7hkUMVaZz4eDg", "science,physics"},
      {"@2MinutePapers", "UCbfYPyITQ-7l4upoX8nvctg", "science,papers"},
      {"@pbsspacetime", "UC7_gcs09iThXybpVgjHZ_7g", "science,space"},
      {"@CGPgrey", "UC2C_jShtL725hvbm1arSV9w", "geography,history"},
      {"@LEMMiNO", "UCRcgy6GzDeccI7dkbbBna3Q", "science,engineering"},
      {"@PhysicsGirl", "UC7DdEm33SyaTDtWYGO2CwdA", "science,physics"},
      {"@smartereveryday", "UC6107grRI4m0o2-emgoDnAA", "science,engineering"},
      {"@SteveMould", "UCEIwxahdLz7bap-VDs9h35A", "science,engineering"},
      {"@MarkRober", "UCY1kMZp36IQSyNx_9h4mpCg", "science,engineering"},
      {"@Techlore", "UCs6KfncB4OV6Vug4o_bzijg", "tech,privacy,security"},
      {"@TechnologyConnections", "UCy0tKL1T7wFoYcxCe0xjN6Q", "tech,engineering"},
      {"@PracticalEngineering", "UCMOqf8ab-42UUQIdVoKwjlQ", "engineering"},
      {"@TheEngineeringMindset", "UCk0fGHsCEzGig-rSzkfCjMw", "engineering"},
      {"@BackyardBallistics", "UCacYi5TdkFISudHwHgGlLPw", "science,engineering"},
      {"@BranchEducation", "UCdp4_l1vPmpN-gDbUwhaRUQ", "education,animation"},
      {"@SolarSands", "UCR6LasBpceuYUhuLToKBzvQ", "science,space"},
      {"@InternetHistorian", "UCR1D15p_vdP3HkrH8wgjQRw", "history"},
      {"@Neotropic", "UCtYKe7-XbaDjpUwcU5x0bLg", "tech,documentary"},
      {"@HalfAsInteresting", "UCuCkxoKLYO_EQ2GeFtbM_bw", "general"},
      {"@WendoverProductions", "UC9RM-iSvTu1uPJb8X5yp3EQ", "general,history"},
      {"@LinusTechTips", "UCXuqSBlHAE6Xw-yeJA0Tunw", "tech,computing"},
      {"@JeffGeerling", "UCR-DXc1voovS8nhAvccRZhg", "tech,computing"},
      {"@MooreLawIsDead", "UCRPdsCVuH53rcbTcEkuY4uQ", "tech,computing"},
      {"@Fireship", "UCsBjURrPoezykLs9EqgamOA", "tech,programming"},
    ].map { |row| Creator.new(row[0], row[1], row[2].split(',')) }
  end
end