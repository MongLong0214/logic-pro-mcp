class LogicProMcp < Formula
  desc "MCP server for Logic Pro — the missing API"
  homepage "https://github.com/MongLong0214/logic-pro-mcp"
  # Keep the newest published stable version here during source release preparation.
  # After publication, update version and sha256 together from SHA256SUMS.txt.
  version "3.23.0"
  license "MIT"

  # GitHub Actions release artifacts are expected to be true universal
  # tarballs. RELEASE-METADATA.json records the architectures for each tag.
  #
  # SHA256 is copied from the published SHA256SUMS.txt for the current
  # LogicProMCP-macOS-universal.tar.gz release artifact.
  #
  # #775: v3.15.0 shipped with the v3.14.0 hash still here, so every
  # `brew install` failed on the documented install path. The copy is a
  # manual step and nothing compared its result to the release it names;
  # `Scripts/ci-verify-formula-sha.sh` now does, on every change to this
  # file. Bump `version` and this line together, and let CI confirm it.
  on_macos do
    url "https://github.com/MongLong0214/logic-pro-mcp/releases/download/v#{version}/LogicProMCP-macOS-universal.tar.gz"
    sha256 "8078ea88fe3c00be964610f9d26d56bb7b7c76ded000a0adcb52032586d01ad7"
  end

  depends_on :macos => :sonoma

  # NOTE (v3.1.6): no `depends_on xcode:` — this Formula installs the
  # pre-built GitHub release binary; it does not invoke `swift build` or any
  # Apple toolchain. Source builds via `Package.swift` use Command Line Tools
  # with Swift 6.0+.

  def install
    bin.install "LogicProMCP"
    # Helper assets shipped with the binary so users can complete Logic Pro
    # integration without re-cloning the repo.
    #
    # Issue #22: these paths must match the tarball layout staged by
    # .github/workflows/release.yml, which packages repo-relative nested
    # paths (docs/, Scripts/). Homebrew flattens them into pkgshare by
    # basename, which install-keycmds.sh relies on (sibling preset lookup).
    # Guarded both ways: VersionConsistencyTests at PR time, and the
    # release workflow's tarball-listing gate at tag time.
    pkgshare.install "docs/SETUP.md"
    pkgshare.install "Scripts/install-keycmds.sh"
    pkgshare.install "Scripts/uninstall-keycmds.sh"
    pkgshare.install "Scripts/keycmd-preset.plist"
    pkgshare.install "Scripts/LogicProMCP-Scripter.js"
    # Releases up to v3.22.1 bounce through Python helpers; later archives have none.
    Dir["Scripts/logic_*.py"].each { |helper| pkgshare.install helper }
  end

  def caveats
    <<~EOS
      The stable command path is #{opt_bin}/LogicProMCP.
      After an upgrade, restart the affected client and run logic_system permissions there.

      Register with Claude Code:
        claude mcp add --scope user logic-pro -e LOGIC_PRO_MCP_SHARE_DIR="#{opt_pkgshare}" -- "#{opt_bin}/LogicProMCP"

      This command checks only the server launched from this terminal.
        "#{opt_bin}/LogicProMCP" --check-permissions

      Complete Logic Pro integration (MCU, Key Commands, Scripter):
        open "#{opt_pkgshare}/SETUP.md"

      Approve manual-validation channels after Logic Pro setup:
        "#{opt_bin}/LogicProMCP" --approve-channel MIDIKeyCommands
        "#{opt_bin}/LogicProMCP" --approve-channel Scripter
    EOS
  end

  test do
    # Verify the binary runs and prints the expected report shape on
    # `--check-permissions`. Exit code is 0 only when Accessibility,
    # Logic/System Events Automation, and PostEvent are granted; it is
    # non-zero when at least one is missing. Don't constrain the test to a
    # specific code — both are valid; the report contents are the contract
    # this test guards.
    output = shell_output("#{bin}/LogicProMCP --check-permissions 2>&1; echo \"exit=$?\"")
    assert_match(/Accessibility/, output)
    assert_match(/Automation/, output)
    assert_match(/PostEvent/, output)
    assert_match(/exit=[01]/, output, "exit code should be 0 (granted) or 1 (missing)")
  end
end
