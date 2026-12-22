{% skip_file if flag?(:api_only) %}

module Invidious::Routes::Misc
  # The root path always opens the recommended feed.
  #
  # `default_home` alone is not enough here. It only provides the *default*
  # for `Preferences`, and a saved `PREFS` cookie or a logged-in user's stored
  # preference takes precedence over it. Overriding `preferences.default_home`
  # here makes the redirect unconditional.
  ROOT_FEED = "/feed/recommended"
  FALLBACK_HOME = "/feed/recommended"

  def self.home(env)
    preferences = env.get("preferences").as(Preferences)
    locale = preferences.locale
    user = env.get? "user"

    preferences.default_home = "Recommended"

    case preferences.default_home
    when "Popular"
      env.redirect "/feed/popular"
    when "Trending", "Recommended"
      env.redirect ROOT_FEED
    when "Subscriptions"
      if user
        env.redirect "/feed/subscriptions"
      else
        env.redirect FALLBACK_HOME
      end
    when "Playlists"
      if user
        env.redirect "/feed/playlists"
      else
        env.redirect FALLBACK_HOME
      end
    else
      templated "search_homepage", navbar_search: false
    end
  end

  def self.privacy(env)
    locale = env.get("preferences").as(Preferences).locale
    templated "privacy"
  end

  def self.licenses(env)
    locale = env.get("preferences").as(Preferences).locale
    rendered "licenses"
  end

  def self.cross_instance_redirect(env)
    referer = get_referer(env)

    instance_list = Invidious::Jobs::InstanceListRefreshJob::INSTANCES["INSTANCES"]
    # Filter out the current instance
    other_available_instances = instance_list.reject { |_, domain| domain == CONFIG.domain }

    if other_available_instances.empty?
      # If the current instance is the only one, use the redirect URL as fallback
      instance_url = "redirect.invidious.io"
    else
      # Select other random instance
      # Sample returns an array
      # Instances are packaged as {region, domain} in the instance list
      instance_url = other_available_instances.sample(1)[0][1]
    end

    env.redirect "https://#{instance_url}#{referer}"
  end
end
