require "../../spec_helper"

private def project_archive_cli_source : String
  File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "project.cr"))
    .lines.reject(&.lstrip.starts_with?('#')).join('\n')
end

private def project_archive_cli_method(source : String, name : String) : String
  source[/(private )?def self\.#{Regex.escape(name)}\b.*?\n      end/m].not_nil!
end

module Gori::CLI::Run
  def self.project_export_args_for_spec(args : Array(String)) : {String, String, Bool, Symbol}
    project_export_args(args)
  end
end

describe "gori run project archive commands" do
  it "routes both verbs and lists them in project help" do
    source = project_archive_cli_source
    dispatch = project_archive_cli_method(source, "cmd_project")
    dispatch.should contain("when \"export\", \"import\"")
    dispatch.should contain("cmd_project_archive(args)")
    archive_dispatch = project_archive_cli_method(source, "cmd_project_archive")
    archive_dispatch.should contain("when \"export\" then cmd_project_export(args[1..])")
    archive_dispatch.should contain("when \"import\" then cmd_project_import(args[1..])")
    source.should contain("export <name>")
    source.should contain("import <archive>")
  end

  it "shows the export inventory before atomically writing a confirmed destination" do
    source = project_archive_cli_source
    export = project_archive_cli_method(source, "cmd_project_export")
    export_args = project_archive_cli_method(source, "project_export_args")
    export_args.should contain("p.on(\"-o PATH\", \"--output=PATH\"")
    export_args.should contain("p.on(\"--force\"")
    export.should contain("ProjectArchive.disclosure(prepared.inventory)")
    export.index!("STDERR.puts").should be < export.index!("prepared.write(")
    export.should contain("overwrite: force")
    # The engine's refusal names no flag; the CLI adds its own.
    export.should contain("rescue ex : ProjectArchive::DestinationExists")
    export.should contain("(use --force to replace it)")
  end

  it "validates and discloses an archive before registering its new project" do
    source = project_archive_cli_source
    import = project_archive_cli_method(source, "cmd_project_import")
    import.should contain("p.on(\"--name=NAME\"")
    import.should contain("ProjectArchive.prepare_import(positional.first)")
    import.should contain("ProjectArchive.disclosure(prepared.inventory)")
    import.index!("STDERR.puts").should be < import.index!("prepared.import_into(")
    import.should contain("ProjectRegistry.new(Paths.projects_dir)")
  end
end

describe "gori run project export/import --format json" do
  it "keeps leading and trailing spaces in the requested archive filename" do
    Gori::CLI::Run.project_export_args_for_spec(["Example", "-o", " backup.gori ", "--force"])
      .should eq({"Example", " backup.gori ", true, :text})
  end

  it "takes --json and --project on export, and --json on import" do
    source = project_archive_cli_source
    export = project_archive_cli_method(source, "project_export_args")
    export.should contain("p.on(\"--project=NAME\"")
    export.should contain("format_flag(p, [:text, :json]")
    project_archive_cli_method(source, "cmd_project_import").should contain("format_flag(p, [:text, :json]")
  end

  it "names the project and the archive with its size" do
    root = File.tempname("gori-archive-json")
    begin
      registry = Gori::ProjectRegistry.new(root)
      project = registry.create("json export")
      archive = File.join(root, "out.gori")
      File.write(archive, "12345")
      j = JSON.parse(Gori::CLI::Run.archive_json(registry, project, archive, File.size(archive)))
      j["name"].as_s.should eq("json export")
      j["slug"].as_s.should eq(registry.slug_of(project))
      j["id"].as_s.should eq(registry.id_of(project))
      j["db_path"].as_s.should eq(project.db_path)
      j["path"].as_s.should eq(archive)
      j["bytes"].as_i.should eq(5)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "reports the validated archive size after registration even if the source was removed" do
    root = File.tempname("gori-archive-json-removed")
    begin
      registry = Gori::ProjectRegistry.new(File.join(root, "projects"))
      original = registry.create("Original")
      Gori::Store.open(original.db_path).close
      path = File.join(root, "backup.gori")
      exported = Gori::ProjectArchive.prepare_export(original)
      begin
        exported.write(path)
      ensure
        exported.close
      end
      bytes = File.size(path)

      prepared = Gori::ProjectArchive.prepare_import(path)
      begin
        File.delete(path)
        restored = prepared.import_into(registry, "Restored")
        j = JSON.parse(Gori::CLI::Run.archive_json(registry, restored, path, prepared.archive_bytes))
        j["bytes"].as_i64.should eq(bytes)
        j["path"].as_s.should eq(path)
        File.file?(restored.db_path).should be_true
      ensure
        prepared.close
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
