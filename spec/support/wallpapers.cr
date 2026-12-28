require "./settings"
require "file_utils"

def with_wallpapers(&)
  home = File.tempname("gori-wallpapers")
  old_home = ENV["GORI_HOME"]?
  old_path = Gori::Settings.path_override
  old_value = Gori::Settings.picker_wallpaper
  ENV["GORI_HOME"] = home
  Gori::Settings.path_override = File.join(home, "settings.json")
  Gori::Settings.picker_wallpaper = "stars"
  begin
    Dir.mkdir_p(Gori::Paths.wallpapers_dir)
    yield Gori::Paths.wallpapers_dir
  ensure
    Gori::Settings.picker_wallpaper = old_value
    Gori::Settings.path_override = old_path
    ENV["GORI_HOME"] = old_home
    FileUtils.rm_rf(home)
  end
end
