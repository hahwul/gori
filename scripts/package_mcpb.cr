require "./mcpb/cli"

# Pack a Claude Desktop MCP Bundle around a release binary.
#
#   crystal run scripts/package_mcpb.cr -- \
#     --os linux --arch x86_64 --input build/gori --output build/gori-v0.11.1-linux-x86_64.mcpb
#
# macOS takes the tarball from scripts/package-macos.sh, not the raw binary:
# the executable loads its dylibs from lib/ beside itself. The icon is
# packaging/mcpb/icon.png, rendered from docs/static/favicon.svg:
#
#   rsvg-convert -w 512 -h 512 --background-color=none \
#     docs/static/favicon.svg -o packaging/mcpb/icon.png
Mcpb::CLI.start(ARGV)
