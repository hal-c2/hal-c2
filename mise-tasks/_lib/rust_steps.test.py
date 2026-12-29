#!/usr/bin/env python3
"""rust_steps reads the runners' step patterns as Rust would build them, and
`features:check` fails on a step line two of a runner's definitions match."""

import sys
import tempfile
import unittest
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import rust_steps  # noqa: E402

loader = SourceFileLoader("features_check", str(HERE.parent / "features/check"))
check = module_from_spec(spec_from_loader("features_check", loader))
loader.exec_module(check)


class Scratch(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)

    def write(self, path: str, text: str) -> Path:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")
        return file

    def patterns(self, *files: str) -> list[str]:
        paths = [self.write(f"{n}.rs", text) for n, text in enumerate(files)]
        return [d.pattern for d in rust_steps.definitions(self.root, paths)]


class Patterns(Scratch):
    def test_literals_plain_escaped_and_raw(self):
        self.assertEqual(
            self.patterns(
                r'''
                // steps.step("a comment's", f);
                steps.step("the user\'s \"cart\" \
                    opens", |world, c, _| Ok(()));
                steps.surface_step(r#"a "raw" (\d+)"#, f);
                '''
            ),
            ["the user's \"cart\" opens", 'a "raw" (\\d+)'],
        )

    def test_a_format_takes_constants_of_another_file_and_its_own_first(self):
        self.assertEqual(
            self.patterns(
                r'pub const Q: &str = "\"([^\"]*)\""; const N: &str = "(\\d+)";',
                r'const N: &str = "(one|two)"; fn r() { steps.step(&format!("{Q} has {N} of {{x}} {}", "a"), f); }',
            ),
            ['"([^"]*)" has (one|two) of {x} a'],
        )

    def test_every_element_of_a_loop_is_a_definition_and_its_variables_move_together(self):
        self.assertEqual(
            self.patterns(
                """
                const WORDS: [(&str, &str); 2] = [("opens", "open"), ("closes", "closed")];
                fn r(steps: &mut Steps) {
                    for (verb, state) in WORDS {
                        steps.step(&format!("it {verb} and is {state}"), f);
                    }
                }
                """
            ),
            ["it opens and is open", "it closes and is closed"],
        )

    def test_a_parameter_is_what_each_caller_passes(self):
        self.assertEqual(
            self.patterns(
                """
                fn says(steps: &mut Steps, what: &str) { steps.step(&format!("it says {what}"), f); }
                fn r(steps: &mut Steps) { says(steps, "yes"); says(steps, "no"); }
                """
            ),
            ["it says yes", "it says no"],
        )

    def test_two_parameters_are_what_one_caller_passes(self):
        self.assertEqual(
            self.patterns(
                """
                fn says(steps: &mut Steps, who: &str, what: &str) {
                    steps.step(&format!("{who} says {what}"), f);
                }
                fn r(steps: &mut Steps) {
                    says(steps, "the cat", "meow");
                    for (who, what) in [("the dog", "woof"), ("the cow", "moo")] { says(steps, who, what); }
                }
                """
            ),
            ["the cat says meow", "the dog says woof", "the cow says moo"],
        )

    def test_a_commented_out_definition_is_none_however_comments_nest(self):
        self.assertEqual(
            self.patterns(
                """
                fn r(steps: &mut Steps) {
                    /* steps.step("one", f); /* inner */ steps.step("two", f); */
                    steps.step("three /* four */", f);
                }
                """
            ),
            ["three /* four */"],
        )

    def test_a_pattern_it_cannot_read_is_an_error_naming_its_line(self):
        with self.assertRaisesRegex(rust_steps.Unreadable, r"^0\.rs:2: "):
            self.patterns("\nfn r() { steps.step(&pattern_of(3), f); }")


class Matching(unittest.TestCase):
    def matcher(self, *patterns: str) -> rust_steps.Matcher:
        return rust_steps.Matcher(
            [rust_steps.Definition(p, False, "steps.rs", n) for n, p in enumerate(patterns, 1)]
        )

    def test_a_definition_is_found_however_its_pattern_begins(self):
        for pattern, text in [
            ("the cart opens", "the cart opens"),
            ('"([^"]*)" is shown in the list', '"Cart" is shown in the list'),
            ("(?:the|a) cart", "a cart"),
            ("the carts? opens?", "the cart open"),
            ("the cart|a basket", "a basket"),
            (r"it costs \$(\d+)\.", "it costs $12."),
            ("(.*)", "anything"),
            ("no[tw] here", "now here"),
            ("(?i)the cart opens", "The CART opens"),
            ("(?i:the cart) opens now", "THE CART opens now"),
        ]:
            with self.subTest(pattern):
                self.assertEqual([d.line for d in self.matcher(pattern).find(text)], [1])

    def test_a_pattern_matches_whole_steps_only(self):
        self.assertEqual(self.matcher("the cart").find("the cart opens"), [])

    def test_a_surfaces_own_definition_wins_over_a_shared_one(self):
        own = rust_steps.Definition("a", True, "phone.rs", 1)
        shared = rust_steps.Definition("a", False, "steps.rs", 1)
        self.assertEqual(rust_steps.chosen([shared, own]), [own])
        self.assertEqual(rust_steps.chosen([shared, shared]), [shared, shared])


class Check(Scratch):
    FEATURE = """@desktop
Feature: Cart
  Background:
    Given a cart

  Scenario Outline: It opens
    Then "<name>" is shown

    Examples:
      | name |
      | Tea  |
"""

    def run_check(self, desktop: str, phone: str = "", feature: str = FEATURE) -> list[str]:
        self.write("apps/desktop/shell/tests/features/steps/a.rs", desktop)
        self.write("apps/mobile/tests/features/phone/a.rs", phone)
        path = self.write("features/cart.feature", feature)
        old, check.ROOT = check.ROOT, self.root
        try:
            return check.runner_steps({"cart.feature": check.parse_feature(path, "cart.feature")})
        finally:
            check.ROOT = old

    CART = 'fn r() { steps.step("a cart", f); steps.step(r#""([^"]*)" is shown"#, f);'

    def test_one_definition_each_is_clean(self):
        self.assertEqual(self.run_check(self.CART + "}"), [])

    def test_two_definitions_are_named_with_the_line_they_match(self):
        found = "\n".join(self.run_check(self.CART + '\nsteps.step(r#""(Tea|Milk)" is shown"#, f); }'))
        self.assertIn('features/cart.feature:7 (desktop): step ""Tea" is shown" matches 2 definitions:', found)
        self.assertIn("steps/a.rs:1", found)
        self.assertIn("steps/a.rs:2", found)

    def test_a_backlogged_scenario_counts_too_and_a_dropped_one_does_not(self):
        twice = self.CART + 'steps.step("a cart", f); }'
        backlog = self.FEATURE.replace("@desktop", "@desktop @backlog")
        self.assertTrue(self.run_check(twice, feature=backlog))
        self.assertEqual(self.run_check(twice, feature=self.FEATURE.replace("@desktop", "@desktop @dropped")), [])

    def test_a_claimed_scenarios_step_without_a_definition_fails(self):
        found = "\n".join(self.run_check('fn r() { steps.step("a cart", f); }'))
        self.assertIn('step ""Tea" is shown" matches no definition', found)

    def test_a_doc_strings_lines_are_not_steps(self):
        for mark, other, media in (('"""', "```", ""), ('"""', "```", "json"), ("```", '"""', ""), ("```", '"""', "md")):
            doc = f"    Given a cart\n      {mark}{media}\n      * a list item\n      {other}\n      Then more\n      {mark}\n"
            feature = self.FEATURE.replace("    Given a cart\n", doc)
            with self.subTest(mark=mark, media=media):
                self.assertEqual(self.run_check(self.CART + "}", feature=feature), [])
                # The steps after it are still read.
                found = "\n".join(self.run_check('fn r() { steps.step("a cart", f); }', feature=feature))
                self.assertIn('step ""Tea" is shown" matches no definition', found)

    def test_the_phone_has_the_desktops_steps_beside_its_own(self):
        phone = self.FEATURE.replace("@desktop", "@mobile")
        self.assertEqual(self.run_check(self.CART + "}", "", phone), [])
        self.assertEqual(self.run_check(self.CART + "}", 'fn r() { steps.surface_step("a cart", f); }', phone), [])
        found = "\n".join(self.run_check(self.CART + "}", 'fn r() { steps.step("a cart", f); }', phone))
        self.assertIn('(mobile): step "a cart" matches 2 definitions:', found)


if __name__ == "__main__":
    unittest.main()
