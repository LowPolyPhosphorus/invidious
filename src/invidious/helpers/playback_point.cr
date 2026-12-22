# Where the viewer left off in one video. `done` means it should not be
# recommended again: they marked it watched, or playback passed 90%.
# Loaded before `config.cr` so the default-preferences tuple can carry an
# empty map into `Preferences.new`.
struct PlaybackPoint
  include JSON::Serializable
  include YAML::Serializable

  property position : Int32 = 0
  property duration : Int32 = 0
  property done : Bool = false
  property updated : Int64 = 0
end
