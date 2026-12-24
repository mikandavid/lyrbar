class Lyrbar < Formula
  desc "Synced Spotify lyrics in the menu bar"
  homepage "https://github.com/mikandavid/lyrbar"
  url "https://github.com/mikandavid/lyrbar/archive/refs/tags/v1.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "MIT"
  head "https://github.com/mikandavid/lyrbar.git", branch: "main"

  depends_on macos: :ventura
  uses_from_macos "swift" => :build, since: :sequoia

  def install
    # Homebrew has its own sandbox, and one cannot run inside another.
    system "./scripts/package.sh", "--native", "--disable-sandbox"
    prefix.install "dist/Lyrbar.app"
    bin.write_exec_script prefix/"Lyrbar.app/Contents/MacOS/lyrbar"
  end

  def caveats
    <<~EOS
      To have Lyrbar in Applications, and to let it open at login:
        cp -R #{opt_prefix}/Lyrbar.app /Applications/
      Repeat this after an upgrade.
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/lyrbar version")
  end
end
