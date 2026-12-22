module Invidious::Frontend::ChannelPage
  extend self

  enum TabsAvailable
    Videos
    Shorts
    Streams
    Podcasts
    Releases
    Courses
    Playlists
    Posts
    Channels
  end

  def generate_tabs_links(locale : String, channel : AboutChannel, selected_tab : TabsAvailable)
    return String.build(1500) do |str|
      base_url = "/channel/#{channel.ucid}"

      TabsAvailable.each do |tab|
        # Ignore playlists, as it is not supported for auto-generated channels yet
        next if (tab.playlists? && channel.auto_generated)

        tab_name = tab.to_s.downcase

        next unless channel.tabs.includes? tab_name

        label = I18n.translate(locale, "channel_tab_#{tab_name}_label")

        if tab == selected_tab
          str << %(<a class="channel-tab selected" aria-current="page">) << label << "</a>"
        else
          # Video tab doesn't have the last path component
          url = tab.videos? ? base_url : "#{base_url}/#{tab_name}"

          str << %(<a class="channel-tab" href=") << url << %(">) << label << "</a>"
        end
      end
    end
  end
end
