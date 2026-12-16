# simflock: a shared pool of slim iOS simulators for coding agents.
#
# The source of this formula is Packaging/homebrew/Formula/simflock.rb in the simflock
# repository; the tap holds a copy. A release sets `url` and `sha256`; the tap's CI adds the
# `bottle do` block (Packaging/homebrew/README.md).
#
# SimSlim is a resource, not a dependency: Homebrew does not tap another tap for a dependency
# (spike F6), and simflock runs only the SimSlim it was tested with, from its own libexec.
class Simflock < Formula
  desc "Shared pool of slim iOS simulators for coding agents"
  homepage "https://github.com/danmunoz/simflock"
  url "https://github.com/danmunoz/simflock/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "230503a7434b5d19335127ccdd05b8b6cc1ffb43ffedf6589ff5ed9ba4f38199"
  license "MIT"
  head "https://github.com/danmunoz/simflock.git", branch: "main"

  bottle do
    root_url "https://github.com/danmunoz/homebrew-tap/releases/download/simflock-0.1.0"
    sha256 cellar: :any_skip_relocation, arm64_golden_gate: "99cdfdd20962b1e875db138127b1573eeea5eb4bcc2f9ee54c22e2f4f649bb39"
  end

  depends_on "go" => :build
  depends_on xcode: ["27.0", :build]
  depends_on arch: :arm64
  depends_on macos: :golden_gate

  # The exact SimSlim simflock is tested with (SimSlim.testedVersion in SimflockCore). A new
  # SimSlim reaches users when this resource moves, after the real-simulator suite passes on it.
  resource "simslim" do
    url "https://github.com/mobai-app/simslim/archive/refs/tags/v0.15.0.tar.gz"
    sha256 "6384ae0995759a12993ae74d398d770e977d3b6536740311b6fb8ca30abe43a4"
  end

  def install
    system "swift", "build", "--disable-sandbox", "--configuration", "release", "--product", "simflock"
    bin.install ".build/release/simflock"

    # simflock runs ../libexec/simslim from the real path of its binary, never a simslim on the PATH.
    simslim = resource("simslim")
    simslim.stage do
      ldflags = "-s -w -X main.version=#{simslim.version}"
      system "go", "build", *std_go_args(output: libexec/"simslim", ldflags:), "./cmd/simslim"
      libexec.install "LICENSE" => "simslim-LICENSE"
    end

    # `simflock setup --skill` links ~/.claude/skills/simflock and ~/.agents/skills/simflock
    # to opt/simflock/share/simflock/skills/simflock, which survives `brew upgrade`.
    (pkgshare/"skills").install "skills/simflock"
  end

  def caveats
    <<~EOS
      Finish the install by connecting simflock to your coding agents:
        simflock setup
      It lists what it will change in Claude Code and Codex, and asks before writing.

      Check the install at any time:
        simflock doctor --human

      To remove simflock, run `simflock uninstall` BEFORE `brew uninstall simflock`.
      brew alone leaves its simulators, agent settings entries and state behind.
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/simflock --version")
    assert_match resource("simslim").version.to_s, shell_output("#{libexec}/simslim --version")
    assert_path_exists pkgshare/"skills/simflock/SKILL.md"
  end
end
