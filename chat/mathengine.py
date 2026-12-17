"""SymPy compute engine — exact math the LLM can trust.

The Mathematician pipeline uses this in two ways:

1. cas_hint(message)  — before the solve call. If the (OCR-flavoured) input
   parses cleanly, SymPy solves/evaluates it EXACTLY and the result is
   injected into the model's context as ground truth, so the LLM writes the
   steps around a guaranteed-correct answer.
2. It never blocks a reply: every entry point is wrapped in complexity bounds,
   a hard non-blocking timeout, and broad exception handling, returning "" on
   any trouble.

Security: expressions are parsed exclusively via Python's `ast.parse(..., mode="eval")`
and walked with a strict AST allowlist — never `eval()`, `exec()`, or SymPy's
`eval`-backed `parse_expr` — so untrusted input cannot execute arbitrary code
or trigger runaway big-integer / power-tower memory exhaustion.
"""

from __future__ import annotations

import ast
import concurrent.futures
import logging
import math
import re
import sys
from typing import Any

from . import telemetry

logger = logging.getLogger(__name__)

_sympy_available: bool | None = None


def symbolic_math_available() -> bool:
    """Load SymPy on demand so Workers allow it to initialize its RNG."""
    global _sympy_available, sympy
    global Eq, N, Symbol, diff, factorial, integrate, limit, oo, simplify, symbols
    if _sympy_available is None:
        try:
            import sympy
            from sympy import Eq, N, Symbol, diff, factorial, integrate, limit, oo, simplify, symbols
        except Exception:
            logger.warning("Symbolic math is unavailable", exc_info=True)
            _sympy_available = False
        else:
            _sympy_available = True
    return _sympy_available

# Hard wall-clock budget for any single CAS attempt (seconds). Handwriting-
# scale problems solve in milliseconds; anything slower isn't worth the wait.
CAS_TIMEOUT = 4.0

_MAX_AST_NODES = 160
_MAX_AST_DEPTH = 25
_MAX_LITERAL_ABS = 10**12
_MAX_EXPONENT_ABS = 1000
_MAX_FACTORIAL_ARG = 200

_SYMBOLS: dict[str, Any] | None = None
_FUNCTIONS: dict[str, Any] | None = None
_LOCALS: dict[str, Any] | None = None


def _setup() -> None:
    global _SYMBOLS, _FUNCTIONS, _LOCALS
    if _LOCALS is not None:
        return
    x, y, z, a, b, c, n, t, u, v, w = symbols("x y z a b c n t u v w")
    _SYMBOLS = {
        "x": x, "y": y, "z": z, "a": a, "b": b, "c": c,
        "n": n, "t": t, "u": u, "v": v, "w": w,
        "e": sympy.E, "pi": sympy.pi, "oo": oo, "inf": oo,
    }
    _FUNCTIONS = {
        "sqrt": sympy.sqrt, "cbrt": sympy.cbrt, "root": sympy.root,
        "sin": sympy.sin, "cos": sympy.cos, "tan": sympy.tan,
        "asin": sympy.asin, "acos": sympy.acos, "atan": sympy.atan,
        "arcsin": sympy.asin, "arccos": sympy.acos, "arctan": sympy.atan,
        "sec": sympy.sec, "csc": sympy.csc, "cot": sympy.cot,
        "sinh": sympy.sinh, "cosh": sympy.cosh, "tanh": sympy.tanh,
        "log": sympy.log, "ln": sympy.log, "exp": sympy.exp,
        "log10": lambda arg: sympy.log(arg, 10),
        "log2": lambda arg: sympy.log(arg, 2),
        "abs": sympy.Abs, "Abs": sympy.Abs,
        "factorial": factorial, "gcd": sympy.gcd, "lcm": sympy.lcm,
        "floor": sympy.floor, "ceil": sympy.ceiling, "ceiling": sympy.ceiling,
        "binomial": sympy.binomial, "C": sympy.binomial,
        "Sum": sympy.Sum, "sum": sympy.Sum,
        "diff": sympy.diff, "integrate": sympy.integrate,
        "limit": sympy.limit, "Matrix": sympy.Matrix,
        "mod": sympy.Mod, "Mod": sympy.Mod,
    }
    _LOCALS = {**_SYMBOLS, **_FUNCTIONS}


# ---------------------------------------------------------------------------
# Normalisation — tolerate handwriting / OCR quirks
# ---------------------------------------------------------------------------

_UNICODE_MAP = {
    "×": "*", "·": "*", "∙": "*", "÷": "/", "−": "-", "–": "-",
    "√": "sqrt", "π": "pi", "∞": "oo", "°": " deg", "≤": "<=", "≥": ">=",
    "≠": "!=", "²": "^2", "³": "^3", "¹": "^1", "⁴": "^4", "⁵": "^5",
    "½": "(1/2)", "⅓": "(1/3)", "¼": "(1/4)", "¾": "(3/4)", "⅔": "(2/3)",
}

_TOKEN_RE = re.compile(
    r"\s*(?:(\d+(?:\.\d+)?)|([A-Za-z_]\w*)|(\*\*|[+\-*/%^(),\[\]])|(.))"
)


def normalize(text: str) -> str:
    """Plain-ASCII cleanup of a handwritten/OCR'd math string."""
    s = _strip_trailing_eq((text or "").strip())
    for k, v in _UNICODE_MAP.items():
        s = s.replace(k, v)
    # "5! " factorial: rewrite n! forms.
    s = re.sub(r"(\d+)\s*!", r"factorial(\1)", s)
    # percentage: "20% of 50" -> "(20/100)*50" ; bare "20%" -> "(20/100)"
    s = re.sub(r"(\d+(?:\.\d+)?)\s*%\s*of\s*", r"(\1/100)*", s, flags=re.I)
    s = re.sub(r"(\d+(?:\.\d+)?)\s*%", r"(\1/100)", s)
    # "mod" as infix: 2^10 mod 7 -> Mod(2^10, 7)
    m = re.match(r"^\s*(.+?)\s+mod\s+(.+?)\s*$", s, flags=re.I)
    if m:
        s = f"Mod({m.group(1)}, {m.group(2)})"
    return s.strip()


def _strip_trailing_eq(s: str) -> str:
    return s[:-1].strip() if s.endswith("=") else s


def _prepare_implicit_mul(expr_str: str) -> str:
    """
    Convert `^` to `**` and insert explicit `*` for standard algebraic
    juxtaposition (`2x`, `3(x+1)`, `(x+1)(x-1)`, `x(x+1)`, `2sin(x)`, `x y`)
    without touching function calls (`sin(x)`).
    """
    _setup()
    assert _FUNCTIONS is not None
    s = expr_str.replace("^", "**")
    tokens: list[tuple[str, str]] = []
    pos = 0
    while pos < len(s):
        m = _TOKEN_RE.match(s, pos)
        if not m:
            raise ValueError("Unparseable token")
        pos = m.end()
        num, ident, op, bad = m.groups()
        if bad is not None:
            raise ValueError(f"Unsupported character: {bad!r}")
        if num is not None:
            tokens.append(("NUM", num))
        elif ident is not None:
            kind = "FUNC" if ident in _FUNCTIONS else "SYM"
            tokens.append((kind, ident))
        elif op is not None:
            tokens.append(("OP", op))

    # Collapse scientific notation like `1.5` + `e` + `3`? Keep explicit `e` as
    # Euler's constant unless written with digits only where intended; standard
    # handwritten math uses `2e` = `2 * E`.
    out: list[str] = []
    for i, (kind, val) in enumerate(tokens):
        if i > 0:
            prev_kind, prev_val = tokens[i - 1]
            left_is_atom = (
                prev_kind in ("NUM", "SYM")
                or (prev_kind == "OP" and prev_val in (")", "]"))
            )
            right_starts_atom = (
                kind in ("NUM", "SYM", "FUNC")
                or (kind == "OP" and val == "(")
            )
            if left_is_atom and right_starts_atom:
                out.append("*")
        out.append(val)
    return "".join(out)


def _eval_ast(node: ast.AST, depth: int = 0) -> Any:
    if depth > _MAX_AST_DEPTH:
        raise ValueError("Expression nested too deeply")
    _setup()
    assert _SYMBOLS is not None and _FUNCTIONS is not None

    if isinstance(node, ast.Expression):
        return _eval_ast(node.body, depth + 1)

    if isinstance(node, ast.Constant):
        val = node.value
        if isinstance(val, bool) or not isinstance(val, (int, float)):
            raise ValueError("Unsupported literal")
        if isinstance(val, int):
            if abs(val) > _MAX_LITERAL_ABS:
                raise ValueError("Integer literal too large")
            return sympy.Integer(val)
        if not math.isfinite(val) or abs(val) > 1e15:
            raise ValueError("Float literal out of range")
        return sympy.nsimplify(repr(val), rational=True)

    if isinstance(node, ast.Name):
        if node.id in _SYMBOLS:
            return _SYMBOLS[node.id]
        raise ValueError(f"Unknown symbol: {node.id}")

    if isinstance(node, ast.UnaryOp):
        operand = _eval_ast(node.operand, depth + 1)
        if isinstance(node.op, ast.UAdd):
            return +operand
        if isinstance(node.op, ast.USub):
            return -operand
        raise ValueError("Unsupported unary operator")

    if isinstance(node, ast.BinOp):
        # Guard against nested power towers like 9**(9**9) before evaluating RHS.
        if isinstance(node.op, ast.Pow) and isinstance(node.right, ast.BinOp) and isinstance(node.right.op, ast.Pow):
            raise ValueError("Nested power tower exceeds CAS complexity limit")
        left = _eval_ast(node.left, depth + 1)
        right = _eval_ast(node.right, depth + 1)
        if isinstance(node.op, ast.Add):
            return left + right
        if isinstance(node.op, ast.Sub):
            return left - right
        if isinstance(node.op, ast.Mult):
            return left * right
        if isinstance(node.op, ast.Div):
            if right == 0:
                raise ZeroDivisionError("division by zero")
            return left / right
        if isinstance(node.op, ast.Mod):
            return sympy.Mod(left, right)
        if isinstance(node.op, ast.Pow):
            if getattr(right, "is_Number", False):
                exp_val = abs(float(right))
                if not math.isfinite(exp_val) or exp_val > _MAX_EXPONENT_ABS:
                    raise ValueError("Exponent too large")
                if getattr(left, "is_Number", False):
                    base_val = abs(float(left))
                    if base_val > 10 and exp_val > 200:
                        raise ValueError("Numeric power too large")
            return left ** right
        raise ValueError("Unsupported binary operator")

    if isinstance(node, (ast.List, ast.Tuple)):
        if len(node.elts) > 16:
            raise ValueError("Sequence too large")
        return [_eval_ast(el, depth + 1) for el in node.elts]

    if isinstance(node, ast.Call):
        if not isinstance(node.func, ast.Name) or node.keywords:
            raise ValueError("Unsupported function call")
        fn_name = node.func.id
        fn = _FUNCTIONS.get(fn_name)
        if fn is None or len(node.args) > 4:
            raise ValueError(f"Unsupported function: {fn_name}")
        args = [_eval_ast(arg, depth + 1) for arg in node.args]
        if fn_name == "factorial":
            if len(args) != 1:
                raise ValueError("factorial expects 1 argument")
            arg0 = args[0]
            if getattr(arg0, "is_Number", False):
                if not getattr(arg0, "is_integer", False):
                    raise ValueError("factorial requires integer")
                iv = int(arg0)
                if iv < 0 or iv > _MAX_FACTORIAL_ARG:
                    raise ValueError("factorial argument out of bounds")
        elif fn_name in ("binomial", "C"):
            for arg in args:
                if getattr(arg, "is_Number", False) and abs(float(arg)) > 1000:
                    raise ValueError("binomial argument too large")
        return fn(*args)

    raise ValueError(f"Forbidden AST node: {type(node).__name__}")


def _parse(s: str):
    cleaned = (s or "").strip()
    if not cleaned or len(cleaned) > 300:
        raise ValueError("Empty or oversized expression")
    prepared = _prepare_implicit_mul(cleaned)
    tree = ast.parse(prepared, mode="eval")
    node_count = sum(1 for _ in ast.walk(tree))
    if node_count > _MAX_AST_NODES:
        raise ValueError("Expression exceeds AST node limit")
    return _eval_ast(tree)


# ---------------------------------------------------------------------------
# Core attempts (run inside the timeout wrapper)
# ---------------------------------------------------------------------------

def _fmt(expr) -> str:
    """Exact form, plus decimal when it adds information."""
    try:
        exact = sympy.sstr(expr)
        if expr.free_symbols or getattr(expr, "is_Integer", False):
            return exact
        num_s = sympy.sstr(N(expr, 6))
        if num_s != exact:
            return f"{exact} ≈ {num_s}"
        return exact
    except Exception:
        return sympy.sstr(expr)


# --- Calculus / linear algebra intent -------------------------------------
#
# PEN-03. Handwritten calculus arrives as words as often as symbols
# ("integral of x^2 dx", "d/dx x^2", "lim as x->0 of sin(x)/x"). These
# patterns pull the operation and its operand out so SymPy can answer
# EXACTLY, instead of the input being dismissed as prose.

_DERIV_RE = re.compile(
    r"^(?:d/d([a-z])\s*|derivative\s+of\s+|differentiate\s+)(.+?)"
    r"(?:\s+(?:with\s+respect\s+to|wrt|in)\s+([a-z]))?$",
    re.I,
)
_INTEGRAL_RE = re.compile(
    r"^(?:integral\s+of\s+|integrate\s+|antiderivative\s+of\s+)(.+?)"
    r"(?:\s*d([a-z]))?(?:\s+from\s+(.+?)\s+to\s+(.+?))?$",
    re.I,
)
_LIMIT_RE = re.compile(
    r"^lim(?:it)?\s*(?:as\s+)?([a-z])\s*(?:->|→|tends?\s+to|approaches)\s*"
    r"([^\s]+)\s*(?:of\s+)?(.+)$",
    re.I,
)


def _pick_var(expr, hint: str | None):
    """The variable to operate on: an explicit hint, else the only symbol."""
    _setup()
    assert _SYMBOLS is not None
    if hint:
        h = hint.lower()
        if len(h) == 1 and h.isalpha() and h not in ("e",):
            return _SYMBOLS.get(h) or Symbol(h)
        return None
    free = sorted(expr.free_symbols, key=lambda s_: s_.name)
    if len(free) == 1:
        return free[0]
    for name in ("x", "t", "y"):
        for s_ in free:
            if s_.name == name:
                return s_
    return free[0] if free else None


def _calculus_attempt(raw: str) -> list[str]:
    """Derivatives, integrals and limits — verified where cheap."""
    lines: list[str] = []

    m = _LIMIT_RE.match(raw)
    if m:
        var_name, point_s, body_s = m.group(1), m.group(2), m.group(3)
        body = _parse(body_s)
        var = _pick_var(body, var_name)
        if var is None:
            return lines
        point = oo if point_s.lower() in ("oo", "inf", "infinity") else _parse(point_s)
        value = limit(body, var, point)
        lines.append(f"limit: {_fmt(value)}")
        return lines

    m = _INTEGRAL_RE.match(raw)
    if m:
        body_s, var_name, lo_s, hi_s = m.groups()
        body = _parse(body_s)
        var = _pick_var(body, var_name)
        if var is None:
            return lines
        if lo_s and hi_s:
            value = integrate(body, (var, _parse(lo_s), _parse(hi_s)))
            lines.append(f"definite integral: {_fmt(value)}")
        else:
            anti = integrate(body, var)
            # VERIFY: differentiating the antiderivative must return the
            # integrand. SymPy can return an unevaluated Integral for hard
            # cases, and a wrong "trusted" hint is worse than none at all.
            if simplify(diff(anti, var) - body) == 0:
                lines.append(f"integral: {_fmt(anti)} + C")
        return lines

    m = _DERIV_RE.match(raw)
    if m:
        lead_var, body_s, trail_var = m.groups()
        body = _parse(body_s)
        var = _pick_var(body, lead_var or trail_var)
        if var is not None:
            lines.append(f"d/d{var}: {_fmt(simplify(diff(body, var)))}")
        return lines

    return lines


def _fmt_matrix(mat) -> str:
    """
    One-line matrix: "[1 2; 3 4]". SymPy's printer emits embedded newlines,
    which would corrupt the line-based [CAS] block the solver reads.
    """
    rows = ["  ".join(sympy.sstr(v) for v in mat.row(r)) for r in range(mat.rows)]
    return "[" + "; ".join(rows) + "]"


def _matrix_attempt(raw: str) -> list[str]:
    """Determinant, inverse, eigenvalues, rank of a written matrix."""
    m = re.match(
        r"^(det|determinant|inverse|inv|eigenvalues|eigenvals|rank|transpose)"
        r"\s*(?:of\s*)?(\[.+\])$",
        raw, re.I,
    )
    if not m:
        return []
    op, body = m.group(1).lower(), m.group(2)
    mat = sympy.Matrix(_parse(body))
    if mat.rows > 8 or mat.cols > 8:
        return []
    if op in ("det", "determinant"):
        return [f"determinant: {_fmt(mat.det())}"]
    if op in ("inverse", "inv"):
        if mat.det() == 0:
            return ["inverse: none (determinant is 0)"]
        return [f"inverse: {_fmt_matrix(mat.inv())}"]
    if op in ("eigenvalues", "eigenvals"):
        vals = ", ".join(f"{_fmt(k)} (x{v})" for k, v in mat.eigenvals().items())
        return [f"eigenvalues: {vals}"]
    if op == "rank":
        return [f"rank: {mat.rank()}"]
    if op == "transpose":
        return [f"transpose: {_fmt_matrix(mat.T)}"]
    return []


def _attempt(message: str) -> str:
    """Return a compact trusted-results block, or '' if nothing parseable."""
    raw = normalize(message)
    raw = _strip_trailing_eq(raw)
    if not raw or len(raw) > 300:
        return ""

    # Calculus and linear algebra are word-led, so they run BEFORE the
    # prose filter below — which would otherwise throw them away.
    for handler in (_calculus_attempt, _matrix_attempt):
        try:
            found = handler(raw)
        except Exception:
            found = []
        if found:
            return "\n".join(found)

    # Reject inputs that are mostly words — CAS is for symbolic input.
    _setup()
    assert _LOCALS is not None
    words = re.findall(r"[A-Za-z]{3,}", raw)
    fn_names = {k.lower() for k in _LOCALS} | {"deg", "mod", "factorial"}
    if sum(1 for wd in words if wd.lower() not in fn_names) >= 2:
        return ""

    lines: list[str] = []

    # Equation (single "=" with content on both sides) or system split by ","/";"
    if "=" in raw and not any(op in raw for op in ("<=", ">=", "!=", "==")):
        parts = [p.strip() for p in re.split(r"[;,]", raw) if p.strip()]
        try:
            eqs, free = [], set()
            for p in parts:
                if "=" not in p:
                    raise ValueError("not an equation")
                lhs, rhs = p.split("=", 1)
                if "=" in rhs:
                    raise ValueError("chained equals")
                eq = Eq(_parse(lhs), _parse(rhs))
                eqs.append(eq)
                free |= eq.free_symbols
            free_sorted = sorted(free, key=lambda s_: s_.name)
            if not free_sorted:
                verdict = all(bool(simplify(e.lhs - e.rhs) == 0) for e in eqs)
                lines.append(f"identity check: {'TRUE' if verdict else 'FALSE'}")
            elif len(eqs) == 1 and len(free_sorted) == 1:
                sol = sympy.solve(eqs[0], free_sorted[0])
                lines.append(
                    f"solve for {free_sorted[0]}: "
                    + (", ".join(_fmt(s_) for s_ in sol) if sol else "no solution")
                )
            else:
                sol = sympy.solve(eqs, free_sorted, dict=True)
                if sol:
                    pretty = "; ".join(
                        ", ".join(f"{k}={_fmt(v)}" for k, v in d.items())
                        for d in sol
                    )
                    lines.append(f"solve system: {pretty}")
        except Exception:
            pass
    else:
        # Plain expression: evaluate / simplify.
        try:
            expr = _parse(raw)
            if isinstance(expr, list):
                return ""
            if expr.free_symbols:
                simp = simplify(expr)
                if sympy.sstr(simp) != sympy.sstr(expr):
                    lines.append(f"simplifies to: {_fmt(simp)}")
                # bonus: derivative w.r.t. the single variable
                if len(expr.free_symbols) == 1:
                    v_ = next(iter(expr.free_symbols))
                    lines.append(f"d/d{v_}: {_fmt(diff(expr, v_))}")
            else:
                lines.append(f"value: {_fmt(expr)}")
        except Exception:
            pass

    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

def cas_hint(message: str) -> str:
    """
    Best-effort exact results for the given problem, formatted as a short
    block the solver prompt treats as ground truth. "" when unavailable.
    Never raises; bounded by CAS_TIMEOUT without blocking on shutdown.
    """
    if not symbolic_math_available():
        return ""
    pool: concurrent.futures.ThreadPoolExecutor | None = None
    try:
        if sys.platform == "emscripten":
            result = _attempt(message) or ""
        else:
            try:
                pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
                fut = pool.submit(_attempt, message)
                result = fut.result(timeout=CAS_TIMEOUT) or ""
            except RuntimeError:
                result = _attempt(message) or ""
        telemetry.record(telemetry.CAS_HIT if result else telemetry.CAS_MISS)
        return result
    except concurrent.futures.TimeoutError:
        # PEN-04: a timeout means we silently dropped to "probably right".
        # Never store raw user messages in telemetry (cross-user privacy).
        telemetry.record(telemetry.CAS_TIMEOUT, "cas_timeout")
        logger.info("CAS hint timed out")
        return ""
    except Exception:
        telemetry.record(telemetry.CAS_MISS)
        logger.exception("CAS hint failed")
        return ""
    finally:
        if pool is not None:
            pool.shutdown(wait=False, cancel_futures=True)
