require "fileutils"
require "tmpdir"

# Runs a block on a copy of the contract in which the named harnesses have
# no reply isolation (FR-131): both can_disable_file_and_shell_tools and
# best_effort_isolation false. Every shipping harness is best-effort, so the
# server's refusal for a harness with none is tested on such a copy.
module ReplyIsolationOff
  def without_reply_isolation(*harnesses)
    root = Dir.mktmpdir("contract")
    FileUtils.cp_r("#{Rails.root.join('contract')}/.", root)
    harnesses.each do |harness|
      path = File.join(root, "harnesses", "#{harness}.json")
      data = JSON.parse(File.read(path))
      data["can_disable_file_and_shell_tools"] = false
      data["best_effort_isolation"] = false
      File.write(path, JSON.pretty_generate(data))
    end
    Leverage::Contract.root = root
    yield
  ensure
    Leverage::Contract.root = nil
    FileUtils.remove_entry(root) if root
  end
end
