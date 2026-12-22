# Install the license and a Finder shortcut to the locally built formula.
cask "rosetta-app" do
  version "1.2"
  sha256 "971bc5bf50ee8a490186e57a8c580d45c0cce3cee5077cfd99f509b7cea1bfbf"

  url "https://raw.githubusercontent.com/JustinJiangNext/Rosetta/v#{version}/LICENSE"
  name "Rosetta"
  desc "Applications shortcut for the Rosetta media converter"
  homepage "https://github.com/JustinJiangNext/Rosetta"

  depends_on formula: "justinjiangnext/rosetta/rosetta"
  container type: :naked

  # Follow upgrades through opt and remove only our own link on uninstall.
  postflight_steps do
    symlink "opt/rosetta/Rosetta.app", "Rosetta.app",
            source_base: :homebrew_prefix, target_base: :appdir, remove_on_uninstall: true
  end
end
