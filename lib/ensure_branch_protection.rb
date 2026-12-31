require "yaml"

# Ensures that a repo has two rulesets:
#
# - "Protected branches" prevents the deletion and force-push of its default
#   branch and of the branches configured in config/protected_branches.yml. The
#   configured branches can be fnmatch patterns, which are passed to the ruleset
#   as-is, so branches created later that match them are protected immediately.
#
#   The global branches are only included if at least one branch in the repo
#   matches, so the script needs to be re-run after a new branch is created that
#   no pattern or name in the repo matched yet. The branches specific to a repo
#   are always included.
#
# - "Protected tags" prevents all tags from being moved or deleted. Creating new
#   tags is still allowed.
#
# An existing ruleset that is already up to date is left alone, and any bypass
# actors added to it manually are preserved.
class EnsureBranchProtection
  BRANCH_RULESET_NAME = "Protected branches".freeze
  TAG_RULESET_NAME    = "Protected tags".freeze

  def self.config
    @config ||= YAML.load_file(MultiRepo.config_dir.join("protected_branches.yml"))
  end

  attr_reader :repo_name, :dry_run

  def initialize(repo_name, dry_run: false, **)
    @repo_name = repo_name
    @dry_run   = dry_run
  end

  def run
    if repository[:private]
      puts "WARNING: skipping #{repo_name}, rulesets are not available for private repos on this plan"
      return
    end

    [branch_ruleset, tag_ruleset].each { |ruleset| ensure_ruleset(ruleset) }
  end

  # The branches that should be protected, which exist in the repo: the default
  # branch, the branches for all repos, and the branches specific to this repo.
  def expected_branches
    branches.keys.select { |name| name == default_branch || configured_branches.any? { |pattern| match?(pattern, name) } }
  end

  # All unprotected branches in the repo, other than the ignored ones.
  def unprotected_branches
    branches.reject { |name, protected| protected || ignored?(name) }.keys
  end

  # Whether all of the commits on the branch are reachable from the default
  # branch, in which case deleting the branch loses no commits. This does not
  # require that the branch was merged through a pull request.
  def reachable_from_default_branch?(branch)
    client.compare(repo_name, default_branch, branch)[:ahead_by].zero?
  end

  private

  def config
    self.class.config
  end

  def global_branches
    config["protected_branches"]
  end

  def repo_branches
    config.fetch("repo_branches", {}).fetch(repo_name, [])
  end

  def configured_branches
    global_branches + repo_branches
  end

  def ignored?(branch)
    config.fetch("ignored_branches", []).any? { |pattern| File.fnmatch?(pattern, branch) }
  end

  def ensure_ruleset(ruleset)
    existing = find_ruleset(ruleset[:name])
    if existing.nil?
      puts "Creating #{ruleset[:name].inspect} ruleset"
      create_ruleset(repo_name, ruleset)
    elsif up_to_date?(existing, ruleset)
      puts "#{ruleset[:name].inspect} ruleset is already up to date"
    else
      puts "Updating #{ruleset[:name].inspect} ruleset"
      update_ruleset(repo_name, existing[:id], ruleset.except(:bypass_actors))
    end
  end

  def branch_ruleset
    build_ruleset(BRANCH_RULESET_NAME, "branch", branch_include_refs, %w[deletion non_fast_forward])
  end

  def tag_ruleset
    build_ruleset(TAG_RULESET_NAME, "tag", ["~ALL"], %w[deletion non_fast_forward update])
  end

  def build_ruleset(name, target, include_refs, rule_types)
    {
      :name          => name,
      :target        => target,
      :enforcement   => "active",
      :bypass_actors => [],
      :conditions    => {:ref_name => {:include => include_refs, :exclude => []}},
      :rules         => rule_types.map { |type| {:type => type} }
    }
  end

  def branch_include_refs
    patterns = global_branches.select { |pattern| branches.keys.any? { |name| match?(pattern, name) } } + repo_branches
    ["~DEFAULT_BRANCH"] + patterns.uniq.map { |pattern| "refs/heads/#{pattern}" }
  end

  # Same matching as GitHub rulesets
  def match?(pattern, branch)
    File.fnmatch?(pattern, branch, File::FNM_PATHNAME)
  end

  def find_ruleset(name)
    @ruleset_summaries ||= client.get("repos/#{repo_name}/rulesets")
    summary = @ruleset_summaries.detect { |r| r[:name] == name }
    summary && client.get("repos/#{repo_name}/rulesets/#{summary[:id]}")
  end

  def up_to_date?(existing, ruleset)
    ref_name = existing[:conditions][:ref_name]

    existing[:target] == ruleset[:target] &&
      existing[:enforcement] == ruleset[:enforcement] &&
      ref_name[:include].sort == ruleset[:conditions][:ref_name][:include].sort &&
      ref_name[:exclude].empty? &&
      existing[:rules].map { |r| r[:type] }.sort == ruleset[:rules].map { |r| r[:type] }.sort
  end

  def create_ruleset(repo_name, ruleset)
    if dry_run
      puts "** dry-run: github.create_ruleset(#{repo_name.inspect}, #{ruleset.inspect[1..-2]})".light_black
    else
      client.post("repos/#{repo_name}/rulesets", ruleset)
    end
  end

  def update_ruleset(repo_name, ruleset_id, ruleset)
    if dry_run
      puts "** dry-run: github.update_ruleset(#{repo_name.inspect}, #{ruleset_id.inspect}, #{ruleset.inspect[1..-2]})".light_black
    else
      client.put("repos/#{repo_name}/rulesets/#{ruleset_id}", ruleset)
    end
  end

  # Hash of branch name to whether or not it is protected
  def branches
    @branches ||= client.branches(repo_name).to_h { |b| [b[:name], b[:protected]] }
  end

  def default_branch
    repository[:default_branch]
  end

  def repository
    @repository ||= client.repository(repo_name)
  end

  def client
    MultiRepo::Service::Github.client
  end
end
