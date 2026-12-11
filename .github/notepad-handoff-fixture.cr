# Exercises gori's real launcher and temp-file lifecycle in the native console.
require "../src/gori"

if File.basename(Process.executable_path.not_nil!).downcase == "notepad.exe"
  # Return like a GUI launcher which passed the file to an existing window.
  File.write(ENV["GORI_EDITOR_FIXTURE_READY"], ARGV.last)
  exit
end

Gori::Settings.editor = Process.quote_windows([ENV["GORI_EDITOR_FIXTURE_PROGRAM"]])
result = Gori::ExternalEditor.edit("original note", :notes) do |program, args|
  Gori::ExternalEditor.run(program, args)
end

File.write(ENV["GORI_EDITOR_FIXTURE_OUTCOME"], JSON.build do |json|
  json.object do
    json.field "outcome", result.outcome.to_s
    json.field "text", result.text
    json.field "error", result.error
  end
end)
abort "The edited note was not applied" unless result.outcome.changed?
