class Dam < Formula
  desc "DCF-native Infrastructure as Code engine with Policy-as-Code, KMS, and Terraform bridge"
  homepage "https://github.com/17robots/dam"
  version "0.15.1"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/17robots/dam/releases/download/v#{version}/dam-#{version}-macos-aarch64.tar.gz"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/17robots/dam/releases/download/v#{version}/dam-#{version}-linux-x86_64.tar.gz"
    end
  end

  def install
    bin.install Dir["bin/*"]
  end

  test do
    assert_match "dam #{version}", shell_output("#{bin}/dam version")
  end
end
