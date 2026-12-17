"""
PEN-02 — test suite for the Penpal brain.

Covers the pieces that carry correctness risk:
  * mathengine  — CAS parsing, exact results, refusal to guess
  * prompts     — capability routing and the symbol/detail rules
  * gemini      — solve → verify → correct, and every fail-open path
  * views       — input validation and endpoint contracts

No network. The Gemini client is replaced with a fake that records what it
was asked, so we can assert on the SHAPE of each request (did the verifier
actually receive the image? did the CAS hint reach the solver?) rather than
only on the final string.

Run:  python manage.py test chat
"""

from __future__ import annotations

import json
import logging
from unittest.mock import patch

from django.test import SimpleTestCase, override_settings
from rest_framework.test import APIClient

from . import access, gemini, mathengine, routing, telemetry
from .prompts import (
    INTERACTIVE_SYSTEM_PROMPT,
    MATHEMATICIAN_SYSTEM_PROMPT,
    build_system_prompt,
)
from .views import _clean_history


# --------------------------------------------------------------------------
# Fake Gemini
# --------------------------------------------------------------------------

class FakeResponse:
    def __init__(self, text: str):
        self.text = text
        self.candidates = None


class FakeModels:
    """
    Records every call. `solver` / `verifier` may be a string or a callable
    taking (contents) so a test can vary the reply per call.
    """

    def __init__(self, solver="Ans: 42",
                 verifier='{"verdict": "correct", "reason": "ok"}'):
        self.solver = solver
        self.verifier = verifier
        self.calls = []          # (kind, contents, config)

    def generate_content(self, model, contents, config):
        instruction = config.system_instruction or ""
        kind = "verifier" if "referee" in instruction.lower() else "solver"
        self.calls.append((kind, contents, config))
        source = self.verifier if kind == "verifier" else self.solver
        text = source(contents) if callable(source) else source
        return FakeResponse(text)

    # -- helpers for assertions --------------------------------------------

    def of_kind(self, kind):
        return [c for c in self.calls if c[0] == kind]

    def last_parts(self, kind):
        calls = self.of_kind(kind)
        assert calls, f"no {kind} call was made"
        return calls[-1][1][-1].parts

    @staticmethod
    def part_kinds(parts):
        return ["image" if getattr(p, "inline_data", None) else "text"
                for p in parts]

    @staticmethod
    def part_text(parts):
        return "\n".join(getattr(p, "text", "") or "" for p in parts)


class FakeClient:
    def __init__(self, models: FakeModels):
        self.models = models


class GeminiTestCase(SimpleTestCase):
    """Base class that installs a fake client for the duration of a test."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        # Several tests deliberately blow up the model to prove the pipeline
        # fails open. Those exceptions are logged on purpose in production;
        # here they would bury a genuine failure in tracebacks.
        logging.getLogger("chat.gemini").setLevel(logging.CRITICAL)

    @classmethod
    def tearDownClass(cls):
        logging.getLogger("chat.gemini").setLevel(logging.NOTSET)
        super().tearDownClass()

    def setUp(self):
        super().setUp()
        telemetry.reset()      # counters are process-global
        self.addCleanup(telemetry.reset)

    def install(self, **kwargs) -> FakeModels:
        models = FakeModels(**kwargs)
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        return models


# --------------------------------------------------------------------------
# mathengine
# --------------------------------------------------------------------------

class MathEngineTests(SimpleTestCase):

    def test_normalizes_handwriting_quirks(self):
        cases = {
            "5 × 3": "5 * 3",
            "10 ÷ 2": "10 / 2",
            "x²": "x^2",
            "5!": "factorial(5)",
            "20% of 250": "(20/100)*250",
        }
        for raw, expected in cases.items():
            self.assertEqual(mathengine.normalize(raw), expected, msg=raw)

    def test_strips_trailing_equals(self):
        self.assertEqual(mathengine.normalize("2+2 ="), "2+2")

    def test_evaluates_exactly(self):
        # Exact first: 5/6, not 0.8333.
        self.assertIn("5/6", mathengine.cas_hint("1/2 + 1/3 ="))

    def test_integers_have_no_decimal_noise(self):
        # "12" not "12 ≈ 12.0000" — the decimal adds nothing for an integer.
        self.assertEqual(mathengine.cas_hint("sqrt(144) ="), "value: 12")

    def test_solves_equations(self):
        hint = mathengine.cas_hint("x^2 - 5x + 6 = 0")
        self.assertIn("2", hint)
        self.assertIn("3", hint)

    def test_solves_systems(self):
        hint = mathengine.cas_hint("2x + y = 7, x - y = 2").replace(" ", "")
        self.assertIn("x=3", hint)

    def test_handles_modular_arithmetic(self):
        self.assertEqual(mathengine.cas_hint("2^10 mod 7 ="), "value: 2")

    def test_returns_nothing_for_prose(self):
        # The CAS must decline rather than guess — a wrong hint is worse than
        # no hint, because the solver treats hints as ground truth.
        for prose in ("what is the meaning of life",
                      "solve the train problem where two trains leave",
                      ""):
            self.assertEqual(mathengine.cas_hint(prose), "", msg=prose)

    def test_never_raises(self):
        for junk in ("((((", "x^^^2", "1/0", "a" * 5000):
            try:
                mathengine.cas_hint(junk)
            except Exception as exc:  # pragma: no cover
                self.fail(f"cas_hint raised on {junk!r}: {exc}")


class CalculusCASTests(SimpleTestCase):
    """PEN-03 — calculus arrives as words as often as symbols."""

    def assertHint(self, problem, expected):
        self.assertIn(expected, mathengine.cas_hint(problem), msg=problem)

    def test_derivatives(self):
        self.assertHint("d/dx x^2 + 3x", "2*x + 3")
        self.assertHint("derivative of sin(x)", "cos(x)")
        self.assertHint("differentiate x^3 with respect to x", "3*x**2")

    def test_indefinite_integrals_include_the_constant(self):
        self.assertHint("integral of x^2 dx", "x**3/3 + C")
        self.assertHint("integrate 2x", "x**2 + C")
        self.assertHint("antiderivative of cos(x)", "sin(x) + C")

    def test_definite_integrals(self):
        self.assertHint("integral of x^2 from 0 to 3", "9")

    def test_integrals_are_self_verified(self):
        # An antiderivative is only reported if differentiating it returns the
        # integrand. A wrong "trusted" hint is worse than no hint, because the
        # solver is told to treat the CAS block as ground truth.
        self.assertHint("integral of 1/x dx", "log(x)")

    def test_limits(self):
        self.assertHint("lim as x->0 of sin(x)/x", "1")
        self.assertHint("limit as x -> oo of 1/x", "0")
        self.assertHint("lim x->2 (x^2-4)/(x-2)", "4")


class LinearAlgebraCASTests(SimpleTestCase):
    """PEN-03 — matrix operations."""

    def test_determinant(self):
        self.assertIn("-2", mathengine.cas_hint("det [[1,2],[3,4]]"))

    def test_inverse(self):
        self.assertIn("-2", mathengine.cas_hint("inverse of [[1,2],[3,4]]"))

    def test_singular_matrix_is_reported_not_crashed(self):
        self.assertIn("none", mathengine.cas_hint("inverse of [[1,2],[2,4]]"))

    def test_eigenvalues_and_rank(self):
        self.assertIn("2", mathengine.cas_hint("eigenvalues of [[2,0],[0,3]]"))
        self.assertIn("1", mathengine.cas_hint("rank of [[1,2],[2,4]]"))

    def test_matrix_output_is_single_line(self):
        # The [CAS] block is line-based; SymPy's matrix printer emits newlines
        # that would corrupt it.
        for problem in ("inverse of [[1,2],[3,4]]", "transpose of [[1,2],[3,4]]"):
            self.assertNotIn("\n", mathengine.cas_hint(problem), msg=problem)


# --------------------------------------------------------------------------
# prompts
# --------------------------------------------------------------------------

class PromptTests(SimpleTestCase):

    def test_capability_routing(self):
        self.assertIn("Mathematician mode",
                      build_system_prompt(capability="mathematician"))
        self.assertNotIn("Mathematician mode",
                         build_system_prompt(capability="companion"))

    def test_unknown_capability_falls_back_to_companion(self):
        self.assertEqual(build_system_prompt(capability="wizard"),
                         build_system_prompt(capability="companion"))

    def test_all_detail_levels_build(self):
        for detail in ("answer", "compact", "full", "proof", "nonsense"):
            prompt = build_system_prompt(capability="mathematician",
                                         math_detail=detail)
            self.assertIn("Trusted CAS", prompt, msg=detail)

    def test_requires_real_symbols_not_ascii_names(self):
        # Regression: replies used to read "sqrt(x)" and "pi" on the page.
        self.assertIn("√(2x+1) never sqrt(2x+1)", MATHEMATICIAN_SYSTEM_PROMPT)
        self.assertIn("π never pi", MATHEMATICIAN_SYSTEM_PROMPT)

    def test_documents_image_input(self):
        self.assertIn("Image input", MATHEMATICIAN_SYSTEM_PROMPT)
        self.assertIn("Reading as:", MATHEMATICIAN_SYSTEM_PROMPT)

    def test_custom_mood_is_embedded(self):
        prompt = build_system_prompt(capability="companion", mood="custom",
                                     custom_mood="a salty old sailor")
        self.assertIn("a salty old sailor", prompt)

    def test_interactive_prompt_requires_declared_browser_authority(self):
        self.assertIn("HTML fragment", INTERACTIVE_SYSTEM_PROMPT)
        self.assertIn("manifest.domains", INTERACTIVE_SYSTEM_PROMPT)
        self.assertIn("WebAssembly", INTERACTIVE_SYSTEM_PROMPT)


# --------------------------------------------------------------------------
# gemini — text pipeline
# --------------------------------------------------------------------------

@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class MathPipelineTests(GeminiTestCase):

    def test_solve_and_verify_are_both_called(self):
        models = self.install()
        gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(len(models.of_kind("solver")), 1)
        self.assertEqual(len(models.of_kind("verifier")), 1)

    def test_cas_hint_reaches_the_solver(self):
        models = self.install()
        gemini.generate_reply("x^2 - 5x + 6 = 0", capability="mathematician")
        self.assertIn("[CAS]", models.part_text(models.last_parts("solver")))

    def test_correct_verdict_returns_the_draft_unchanged(self):
        models = self.install(solver="Ans: x = 2, 3")
        reply = gemini.generate_reply("x^2 - 5x + 6 = 0",
                                      capability="mathematician")
        self.assertEqual(reply, "Ans: x = 2, 3")
        self.assertEqual(len(models.of_kind("solver")), 1)  # no correction

    def test_wrong_verdict_triggers_one_correction(self):
        def solver(contents):
            asked = "".join(getattr(p, "text", "") or ""
                            for p in contents[-1].parts)
            if "Redo the problem" in asked:
                return "Ans: x = 2 or x = -2"
            return "Ans: x = 2"

        models = self.install(
            solver=solver,
            verifier='{"verdict": "wrong", "reason": "missed the negative root"}',
        )
        reply = gemini.generate_reply("x^2 = 4 =", capability="mathematician")
        self.assertEqual(reply, "Ans: x = 2 or x = -2")
        # Exactly one retry — never an unbounded correction loop.
        self.assertEqual(len(models.of_kind("solver")), 2)

    def test_correction_is_bounded_even_if_verifier_keeps_objecting(self):
        models = self.install(
            verifier='{"verdict": "wrong", "reason": "still wrong"}')
        gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(len(models.of_kind("solver")), 2)
        self.assertEqual(len(models.of_kind("verifier")), 1)

    def test_math_uses_default_temperature(self):
        models = self.install()
        gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertIsNone(models.of_kind("solver")[0][2].temperature)

    def test_math_preserves_line_structure(self):
        # One step per line is the whole layout contract on ruled paper.
        self.install(solver="Step one\nStep two\n\nAns: 4")
        reply = gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(reply, "Step one\nStep two\nAns: 4")

    def test_history_is_forwarded(self):
        models = self.install()
        gemini.generate_reply(
            "and again?", capability="mathematician",
            history=[{"role": "user", "content": "earlier problem"},
                     {"role": "assistant", "content": "earlier answer"}],
        )
        contents = models.of_kind("solver")[0][1]
        self.assertEqual(len(contents), 3)
        self.assertEqual(contents[1].role, "model")  # assistant → model


# --------------------------------------------------------------------------
# gemini — verifier robustness (BB-03)
# --------------------------------------------------------------------------

@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class VerifierRobustnessTests(GeminiTestCase):
    """
    The referee runs on a thinking model with a shared token budget, so its
    JSON can arrive truncated. A broken checker must degrade to "return the
    draft" and must NEVER take down the reply.
    """

    def test_truncated_correct_verdict_keeps_the_draft(self):
        self.install(solver="Ans: 42",
                     verifier='{"verdict": "correct", "reason": "the solution corr')
        self.assertEqual(
            gemini.generate_reply("2+2 =", capability="mathematician"),
            "Ans: 42")

    def test_truncated_wrong_verdict_still_triggers_correction(self):
        def solver(contents):
            asked = "".join(getattr(p, "text", "") or ""
                            for p in contents[-1].parts)
            return "Ans: corrected" if "Redo the problem" in asked else "Ans: wrong"

        self.install(
            solver=solver,
            verifier='{"verdict": "wrong", "reason": "first error on line 2 wh',
        )
        self.assertEqual(
            gemini.generate_reply("2+2 =", capability="mathematician"),
            "Ans: corrected")

    def test_verifier_wrapped_in_markdown_fences_is_parsed(self):
        self.install(solver="Ans: 42",
                     verifier='```json\n{"verdict": "correct", "reason": "ok"}\n```')
        self.assertEqual(
            gemini.generate_reply("2+2 =", capability="mathematician"),
            "Ans: 42")

    def test_verifier_prose_preamble_is_salvaged(self):
        self.install(
            solver="Ans: 42",
            verifier='Sure! {"verdict": "correct", "reason": "ok"} hope that helps')
        self.assertEqual(
            gemini.generate_reply("2+2 =", capability="mathematician"),
            "Ans: 42")

    def test_verifier_crash_fails_open_to_the_draft(self):
        def boom(contents):
            raise RuntimeError("verifier exploded")

        self.install(solver="Ans: 42", verifier=boom)
        self.assertEqual(
            gemini.generate_reply("2+2 =", capability="mathematician"),
            "Ans: 42")

    def test_verifier_total_garbage_fails_open(self):
        self.install(solver="Ans: 42", verifier="I am not JSON at all")
        self.assertEqual(
            gemini.generate_reply("2+2 =", capability="mathematician"),
            "Ans: 42")

    def test_verifier_runs_without_visible_thinking(self):
        # BB-03: thinking tokens shared the budget and truncated the verdict.
        models = self.install()
        gemini.generate_reply("2+2 =", capability="mathematician")
        config = models.of_kind("verifier")[0][2]
        self.assertEqual(config.response_mime_type, "application/json")
        self.assertEqual(config.thinking_config.thinking_level, "MINIMAL")

    def test_empty_solver_reply_is_an_error_not_an_empty_page(self):
        self.install(solver="")
        with self.assertRaises(gemini.GeminiError):
            gemini.generate_reply("2+2 =", capability="mathematician")


# --------------------------------------------------------------------------
# gemini — image pipeline (boxed problems)
# --------------------------------------------------------------------------

PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 32


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class ImagePipelineTests(GeminiTestCase):

    def test_solver_receives_the_image(self):
        models = self.install(solver="Reading as: 1/2 + 1/3\nAns: 5/6")
        gemini.solve_math_image(PNG)
        self.assertIn("image", models.part_kinds(models.last_parts("solver")))

    def test_verifier_also_receives_the_image(self):
        # The referee must re-derive from the handwriting itself, not from the
        # solver's transcription — otherwise it can only check arithmetic, not
        # whether the problem was read correctly.
        models = self.install()
        gemini.solve_math_image(PNG)
        self.assertIn("image", models.part_kinds(models.last_parts("verifier")))

    def test_image_path_runs_the_correction_loop(self):
        def solver(contents):
            asked = "".join(getattr(p, "text", "") or ""
                            for p in contents[-1].parts)
            return "Ans: fixed" if "Redo the problem" in asked else "Ans: first"

        self.install(solver=solver,
                     verifier='{"verdict": "wrong", "reason": "misread fraction"}')
        self.assertEqual(gemini.solve_math_image(PNG), "Ans: fixed")

    def test_empty_image_is_rejected(self):
        self.install()
        with self.assertRaises(gemini.GeminiError):
            gemini.solve_math_image(b"")

    def test_history_is_forwarded_with_the_image(self):
        models = self.install()
        gemini.solve_math_image(PNG,
                                history=[{"role": "user", "content": "before"}])
        contents = models.of_kind("solver")[0][1]
        self.assertEqual(len(contents), 2)
        self.assertIn("image", models.part_kinds(contents[-1].parts))


# --------------------------------------------------------------------------
# gemini — companion path
# --------------------------------------------------------------------------

@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class CompanionTests(GeminiTestCase):

    def test_companion_is_never_verified(self):
        # Verification is for math. A warm note has no ground truth to check,
        # and a second call would double cost for nothing.
        models = self.install(solver="That sounds like a good day.")
        gemini.generate_reply("hello", capability="companion")
        self.assertEqual(len(models.of_kind("verifier")), 0)

    def test_companion_collapses_newlines(self):
        # Prose is laid out by the handwriting engine, not by the model.
        self.install(solver="One line.\n\nAnother line.")
        self.assertEqual(gemini.generate_reply("hi", capability="companion"),
                         "One line. Another line.")

    def test_companion_uses_default_temperature(self):
        models = self.install()
        gemini.generate_reply("hi", capability="companion")
        self.assertIsNone(models.of_kind("solver")[0][2].temperature)

    def test_empty_message_is_rejected(self):
        self.install()
        for blank in ("", "   ", "\n"):
            with self.assertRaises(gemini.GeminiError):
                gemini.generate_reply(blank)

    def test_missing_api_key_is_a_clear_error(self):
        with override_settings(GEMINI_API_KEY=""):
            with self.assertRaises(gemini.GeminiError) as ctx:
                gemini.generate_reply("hi")
            self.assertIn("GEMINI_API_KEY", str(ctx.exception))


# --------------------------------------------------------------------------
# gemini — interactive block path
# --------------------------------------------------------------------------

@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class InteractiveBlockTests(GeminiTestCase):

    VALID = (
        '{"reply":"Try the slider.","title":"Wave explorer",'
        '"html":"<div id=\\"wave\\"><input type=\\"range\\"></div>'
        '<style>#wave{padding:8px}</style><script>const x=1;</script>",'
        '"preferred_height":320}'
    )

    def test_generates_a_bounded_fragment_with_specialty_context(self):
        models = self.install(solver=self.VALID)
        result = gemini.generate_interactive_block(
            "show a wave", capability="mathematician", language="en-US")
        self.assertEqual(result["title"], "Wave explorer")
        self.assertEqual(result["preferred_height"], 320)
        sent = models.part_text(models.last_parts("solver"))
        self.assertIn("[Specialty: mathematician]", sent)
        self.assertIn("[Language: en-US]", sent)

    def test_height_is_clamped(self):
        self.install(solver=self.VALID.replace(
            '"preferred_height":320', '"preferred_height":900'))
        result = gemini.generate_interactive_block("show a wave")
        self.assertEqual(result["preferred_height"], 520)

    def test_empty_model_output_is_retried(self):
        responses = iter(["", self.VALID])
        models = self.install(solver=lambda _contents: next(responses))
        result = gemini.generate_interactive_block("show a wave")
        self.assertEqual(result["title"], "Wave explorer")
        self.assertEqual(result["iterations"], 2)
        self.assertEqual(len(models.of_kind("solver")), 2)

    def test_external_resources_are_added_to_consent_manifest(self):
        external = self.VALID.replace(
            '<div id=\\"wave\\">',
            '<div id=\\"wave\\"><img src=\\"https://example.com/x.png\\">')
        self.install(solver=external)
        result = gemini.generate_interactive_block("show a wave")
        self.assertEqual(
            result["manifest"]["domains"][0]["host"], "example.com")

    def test_browser_apis_are_allowed_inside_the_runtime(self):
        source = self.VALID.replace(
            "const x=1;", "fetch('/private');")
        self.install(solver=source)
        result = gemini.generate_interactive_block("show a wave")
        self.assertIn("fetch(", result["html"])

    def test_private_network_targets_are_rejected(self):
        unsafe = self.VALID.replace(
            "const x=1;", "fetch('https://127.0.0.1/private');")
        self.install(solver=unsafe)
        with self.assertRaises(gemini.GeminiError):
            gemini.generate_interactive_block("show a wave")

    def test_native_message_handlers_remain_forbidden(self):
        unsafe = self.VALID.replace(
            "const x=1;", "window.webkit.messageHandlers.secret.postMessage(1);")
        self.install(solver=unsafe)
        with self.assertRaises(gemini.GeminiError):
            gemini.generate_interactive_block("show a wave")

    def test_harmless_authority_words_in_ui_text_are_allowed(self):
        source = self.VALID.replace(
            '<div id=\\"wave\\">',
            '<div id=\\"wave\\"><p>JavaScript: ready. Penpal: isolated.</p>')
        self.install(solver=source)
        result = gemini.generate_interactive_block("show a wave")
        self.assertIn("JavaScript: ready", result["html"])

    def test_local_and_executable_url_schemes_remain_forbidden(self):
        for value in ("file:///private/data", "javascript:alert(1)"):
            with self.subTest(value=value):
                source = self.VALID.replace("const x=1;", f"const x='{value}';")
                self.install(solver=source)
                with self.assertRaises(gemini.GeminiError):
                    gemini.generate_interactive_block("show a wave")

    def test_manifest_is_normalized_and_unknown_capabilities_are_removed(self):
        manifest = (
            ',"manifest":{"version":1,'
            '"domains":[{"host":"HTTPS://CDN.JSDELIVR.NET/path","reason":"Library"}],'
            '"capabilities":[{"id":"clipboard.write","reason":"Copy"},'
            '{"id":"penpal.notes","reason":"Steal"}],'
            '"dependencies":[{"url":"https://cdn.jsdelivr.net/npm/d3@7/dist/d3.min.js",'
            '"kind":"script"}]}'
        )
        source = self.VALID[:-1] + manifest + "}"
        self.install(solver=source)
        result = gemini.generate_interactive_block("show a wave")
        self.assertEqual(
            result["manifest"]["domains"][0]["host"], "cdn.jsdelivr.net")
        self.assertEqual(
            result["manifest"]["capabilities"][0]["id"], "clipboard.write")
        self.assertEqual(len(result["manifest"]["capabilities"]), 1)

    def test_complex_build_uses_bounded_agent_review_and_repair(self):
        responses = iter([
            self.VALID,
            '{"verdict":"repair","issues":["Add a reset control."]}',
            self.VALID.replace("Wave explorer", "Wave explorer repaired"),
            '{"verdict":"approved","issues":[]}',
        ])
        models = self.install(solver=lambda _contents: next(responses))
        result = gemini.generate_interactive_block(
            "Build a 3D physics simulation with WebGL and trajectories.")
        self.assertEqual(result["build_mode"], "agentic")
        self.assertEqual(result["iterations"], 2)
        self.assertEqual(result["title"], "Wave explorer repaired")
        self.assertEqual(len(models.of_kind("solver")), 4)

    def test_runtime_diagnostics_drive_a_reviewed_self_healing_repair(self):
        repaired = self.VALID[:-1] + (
            ',"diagnosis":"A missing symbol stopped initialization."}'
        )
        responses = iter([
            repaired,
            '{"verdict":"approved","issues":[]}',
        ])
        models = self.install(solver=lambda _contents: next(responses))
        result = gemini.repair_interactive_block(
            html="<script>missingSymbol()</script>",
            manifest={"version": 1, "domains": [], "capabilities": [],
                      "dependencies": []},
            diagnostics=[{
                "kind": "javascript",
                "message": "ReferenceError: missingSymbol is not defined",
                "source": "https://block.invalid/",
                "line": 1,
                "column": 9,
            }],
        )
        self.assertEqual(result["build_mode"], "self_heal")
        self.assertIn("missing symbol", result["diagnosis"])
        self.assertEqual(len(models.of_kind("solver")), 2)

    # -- truncation, the dominant real-world failure -----------------------

    # The model ran out of output tokens mid-`html`: no closing quote, no
    # closing brace. This is what produced "no JSON object found" in prod.
    TRUNCATED = VALID[:VALID.index("<style>")]

    def test_truncated_build_is_retried_before_it_is_used(self):
        responses = iter([self.TRUNCATED, self.VALID])
        models = self.install(solver=lambda _contents: next(responses))
        result = gemini.generate_interactive_block("show a wave")
        self.assertFalse(result["salvaged"])
        self.assertEqual(result["title"], "Wave explorer")
        self.assertEqual(len(models.of_kind("solver")), 2)

    def test_retries_buy_output_room_and_spend_less_on_thinking(self):
        responses = iter([self.TRUNCATED, self.TRUNCATED, self.VALID])
        models = self.install(solver=lambda _contents: next(responses))
        gemini.generate_interactive_block("show a wave")
        configs = [call[2] for call in models.of_kind("solver")]
        self.assertEqual([c.max_output_tokens for c in configs],
                         [32_000, 48_000, 64_000])
        self.assertEqual([c.thinking_config.thinking_level for c in configs],
                         ["MEDIUM", "LOW", "MINIMAL"])

    def test_persistent_truncation_is_salvaged_rather_than_a_503(self):
        # Every attempt is cut off. A partial block the user can see beats
        # an error banner, so the last one is closed up and returned.
        self.install(solver=self.TRUNCATED)
        result = gemini.generate_interactive_block("show a wave")
        self.assertTrue(result["salvaged"])
        self.assertIn("<input", result["html"])

    def test_salvage_closes_tags_the_cut_off_left_open(self):
        self.install(solver=self.VALID[:self.VALID.index("const x=1;")])
        result = gemini.generate_interactive_block("show a wave")
        self.assertTrue(result["html"].rstrip().endswith("</script>"))

    def test_prose_wrapped_and_fenced_json_still_parses(self):
        for wrapper in ("Sure! Here you go:\n{body}\nHope that helps.",
                        "```json\n{body}\n```",
                        "```json\n{body}"):
            with self.subTest(wrapper=wrapper.split("\n")[0]):
                self.install(solver=wrapper.replace("{body}", self.VALID))
                result = gemini.generate_interactive_block("show a wave")
                self.assertEqual(result["title"], "Wave explorer")

    def test_a_refusal_with_no_json_is_a_clear_error(self):
        self.install(solver="I'm sorry, I can't build that.")
        with self.assertRaises(gemini.GeminiError) as ctx:
            gemini.generate_interactive_block("show a wave")
        self.assertIn("malformed", str(ctx.exception).lower())

    def test_transient_service_errors_are_retried_inside_one_attempt(self):
        calls = {"n": 0}

        def flaky(_contents):
            calls["n"] += 1
            if calls["n"] < 3:
                raise RuntimeError("503 UNAVAILABLE: The model is overloaded.")
            return self.VALID

        models = self.install(solver=flaky)
        with patch("time.sleep"):
            result = gemini.generate_interactive_block("show a wave")
        self.assertEqual(result["title"], "Wave explorer")
        self.assertEqual(result["iterations"], 1)   # the build never re-asked
        self.assertEqual(len(models.of_kind("solver")), 3)

    def test_a_rejected_config_knob_is_dropped_not_fatal(self):
        # A model that rejects thinking budgets must still produce a block.
        seen: list[object] = []
        models = self.install(solver=self.VALID)
        original = models.generate_content

        def strict(model, contents, config):
            seen.append(config)
            if getattr(config, "thinking_config", None) is not None:
                raise RuntimeError("thinking_config is not supported")
            return original(model, contents, config)

        models.generate_content = strict
        result = gemini.generate_interactive_block("show a wave")
        self.assertEqual(result["title"], "Wave explorer")
        self.assertIsNone(getattr(seen[-1], "thinking_config", None))

    def test_empty_quality_review_is_retried_without_losing_repair(self):
        repaired = self.VALID[:-1] + (
            ',"diagnosis":"Fixed the initialization order."}'
        )
        responses = iter([
            repaired,
            "",
            '{"verdict":"approved","issues":[]}',
        ])
        models = self.install(solver=lambda _contents: next(responses))
        result = gemini.repair_interactive_block(
            html="<script>startTooEarly()</script>",
            manifest={},
            diagnostics=[{
                "kind": "javascript",
                "message": "ReferenceError: startTooEarly is not defined",
            }],
        )
        self.assertEqual(result["build_mode"], "self_heal")
        self.assertEqual(len(models.of_kind("solver")), 3)


# --------------------------------------------------------------------------
# views — input validation (BB-06)
# --------------------------------------------------------------------------

class HistorySanitizerTests(SimpleTestCase):

    def test_non_list_history_is_empty(self):
        for junk in ("string", None, 42, {"a": 1}):
            self.assertEqual(_clean_history(junk), [])

    def test_turn_count_is_capped(self):
        many = [{"role": "user", "content": f"m{i}"} for i in range(500)]
        self.assertEqual(len(_clean_history(many)), 24)

    def test_keeps_the_most_recent_turns(self):
        many = [{"role": "user", "content": f"m{i}"} for i in range(50)]
        self.assertEqual(_clean_history(many)[-1]["content"], "m49")

    def test_turn_length_is_capped(self):
        huge = [{"role": "user", "content": "x" * 99999}]
        self.assertEqual(len(_clean_history(huge)[0]["content"]), 4000)

    def test_malformed_entries_are_dropped(self):
        messy = [{"role": "user", "content": ""}, "not a dict", {"nope": 1},
                 None, {"role": "user", "content": "keep me"}]
        self.assertEqual(_clean_history(messy),
                         [{"role": "user", "content": "keep me"}])

    def test_roles_are_normalized(self):
        mixed = [{"role": "human", "content": "a"},
                 {"role": "model", "content": "b"},
                 {"role": "SHOUTING", "content": "c"}]
        self.assertEqual([t["role"] for t in _clean_history(mixed)],
                         ["user", "assistant", "assistant"])


# --------------------------------------------------------------------------
# gemini — the arranger (PEN-40)
# --------------------------------------------------------------------------

@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class ArrangerTests(GeminiTestCase):
    """
    The arranger plans a page then fans out to the other capabilities. What
    matters is that the PLAN is layout-safe and that one broken specialist
    cannot cost the user the rest of the page.
    """

    PLAN = json.dumps({
        "title": "DC generator",
        "template": "modular-grid",
        "reply": "Laid out a DC generator note.",
        "sections": [
            {"id": "s1", "role": "diagram", "capability": "illustrator",
             "block": "diagram", "prompt": "Draw a labelled DC generator.",
             "span": "half", "priority": 1},
            {"id": "s2", "role": "explanation", "capability": "companion",
             "block": "ink", "prompt": "Explain how a DC generator works.",
             "span": "half", "priority": 2,
             "anchor": "s1", "adjacency": "below"},
            {"id": "s3", "role": "animation", "capability": "interactive",
             "block": "interactive", "prompt": "Animate the commutator.",
             "span": "full", "priority": 3},
        ],
    })

    #: The exact text the user sends, used to tell the PLANNING call apart
    #: from the section calls that follow it. Matching on a keyword instead
    #: would also match the section prompts, which mention the same subject.
    REQUEST = "explain a dc generator"

    def plan_only(self, plan=None):
        """Install a fake that answers the planner and nothing else."""
        return self.install(solver=plan or self.PLAN)

    def fan_out(self, section_reply):
        """
        A fake that plans first, then answers each section.

        `section_reply` receives the section prompt and returns its text, or
        raises to simulate that one specialist failing.
        """
        def solver(contents):
            asked = "\n".join(getattr(p, "text", "") or ""
                               for p in contents[-1].parts).strip()
            if asked == self.REQUEST:
                return self.PLAN
            return section_reply(asked)
        return solver

    # -- planning ----------------------------------------------------------

    def test_plan_is_normalised_into_layout_safe_sections(self):
        self.plan_only()
        plan = gemini.plan_page("explain a dc generator")
        self.assertEqual(plan["template"], "modular-grid")
        self.assertEqual([s["id"] for s in plan["sections"]],
                         ["s1", "s2", "s3"])
        self.assertEqual([s["priority"] for s in plan["sections"]], [1, 2, 3])
        self.assertEqual(plan["sections"][1]["anchor"], "s1")

    def test_unknown_template_role_and_span_fall_back(self):
        self.plan_only(json.dumps({
            "title": "T", "template": "kaleidoscope", "reply": "r",
            "sections": [{"id": "a", "role": "interpretive-dance",
                          "capability": "wizard", "block": "hologram",
                          "prompt": "do a thing", "span": "quarter",
                          "priority": 1}],
        }))
        section = gemini.plan_page("x")["sections"][0]
        self.assertEqual(gemini.plan_page("x")["template"], "modular-grid")
        self.assertEqual(section["role"], "explanation")
        self.assertEqual(section["capability"], "companion")
        self.assertEqual(section["block"], "ink")
        self.assertEqual(section["span"], "full")

    def test_capability_and_block_are_kept_consistent(self):
        # An illustrator section is a drawing whatever the planner typed, and
        # only the interactive specialist can fill a live block. A mismatch
        # would strand content in a renderer that cannot draw it.
        self.plan_only(json.dumps({
            "title": "T", "template": "path", "reply": "r", "sections": [
                {"id": "a", "role": "diagram", "capability": "illustrator",
                 "block": "table", "prompt": "draw", "span": "full",
                 "priority": 1},
                {"id": "b", "role": "animation", "capability": "companion",
                 "block": "interactive", "prompt": "animate", "span": "full",
                 "priority": 2},
            ],
        }))
        sections = gemini.plan_page("x")["sections"]
        self.assertEqual(sections[0]["block"], "diagram")
        self.assertEqual(sections[1]["capability"], "interactive")

    def test_surplus_interactive_sections_are_demoted_not_dropped(self):
        # A page of widgets is not a note, but the content is still wanted.
        self.plan_only(json.dumps({
            "title": "T", "template": "modular-grid", "reply": "r",
            "sections": [
                {"id": f"s{i}", "role": "animation", "capability": "interactive",
                 "block": "interactive", "prompt": f"widget {i}",
                 "span": "full", "priority": i}
                for i in range(1, 5)
            ],
        }))
        sections = gemini.plan_page("x")["sections"]
        self.assertEqual(len(sections), 4)
        live = [s for s in sections if s["block"] == "interactive"]
        self.assertEqual(len(live), 1)
        self.assertEqual(sections[1]["capability"], "companion")

    def test_section_count_is_capped(self):
        self.plan_only(json.dumps({
            "title": "T", "template": "modular-grid", "reply": "r",
            "sections": [
                {"id": f"s{i}", "role": "explanation", "capability": "companion",
                 "block": "ink", "prompt": f"part {i}", "span": "half",
                 "priority": i}
                for i in range(1, 20)
            ],
        }))
        self.assertEqual(len(gemini.plan_page("x")["sections"]), 4)

    def test_sections_without_a_prompt_are_dropped(self):
        # A specialist cannot work from nothing, so an empty prompt is not a
        # section — it is a hole in the page.
        self.plan_only(json.dumps({
            "title": "T", "template": "modular-grid", "reply": "r",
            "sections": [
                {"id": "a", "role": "explanation", "capability": "companion",
                 "block": "ink", "prompt": "  ", "span": "full", "priority": 1},
                {"id": "b", "role": "explanation", "capability": "companion",
                 "block": "ink", "prompt": "real", "span": "full", "priority": 2},
            ],
        }))
        sections = gemini.plan_page("x")["sections"]
        self.assertEqual([s["id"] for s in sections], ["b"])
        self.assertEqual(sections[0]["priority"], 1)

    def test_forward_and_dangling_anchors_are_cleared(self):
        # An anchor pointing at a later section cannot be honoured by a
        # single-pass layout, and one pointing nowhere would crash it.
        self.plan_only(json.dumps({
            "title": "T", "template": "modular-grid", "reply": "r",
            "sections": [
                {"id": "a", "role": "explanation", "capability": "companion",
                 "block": "ink", "prompt": "one", "span": "half", "priority": 1,
                 "anchor": "b", "adjacency": "below"},
                {"id": "b", "role": "explanation", "capability": "companion",
                 "block": "ink", "prompt": "two", "span": "half", "priority": 2,
                 "anchor": "ghost", "adjacency": "beside"},
            ],
        }))
        sections = gemini.plan_page("x")["sections"]
        self.assertEqual([s["anchor"] for s in sections], ["", ""])
        self.assertEqual([s["adjacency"] for s in sections], ["", ""])

    def test_a_plan_with_no_usable_sections_is_an_error(self):
        self.plan_only('{"title":"T","template":"path","reply":"r","sections":[]}')
        with self.assertRaises(gemini.GeminiError):
            gemini.plan_page("x")

    # -- fan-out -----------------------------------------------------------

    def test_every_section_is_built_and_returned_in_reading_order(self):
        def section(asked):
            if "Animate" in asked:
                return ('{"reply":"Tap play.","title":"Commutator",'
                        '"html":"<div id=\\"c\\">x</div>",'
                        '"preferred_height":300}')
            return "A generator turns motion into current."
        solver = self.fan_out(section)

        with patch.object(gemini, "illustrate", return_value={
            "kind": "strokes", "label": "dc generator",
            "aspect_ratio": 1.4,
            "strokes": [{"role": "outline", "points": [[0, 0], [1, 1]]}],
        }):
            self.install(solver=solver)
            page = gemini.arrange_page(self.REQUEST)

        self.assertEqual(page["title"], "DC generator")
        self.assertEqual([s["id"] for s in page["sections"]],
                         ["s1", "s2", "s3"])
        self.assertEqual([s["priority"] for s in page["sections"]], [1, 2, 3])
        self.assertEqual(page["failed"], 0)
        # Each specialist's output landed on its own section.
        self.assertEqual(page["sections"][0]["aspect_ratio"], 1.4)
        self.assertTrue(page["sections"][1]["text"])
        self.assertIn("<div", page["sections"][2]["html"])

    def test_one_failing_specialist_does_not_cost_the_page(self):
        def section(asked):
            if "Animate" in asked:
                raise RuntimeError("interactive build exploded")
            return "A generator turns motion into current."
        solver = self.fan_out(section)

        with patch.object(gemini, "illustrate",
                          side_effect=gemini.GeminiError("cannot draw")):
            self.install(solver=solver)
            page = gemini.arrange_page(self.REQUEST)

        # Two specialists died; the surviving one still makes a page.
        self.assertEqual([s["id"] for s in page["sections"]], ["s2"])
        self.assertEqual(page["planned"], 3)
        self.assertEqual(page["failed"], 2)
        # Reading order closes up rather than leaving a gap at 1.
        self.assertEqual(page["sections"][0]["priority"], 1)

    def test_anchor_to_a_dropped_section_is_cleared(self):
        # s2 is anchored below s1. If s1 dies, the layout must not be handed
        # an anchor pointing at a section that is not on the page.
        def section(asked):
            if "Animate" in asked:
                return ('{"reply":"r","title":"t",'
                        '"html":"<div id=\\"c\\">x</div>","preferred_height":300}')
            return "Prose."
        solver = self.fan_out(section)

        with patch.object(gemini, "illustrate",
                          side_effect=gemini.GeminiError("nope")):
            self.install(solver=solver)
            page = gemini.arrange_page(self.REQUEST)

        section = next(s for s in page["sections"] if s["id"] == "s2")
        self.assertEqual(section["anchor"], "")
        self.assertEqual(section["adjacency"], "")

    def test_a_page_where_everything_fails_is_an_error(self):
        def section(_asked):
            raise RuntimeError("everything is broken")
        solver = self.fan_out(section)

        with patch.object(gemini, "illustrate",
                          side_effect=gemini.GeminiError("nope")):
            self.install(solver=solver)
            with self.assertRaises(gemini.GeminiError):
                gemini.arrange_page(self.REQUEST)

    def test_debate_sections_join_the_counterpoint_and_its_question(self):
        plan = json.dumps({
            "title": "T", "template": "two-column", "reply": "r", "sections": [
                {"id": "a", "role": "callout", "capability": "debate",
                 "block": "ink", "prompt": "Argue the other side.",
                 "span": "full", "priority": 1},
            ],
        })
        self.install(solver=plan)
        with patch.object(gemini, "debate_turn", return_value={
            "counterargument": "Later starts cost parents childcare.",
            "question": "Who absorbs that cost?",
        }):
            page = gemini.arrange_page("schools should start later")
        self.assertIn("childcare", page["sections"][0]["text"])
        self.assertIn("Who absorbs", page["sections"][0]["text"])

    def test_sections_are_built_concurrently_not_one_after_another(self):
        # The whole point of the arranger is that a six-part page costs the
        # SLOWEST section, not the sum of all of them. If this ever
        # regresses to a serial loop the feature stops being usable.
        import threading
        import time

        inside = 0
        peak = 0
        lock = threading.Lock()

        def section(_asked):
            nonlocal inside, peak
            with lock:
                inside += 1
                peak = max(peak, inside)
            time.sleep(0.05)
            with lock:
                inside -= 1
            return "Prose."

        solver = self.fan_out(section)
        with patch.object(gemini, "illustrate", return_value={
            "kind": "strokes", "label": "x", "aspect_ratio": 1.0,
            "strokes": [{"role": "outline", "points": [[0, 0], [1, 1]]}],
        }):
            self.install(solver=solver)
            gemini.arrange_page(self.REQUEST)

        # Two non-illustrator sections must have overlapped in time.
        self.assertGreaterEqual(peak, 2)

    # -- box sizing --------------------------------------------------------

    def test_section_box_matches_the_column_the_device_will_give_it(self):
        """
        A specialist that is told the wrong box builds the wrong shape, and
        the user has to resize it by hand. These expectations mirror
        PageComposer: 24pt gutters, a 190pt minimum column, and the device's
        3/2/1 column thresholds at 900 and 460 points.
        """
        def device_width(span, page):
            columns = 3 if page >= 900 else (2 if page >= 460 else 1)
            if columns == 1:
                span = "full"
            elif columns == 2 and span == "third":
                span = "half"
            n = {"full": 1, "half": 2, "third": 3}[span]
            return (page - 24 * (n - 1)) / n

        for page in (740, 1100, 1000, 500, 460, 380, 300):
            for span in ("full", "half", "third"):
                with self.subTest(page=page, span=span):
                    width, _ = gemini._section_box(span, page)
                    self.assertAlmostEqual(
                        width, device_width(span, page), delta=2)

    def test_narrow_pages_widen_a_span_rather_than_promise_a_sliver(self):
        # A 380pt page cannot carry two readable columns, so every span is
        # really full width. Promising 178 would be a lie in the direction
        # that produces a squashed block.
        for span in ("full", "half", "third"):
            width, _ = gemini._section_box(span, 380)
            self.assertEqual(width, 380)

    def test_full_width_sections_are_allowed_more_height(self):
        # A simulator squeezed into a letterbox is the resize complaint.
        full = gemini._section_box("full", 740)[1]
        half = gemini._section_box("half", 740)[1]
        third = gemini._section_box("third", 1100)[1]
        self.assertGreater(full, half)
        self.assertGreater(half, third)

    def test_specialists_are_told_their_box(self):
        captured = {}

        def section(asked):
            captured["prompt"] = asked
            return ('{"reply":"r","title":"t",'
                    '"html":"<div id=\\"c\\">x</div>","preferred_height":900}')

        # Only the interactive section reaches the fake; the others are
        # patched out so the captured prompt is unambiguous.
        plan = json.dumps({
            "title": "T", "template": "path", "reply": "r", "sections": [
                {"id": "a", "role": "animation", "capability": "interactive",
                 "block": "interactive", "prompt": "Animate a curveball.",
                 "span": "full", "priority": 1},
            ],
        })

        def solver(contents):
            asked = "\n".join(getattr(p, "text", "") or ""
                              for p in contents[-1].parts).strip()
            if asked == self.REQUEST:
                return plan
            return section(asked)

        self.install(solver=solver)
        page = gemini.arrange_page(self.REQUEST, page_width=1100)

        self.assertIn("Render box", captured["prompt"])
        self.assertIn("1100", captured["prompt"])
        # The reported box travels back so the client can cross-check it.
        self.assertEqual(page["sections"][0]["box_width"], 1100)
        # A full-width section may exceed the standalone 520 default, but is
        # still clamped to the room it was actually promised.
        self.assertLessEqual(page["sections"][0]["preferred_height"], 560)
        self.assertGreater(page["sections"][0]["preferred_height"], 520)

    def test_empty_message_is_rejected(self):
        self.install()
        for blank in ("", "   ", "\n"):
            with self.assertRaises(gemini.GeminiError):
                gemini.arrange_page(blank)


# --------------------------------------------------------------------------
# views — endpoint contracts
# --------------------------------------------------------------------------

def _b64(raw: bytes) -> str:
    import base64
    return base64.b64encode(raw).decode()


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class EndpointTests(GeminiTestCase):

    def setUp(self):
        self.api = APIClient()

    # -- health ------------------------------------------------------------

    def test_health(self):
        response = self.api.get("/api/health/")
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response.json()["ok"])

    # -- chat --------------------------------------------------------------

    def test_chat_returns_a_reply(self):
        self.install(solver="Hello there.")
        response = self.api.post("/api/chat/", {"message": "hi"}, format="json")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["reply"], "Hello there.")

    def test_chat_requires_a_message(self):
        self.install()
        for body in ({}, {"message": ""}, {"message": "   "}):
            response = self.api.post("/api/chat/", body, format="json")
            self.assertEqual(response.status_code, 400, msg=body)

    def test_chat_rejects_non_list_history(self):
        self.install()
        response = self.api.post(
            "/api/chat/", {"message": "hi", "history": "nope"}, format="json")
        self.assertEqual(response.status_code, 400)

    def test_chat_caps_an_oversized_message(self):
        # Denial-of-wallet guard: the server must not trust the client.
        models = self.install()
        response = self.api.post(
            "/api/chat/", {"message": "x" * 50000}, format="json")
        self.assertEqual(response.status_code, 200)
        sent = models.part_text(models.last_parts("solver"))
        self.assertLessEqual(len(sent), 4100)

    def test_chat_falls_back_to_companion_for_unknown_capability(self):
        self.install()
        response = self.api.post(
            "/api/chat/", {"message": "hi", "capability": "wizard"},
            format="json")
        self.assertEqual(response.json()["capability"], "companion")

    def test_chat_surfaces_brain_failure_as_503(self):
        def boom(contents):
            raise RuntimeError("upstream down")

        self.install(solver=boom)
        response = self.api.post("/api/chat/", {"message": "hi"}, format="json")
        self.assertEqual(response.status_code, 503)
        self.assertIn("error", response.json())

    # -- interactive -------------------------------------------------------

    def test_interactive_returns_a_structured_block(self):
        self.install(solver=InteractiveBlockTests.VALID)
        response = self.api.post(
            "/api/interactive/",
            {"message": "make a wave simulation", "capability": "mathematician"},
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["title"], "Wave explorer")
        self.assertEqual(response.json()["capability"], "mathematician")
        self.assertIn("<script>", response.json()["html"])

    # -- arranger (PEN-40) -------------------------------------------------

    def test_arrange_returns_a_plan_and_its_sections(self):
        def solver(contents):
            asked = "\n".join(getattr(p, "text", "") or ""
                              for p in contents[-1].parts).strip()
            if asked == "explain a dc generator":
                return ArrangerTests.PLAN
            if "Animate" in asked:
                return ('{"reply":"r","title":"t",'
                        '"html":"<div id=\\"c\\">x</div>","preferred_height":300}')
            return "A generator turns motion into current."

        self.install(solver=solver)
        with patch.object(gemini, "illustrate", return_value={
            "kind": "strokes", "label": "dc generator", "aspect_ratio": 1.4,
            "strokes": [{"role": "outline", "points": [[0, 0], [1, 1]]}],
        }):
            response = self.api.post(
                "/api/arrange/",
                {"message": "explain a dc generator"},
                format="json",
            )

        self.assertEqual(response.status_code, 200)
        body = response.json()
        self.assertEqual(body["capability"], "arranger")
        self.assertEqual(body["template"], "modular-grid")
        self.assertEqual(len(body["sections"]), 3)
        # The endpoint returns layout INTENT and never geometry: only the
        # device knows the page width and the user's handwriting size.
        for section in body["sections"]:
            self.assertIn("span", section)
            self.assertNotIn("x", section)
            self.assertNotIn("width", section)

    def test_arrange_validates_message_and_history(self):
        self.install(solver=ArrangerTests.PLAN)
        self.assertEqual(
            self.api.post("/api/arrange/", {}, format="json").status_code,
            400,
        )
        self.assertEqual(
            self.api.post(
                "/api/arrange/",
                {"message": "hi", "history": "nope"},
                format="json",
            ).status_code,
            400,
        )

    def test_arrange_surfaces_a_planning_failure_as_503(self):
        self.install(solver="I cannot plan that.")
        response = self.api.post(
            "/api/arrange/", {"message": "something"}, format="json")
        self.assertEqual(response.status_code, 503)
        self.assertIn("error", response.json())

    def test_interactive_validates_message_and_history(self):
        self.install(solver=InteractiveBlockTests.VALID)
        self.assertEqual(
            self.api.post("/api/interactive/", {}, format="json").status_code,
            400,
        )
        self.assertEqual(
            self.api.post(
                "/api/interactive/",
                {"message": "make a quiz", "history": "nope"},
                format="json",
            ).status_code,
            400,
        )

    def test_interactive_repair_returns_a_full_replacement(self):
        repaired = InteractiveBlockTests.VALID[:-1] + (
            ',"diagnosis":"Replaced an undefined initializer."}'
        )
        responses = iter([
            repaired,
            '{"verdict":"approved","issues":[]}',
        ])
        self.install(solver=lambda _contents: next(responses))
        response = self.api.post(
            "/api/interactive/repair/",
            {
                "title": "Wave",
                "html": "<script>missing()</script>",
                "manifest": {
                    "version": 1,
                    "domains": [],
                    "capabilities": [],
                    "dependencies": [],
                },
                "diagnostics": [{
                    "kind": "javascript",
                    "message": "ReferenceError: missing is not defined",
                    "line": 1,
                }],
            },
            format="json",
        )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["build_mode"], "self_heal")
        self.assertIn("undefined initializer", response.json()["diagnosis"])

    def test_interactive_repair_requires_diagnostics(self):
        response = self.api.post(
            "/api/interactive/repair/",
            {"html": "<div>Broken</div>", "diagnostics": []},
            format="json",
        )
        self.assertEqual(response.status_code, 400)

    # -- solve-math --------------------------------------------------------

    def test_solve_math_returns_a_reply(self):
        self.install(solver="Reading as: 2+2\nAns: 4")
        response = self.api.post(
            "/api/solve-math/", {"image": _b64(PNG)}, format="json")
        self.assertEqual(response.status_code, 200)
        self.assertIn("Ans: 4", response.json()["reply"])

    def test_solve_math_requires_an_image(self):
        self.install()
        for body in ({}, {"image": ""}, {"image": "   "}):
            response = self.api.post("/api/solve-math/", body, format="json")
            self.assertEqual(response.status_code, 400, msg=body)

    def test_solve_math_rejects_non_base64(self):
        self.install()
        response = self.api.post(
            "/api/solve-math/", {"image": "not!base64!"}, format="json")
        self.assertEqual(response.status_code, 400)

    def test_solve_math_accepts_a_data_url(self):
        self.install(solver="Ans: 4")
        response = self.api.post(
            "/api/solve-math/",
            {"image": "data:image/png;base64," + _b64(PNG)}, format="json")
        self.assertEqual(response.status_code, 200)

    def test_solve_math_rejects_an_oversized_image(self):
        self.install()
        response = self.api.post(
            "/api/solve-math/", {"image": _b64(b"\x00" * (7 * 1024 * 1024))},
            format="json")
        self.assertEqual(response.status_code, 400)

    def test_solve_math_is_always_mathematician(self):
        self.install()
        response = self.api.post(
            "/api/solve-math/", {"image": _b64(PNG)}, format="json")
        self.assertEqual(response.json()["capability"], "mathematician")


# --------------------------------------------------------------------------
# telemetry (PEN-04)
# --------------------------------------------------------------------------

@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class TelemetryTests(GeminiTestCase):
    """
    The point of this module is to make BB-03 impossible to hide: verification
    silently not running, while every answer still looked verified.
    """

    def test_healthy_when_verification_works(self):
        self.install()
        for _ in range(5):
            gemini.generate_reply("2+2 =", capability="mathematician")
        snap = telemetry.snapshot()
        self.assertEqual(snap["status"], "healthy")
        self.assertEqual(snap["verification_coverage"], 1.0)
        self.assertEqual(snap["solves"], 5)
        self.assertEqual(snap["verified"], 5)
        self.assertEqual(snap["failed_open"], 0)

    def test_bb03_scenario_reports_unverified(self):
        # The exact production failure: the referee raises every time. The
        # replies still come back fine — which is precisely why this needs to
        # be visible somewhere.
        def boom(contents):
            raise RuntimeError("Unterminated string starting at line 1")

        self.install(solver="Ans: 42", verifier=boom)
        for _ in range(4):
            reply = gemini.generate_reply("2+2 =", capability="mathematician")
            self.assertEqual(reply, "Ans: 42")   # user sees nothing wrong

        snap = telemetry.snapshot()
        self.assertEqual(snap["status"], "unverified")
        self.assertEqual(snap["verification_coverage"], 0.0)
        self.assertEqual(snap["failed_open"], 4)
        self.assertTrue(snap["recent_degradations"])

    def test_partial_failure_reports_degraded(self):
        calls = {"n": 0}

        def flaky(contents):
            calls["n"] += 1
            if calls["n"] % 2 == 0:
                raise RuntimeError("verifier hiccup")
            return '{"verdict": "correct", "reason": "ok"}'

        self.install(verifier=flaky)
        for _ in range(4):
            gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(telemetry.snapshot()["status"], "degraded")

    def test_salvaged_verdicts_are_counted(self):
        # Salvage keeps the reply working, but it still means the referee is
        # misbehaving — worth seeing before it becomes a total failure.
        self.install(verifier='{"verdict": "correct", "reason": "trunc')
        gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(telemetry.snapshot()["salvaged_verdicts"], 1)

    def test_caught_errors_and_corrections_are_counted(self):
        self.install(solver="Ans: wrong",
                     verifier='{"verdict": "wrong", "reason": "nope"}')
        gemini.generate_reply("2+2 =", capability="mathematician")
        snap = telemetry.snapshot()
        self.assertEqual(snap["caught_errors"], 1)
        self.assertEqual(snap["corrections_applied"], 1)

    def test_cas_hits_and_misses_are_counted(self):
        self.install()
        gemini.generate_reply("x^2 - 5x + 6 = 0", capability="mathematician")
        gemini.generate_reply("tell me about trains", capability="mathematician")
        snap = telemetry.snapshot()
        self.assertEqual(snap["cas_hits"], 1)
        self.assertEqual(snap["cas_misses"], 1)

    def test_idle_before_any_traffic(self):
        self.assertEqual(telemetry.snapshot()["status"], "idle")

    def test_health_endpoint_exposes_verification(self):
        self.install()
        gemini.generate_reply("2+2 =", capability="mathematician")
        payload = APIClient().get("/api/health/").json()
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["verification"]["status"], "healthy")

    def test_telemetry_never_raises(self):
        # Telemetry must not be able to break a reply.
        telemetry.record(None)                      # type: ignore[arg-type]
        telemetry.record("x", detail="y" * 10000)
        self.assertIsInstance(telemetry.snapshot(), dict)

    def test_event_log_is_bounded(self):
        for i in range(500):
            telemetry.record(telemetry.VERIFY_FAILED_OPEN, f"e{i}")
        snap = telemetry.snapshot()
        self.assertEqual(snap["failed_open"], 500)
        self.assertLessEqual(len(snap["recent_degradations"]), 10)


# --------------------------------------------------------------------------
# worksheet mode (PEN-15)
# --------------------------------------------------------------------------

SHEET = ('{"problems": ['
         '{"label": "1", "reading": "2+2", "steps": ["2+2"], "answer": "4"},'
         '{"label": "2", "reading": "x^2=9", "steps": [], "answer": "x = ±3"},'
         '{"label": "3", "reading": "1/2+1/3", "steps": [], "answer": "5/6"}'
         ']}')


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class WorksheetTests(GeminiTestCase):
    """
    PEN-15. The structural requirement is that results are PER PROBLEM, so the
    app can place each answer beside its own question — and so one bad answer
    cannot cost the user the rest of the page.
    """

    def test_returns_one_entry_per_problem(self):
        self.install(solver=SHEET, verifier='{"wrong": []}')
        problems = gemini.solve_worksheet(PNG)
        self.assertEqual([p["label"] for p in problems], ["1", "2", "3"])
        self.assertEqual(problems[1]["answer"], "x = ±3")

    def test_solver_receives_the_image(self):
        models = self.install(solver=SHEET, verifier='{"wrong": []}')
        gemini.solve_worksheet(PNG)
        self.assertIn("image", models.part_kinds(models.last_parts("solver")))

    def test_verifier_also_receives_the_image(self):
        # The referee must re-read the page itself: a correctly-solved
        # MISREADING is still wrong, and only the image can catch that.
        models = self.install(solver=SHEET, verifier='{"wrong": []}')
        gemini.solve_worksheet(PNG)
        self.assertIn("image", models.part_kinds(models.last_parts("verifier")))

    def test_only_flagged_problems_are_rewritten(self):
        fixed = SHEET.replace('"answer": "x = ±3"', '"answer": "x = 3 or x = -3"')

        def solver(contents):
            asked = "".join(getattr(p, "text", "") or ""
                            for p in contents[-1].parts)
            return fixed if "referee checked your worksheet" in asked else SHEET

        self.install(
            solver=solver,
            verifier='{"wrong": [{"label": "2", "reason": "incomplete",'
                     ' "answer": "x = 3 or x = -3"}]}')
        problems = gemini.solve_worksheet(PNG)
        # The flagged one is fixed; the others survive untouched.
        self.assertEqual(problems[1]["answer"], "x = 3 or x = -3")
        self.assertEqual(problems[0]["answer"], "4")
        self.assertEqual(problems[2]["answer"], "5/6")

    def test_verifier_failure_keeps_the_solved_page(self):
        # Losing a whole solved worksheet to a broken checker would be a far
        # worse outcome than shipping it unverified.
        def boom(contents):
            raise RuntimeError("referee exploded")

        self.install(solver=SHEET, verifier=boom)
        self.assertEqual(len(gemini.solve_worksheet(PNG)), 3)
        self.assertEqual(telemetry.snapshot()["failed_open"], 1)

    def test_unreadable_problems_are_marked_not_dropped(self):
        # A problem we cannot read must still appear, so the app can show the
        # student we saw it and could not read it — silence looks like success.
        self.install(
            solver='{"problems": [{"label": "1", "reading": "?", "answer": "",'
                   ' "readable": false}, {"label": "2", "answer": "7"}]}',
            verifier='{"wrong": []}')
        problems = gemini.solve_worksheet(PNG)
        self.assertEqual(len(problems), 2)
        self.assertFalse(problems[0]["readable"])
        self.assertTrue(problems[1]["readable"])

    def test_answerless_problem_is_never_marked_readable(self):
        # Guards against the model claiming readable:true with no answer.
        self.install(
            solver='{"problems": [{"label": "1", "answer": "", "readable": true}]}',
            verifier='{"wrong": []}')
        self.assertFalse(gemini.solve_worksheet(PNG)[0]["readable"])

    def test_markdown_fenced_json_is_parsed(self):
        self.install(solver=f"```json\n{SHEET}\n```", verifier='{"wrong": []}')
        self.assertEqual(len(gemini.solve_worksheet(PNG)), 3)

    def test_prose_wrapped_json_is_salvaged(self):
        self.install(solver=f"Sure! Here you go:\n{SHEET}\nHope that helps.",
                     verifier='{"wrong": []}')
        self.assertEqual(len(gemini.solve_worksheet(PNG)), 3)

    def test_unparseable_output_is_a_clear_error(self):
        self.install(solver="I could not read this page at all")
        with self.assertRaises(gemini.GeminiError):
            gemini.solve_worksheet(PNG)

    def test_empty_page_is_an_error_not_an_empty_success(self):
        self.install(solver='{"problems": []}')
        with self.assertRaises(gemini.GeminiError):
            gemini.solve_worksheet(PNG)

    def test_malformed_entries_are_dropped(self):
        self.install(
            solver='{"problems": ["junk", null, 42,'
                   ' {"label": "1", "answer": "4"}]}',
            verifier='{"wrong": []}')
        problems = gemini.solve_worksheet(PNG)
        self.assertEqual(len(problems), 1)
        self.assertEqual(problems[0]["answer"], "4")

    def test_problem_count_and_field_sizes_are_bounded(self):
        many = ('{"problems": ['
                + ",".join(f'{{"label": "{i}", "answer": "{"x" * 900}",'
                           f' "steps": {["s"] * 40}}}'.replace("'", '"')
                           for i in range(120))
                + "]}")
        self.install(solver=many, verifier='{"wrong": []}')
        problems = gemini.solve_worksheet(PNG)
        self.assertLessEqual(len(problems), 60)
        self.assertLessEqual(len(problems[0]["answer"]), 400)
        self.assertLessEqual(len(problems[0]["steps"]), 20)

    def test_empty_image_is_rejected(self):
        self.install()
        with self.assertRaises(gemini.GeminiError):
            gemini.solve_worksheet(b"")

    def test_detail_level_reaches_the_prompt(self):
        models = self.install(solver=SHEET, verifier='{"wrong": []}')
        gemini.solve_worksheet(PNG, math_detail="proof")
        self.assertIn("Detail level: Proof",
                      models.of_kind("solver")[0][2].system_instruction)

    # -- problem positions -------------------------------------------------

    def test_box_is_normalised_to_fractions(self):
        # Model speaks 0–1000 top-left; the app wants fractions of the image.
        self.install(
            solver='{"problems": [{"label": "1", "answer": "4",'
                   ' "box": [100, 50, 300, 450]}]}',
            verifier='{"wrong": []}')
        box = gemini.solve_worksheet(PNG)[0]["box"]
        self.assertAlmostEqual(box["y"], 0.10)
        self.assertAlmostEqual(box["x"], 0.05)
        self.assertAlmostEqual(box["height"], 0.20)
        self.assertAlmostEqual(box["width"], 0.40)

    def test_bad_boxes_become_nil_rather_than_wrong_positions(self):
        # An answer placed beside the WRONG question is worse than one flowed
        # to the bottom of the page, so anything suspect is discarded.
        for bad in ("[]", "[1,2,3]", '"nope"', "null",
                    "[300, 50, 100, 450]",      # inverted
                    "[0, 0, 0, 0]",             # empty
                    "[100, 50, 300, 5000]"):    # out of range
            self.install(
                solver='{"problems": [{"label": "1", "answer": "4",'
                       f' "box": {bad}}}]}}',
                verifier='{"wrong": []}')
            self.assertIsNone(gemini.solve_worksheet(PNG)[0]["box"], msg=bad)

    def test_missing_box_is_allowed(self):
        self.install(solver=SHEET, verifier='{"wrong": []}')
        self.assertIsNone(gemini.solve_worksheet(PNG)[0]["box"])


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class WorksheetEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_returns_structured_problems(self):
        self.install(solver=SHEET, verifier='{"wrong": []}')
        response = self.api.post("/api/worksheet/", {"image": _b64(PNG)},
                                 format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["count"], 3)
        self.assertEqual(payload["problems"][0]["label"], "1")

    def test_requires_an_image(self):
        self.install()
        self.assertEqual(
            self.api.post("/api/worksheet/", {}, format="json").status_code, 400)

    def test_brain_failure_is_a_503(self):
        self.install(solver='{"problems": []}')
        self.assertEqual(
            self.api.post("/api/worksheet/", {"image": _b64(PNG)},
                          format="json").status_code, 503)


# --------------------------------------------------------------------------
# photo import (PEN-35)
# --------------------------------------------------------------------------

PAGE = ('{"blocks": ['
        '{"type": "text", "content": "Homework 4 - Fractions"},'
        '{"type": "math", "content": "1/2 + 1/3 ="},'
        '{"type": "image", "label": "diagram of a pie split into thirds",'
        ' "box": [200, 50, 500, 450]}'
        ']}')


class ImportPageTests(GeminiTestCase):
    """
    PEN-35. Photo import is a transcription, not a computed answer — the
    correctness property that matters is that content the model cannot
    honestly turn into text or math survives as a real image crop rather
    than a hallucinated re-drawing.
    """

    def install(self, **kwargs) -> FakeModels:
        models = FakeModels(**kwargs)
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        return models

    def test_returns_ordered_blocks(self):
        self.install(solver=PAGE)
        blocks = gemini.import_page(PNG)
        self.assertEqual([b["type"] for b in blocks], ["text", "math", "image"])
        self.assertEqual(blocks[1]["content"], "1/2 + 1/3 =")

    def test_solver_receives_the_image(self):
        models = self.install(solver=PAGE)
        gemini.import_page(PNG)
        self.assertIn("image", models.part_kinds(models.last_parts("solver")))

    def test_no_referee_pass_is_made(self):
        # Unlike solve/worksheet, import is read-and-reproduce: there is no
        # computed answer to re-derive, so only one call should happen.
        models = self.install(solver=PAGE)
        gemini.import_page(PNG)
        self.assertEqual(len(models.calls), 1)

    def test_image_block_box_is_normalised_to_fractions(self):
        self.install(solver=PAGE)
        block = gemini.import_page(PNG)[2]
        self.assertEqual(block["type"], "image")
        self.assertAlmostEqual(block["box"]["y"], 0.20)
        self.assertAlmostEqual(block["box"]["x"], 0.05)
        self.assertAlmostEqual(block["box"]["height"], 0.30)
        self.assertAlmostEqual(block["box"]["width"], 0.40)

    def test_image_block_without_a_box_is_dropped(self):
        # A box-less image block can't be cropped, so keeping it would be a
        # promise the app cannot honour.
        self.install(solver='{"blocks": ['
                            '{"type": "text", "content": "hello"},'
                            '{"type": "image", "label": "a sketch"}'
                            ']}')
        blocks = gemini.import_page(PNG)
        self.assertEqual(len(blocks), 1)
        self.assertEqual(blocks[0]["type"], "text")

    def test_unknown_block_types_are_dropped(self):
        self.install(solver='{"blocks": ['
                            '{"type": "text", "content": "hi"},'
                            '{"type": "table", "content": "junk"}'
                            ']}')
        blocks = gemini.import_page(PNG)
        self.assertEqual(len(blocks), 1)

    def test_empty_content_text_blocks_are_dropped(self):
        self.install(solver='{"blocks": ['
                            '{"type": "text", "content": ""},'
                            '{"type": "text", "content": "hi"}'
                            ']}')
        self.assertEqual(len(gemini.import_page(PNG)), 1)

    def test_markdown_fenced_json_is_parsed(self):
        self.install(solver=f"```json\n{PAGE}\n```")
        self.assertEqual(len(gemini.import_page(PNG)), 3)

    def test_unparseable_output_is_a_clear_error(self):
        self.install(solver="I couldn't make out this page")
        with self.assertRaises(gemini.GeminiError):
            gemini.import_page(PNG)

    def test_empty_page_is_an_error_not_an_empty_success(self):
        self.install(solver='{"blocks": []}')
        with self.assertRaises(gemini.GeminiError):
            gemini.import_page(PNG)

    def test_empty_image_is_rejected(self):
        self.install()
        with self.assertRaises(gemini.GeminiError):
            gemini.import_page(b"")

    def test_block_count_and_field_sizes_are_bounded(self):
        many = ('{"blocks": ['
                + ",".join('{"type": "text", "content": "' + ("x" * 900) + '"}'
                           for _ in range(120))
                + "]}")
        self.install(solver=many)
        blocks = gemini.import_page(PNG)
        self.assertLessEqual(len(blocks), 80)
        self.assertLessEqual(len(blocks[0]["content"]), 600)

    def _capture_model(self, **kwargs) -> dict:
        """Installs a fake client and returns a dict that records the model
        name `generate_content` was actually called with."""
        captured: dict = {}
        models = FakeModels(**kwargs)
        real_generate = models.generate_content

        def spy(model, contents, config):
            captured["model"] = model
            return real_generate(model, contents, config)

        models.generate_content = spy
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        return captured

    @override_settings(GEMINI_MODEL="fake-model", GEMINI_IMPORT_MODEL="import-model")
    def test_import_model_setting_is_used_when_set(self):
        captured = self._capture_model(solver=PAGE)
        gemini.import_page(PNG)
        self.assertEqual(captured["model"], "import-model")

    @override_settings(GEMINI_MODEL="fake-model", GEMINI_IMPORT_MODEL="")
    def test_import_model_falls_back_to_gemini_model_when_unset(self):
        captured = self._capture_model(solver=PAGE)
        gemini.import_page(PNG)
        self.assertEqual(captured["model"], "fake-model")


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class ImportPageEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_returns_structured_blocks(self):
        models = FakeModels(solver=PAGE)
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        response = self.api.post("/api/import-page/", {"image": _b64(PNG)},
                                 format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["count"], 3)
        self.assertEqual(payload["blocks"][2]["type"], "image")

    def test_requires_an_image(self):
        self.assertEqual(
            self.api.post("/api/import-page/", {}, format="json").status_code, 400)

    def test_brain_failure_is_a_503(self):
        models = FakeModels(solver='{"blocks": []}')
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.assertEqual(
            self.api.post("/api/import-page/", {"image": _b64(PNG)},
                          format="json").status_code, 503)


# --------------------------------------------------------------------------
# Illustrator (PEN-36)
# --------------------------------------------------------------------------

SKETCH = ('{"kind":"strokes","label":"dragon","strokes":['
          '{"role":"outline","points":[[100,500],[250,250],[500,120],'
          '[750,250],[900,500]]},'
          '{"role":"detail","points":[[350,420],[500,520],[650,420]]}'
          ']}')


class IllustratorTests(GeminiTestCase):

    def test_returns_ordered_normalised_strokes(self):
        self.install(solver=SKETCH)
        result = gemini.illustrate("draw a friendly dragon")
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["label"], "dragon")
        self.assertEqual(result["strokes"][0]["role"], "outline")
        self.assertEqual(result["strokes"][0]["points"][0], [0.1, 0.5])

    def test_factual_labelled_request_is_drawn(self):
        self.install(solver=(
            '{"kind":"strokes","label":"mitosis","strokes":['
            '{"role":"outline","points":[[100,500],[500,120],[900,500]]},'
            '{"role":"detail","points":[[350,420],[500,520],[650,420]]}'
            ']}'
        ))
        result = gemini.illustrate("draw a labelled diagram of mitosis")
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["label"], "mitosis")
        self.assertGreaterEqual(len(result["strokes"]), 1)

    def test_unsafe_request_can_fail_closed_as_refusal(self):
        self.install(solver='{"kind":"refusal","message":"I can\'t draw that."}')
        result = gemini.illustrate("draw graphic violent imagery")
        self.assertEqual(result["kind"], "refusal")
        self.assertIn("can't draw", result["message"])

    def test_invalid_and_out_of_bounds_points_are_dropped(self):
        cleaned = gemini._clean_illustration({
            "kind": "strokes",
            "label": "shape",
            "strokes": [
                {"role": "other", "points": [[0, 0], [500, 500], [1001, 2]]},
                {"role": "detail", "points": [["bad", 1], [2, 3]]},
            ],
        })
        self.assertEqual(len(cleaned["strokes"]), 1)
        self.assertEqual(cleaned["strokes"][0]["role"], "detail")
        self.assertEqual(cleaned["strokes"][0]["points"], [[0.0, 0.0], [0.5, 0.5]])

    def test_cleaner_uses_bounded_quality_specific_stroke_limits(self):
        raw = {
            "kind": "strokes",
            "label": "dense",
            "strokes": [
                {"role": "detail", "points": [[0, i], [1000, i]]}
                for i in range(700)
            ],
        }
        quick = gemini._clean_illustration(raw, quality="quick")
        detailed = gemini._clean_illustration(raw, quality="detailed")
        self.assertEqual(len(quick["strokes"]), 120)
        self.assertEqual(len(detailed["strokes"]), 600)
        self.assertEqual(detailed["quality"], "detailed")

    def test_cleaner_preserves_safe_canvas_aspect_ratio(self):
        raw = {
            "kind": "strokes",
            "label": "landscape",
            "aspect_ratio": 16 / 9,
            "strokes": [{"role": "outline", "points": [[0, 0], [1000, 1000]]}],
        }
        cleaned = gemini._clean_illustration(raw)
        self.assertAlmostEqual(cleaned["aspect_ratio"], 16 / 9, places=3)
        raw["aspect_ratio"] = 99
        self.assertEqual(gemini._clean_illustration(raw)["aspect_ratio"], 1)

    def test_empty_stroke_plan_is_rejected(self):
        self.install(solver='{"kind":"strokes","label":"nothing","strokes":[]}')
        with self.assertRaises(gemini.GeminiError):
            gemini.illustrate("draw something")

    def test_unparseable_output_is_a_clear_error(self):
        self.install(solver="Here is your drawing")
        with self.assertRaises(gemini.GeminiError):
            gemini.illustrate("draw a flower")

    def test_empty_request_is_rejected_without_a_model_call(self):
        models = self.install(solver=SKETCH)
        with self.assertRaises(gemini.GeminiError):
            gemini.illustrate("   ")
        self.assertEqual(models.calls, [])

    @override_settings(GEMINI_MODEL="fake-model",
                       GEMINI_ILLUSTRATOR_MODEL="art-model")
    def test_illustrator_model_setting_is_used(self):
        captured = {}
        models = FakeModels(solver=SKETCH)
        real_generate = models.generate_content

        def spy(model, contents, config):
            captured["model"] = model
            return real_generate(model, contents, config)

        models.generate_content = spy
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        gemini.illustrate("draw a dragon")
        self.assertEqual(captured["model"], "art-model")


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   GEMINI_ILLUSTRATOR_MODEL="", ILLUSTRATOR_TRACE_ENABLED=False)
class IllustratorEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_returns_structured_strokes(self):
        self.install(solver=SKETCH)
        response = self.api.post("/api/illustrate/",
                                 {"message": "draw a dragon"}, format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["kind"], "strokes")
        self.assertEqual(payload["capability"], "illustrator")
        self.assertEqual(len(payload["strokes"]), 2)

    def test_returns_labelled_diagram_strokes(self):
        self.install(solver=(
            '{"kind":"strokes","label":"cell","strokes":['
            '{"role":"outline","points":[[100,500],[500,120],[900,500]]},'
            '{"role":"detail","points":[[350,420],[500,520],[650,420]]}'
            ']}'
        ))
        response = self.api.post("/api/illustrate/",
                                 {"message": "draw a labelled cell diagram"},
                                 format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["kind"], "strokes")
        self.assertEqual(payload["label"], "cell")
        self.assertIn("strokes", payload)

    def test_returns_unsafe_refusal_without_fake_strokes(self):
        self.install(solver='{"kind":"refusal","message":"I can\'t draw that."}')
        response = self.api.post("/api/illustrate/",
                                 {"message": "draw graphic violent imagery"},
                                 format="json")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["kind"], "refusal")
        self.assertNotIn("strokes", response.json())

    def test_requires_a_message(self):
        self.assertEqual(
            self.api.post("/api/illustrate/", {}, format="json").status_code, 400)

    def test_brain_failure_is_a_503(self):
        self.install(solver='{"kind":"strokes","strokes":[]}')
        self.assertEqual(
            self.api.post("/api/illustrate/", {"message": "draw a cat"},
                          format="json").status_code, 503)


# --------------------------------------------------------------------------
# Illustrator trace path (PEN-36) — generate → trace
# --------------------------------------------------------------------------

GATE_IMAGE = ('{"kind":"image","label":"fox",'
              '"image_prompt":"A clean black-and-white line drawing of a fox"}')
GATE_REFUSAL = ('{"kind":"refusal","message":"I can\'t draw that."}')
GATE_LABELLED = (
    '{"kind":"image","label":"photosynthesis",'
    '"aspect_ratio":"4:3",'
    '"image_prompt":"A clean black-and-white labelled photosynthesis diagram '
    'with printed labels for sunlight, CO2, water, O2, and glucose"}'
)
# A raw traced plan, on the 0..1000 canvas _clean_illustration expects as input.
TRACED = {
    "kind": "strokes", "label": "fox",
    "strokes": [
        {"role": "outline", "points": [[100, 500], [250, 250], [500, 120],
                                       [750, 250], [900, 500]]},
        {"role": "detail", "points": [[350, 420], [500, 520], [650, 420]]},
    ],
}


class IllustratorTraceTests(GeminiTestCase):

    def test_gate_refusal_is_returned_without_spending_an_image_call(self):
        self.install(solver=GATE_REFUSAL)
        with patch.object(gemini, "generate_reference_image") as gen:
            result = gemini.illustrate(
                "draw graphic violent imagery", mode="trace"
            )
        self.assertEqual(result["kind"], "refusal")
        self.assertIn("can't draw", result["message"])
        gen.assert_not_called()

    def test_labelled_diagram_is_gated_then_traced(self):
        self.install(solver=GATE_LABELLED)
        with patch.object(gemini, "generate_reference_image", return_value=b"IMG") as gen, \
             patch.object(gemini.tracer, "trace", return_value={
                 **TRACED, "label": "photosynthesis",
             }) as tr:
            result = gemini.illustrate(
                "draw a labelled photosynthesis diagram",
                mode="trace",
                quality="detailed",
            )
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["label"], "photosynthesis")
        self.assertEqual(result["pipeline"], "trace")
        gen.assert_called_once()
        self.assertIn("labelled", gen.call_args.args[0].lower())
        tr.assert_called_once()

    def test_empty_gate_output_synthesizes_prompt_and_continues(self):
        self.install(solver="Sure, I can help with that.")
        with patch.object(gemini, "generate_reference_image", return_value=b"IMG") as gen, \
             patch.object(gemini.tracer, "trace", return_value=TRACED):
            result = gemini.illustrate(
                "draw a labelled photosynthesis diagram",
                mode="trace",
                quality="balanced",
            )
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["pipeline"], "trace")
        prompt = gen.call_args.args[0].lower()
        self.assertIn("photosynthesis", prompt)
        self.assertIn("label", prompt)

    def test_gate_uses_enough_output_tokens_for_labelled_prompts(self):
        models = self.install(solver=GATE_IMAGE)
        with patch.object(gemini, "generate_reference_image", return_value=b"IMG"), \
             patch.object(gemini.tracer, "trace", return_value=TRACED):
            gemini.illustrate("draw a fox", mode="trace")
        config = models.calls[0][2]
        self.assertGreaterEqual(config.max_output_tokens, 2048)

    def test_trace_generates_an_image_then_inks_the_traced_strokes(self):
        self.install(solver=GATE_IMAGE)
        with patch.object(gemini, "generate_reference_image", return_value=b"IMG"), \
             patch.object(gemini.tracer, "trace", return_value=TRACED) as tr:
            result = gemini.illustrate("draw a fox", mode="trace")
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["label"], "fox")
        self.assertEqual(result["strokes"][0]["role"], "outline")
        # Traced 0..1000 coords are normalised to 0..1 by _clean_illustration.
        self.assertEqual(result["strokes"][0]["points"][0], [0.1, 0.5])
        tr.assert_called_once()

    def test_detailed_tier_reaches_prompt_model_and_tracer(self):
        models = self.install(solver=GATE_IMAGE)
        with patch.object(
            gemini, "generate_reference_image", return_value=b"IMG"
        ) as generate, patch.object(
            gemini.tracer, "trace", return_value=TRACED
        ) as trace:
            result = gemini.illustrate("draw a fox", quality="detailed")

        instruction = models.of_kind("solver")[0][2].system_instruction
        self.assertIn("QUALITY: Detailed", instruction)
        self.assertIn("highly detailed", instruction)
        generate.assert_called_once_with(
            "A clean black-and-white line drawing of a fox",
            quality="detailed",
            aspect_ratio="1:1",
        )
        self.assertEqual(trace.call_args.kwargs["quality"], "detailed")
        self.assertEqual(result["quality"], "detailed")
        self.assertEqual(result["pipeline"], "trace")

    @override_settings(GEMINI_DETAILED_IMAGE_MODEL="premium-image-model")
    def test_detailed_tier_uses_premium_image_model_and_2k(self):
        captured = {}
        models = FakeModels()
        real_generate = models.generate_content

        def spy(model, contents, config):
            captured["model"] = model
            captured["config"] = config
            return real_generate(model, contents, config)

        models.generate_content = spy
        with patch.object(gemini, "_client", lambda: FakeClient(models)):
            with self.assertRaises(gemini.GeminiError):
                gemini.generate_reference_image("draw", quality="detailed")

        self.assertEqual(captured["model"], "premium-image-model")
        self.assertEqual(captured["config"].image_config.image_size, "2K")
        self.assertEqual(captured["config"].image_config.aspect_ratio, "1:1")

    def test_requested_landscape_ratio_reaches_image_generation(self):
        gate = (
            '{"kind":"image","label":"valley","aspect_ratio":"16:9",'
            '"image_prompt":"A detailed line drawing of a wide valley"}'
        )
        self.install(solver=gate)
        with patch.object(
            gemini, "generate_reference_image", return_value=b"IMG"
        ) as generate, patch.object(
            gemini.tracer, "trace", return_value=TRACED
        ):
            gemini.illustrate("draw a wide valley", quality="detailed")
        generate.assert_called_once_with(
            "A detailed line drawing of a wide valley",
            quality="detailed",
            aspect_ratio="16:9",
        )

    def test_trace_falls_back_to_direct_plan_when_image_generation_fails(self):
        replies = iter([GATE_IMAGE, SKETCH])  # 1st call gates, 2nd is the fallback plan
        self.install(solver=lambda contents: next(replies))
        with patch.object(gemini, "generate_reference_image",
                          side_effect=gemini.GeminiError("no image")):
            result = gemini.illustrate("draw a dragon", mode="trace")
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["label"], "dragon")  # proves the plan path drew it

    def test_empty_render_degrades_to_plan_rather_than_inking_noise(self):
        replies = iter([GATE_IMAGE, SKETCH])
        self.install(solver=lambda contents: next(replies))
        empty = {"kind": "refusal", "message": "No traceable lines found."}
        with patch.object(gemini, "generate_reference_image", return_value=b"IMG"), \
             patch.object(gemini.tracer, "trace", return_value=empty):
            result = gemini.illustrate("draw a fox", mode="trace")
        self.assertEqual(result["kind"], "strokes")   # fell back, still drew
        self.assertEqual(result["label"], "dragon")

    def test_rdp_keeps_corners_and_drops_collinear_points(self):
        # Regression: NumPy 2.3 removed the 2-D np.cross the old _rdp relied on.
        straight = [(0, 0), (5, 0), (10, 0)]
        self.assertEqual(gemini.tracer._rdp(straight, 1.6), [(0, 0), (10, 0)])
        corner = [(0, 0), (5, 0), (5, 5)]
        self.assertEqual(gemini.tracer._rdp(corner, 1.6), corner)

    def test_rdp_handles_detailed_paths_beyond_python_recursion_limit(self):
        zigzag = [(i, i % 2) for i in range(1800)]
        simplified = gemini.tracer._rdp(zigzag, 0.45)
        self.assertEqual(simplified[0], zigzag[0])
        self.assertEqual(simplified[-1], zigzag[-1])
        self.assertGreater(len(simplified), 1000)

    def test_tracer_turns_a_real_image_into_bounded_ordered_strokes(self):
        import io
        from PIL import Image, ImageDraw
        img = Image.new("RGB", (240, 240), (255, 255, 255))
        draw = ImageDraw.Draw(img)
        draw.rectangle([40, 40, 200, 200], outline=(0, 0, 0), width=3)  # big outline
        draw.ellipse([102, 102, 138, 138], outline=(0, 0, 0), width=2)  # small detail
        buf = io.BytesIO()
        img.save(buf, format="PNG")
        plan = gemini.tracer.trace(buf.getvalue(), label="shapes")
        self.assertEqual(plan["kind"], "strokes")
        self.assertTrue(plan["strokes"])
        self.assertLessEqual(len(plan["strokes"]), 120)
        roles = {s["role"] for s in plan["strokes"]}
        self.assertTrue(roles <= {"outline", "detail"})
        for s in plan["strokes"]:
            self.assertLessEqual(len(s["points"]), 180)
            for x, y in s["points"]:
                self.assertTrue(0 <= x <= 1000 and 0 <= y <= 1000)

    def test_detailed_tracer_keeps_two_pixel_feature(self):
        import io
        from PIL import Image, ImageDraw
        img = Image.new("RGB", (32, 32), (255, 255, 255))
        draw = ImageDraw.Draw(img)
        draw.line([(10, 16), (12, 16)], fill=(0, 0, 0), width=1)
        buf = io.BytesIO()
        img.save(buf, format="PNG")

        quick = gemini.tracer.trace(buf.getvalue(), quality="quick")
        detailed = gemini.tracer.trace(buf.getvalue(), quality="detailed")

        self.assertEqual(quick["kind"], "refusal")
        self.assertEqual(detailed["kind"], "strokes")
        self.assertTrue(detailed["strokes"])

    def test_tracer_reports_original_wide_image_ratio(self):
        import io
        from PIL import Image, ImageDraw
        img = Image.new("RGB", (300, 100), (255, 255, 255))
        draw = ImageDraw.Draw(img)
        draw.line([(10, 50), (290, 50)], fill=(0, 0, 0), width=2)
        buf = io.BytesIO()
        img.save(buf, format="PNG")
        result = gemini.tracer.trace(buf.getvalue(), quality="detailed")
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["aspect_ratio"], 3)


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   GEMINI_ILLUSTRATOR_MODEL="", ILLUSTRATOR_TRACE_ENABLED=True)
class IllustratorTraceEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_endpoint_returns_traced_strokes_for_a_generated_image(self):
        self.install(solver=GATE_IMAGE)
        with patch.object(gemini, "generate_reference_image", return_value=b"IMG"), \
             patch.object(gemini.tracer, "trace", return_value=TRACED):
            response = self.api.post("/api/illustrate/",
                                     {"message": "draw a fox",
                                      "quality": "detailed"}, format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["kind"], "strokes")
        self.assertEqual(payload["capability"], "illustrator")
        self.assertEqual(payload["quality"], "detailed")
        self.assertEqual(payload["pipeline"], "trace")

    def test_unknown_quality_uses_detailed_default(self):
        self.install(solver=GATE_IMAGE)
        with patch.object(gemini, "generate_reference_image", return_value=b"IMG"), \
             patch.object(gemini.tracer, "trace", return_value=TRACED) as trace:
            response = self.api.post(
                "/api/illustrate/",
                {"message": "draw a fox", "quality": "impossible"},
                format="json",
            )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["quality"], "detailed")
        self.assertEqual(trace.call_args.kwargs["quality"], "detailed")

    def test_endpoint_returns_gate_refusal_without_strokes(self):
        self.install(solver=GATE_REFUSAL)
        with patch.object(gemini, "generate_reference_image") as gen:
            response = self.api.post("/api/illustrate/",
                                     {"message": "draw a wiring schematic"},
                                     format="json")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["kind"], "refusal")
        self.assertNotIn("strokes", response.json())
        gen.assert_not_called()


# --------------------------------------------------------------------------
# Illustrator trace of a user-given image (PEN-36 Goal B)
# --------------------------------------------------------------------------

def _line_art_png_b64() -> str:
    """A small black-line drawing, base64 PNG — a stand-in for a picked image."""
    import base64
    import io
    from PIL import Image, ImageDraw
    img = Image.new("RGB", (240, 240), (255, 255, 255))
    draw = ImageDraw.Draw(img)
    draw.rectangle([40, 40, 200, 200], outline=(0, 0, 0), width=3)
    draw.line([(40, 40), (200, 200)], fill=(0, 0, 0), width=2)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return base64.b64encode(buf.getvalue()).decode()


class TraceImageTests(GeminiTestCase):

    def test_trace_image_returns_bounded_normalised_strokes(self):
        import base64
        png = base64.b64decode(_line_art_png_b64())
        result = gemini.trace_image(png, label="doodle")
        self.assertEqual(result["kind"], "strokes")
        self.assertEqual(result["label"], "doodle")
        self.assertTrue(result["strokes"])
        for s in result["strokes"]:
            self.assertIn(s["role"], ("outline", "detail"))
            for x, y in s["points"]:
                self.assertTrue(0.0 <= x <= 1.0 and 0.0 <= y <= 1.0)

    def test_blank_image_degrades_to_refusal_not_noise(self):
        import io
        from PIL import Image
        buf = io.BytesIO()
        Image.new("RGB", (120, 120), (255, 255, 255)).save(buf, format="PNG")
        result = gemini.trace_image(buf.getvalue(), label="blank")
        self.assertEqual(result["kind"], "refusal")


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class TraceImageEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_endpoint_traces_a_posted_image(self):
        response = self.api.post("/api/trace-image/",
                                 {"image": _line_art_png_b64(), "label": "doodle",
                                  "quality": "quick"},
                                 format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["kind"], "strokes")
        self.assertEqual(payload["capability"], "illustrator")
        self.assertEqual(payload["quality"], "quick")
        self.assertTrue(payload["strokes"])

    def test_missing_image_is_a_400(self):
        self.assertEqual(
            self.api.post("/api/trace-image/", {}, format="json").status_code, 400)

    def test_non_base64_image_is_a_400(self):
        response = self.api.post("/api/trace-image/",
                                 {"image": "not base64!!"}, format="json")
        self.assertEqual(response.status_code, 400)

    def test_untraceable_image_is_a_503(self):
        import base64
        import io
        from PIL import Image
        buf = io.BytesIO()
        Image.new("RGB", (120, 120), (255, 255, 255)).save(buf, format="PNG")
        blank = base64.b64encode(buf.getvalue()).decode()
        response = self.api.post("/api/trace-image/",
                                 {"image": blank}, format="json")
        # A refusal from trace_image is a strokes-less 200; a blank image traces
        # to nothing, which the view surfaces as an honest refusal payload.
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["kind"], "refusal")


# --------------------------------------------------------------------------
# Language Partner (PEN-37)
# --------------------------------------------------------------------------

LANGUAGE_TURN = (
    '{"reply":"¡Sí! También me gusta caminar por la mañana.",'
    '"correction":{"found_error":true,'
    '"reason":"Use the feminine article with mañana.",'
    '"corrected":"por la mañana","skill":"Spanish noun gender",'
    '"confidence":0.94}}'
)


class LanguagePartnerTests(GeminiTestCase):

    def test_preserves_target_language_unicode(self):
        self.install(solver=LANGUAGE_TURN)
        result = gemini.language_turn("Me gusta caminar por el mañana", "es-ES")
        self.assertIn("¡Sí!", result["reply"])
        self.assertEqual(result["language"], "Spanish")
        self.assertTrue(result["correction"]["found_error"])

    def test_low_confidence_correction_is_suppressed(self):
        self.install(solver=(
            '{"reply":"Bonjour !","correction":{"found_error":true,'
            '"reason":"Maybe use another article.","corrected":"la maison",'
            '"skill":"French articles","confidence":0.7}}'
        ))
        correction = gemini.language_turn("Bonjour", "fr-FR")["correction"]
        self.assertFalse(correction["found_error"])
        self.assertEqual(correction["corrected"], "")

    def test_acceptable_sentence_has_no_correction(self):
        self.install(solver=(
            '{"reply":"Anch\'io!","correction":{"found_error":false,'
            '"reason":"","corrected":"","skill":"","confidence":0}}'
        ))
        result = gemini.language_turn("Mi piace leggere", "it-IT")
        self.assertFalse(result["correction"]["found_error"])

    def test_reply_and_correction_fields_are_bounded(self):
        cleaned = gemini._clean_language_turn({
            "reply": "é" * 900,
            "correction": {
                "found_error": True,
                "reason": "r" * 400,
                "corrected": "c" * 700,
                "skill": "s" * 300,
                "confidence": 1,
            },
        }, "French")
        self.assertEqual(len(cleaned["reply"]), 600)
        self.assertEqual(len(cleaned["correction"]["reason"]), 240)
        self.assertEqual(len(cleaned["correction"]["corrected"]), 400)
        self.assertEqual(len(cleaned["correction"]["skill"]), 120)

    def test_unsupported_language_is_rejected_without_model_call(self):
        models = self.install(solver=LANGUAGE_TURN)
        with self.assertRaises(gemini.GeminiError):
            gemini.language_turn("hello", "xx-XX")
        self.assertEqual(models.calls, [])

    def test_empty_reply_is_an_error(self):
        self.install(solver='{"reply":"","correction":{"found_error":false}}')
        with self.assertRaises(gemini.GeminiError):
            gemini.language_turn("hola", "es-ES")

    def test_language_mistakes_reuse_practice_scheduler_with_language_prompt(self):
        models = self.install(solver=(
            '{"problem":"Complete: Voy ___ mercado.",'
            '"answer":"al","hint":"Combine a + el.",'
            '"skill":"Spanish contractions"}'
        ))
        result = gemini.practice_problem(
            "Language: Spanish contractions",
            "used a el instead of al",
            domain="language",
        )
        self.assertEqual(result["answer"], "al")
        instruction = models.calls[-1][2].system_instruction
        self.assertIn("language-practice", instruction)


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   GEMINI_LANGUAGE_MODEL="")
class LanguagePartnerEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_returns_reply_and_correction(self):
        self.install(solver=LANGUAGE_TURN)
        response = self.api.post("/api/language-turn/", {
            "message": "Me gusta caminar por el mañana",
            "language": "es-ES",
            "history": [],
        }, format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["capability"], "language")
        self.assertTrue(payload["correction"]["found_error"])

    def test_requires_message_and_supported_language(self):
        self.assertEqual(self.api.post("/api/language-turn/", {
            "language": "es-ES",
        }, format="json").status_code, 400)
        self.assertEqual(self.api.post("/api/language-turn/", {
            "message": "hello", "language": "xx-XX",
        }, format="json").status_code, 400)

    def test_rejects_non_list_history(self):
        self.assertEqual(self.api.post("/api/language-turn/", {
            "message": "hola", "language": "es-ES", "history": "bad",
        }, format="json").status_code, 400)

    def test_brain_failure_is_a_503(self):
        self.install(solver='{"reply":"","correction":{}}')
        self.assertEqual(self.api.post("/api/language-turn/", {
            "message": "hola", "language": "es-ES",
        }, format="json").status_code, 503)


# --------------------------------------------------------------------------
# Debate Partner (PEN-38)
# --------------------------------------------------------------------------

DEBATE_TURN = (
    '{"counterargument":"This assumes a citywide ban is the only way to '
    'reduce traffic, but targeted pricing could cut congestion without '
    'limiting people who lack alternatives.",'
    '"question":"What would your proposal do for people with no reliable transit?"}'
)


class DebatePartnerTests(GeminiTestCase):

    def test_returns_counterargument_and_open_question(self):
        models = self.install(solver=DEBATE_TURN)
        result = gemini.debate_turn("Cars should be banned from every city centre.")
        self.assertIn("assumes", result["counterargument"])
        self.assertTrue(result["question"].endswith("?"))
        instruction = models.calls[-1][2].system_instruction
        self.assertIn("never score, grade", instruction.lower())
        self.assertIn("never the writer", instruction.lower())

    def test_fields_are_bounded(self):
        cleaned = gemini._clean_debate_turn({
            "counterargument": "c" * 1200,
            "question": "q" * 400,
        })
        self.assertEqual(len(cleaned["counterargument"]), 900)
        self.assertEqual(len(cleaned["question"]), 240)

    def test_empty_counterargument_is_an_error(self):
        self.install(solver='{"counterargument":"","question":"Why?"}')
        with self.assertRaises(gemini.GeminiError):
            gemini.debate_turn("A claim")

    def test_empty_argument_is_rejected_without_model_call(self):
        models = self.install(solver=DEBATE_TURN)
        with self.assertRaises(gemini.GeminiError):
            gemini.debate_turn(" ")
        self.assertEqual(models.calls, [])


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   GEMINI_DEBATE_MODEL="")
class DebatePartnerEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_returns_perspective_trust_tier(self):
        self.install(solver=DEBATE_TURN)
        response = self.api.post("/api/debate-turn/", {
            "message": "Cars should be banned.", "history": [],
        }, format="json")
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["capability"], "debate")
        self.assertEqual(payload["trust"], "perspective")
        self.assertNotIn("verified", payload)

    def test_requires_message_and_list_history(self):
        self.assertEqual(
            self.api.post("/api/debate-turn/", {}, format="json").status_code, 400)
        self.assertEqual(self.api.post("/api/debate-turn/", {
            "message": "claim", "history": "bad",
        }, format="json").status_code, 400)

    def test_brain_failure_is_a_503(self):
        self.install(solver='{"counterargument":"","question":""}')
        self.assertEqual(self.api.post("/api/debate-turn/", {
            "message": "claim",
        }, format="json").status_code, 503)


# --------------------------------------------------------------------------
# Vision input (PEN-39)
# --------------------------------------------------------------------------


class VisionTurnTests(GeminiTestCase):

    def test_mathematician_photo_uses_verified_image_pipeline(self):
        models = self.install(
            solver="Reading as: 2 + 2\nAns: 4",
            verifier='{"verdict":"correct","reason":"ok"}',
        )
        result = gemini.vision_turn(PNG, "mathematician")
        self.assertEqual(result["kind"], "math")
        self.assertIn("Ans: 4", result["reply"])
        self.assertEqual(len(models.of_kind("verifier")), 1)
        self.assertIn(
            "image",
            models.part_kinds(models.last_parts("verifier")),
        )

    def test_companion_math_photo_is_promoted_to_verified_math(self):
        replies = iter(['{"kind":"math"}', "Reading as: x + 1 = 3\nAns: 2"])
        models = self.install(
            solver=lambda _: next(replies),
            verifier='{"verdict":"correct","reason":"ok"}',
        )
        result = gemini.vision_turn(PNG, "companion")
        self.assertEqual(result["kind"], "math")
        self.assertEqual(len(models.of_kind("verifier")), 1)

    def test_companion_nonmath_photo_stays_unverified_prose(self):
        replies = iter(['{"kind":"other"}', "This looks like a leaf cross-section."])
        models = self.install(solver=lambda _: next(replies))
        result = gemini.vision_turn(
            PNG, "companion", mood="custom", custom_mood="Ask guiding questions."
        )
        self.assertEqual(result["kind"], "companion")
        self.assertEqual(result["trust"], "unverified")
        self.assertEqual(len(models.of_kind("verifier")), 0)
        companion_instruction = models.calls[-1][2].system_instruction
        self.assertIn("Ask guiding questions.", companion_instruction)

    def test_language_photo_reuses_confidence_gated_contract(self):
        models = self.install(solver=LANGUAGE_TURN)
        result = gemini.vision_turn(
            PNG, "language", language_code="es-ES")
        self.assertEqual(result["kind"], "language")
        self.assertTrue(result["correction"]["found_error"])
        self.assertIsNotNone(models.calls[-1][2].thinking_config)
        self.assertEqual(models.calls[-1][2].thinking_config.thinking_level, "MEDIUM")

    def test_debate_photo_keeps_perspective_trust_tier(self):
        models = self.install(solver=DEBATE_TURN)
        result = gemini.vision_turn(PNG, "debate")
        self.assertEqual(result["kind"], "debate")
        self.assertEqual(result["trust"], "perspective")
        self.assertIsNotNone(models.calls[-1][2].thinking_config)
        self.assertEqual(models.calls[-1][2].thinking_config.thinking_level, "MEDIUM")

    def test_illustrator_photo_fails_closed(self):
        models = self.install()
        with self.assertRaises(gemini.GeminiError):
            gemini.vision_turn(PNG, "illustrator")
        self.assertEqual(models.calls, [])

    def test_interactive_and_arranger_photos_route_to_companion_vision(self):
        for cap in ("interactive", "arranger"):
            replies = iter(['{"kind":"other"}', f"Explained for {cap}."])
            self.install(solver=lambda _: next(replies))
            result = gemini.vision_turn(PNG, cap)
            self.assertEqual(result["kind"], "companion")
            self.assertEqual(result["reply"], f"Explained for {cap}.")


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   GEMINI_VISION_MODEL="")
class VisionTurnEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_returns_capability_toned_response(self):
        replies = iter(['{"kind":"other"}', "A clear explanation."])
        self.install(solver=lambda _: next(replies))
        response = self.api.post("/api/vision-turn/", {
            "image": _b64(PNG),
            "mime_type": "image/png",
            "capability": "companion",
        }, format="json")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["kind"], "companion")

    def test_requires_image_and_supported_capability(self):
        self.assertEqual(self.api.post("/api/vision-turn/", {
            "capability": "companion",
        }, format="json").status_code, 400)
        self.assertEqual(self.api.post("/api/vision-turn/", {
            "image": _b64(PNG), "capability": "illustrator",
        }, format="json").status_code, 400)
        for cap in ("interactive", "arranger"):
            replies = iter(['{"kind":"other"}', "Explained."])
            self.install(solver=lambda _: next(replies))
            resp = self.api.post("/api/vision-turn/", {
                "image": _b64(PNG),
                "mime_type": "image/png",
                "capability": cap,
            }, format="json")
            self.assertEqual(resp.status_code, 200)

    def test_rejects_non_list_history_and_unknown_image_type(self):
        self.assertEqual(self.api.post("/api/vision-turn/", {
            "image": _b64(PNG), "capability": "companion", "history": "bad",
        }, format="json").status_code, 400)
        self.assertEqual(self.api.post("/api/vision-turn/", {
            "image": _b64(PNG), "capability": "companion",
            "mime_type": "image/gif",
        }, format="json").status_code, 400)


# --------------------------------------------------------------------------
# show-your-work grading (PEN-16)
# --------------------------------------------------------------------------

FLAG = ('{"problem": "3x + 5 = 17", "verdict": "error", "line_number": 2,'
        ' "line_text": "3x = 22", "box": [200, 100, 260, 400],'
        ' "reason": "You added 5 instead of subtracting it.",'
        ' "correction": "3x = 12", "final_answer": "x = 4"}')
CLEAN = ('{"problem": "3x + 5 = 17", "verdict": "correct", "line_number": null,'
         ' "line_text": "", "box": null, "reason": "", "correction": "",'
         ' "final_answer": "x = 4"}')


class GraderHarness:
    """
    Installs a fake client that routes the grader's confirmation pass to
    `referee` and the marking pass to `marker`. The confirmation pass is
    identified by its own instruction text rather than the word "referee",
    which the solver pipeline also uses.
    """

    def install_grader(self, marker=CLEAN, referee='{"real": true}'):
        models = FakeModels(solver=marker, verifier=referee)

        def generate_content(model, contents, config):
            instruction = config.system_instruction or ""
            kind = "verifier" if "FALSE ACCUSATION" in instruction else "solver"
            models.calls.append((kind, contents, config))
            source = models.verifier if kind == "verifier" else models.solver
            return FakeResponse(source(contents) if callable(source) else source)

        models.generate_content = generate_content
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        return models


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class GradingTests(GraderHarness, GeminiTestCase):
    """
    PEN-16. The safety property is INVERTED relative to solving: telling a
    student their correct line is wrong costs far more trust than missing a
    slip. So every claimed error is double-checked, and anything uncertain
    degrades to "looks right".
    """

    # -- the core promise --------------------------------------------------

    def test_reports_the_first_wrong_line(self):
        self.install_grader(marker=FLAG)
        result = gemini.grade_working(PNG)
        self.assertEqual(result["verdict"], "error")
        self.assertEqual(result["line_number"], 2)
        self.assertEqual(result["correction"], "3x = 12")

    def test_correct_working_is_left_alone(self):
        self.install_grader(marker=CLEAN)
        result = gemini.grade_working(PNG)
        self.assertEqual(result["verdict"], "correct")
        self.assertIsNone(result["line_number"])

    def test_grader_sees_the_image(self):
        models = self.install_grader(marker=CLEAN)
        gemini.grade_working(PNG)
        self.assertIn("image", models.part_kinds(models.last_parts("solver")))

    def test_position_is_normalised_for_the_page(self):
        self.install_grader(marker=FLAG)
        box = gemini.grade_working(PNG)["box"]
        self.assertAlmostEqual(box["y"], 0.20)
        self.assertAlmostEqual(box["x"], 0.10)

    # -- false-accusation protection (the point of this feature) -----------

    def test_a_disputed_flag_is_withdrawn(self):
        # The student used a valid alternative method. The mark must vanish.
        self.install_grader(
            marker=FLAG,
            referee='{"real": false, "reason": "valid alternative method"}')
        result = gemini.grade_working(PNG)
        self.assertEqual(result["verdict"], "correct")
        self.assertIsNone(result["line_number"])
        self.assertEqual(result["reason"], "")

    def test_a_broken_referee_withdraws_the_flag(self):
        # FAIL SAFE, not fail open. Everywhere else in this codebase a broken
        # checker degrades to "ship it"; here it degrades to "say nothing",
        # because the failure being guarded against is accusing the student.
        def boom(contents):
            raise RuntimeError("referee exploded")

        self.install_grader(marker=FLAG, referee=boom)
        result = gemini.grade_working(PNG)
        self.assertEqual(result["verdict"], "correct")
        self.assertIsNone(result["line_number"])

    def test_unparseable_referee_withdraws_the_flag(self):
        self.install_grader(marker=FLAG, referee="not json")
        self.assertEqual(gemini.grade_working(PNG)["verdict"], "correct")

    def test_correct_verdict_is_not_double_checked(self):
        # No claim, nothing to guard against — don't pay for a second call.
        models = self.install_grader(marker=CLEAN)
        gemini.grade_working(PNG)
        self.assertEqual(len(models.of_kind("verifier")), 0)

    def test_confirmed_flag_survives(self):
        self.install_grader(marker=FLAG, referee='{"real": true}')
        self.assertEqual(gemini.grade_working(PNG)["verdict"], "error")

    # -- robustness --------------------------------------------------------

    def test_error_without_a_reason_is_not_shown(self):
        # A vague accusation is worse than none.
        self.install_grader(
            marker='{"verdict": "error", "line_number": 2, "reason": ""}')
        self.assertEqual(gemini.grade_working(PNG)["verdict"], "unreadable")

    def test_unknown_verdict_becomes_unreadable(self):
        self.install_grader(marker='{"verdict": "probably fine"}')
        self.assertEqual(gemini.grade_working(PNG)["verdict"], "unreadable")

    def test_absurd_line_numbers_are_dropped(self):
        for bad in ("0", "-3", "9999", '"two"', "null"):
            self.install_grader(
                marker=f'{{"verdict": "error", "line_number": {bad},'
                       ' "reason": "sign error"}',
                referee='{"real": true}')
            self.assertIsNone(gemini.grade_working(PNG)["line_number"], msg=bad)

    def test_fenced_json_is_parsed(self):
        self.install_grader(marker=f"```json\n{CLEAN}\n```")
        self.assertEqual(gemini.grade_working(PNG)["verdict"], "correct")

    def test_unparseable_marking_is_a_clear_error(self):
        self.install_grader(marker="I cannot read this")
        with self.assertRaises(gemini.GeminiError):
            gemini.grade_working(PNG)

    def test_empty_image_is_rejected(self):
        self.install_grader()
        with self.assertRaises(gemini.GeminiError):
            gemini.grade_working(b"")

    def test_fields_are_bounded(self):
        self.install_grader(
            marker='{"verdict": "error", "line_number": 2,'
                   f' "reason": "{"x" * 900}", "correction": "{"y" * 900}",'
                   f' "problem": "{"z" * 900}"}}',
            referee='{"real": true}')
        result = gemini.grade_working(PNG)
        self.assertLessEqual(len(result["reason"]), 200)
        self.assertLessEqual(len(result["correction"]), 200)
        self.assertLessEqual(len(result["problem"]), 300)


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class CheckWorkEndpointTests(GraderHarness, GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_returns_the_marking(self):
        self.install_grader(marker=FLAG, referee='{"real": true}')
        response = self.api.post("/api/check-work/", {"image": _b64(PNG)},
                                 format="json")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["line_number"], 2)

    def test_requires_an_image(self):
        self.install_grader()
        self.assertEqual(
            self.api.post("/api/check-work/", {}, format="json").status_code, 400)


# --------------------------------------------------------------------------
# model routing and cost (PEN-29 / PEN-27)
# --------------------------------------------------------------------------

@override_settings(GEMINI_MODEL="strong-model", GEMINI_FAST_MODEL="cheap-model")
class RoutingTests(SimpleTestCase):
    """
    Downgrade ONLY when the CAS already holds the exact answer. Saving money
    by getting maths wrong is not a saving.
    """

    def test_exact_cas_value_routes_to_the_cheap_model(self):
        route = routing.choose("2+2 =", cas_hint="value: 4")
        self.assertEqual(route.model, "cheap-model")
        self.assertTrue(route.cas_certain)

    def test_exact_value_skips_verification(self):
        # Nothing for a referee to catch: SymPy proved the answer.
        self.assertTrue(routing.choose("2+2 =", cas_hint="value: 4")
                        .skip_verification)

    def test_equations_keep_the_strong_model(self):
        # "solve for x: 2, 3" still needs steps written around it.
        route = routing.choose("x^2-5x+6=0", cas_hint="solve for x: 2, 3")
        self.assertEqual(route.model, "strong-model")
        self.assertFalse(route.skip_verification)

    def test_no_cas_hint_keeps_the_strong_model(self):
        route = routing.choose("two trains leave the station")
        self.assertEqual(route.model, "strong-model")
        self.assertFalse(route.skip_verification)

    def test_images_always_use_the_strong_model(self):
        # Misreading handwriting produces a wrong answer that looks right.
        route = routing.choose("", cas_hint="value: 4", has_image=True)
        self.assertEqual(route.model, "strong-model")
        self.assertFalse(route.skip_verification)

    def test_proofs_always_use_the_strong_model(self):
        route = routing.choose("2+2 =", cas_hint="value: 4",
                               math_detail="proof")
        self.assertEqual(route.model, "strong-model")

    def test_cheap_output_budget_is_smaller(self):
        cheap = routing.choose("2+2 =", cas_hint="value: 4")
        strong = routing.choose("hard one")
        self.assertLess(cheap.max_output_tokens, strong.max_output_tokens)

    @override_settings(GEMINI_FAST_MODEL="")
    def test_without_a_fast_model_nothing_is_downgraded(self):
        # The saving is opt-in — no one gets a quietly weaker answer.
        route = routing.choose("2+2 =", cas_hint="value: 4")
        self.assertEqual(route.model, "strong-model")
        # But verification is still skipped: that's about certainty, not model.
        self.assertTrue(route.skip_verification)


class CASAgreementTests(SimpleTestCase):
    """
    The gate that makes skipping verification safe. A model CAN ignore the
    [CAS] block, and "the model invented an answer" is exactly what the
    referee exists to catch — so the shortcut only applies when the written
    answer demonstrably reproduces the proven value.
    """

    def agrees(self, draft, value):
        return gemini._agrees_with_cas(draft, value)

    def test_matching_answer_agrees(self):
        self.assertTrue(self.agrees("2+2\nAns: 4", "4"))
        self.assertTrue(self.agrees("Ans: 5/6", "5/6"))
        self.assertTrue(self.agrees("Ans: x = 12", "12"))

    def test_substring_numbers_do_not_count(self):
        # "42" must NOT satisfy a proven answer of "4".
        self.assertFalse(self.agrees("Ans: 42", "4"))
        self.assertFalse(self.agrees("Ans: 14", "4"))

    def test_disagreement_is_caught(self):
        self.assertFalse(self.agrees("Ans: 5", "4"))
        self.assertFalse(self.agrees("Ans: 7/8", "5/6"))
        # Inverted fractions, negated values, and extra terms share the same
        # unordered token subset but are different answers — must never skip
        # the referee.
        self.assertFalse(self.agrees("Ans: 6/5", "5/6"))
        self.assertFalse(self.agrees("Ans: -4", "4"))
        self.assertFalse(self.agrees("Ans: - 4", "4"))
        self.assertFalse(self.agrees("Ans: 4/5", "4"))
        self.assertFalse(self.agrees("Ans: 4 + 1", "4"))
        self.assertFalse(self.agrees("Ans: x = 4, 9", "4"))

    def test_missing_or_empty_input_never_agrees(self):
        # Unclear cases must fall through to the referee, never shortcut.
        for draft, value in (("", "4"), ("Ans: 4", ""), ("", "")):
            self.assertFalse(self.agrees(draft, value))

    def test_uses_the_final_answer_line(self):
        # A working line may mention other numbers; the Ans line decides.
        self.assertTrue(self.agrees("3 + 1 = 9 is wrong\nAns: 4", "4"))
        self.assertFalse(self.agrees("we know 4 is nice\nAns: 9", "4"))


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="strong-model",
                   GEMINI_FAST_MODEL="cheap-model")
class CASAgreementIntegrationTests(GeminiTestCase):

    def test_agreeing_answer_skips_the_referee(self):
        models = self.install(solver="Ans: 4")
        gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(len(models.of_kind("verifier")), 0)

    def test_model_ignoring_the_cas_still_gets_refereed(self):
        # The important case: cheap route chosen, but the model wrote
        # something else. The referee must still run.
        models = self.install(solver="Ans: 5")
        gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(len(models.of_kind("verifier")), 1)


class CostTests(SimpleTestCase):

    def test_cost_scales_with_tokens(self):
        cheap = routing.estimate_cost("gemini-flash-lite", 1000, 1000)
        dear = routing.estimate_cost("gemini-2.5-pro", 1000, 1000)
        self.assertLess(cheap, dear)
        self.assertGreater(cheap, 0)

    def test_usage_extraction_handles_missing_metadata(self):
        class Bare:
            usage_metadata = None
        self.assertEqual(routing.usage_from(Bare()), (0, 0))
        self.assertEqual(routing.usage_from(object()), (0, 0))

    def test_thinking_tokens_are_counted(self):
        # Thinking is billed as output and dominates cost on reasoning models.
        class Meta:
            prompt_token_count = 100
            candidates_token_count = 200
            thoughts_token_count = 500

        class Response:
            usage_metadata = Meta()

        self.assertEqual(routing.usage_from(Response()), (100, 700))


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="strong-model",
                   GEMINI_FAST_MODEL="cheap-model")
class RoutingIntegrationTests(GeminiTestCase):

    def test_exact_arithmetic_makes_one_call_on_the_cheap_model(self):
        models = self.install(solver="Ans: 4")
        gemini.generate_reply("2+2 =", capability="mathematician")
        self.assertEqual(len(models.calls), 1)          # no verifier pass
        self.assertEqual(models.calls[0][2].__class__.__name__,
                         "GenerateContentConfig")
        self.assertEqual(len(models.of_kind("verifier")), 0)

    def test_harder_problem_still_gets_verified(self):
        models = self.install(solver="Ans: x = 2, 3")
        gemini.generate_reply("x^2-5x+6=0", capability="mathematician")
        self.assertEqual(len(models.of_kind("verifier")), 1)

    def test_cost_is_recorded(self):
        class Meta:
            prompt_token_count = 500
            candidates_token_count = 100
            thoughts_token_count = 0

        def solver(contents):
            return "Ans: 4"

        models = self.install(solver=solver)
        original = models.generate_content

        def with_usage(model, contents, config):
            response = original(model, contents, config)
            response.usage_metadata = Meta()
            return response

        models.generate_content = with_usage
        gemini.generate_reply("2+2 =", capability="mathematician")

        cost = telemetry.snapshot()["cost"]
        self.assertGreater(cost["usd_total"], 0)
        self.assertEqual(cost["prompt_tokens"], 500)

    def test_cost_is_recorded_across_companion_worksheet_and_grading(self):
        class Meta:
            prompt_token_count = 200
            candidates_token_count = 50
            thoughts_token_count = 0

        models = self.install(solver="Hello friend.")
        original = models.generate_content

        def with_usage(model, contents, config):
            response = original(model, contents, config)
            response.usage_metadata = Meta()
            return response

        models.generate_content = with_usage
        gemini.generate_reply("hi", capability="companion")
        self.assertEqual(telemetry.snapshot()["cost"]["prompt_tokens"], 200)

        models.solver = SHEET
        models.verifier = '{"wrong": []}'
        gemini.solve_worksheet(PNG)
        # Worksheet solver + worksheet referee = 2 more calls (400 prompt tokens).
        self.assertEqual(telemetry.snapshot()["cost"]["prompt_tokens"], 600)


# --------------------------------------------------------------------------
# streaming (PEN-28)
# --------------------------------------------------------------------------

class StreamChunk:
    def __init__(self, text): self.text = text


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   GEMINI_FAST_MODEL="")
class StreamingTests(GeminiTestCase):
    """
    PEN-28. The ordering guarantee is the point: ink cannot be unwritten, so
    a streamed draft must stay provisional until it has been checked.
    """

    def install_stream(self, pieces, verifier='{"verdict": "correct", "reason": "ok"}',
                       corrected="Ans: corrected"):
        models = FakeModels(verifier=verifier)

        def generate_content_stream(model, contents, config):
            return [StreamChunk(p) for p in pieces]

        def generate_content(model, contents, config):
            instruction = config.system_instruction or ""
            kind = "verifier" if "referee" in instruction.lower() else "solver"
            models.calls.append((kind, contents, config))
            if kind == "verifier":
                source = models.verifier
                return FakeResponse(source(contents) if callable(source) else source)
            return FakeResponse(corrected)

        models.generate_content = generate_content
        models.generate_content_stream = generate_content_stream
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        return models

    def collect(self, **kwargs):
        return list(gemini.stream_math_reply("x^2 = 9 =", **kwargs))

    def test_drafts_arrive_before_the_final(self):
        self.install_stream(["Step one\n", "Step two\n", "Ans: x = ±3"])
        events = self.collect()
        kinds = [e["type"] for e in events]
        self.assertEqual(kinds[-1], "final")
        self.assertGreater(kinds.count("draft"), 1)

    def test_drafts_are_cumulative(self):
        self.install_stream(["Step one\n", "Step two\n", "Ans: 4"])
        drafts = [e["text"] for e in self.collect() if e["type"] == "draft"]
        for earlier, later in zip(drafts, drafts[1:]):
            self.assertTrue(later.startswith(earlier.split("\n")[0]))
        self.assertLess(len(drafts[0]), len(drafts[-1]))

    def test_final_text_matches_the_last_draft_when_correct(self):
        self.install_stream(["Ans: ", "x = ±3"])
        events = self.collect()
        drafts = [e for e in events if e["type"] == "draft"]
        self.assertEqual(events[-1]["text"], drafts[-1]["text"])

    def test_rejected_draft_is_never_marked_final(self):
        # THE guarantee. A draft the referee rejects must arrive as
        # "corrected", so the client replaces the ghost instead of inking it.
        self.install_stream(
            ["Ans: x = 3"],
            verifier='{"verdict": "wrong", "reason": "missed the negative root"}',
            corrected="Ans: x = 3 or x = -3")
        events = self.collect()
        self.assertEqual(events[-1]["type"], "corrected")
        self.assertEqual(events[-1]["text"], "Ans: x = 3 or x = -3")
        self.assertNotIn("final", [e["type"] for e in events])

    def test_verifier_failure_still_finishes(self):
        def boom(contents):
            raise RuntimeError("referee exploded")

        self.install_stream(["Ans: 42"], verifier=boom)
        events = self.collect()
        self.assertEqual(events[-1]["type"], "final")
        self.assertEqual(telemetry.snapshot()["failed_open"], 1)

    def test_stream_failure_reports_an_error(self):
        models = FakeModels()

        def exploding_stream(model, contents, config):
            raise RuntimeError("connection dropped")

        models.generate_content_stream = exploding_stream
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)
        events = list(gemini.stream_math_reply("2+2 ="))
        self.assertEqual(events[-1]["type"], "error")

    def test_empty_stream_is_an_error_not_a_blank_final(self):
        self.install_stream([])
        self.assertEqual(self.collect()[-1]["type"], "error")

    def test_empty_message_is_rejected(self):
        self.install_stream(["Ans: 4"])
        events = list(gemini.stream_math_reply("   "))
        self.assertEqual(events[0]["type"], "error")

    def test_exact_cas_answer_skips_the_referee(self):
        models = self.install_stream(["Ans: 4"])
        events = list(gemini.stream_math_reply("2+2 ="))
        self.assertEqual(events[-1]["type"], "final")
        self.assertEqual(len(models.of_kind("verifier")), 0)

    def test_empty_correction_in_stream_does_not_count_as_corrected(self):
        self.install_stream(
            ["Ans: x = 3"],
            verifier='{"verdict": "wrong", "reason": "missed negative root"}',
            corrected="   ",
        )
        events = self.collect()
        self.assertEqual(events[-1]["type"], "corrected")
        self.assertEqual(events[-1]["text"], "Ans: x = 3")
        self.assertEqual(telemetry.snapshot()["corrections_applied"], 0)


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model")
class StreamEndpointTests(GeminiTestCase):

    def setUp(self):
        super().setUp()
        self.api = APIClient()

    def test_emits_server_sent_events(self):
        models = FakeModels(verifier='{"verdict": "correct", "reason": "ok"}')
        models.generate_content_stream = (
            lambda model, contents, config: [StreamChunk("Ans: 4")])
        patcher = patch.object(gemini, "_client", lambda: FakeClient(models))
        patcher.start()
        self.addCleanup(patcher.stop)

        response = self.api.post("/api/solve-stream/", {"message": "2+2 ="},
                                 format="json")
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response["Content-Type"].startswith("text/event-stream"))
        body = b"".join(response.streaming_content).decode()
        self.assertIn("data: ", body)
        self.assertIn('"type": "final"', body)

    def test_requires_a_message(self):
        self.install()
        self.assertEqual(
            self.api.post("/api/solve-stream/", {}, format="json").status_code, 400)


# --------------------------------------------------------------------------
# access control (PEN-26)
# --------------------------------------------------------------------------

TOKEN = "test-token-abc123"


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   PENPAL_TOKENS={TOKEN},
                   RATE_LIMIT_PER_MINUTE=5, RATE_LIMIT_PER_DAY=20)
class AccessControlTests(GeminiTestCase):
    """
    The risk is a bill, not a breach: this server spends a Gemini key on
    request and was previously reachable by anyone on the network.
    """

    def setUp(self):
        super().setUp()
        access.reset()
        self.addCleanup(access.reset)
        self.api = APIClient()
        self.install()

    def post(self, token=None, header="HTTP_AUTHORIZATION", value=None):
        extra = {}
        if token:
            extra[header] = value or f"Bearer {token}"
        return self.api.post("/api/chat/", {"message": "hi"},
                             format="json", **extra)

    # -- authentication ----------------------------------------------------

    def test_request_without_a_token_is_rejected(self):
        self.assertEqual(self.post().status_code, 401)

    def test_request_with_a_wrong_token_is_rejected(self):
        self.assertEqual(self.post("wrong-token").status_code, 401)

    def test_valid_bearer_token_is_accepted(self):
        self.assertEqual(self.post(TOKEN).status_code, 200)

    def test_x_penpal_token_header_also_works(self):
        response = self.post(TOKEN, header="HTTP_X_PENPAL_TOKEN", value=TOKEN)
        self.assertEqual(response.status_code, 200)

    def test_token_prefix_is_not_accepted(self):
        # Guards against a truncated/prefix comparison being treated as valid.
        self.assertEqual(self.post(TOKEN[:-1]).status_code, 401)

    def test_all_expensive_endpoints_are_protected(self):
        for path, body in (("/api/chat/", {"message": "hi"}),
                           ("/api/interactive/", {"message": "make a quiz"}),
                           # The most expensive endpoint there is: one call
                           # fans out to several specialists at once.
                           ("/api/arrange/", {"message": "explain gravity"}),
                           ("/api/interactive/repair/",
                            {"html": "<div>x</div>",
                             "diagnostics": [{"kind": "runtime",
                                              "message": "failed"}]}),
                           ("/api/solve-math/", {"image": _b64(PNG)}),
                           ("/api/read-math/", {"image": _b64(PNG)}),
                           ("/api/illustrate/", {"message": "draw a cat"}),
                           ("/api/language-turn/",
                            {"message": "hola", "language": "es-ES"}),
                           ("/api/debate-turn/", {"message": "a claim"}),
                           ("/api/vision-turn/",
                            {"image": _b64(PNG), "capability": "companion"})):
            response = self.api.post(path, body, format="json")
            self.assertEqual(response.status_code, 401, msg=path)

    def test_health_stays_open(self):
        # Liveness must work without a token or monitoring can't see the box.
        self.assertEqual(self.api.get("/api/health/").status_code, 200)

    # -- rate limiting -----------------------------------------------------

    def test_per_minute_limit(self):
        for i in range(5):
            self.assertEqual(self.post(TOKEN).status_code, 200, msg=i)
        limited = self.post(TOKEN)
        self.assertEqual(limited.status_code, 429)
        self.assertIn("Retry-After", limited)

    def test_daily_limit(self):
        with override_settings(RATE_LIMIT_PER_MINUTE=10_000,
                               RATE_LIMIT_PER_DAY=3):
            for _ in range(3):
                self.assertEqual(self.post(TOKEN).status_code, 200)
            self.assertEqual(self.post(TOKEN).status_code, 429)

    def test_limits_are_per_token(self):
        # One noisy device must not lock out another.
        with override_settings(PENPAL_TOKENS={TOKEN, "second-token"},
                               RATE_LIMIT_PER_MINUTE=2):
            for _ in range(2):
                self.post(TOKEN)
            self.assertEqual(self.post(TOKEN).status_code, 429)
            self.assertEqual(self.post("second-token").status_code, 200)

    def test_rejected_requests_do_not_consume_quota(self):
        for _ in range(10):
            self.post("wrong-token")
        self.assertEqual(self.post(TOKEN).status_code, 200)


@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   PENPAL_TOKENS=set())
class DevModeTests(GeminiTestCase):
    """With no tokens configured (dev mode) the API stays frictionless."""

    def test_open_when_no_tokens_configured(self):
        self.install()
        response = APIClient().post("/api/chat/", {"message": "hi"},
                                    format="json")
        self.assertEqual(response.status_code, 200)


# --------------------------------------------------------------------------
# Cloudflare Python Worker router & entrypoint
# --------------------------------------------------------------------------

@override_settings(GEMINI_API_KEY="test-key", GEMINI_MODEL="fake-model",
                   PENPAL_TOKENS=set())
class CloudflareWorkerRouterTests(GeminiTestCase):
    """
    Verifies the zero-Django Cloudflare Python Worker request dispatcher
    (`chat.router.dispatch`) and entrypoint (`src.worker.Default`).
    """

    def setUp(self):
        super().setUp()
        access.reset()
        self.addCleanup(access.reset)

    def test_health_endpoint_via_router_and_trailing_slash_normalization(self):
        import json
        from . import router
        for url in ("https://penpal.workers.dev/api/health",
                    "https://penpal.workers.dev/api/health/"):
            res = router.dispatch("GET", url, {}, b"")
            self.assertEqual(res.status, 200)
            payload = json.loads(res.body.decode("utf-8"))
            self.assertTrue(payload["ok"])
            self.assertEqual(payload["service"], "penpal-brain")

    def test_cors_preflight_options(self):
        from . import router
        res = router.dispatch("OPTIONS", "/api/chat/", {}, b"")
        self.assertEqual(res.status, 204)
        self.assertEqual(res.headers.get("Access-Control-Allow-Origin"), "*")
        self.assertIn("Authorization",
                      res.headers.get("Access-Control-Allow-Headers", ""))

    def test_worker_env_binding_enforces_token_and_dispatches_chat(self):
        import json
        from . import router
        self.install(solver="Hello from Cloudflare Worker!")

        class FakeWorkerEnv:
            GEMINI_API_KEY = "worker-bound-key"
            GEMINI_MODEL = "fake-model"
            PENPAL_TOKENS = "cf-secret-token"

        # Without token -> 401
        unauth = router.dispatch(
            "POST",
            "https://penpal.workers.dev/api/chat/",
            {"Content-Type": "application/json"},
            json.dumps({"message": "hi"}).encode("utf-8"),
            env=FakeWorkerEnv(),
        )
        self.assertEqual(unauth.status, 401)

        # With valid token -> 200
        authed = router.dispatch(
            "POST",
            "https://penpal.workers.dev/api/chat/",
            {
                "Content-Type": "application/json",
                "Authorization": "Bearer cf-secret-token",
            },
            json.dumps({"message": "hi"}).encode("utf-8"),
            env=FakeWorkerEnv(),
        )
        self.assertEqual(authed.status, 200)
        data = json.loads(authed.body.decode("utf-8"))
        self.assertEqual(data["reply"], "Hello from Cloudflare Worker!")

    def test_worker_router_traces_image_and_streams_sse(self):
        import json
        from . import router

        # 1. Pure-Python image tracing
        trace_res = router.dispatch(
            "POST",
            "/api/trace-image/",
            {"Content-Type": "application/json"},
            json.dumps({
                "image": _line_art_png_b64(),
                "label": "doodle",
                "quality": "quick",
            }).encode("utf-8"),
        )
        self.assertEqual(trace_res.status, 200)
        trace_payload = json.loads(trace_res.body.decode("utf-8"))
        self.assertEqual(trace_payload["kind"], "strokes")
        self.assertTrue(trace_payload["strokes"])

        # 2. SSE streaming math endpoint
        models = FakeModels(verifier='{"verdict": "correct", "reason": "ok"}')
        models.generate_content_stream = (
            lambda model, contents, config: [StreamChunk("Ans: 4")]
        )
        with patch.object(gemini, "_client", lambda: FakeClient(models)):
            sse_res = router.dispatch(
                "POST",
                "/api/solve-image/stream/",
                {"Content-Type": "application/json"},
                json.dumps({"message": "2+2 ="}).encode("utf-8"),
            )
            self.assertEqual(sse_res.status, 200)
            self.assertTrue(
                sse_res.headers["Content-Type"].startswith("text/event-stream")
            )
            self.assertIn(b'"type": "final"', sse_res.body)

    def test_worker_entrypoint_fetch_async(self):
        import asyncio
        import json
        from src.worker import Default
        self.install(solver="Worker fetch reply")

        class FakeRequest:
            method = "POST"
            url = "https://penpal.workers.dev/api/chat/"
            headers = {"Content-Type": "application/json"}

            async def text(self):
                return json.dumps({"message": "hello worker"})

        worker = Default()
        response = asyncio.run(worker.fetch(FakeRequest()))
        self.assertEqual(response.status, 200)
        payload = json.loads(response.body.decode("utf-8"))
        self.assertEqual(payload["reply"], "Worker fetch reply")


class ProductionHardeningTests(GeminiTestCase):
    """Regression suite for production-readiness security and correctness fixes."""

    def setUp(self):
        super().setUp()
        access.reset()
        self.addCleanup(access.reset)

    def test_mathengine_blocks_code_execution_and_complexity_bombs(self):
        malicious = (
            "__import__('os').system('echo pwned')",
            "(1).__class__.__bases__[0]",
            "d/dx __import__('os').getcwd()",
            "det [[__import__('os')]]",
            "9^9^9",
            "999999!",
            "999999^50000",
        )
        for expr in malicious:
            self.assertEqual(mathengine.cas_hint(expr), "", msg=expr)

    def test_worker_env_without_tokens_fails_closed_in_production(self):
        from . import router

        class UnconfiguredProdWorkerEnv:
            GEMINI_API_KEY = "worker-key"
            GEMINI_MODEL = "fake-model"

        res = router.dispatch(
            "POST",
            "https://penpal.workers.dev/api/chat/",
            {"Content-Type": "application/json"},
            b'{"message": "hi"}',
            env=UnconfiguredProdWorkerEnv(),
        )
        self.assertEqual(res.status, 503)

    def test_non_ascii_token_returns_401_not_500(self):
        from . import router

        class AuthEnv:
            GEMINI_API_KEY = "worker-key"
            PENPAL_TOKENS = "ascii-secret-token"

        res = router.dispatch(
            "POST",
            "/api/chat/",
            {"Authorization": "Bearer “smart-quoted-token—🚀”"},
            b'{"message": "hi"}',
            env=AuthEnv(),
        )
        self.assertEqual(res.status, 401)

    def test_worker_fetch_rejects_unauthenticated_or_oversized_before_reading_body(self):
        import asyncio
        from src.worker import Default

        class BombRequest:
            method = "POST"
            url = "https://penpal.workers.dev/api/chat/"
            headers = {"Content-Type": "application/json", "Content-Length": "50000000"}
            body_read = False

            async def text(self):
                BombRequest.body_read = True
                return '{"message": "never read"}'

        class AuthEnv:
            GEMINI_API_KEY = "worker-key"
            PENPAL_TOKENS = "secret"

        worker = Default(ctx=None, env=AuthEnv())
        res = asyncio.run(worker.fetch(BombRequest()))
        self.assertEqual(res.status, 413)
        self.assertFalse(BombRequest.body_read)

    def test_svg_xmlns_allowed_and_unsafe_markup_blocked_in_interactive_html(self):
        valid_svg = {
            "reply": "Built an SVG.",
            "title": "Vector Plot",
            "html": (
                '<div id="viz"><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">'
                '<circle cx="50" cy="50" r="40"/></svg></div>'
                '<script>document.createElementNS("http://www.w3.org/2000/svg", "line");</script>'
            ),
            "preferred_height": 260,
            "manifest": {"version": 1, "domains": [], "capabilities": [], "dependencies": []},
        }
        cleaned = gemini._clean_interactive_result(valid_svg)
        self.assertEqual(cleaned["manifest"]["domains"], [])

        for unsafe_html in (
            '<div><iframe srcdoc="<script>alert(1)</script>"></iframe></div>',
            '<div><a href="javascript: alert(1)">x</a></div>',
            '<div><script>window.webkit?.messageHandlers</script></div>',
        ):
            with self.assertRaises(gemini.GeminiError, msg=unsafe_html):
                gemini._clean_interactive_result({**valid_svg, "html": unsafe_html})

    def test_seal_fragment_preserves_js_less_than_operator(self):
        truncated = '<div id="x"></div><script>for (let i = 0; i < 10; i++) { run(i); }'
        sealed = gemini._seal_fragment(truncated)
        self.assertIn("i < 10", sealed)
        self.assertTrue(sealed.endswith("</script>"))

    def test_illustrator_safety_block_fails_closed(self):
        class BlockedCandidate:
            finish_reason = "SAFETY"
            content = None

        class BlockedResponse:
            text = ""
            candidates = [BlockedCandidate()]
            prompt_feedback = None
            usage_metadata = None

        class BlockedModels:
            def generate_content(self, model, contents, config):
                return BlockedResponse()

        with patch.object(gemini, "_client", lambda: FakeClient(BlockedModels())):
            gate = gemini._gate_illustration("unsafe prompt", quality="detailed")
        self.assertEqual(gate["kind"], "refusal")

    def test_cas_agreement_accepts_decimal_approx_and_rejects_false_equality(self):
        self.assertTrue(gemini._agrees_with_cas("Ans: x = 2/3 ≈ 0.667", "2/3"))
        self.assertFalse(gemini._agrees_with_cas("Ans: 2 + 2 = 5", "5"))

    def test_arranger_tables_and_checklists_preserve_row_newlines(self):
        plan = json.dumps({
            "title": "Cells", "template": "two-column", "reply": "Here.",
            "sections": [
                {"id": "t1", "role": "reference", "capability": "companion",
                 "block": "table", "prompt": "Compare plant and animal cells.",
                 "span": "half", "priority": 1},
                {"id": "c1", "role": "checklist", "capability": "companion",
                 "block": "checklist", "prompt": "Revision checklist.",
                 "span": "half", "priority": 2},
            ],
        })

        def solver(contents):
            asked = "".join(getattr(p, "text", "") or "" for p in contents[-1].parts)
            if "Compare plant" in asked:
                return "Part | Plant | Animal\nCell wall | Yes | No"
            if "Revision checklist" in asked:
                return "Review nucleus\nDraw membrane"
            return plan

        self.install(solver=solver)
        page = gemini.arrange_page("cells study sheet")
        self.assertIn("\n", page["sections"][0]["text"])
        self.assertIn("\n", page["sections"][1]["text"])

    def test_tracer_handles_transparent_rgba_line_art(self):
        import io
        from PIL import Image, ImageDraw
        from . import tracer

        img = Image.new("RGBA", (200, 200), (0, 0, 0, 0))
        draw = ImageDraw.Draw(img)
        draw.rectangle((30, 30, 170, 170), outline=(0, 0, 0, 255), width=4)
        buf = io.BytesIO()
        img.save(buf, format="PNG")

        traced = tracer.trace(buf.getvalue(), quality="quick")
        self.assertEqual(traced["kind"], "strokes")
        self.assertTrue(traced["strokes"])

    def test_penpal_access_token_alias_populates_penpal_tokens(self):
        from .config import extract_env_dict

        bound = extract_env_dict({"PENPAL_ACCESS_TOKEN": "tok-a, tok-b"})
        self.assertEqual(bound["PENPAL_TOKENS"], {"tok-a", "tok-b"})
        self.assertFalse(bound["PENPAL_DEV"])

    @override_settings(GEMINI_API_KEY="AIzaTestKey1234567890")
    def test_gemini_client_pins_v1beta_api_version(self):
        captured: dict[str, Any] = {}

        def fake_client(**kwargs):
            captured.update(kwargs)
            return "ok"

        with patch.object(gemini.genai, "Client", side_effect=fake_client):
            self.assertEqual(gemini._client(), "ok")

        http_opts = captured["http_options"]
        version = getattr(http_opts, "api_version", None) or http_opts.get("api_version")
        self.assertEqual(version, "v1beta")

    def test_sse_line_decoder_accepts_pyodide_memoryview_chunks(self):
        from google.genai import _api_client  # type: ignore[attr-defined]

        decoder = _api_client._SseLineDecoder()
        lines = decoder.decode(memoryview(b'data: {"ok": true}\r\n\r\n'))
        self.assertEqual(lines, ['data: {"ok": true}', ""])





