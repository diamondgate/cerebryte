import CerebryteProtocol
import Testing

// Repository names, `host/owner/name` in lowercase, as job payloads name them and grant scopes restrict them
// (docs/spec/job-spec.md, "Payload"; docs/spec/grants.md, "Scopes").

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "github.com/acme/app", "gitlab.example.org/team-1/my_repo.git", "a/b/c", "0/1/2", "host/..x/.y",
    "host/owner/-.-_",
  ])
func lowercaseHostOwnerNameIsARepositoryName(name: String) {
  #expect(RepoName.isValid(name))
  #expect(RepoName.isValidPattern(name))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "GitHub.com/acme/app", "github.com/acme/App", "github.com/../app", "github.com/acme/..", "../acme/app",
    "github.com/./app", "github.com/acme/.", #"github.com/ac\me/app"#, "github.com/acme/app?x",
    "github.com/acme/app#x", "github.com/acme/a%20b", "github.com//app", "/acme/app", "github.com/acme/",
    "github.com/acme", "github.com/acme/app/x", "", "github.com/acme/a b", "github.com/acme/äpp",
    "github.com/acme/*",
  ])
func anythingElseIsNotARepositoryName(name: String) {
  #expect(!RepoName.isValid(name))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "*", "git*", "github.com/*", "github.com/acme*", "github.com/acme/*", "github.com/acme/ap*",
    "github.com/.*",
    "github.com/acme/..*",
  ])
func aPrefixOfARepositoryNameFollowedByAStarIsAPattern(pattern: String) {
  #expect(RepoName.isValidPattern(pattern))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "GitHub.com/*", "github.com/Acme*", "github.com/../*", "github.com/./*", "github.com/acme/app/*",
    "github.com//*", "/*", "github.com/a?*", #"github.com/a\*"#, "github.com/a%*", "github.com/a#*", "**",
    "github.com/a*/b", "github.com/acme", "github.com/acme/app/x",
  ])
func aPatternMustBeANameOrThePrefixOfOne(pattern: String) {
  #expect(!RepoName.isValidPattern(pattern))
}
