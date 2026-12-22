# Build the tagged macOS app locally and let Homebrew manage its FFmpeg dependency.
class Rosetta < Formula
  desc "Convert videos, animated images, and subtitles on macOS"
  homepage "https://github.com/JustinJiangNext/Rosetta"
  url "https://github.com/JustinJiangNext/Rosetta/archive/refs/tags/v1.2.tar.gz"
  sha256 "8b2aed02a8b8d31d1602a012ffd3be63d7bba324a436cab70f67dff380c6134a"
  license :cannot_represent # MIT + NO CLAUDE (MITNC-1.0)

  depends_on "ffmpeg-full"
  depends_on macos: :sonoma

  # Launch the current version without copying the bundle outside Homebrew.
  def install
    system "make"
    prefix.install "Rosetta.app"
    (bin/"rosetta").write <<~SH
      #!/bin/sh
      exec /usr/bin/open "#{opt_prefix}/Rosetta.app"
    SH
  end

  # Check the launcher and the locally signed bundle without opening a window.
  test do
    assert_predicate bin/"rosetta", :executable?
    system "/usr/bin/codesign", "--verify", "--strict", prefix/"Rosetta.app"
  end
end
