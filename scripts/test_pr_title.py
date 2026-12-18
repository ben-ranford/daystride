"""Exercise generated descriptions and the human pull request template."""
import unittest
from pathlib import Path

from check_pr_title import problems


class PullRequestTests(unittest.TestCase):
    title = "ci: bump googleapis/release-please-action from 5.0.0 to 5.0.3"
    bot = dict(author="dependabot[bot]", author_type="Bot",
               head_ref="dependabot/github_actions/googleapis/release-please-action-5.0.3")

    def test_generated_description_still_requires_conventional_title(self):
        self.assertEqual(problems(self.title, "Bumps an action.", **self.bot), [])
        self.assertTrue(problems("Invalid", "Bumps an action.", **self.bot))

    def test_branch_name_alone_cannot_skip_template(self):
        self.assertTrue(problems(self.title, "Update.", head_ref=self.bot["head_ref"]))
        self.assertTrue(problems(self.title, "Update.", **dict(self.bot, head_ref="fix/example")))

    def test_completed_human_template(self):
        template = Path(".github/pull_request_template.md").read_text()
        body = template.replace("<!-- What changed, and why. -->", "Fix the countdown.")
        body = body.replace("[ ] `fix:`", "[x] `fix:`")
        self.assertEqual(problems("fix: preserve paused time", body), [])
        self.assertTrue(problems("feat: add a clock", body))


if __name__ == "__main__":
    unittest.main()
