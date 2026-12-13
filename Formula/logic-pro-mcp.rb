class LogicProMcp < Formula
  desc "MCP server for Logic Pro — the missing API"
  homepage "https://github.com/MongLong0214/logic-pro-mcp"
  # Keep the newest published stable version here during source release preparation.
  # After publication, update version and sha256 together from SHA256SUMS.txt.
  version "3.20.3"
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
    sha256 "2f2cc3a64905c36bb7a570815e482c562ea84fae2eba1284358774aa8e6a0f16"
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
    pkgshare.install "Scripts/logic_bounce.py" if (buildpath/"Scripts/logic_bounce.py").exist?
    pkgshare.install "Scripts/logic_bounce_ui.py" if (buildpath/"Scripts/logic_bounce_ui.py").exist?
    pkgshare.install "Scripts/logic_ui_jxa.py" if (buildpath/"Scripts/logic_ui_jxa.py").exist?
    pkgshare.install "Scripts/logic_input_source.py" if (buildpath/"Scripts/logic_input_source.py").exist?
    # #427: shared dependency imported by logic_bounce.py / logic_bounce_ui.py /
    # logic_ui_jxa.py. Omitting it shipped a package that failed at runtime with
    # ModuleNotFoundError on the bounce/export path. The import-closure gate in
    # release-verify-formula-install-paths.sh now fails the release if this (or any
    # other transitively-imported logic_* helper) is not installed.
    pkgshare.install "Scripts/logic_variants.py" if (buildpath/"Scripts/logic_variants.py").exist?
    # #919: generated from AXLocalePolicy and imported by logic_bounce_ui.py. Same rule as
    # logic_variants.py above -- release-verify-formula-install-paths.sh walks the import closure
    # and fails if a logic_* module a shipped helper imports is not installed.
    pkgshare.install "Scripts/logic_ui_labels.py" if (buildpath/"Scripts/logic_ui_labels.py").exist?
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
