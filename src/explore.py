"""Answers the questions of the variables panel and the table viewer (see explore.rs).

This runs inside the user's kernel, as a module they never see. It must not change what is
theirs, and it must not trust it either: a class of theirs can be slow, raise, or do
something when it is looked at. So values are told apart by their type alone, and only
the methods of well-known libraries are called, never those of an unknown class.
"""
import ast
import itertools
import json
import math
import sys
import time


class Refused(Exception):
    """A question without an answer. The message is for the user."""


class Answer:
    """IPython turns the value of an expression into something to display: hand it JSON."""

    def __init__(self, content):
        self.content = content

    def __repr__(self):
        return ""

    def _repr_mimebundle_(self, **_):
        return {"application/json": self.content}


def answer(question):
    question = json.loads(question)
    try:
        return Answer({"result": QUESTIONS[question["what"]](**question["args"] or {})})
    except Refused as e:
        return Answer({"error": str(e)})
    except Exception as e:
        return Answer({"error": clean(f"{type(e).__name__}: {e}", 300)})


def shell():
    from IPython import get_ipython

    return get_ipython()


def clean(text, limit=200):
    """One line of text without anything that could upset the editor."""
    text = str.__str__(text)
    if len(text) > limit:
        text = text[:limit] + "…"
    text = text.replace("\r\n", "↵").replace("\n", "↵").replace("\t", " ")
    if not text.isprintable():
        text = "".join(c if c.isprintable() else "·" for c in text)
    return text


# ───────────────────────────── one value in a few words ─────────────────────────────


def lineage(obj):
    """The classes an object is made of, as "library.Class". Unlike isinstance() this
    needs no import, and asks the object nothing."""
    return {f"{str(c.__module__).partition('.')[0]}.{c.__name__}" for c in type(obj).__mro__}


CONTAINERS = {"builtins.list": list, "builtins.tuple": tuple, "builtins.dict": dict,
              "builtins.set": set, "builtins.frozenset": frozenset}  # fmt: skip
SCALARS = (bool, int, float, complex, type(None))
# arrays of these are asked for shape and dtype, and can be turned into NumPy arrays
ARRAY_LIBRARIES = {"jax", "jaxlib", "tensorflow", "cupy", "xarray"}
# as text these are short and clear
READABLE = {"datetime", "pathlib", "decimal", "fractions", "uuid", "range"}


def is_table(obj, kinds=None):
    """Something with rows, for the table viewer."""
    kinds = kinds or lineage(obj)
    if kinds & {"pandas.DataFrame", "pandas.Series", "polars.DataFrame", "polars.Series"}:
        return True
    if kinds & {"torch.Tensor", "numpy.ndarray"} or is_other_array(obj):
        return len(obj.shape) > 0
    return False


def is_other_array(obj):
    library = str(type(obj).__module__).partition(".")[0]
    return library in ARRAY_LIBRARIES and hasattr(obj, "shape") and hasattr(obj, "dtype")


def shape_text(shape):
    return "×".join(f"{n:,}" if len(shape) < 3 else str(n) for n in shape)


def dtype_text(dtype):
    """NumPy calls text of up to 9 characters `<U9`."""
    text = str(dtype).replace("torch.", "")
    return {"<U": "str", "|S": "bytes"}.get(text[:2], text)


def number_text(x):
    """A number read off an array: float32 0.1 is 0.1, not 0.10000000149."""
    return f"{x:.6g}" if isinstance(x, float) else str(x)


def tensor_value(t):
    """The number in a tensor without dimensions, or None if one would have to wait for it."""
    if t.device.type == "cuda" and not sys.modules["torch"].cuda.current_stream(t.device).query():
        return None
    return None if t.device.type == "meta" else number_text(t.item())


def tensor_info(t):
    shape = shape_text(t.shape) if t.dim() else tensor_value(t) or "one number"
    parts = [shape, dtype_text(t.dtype)]
    if t.device.type != "cpu":
        parts.append(str(t.device))
    if t.requires_grad:
        parts.append("grad")
    return "  ".join(parts)


def total_text(x):
    """A number about a whole column."""
    if isinstance(x, float):
        return f"{x:,.1f}" if 1e5 <= abs(x) < 1e15 else f"{x:.6g}"
    return f"{x:,}" if isinstance(x, int) else str(x)


def count_text(n):
    for size, unit in ((1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "k")):
        if n >= size:
            return f"{n / size:.4g}{unit}"
    return str(n)


def network(module):
    """The parameters of a torch.nn.Module: words, and bytes with the buffers."""
    base = sys.modules["torch"].nn.Module
    parameters = list(base.parameters(module))
    total = sum(p.numel() for p in parameters)
    trainable = sum(p.numel() for p in parameters if p.requires_grad)
    parts = [f"{count_text(total)} params"]
    if trainable < total:
        parts.append(f"{count_text(trainable)} trainable" if trainable else "frozen")
    devices = sorted({str(p.device) for p in parameters} - {"cpu"})
    parts += devices if len(devices) < 3 else [f"{len(devices)} devices"]
    size = sum(t.numel() * t.element_size() for t in parameters + list(base.buffers(module)))
    return "  ".join(parts), size


def array_size(obj, kinds):
    """Bytes of an array or table, None for anything else."""
    if "torch.Tensor" in kinds:
        return obj.numel() * obj.element_size()
    if "numpy.ndarray" in kinds:
        return obj.nbytes
    if "pandas.DataFrame" in kinds:
        return int(obj.memory_usage().sum())
    if "pandas.Series" in kinds:
        return int(obj.memory_usage())
    if kinds & {"polars.DataFrame", "polars.Series"}:
        return int(obj.estimated_size())
    if is_other_array(obj):
        return getattr(obj, "nbytes", None)
    return None


def scalar_text(x):
    if type(x) is int and x.bit_length() > 256:
        return f"about 2^{x.bit_length() - 1}"  # its digits could take minutes
    if type(x) in (str, bytes):
        return repr(x[:40]) + ("…" if len(x) > 40 else "")
    return repr(x)


def container(obj, base, thorough):
    """Words about a list, dict, …, and its bytes with those of the arrays right in it."""
    n = base.__len__(obj)
    values = dict.values(obj) if base is dict else base.__iter__(obj)
    text = f"len {n:,}"
    first = list(itertools.islice(base.__iter__(obj), 4))
    more = ", …" if n > 4 else ""
    if first and all(type(x) in SCALARS or type(x) is str for x in first):
        text += "  " + ", ".join(scalar_text(x) for x in first) + more
    elif first:
        text += f"  {type(first[0]).__name__}{', …' if n > 1 else ''}"
    size = base.__sizeof__(obj)
    if n > 1000 or not thorough:
        # too many to look at. Of plain values the container itself is the most of it.
        plain = first and all(type(x) in SCALARS for x in first)
        return text, size if plain else None
    return text, size + sum(array_size(x, lineage(x)) or 0 for x in values)


def info_and_size(obj, kinds, thorough):
    kind = type(obj)
    library = str(kind.__module__).partition(".")[0]
    if kind in SCALARS:
        return scalar_text(obj), None
    if kind in (str, bytes):
        long = len(obj) > 40
        return (f"len {len(obj):,}  " if long else "") + scalar_text(obj), sys.getsizeof(obj) if long else None
    if "torch.Module" in kinds:
        return network(obj)
    size = array_size(obj, kinds)
    if "torch.Tensor" in kinds:
        return tensor_info(obj), size
    if kinds & {"pandas.DataFrame", "polars.DataFrame"}:
        return f"{obj.shape[0]:,} × {obj.shape[1]:,}", size
    if kinds & {"pandas.Series", "polars.Series", "pandas.Index"}:
        return f"{obj.shape[0]:,}  {obj.dtype}", size
    if "numpy.ndarray" in kinds or is_other_array(obj):
        shape = shape_text(obj.shape) if len(obj.shape) else str(obj)
        return f"{shape}  {dtype_text(obj.dtype)}", size
    if "numpy.generic" in kinds:
        return f"{obj}  {obj.dtype}", None
    for name, base in CONTAINERS.items():
        if name in kinds:
            return container(obj, base, thorough)
    if library in READABLE or kinds & {"builtins.range", "torch.device", "torch.dtype", "pandas.Timestamp"}:
        return str(obj), None
    if library in ("__main__", "builtins"):
        return "", None
    return library, None  # at least where it is from


def describe(obj, thorough=True):
    """{type, info, size?, table}: what one wants to know about a value at a glance."""
    kinds = lineage(obj)
    try:
        info, size = info_and_size(obj, kinds, thorough)
        table = is_table(obj, kinds)
    except Exception:  # e.g. a parameter without a shape yet, a closed file
        info, size, table = "", None, False
    return {"type": clean(type(obj).__name__, 60), "info": clean(info), "size": size, "table": table}


# ───────────────────────────── the variables panel ─────────────────────────────

NOT_DATA = {"builtins.module", "builtins.function", "builtins.builtin_function_or_method",
            "builtins.method", "builtins.type", "numpy.ufunc"}  # fmt: skip
MOST = 2000  # variables in an answer

seen = {}  # name → (what it was, when that was new)
visits = 0


def their_names():
    """The user's variables: no imports, functions or classes, and nothing of IPython's."""
    names, hidden = shell().user_ns, shell().user_ns_hidden
    for name, obj in list(names.items()):
        if type(name) is not str or name.startswith("_") or (name in hidden and hidden[name] is obj):
            continue
        if not lineage(obj) & NOT_DATA:
            yield name, obj


def variables():
    """All of them, the one that changed last first."""
    global visits
    visits += 1
    out, present = [], {}
    in_time = time.monotonic() + 0.2
    for position, (name, obj) in enumerate(their_names()):
        item = describe(obj, time.monotonic() < in_time)
        what = (id(obj), item["type"], item["info"])
        before = seen.get(name)
        present[name] = before if before and before[0] == what else (what, visits)
        out.append((present[name][1], position, {"name": clean(name, 80), **item}))
    seen.clear()
    seen.update(present)
    out.sort(key=lambda entry: entry[:2], reverse=True)
    return {"variables": [entry[2] for entry in out[:MOST]], "total": len(out), "memory": gpu_memory()}


def gpu_memory():
    """Memory of the GPUs this kernel uses. Asking for it must not start using one."""
    out = []
    torch = sys.modules.get("torch")
    cuda = getattr(torch, "cuda", None)
    if cuda and cuda.is_available() and cuda.is_initialized():
        for i in range(cuda.device_count()):
            if cuda.memory_reserved(i):
                free, total = cuda.mem_get_info(i)
                out.append({"device": f"cuda:{i}", "tensors": cuda.memory_allocated(i),
                            "kernel": cuda.memory_reserved(i), "used": total - free, "total": total})  # fmt: skip
    mps = getattr(torch, "mps", None)
    if mps and torch.backends.mps.is_available() and mps.current_allocated_memory():
        out.append({"device": "mps", "tensors": mps.current_allocated_memory()})
    return out


def lookup(name):
    try:
        return shell().user_ns[name]
    except KeyError:
        raise Refused(f"There is no variable {name} any more.") from None


def full_text(obj):
    """All there is to say about a value, up to a point. The user asked for it, so here
    their own __repr__ is called too."""
    from IPython.lib.pretty import pretty

    text = obj if type(obj) is str else pretty(obj, max_seq_length=200)
    limit = 200_000
    if len(text) > limit:
        text = f"{text[:limit]}\n… {len(text) - limit:,} more characters"
    return text.encode("utf-8", "replace").decode()


def details(name):
    obj = lookup(name)
    kinds = lineage(obj)
    item = describe(obj)
    module = str(type(obj).__module__)
    about = [item["type"] if module in ("builtins", "__main__") else f"{module}.{item['type']}"]
    about += [part for part in item["info"].split("  ") if part not in ("", module.partition(".")[0])]
    if "torch.Module" in kinds:
        about.append("training mode" if obj.training else "evaluation mode")
    if "pandas.DataFrame" in kinds:
        import io

        out = io.StringIO()
        obj.info(buf=out)
        body = out.getvalue()
    else:
        body = full_text(obj)
    fields = getattr(obj, "__dict__", None) if not kinds & {"torch.Module", "torch.Tensor", "pandas.DataFrame"} else None
    if type(fields) is dict and fields:
        body += "\n\nAttributes\n"
        for key, value in itertools.islice(fields.items(), 200):
            about = describe(value, False)
            body += f"  {key}: {about['type']}  {about['info']}\n"
    return {"about": about, "size": item["size"], "text": body}


def delete(name):
    lookup(name)
    del shell().user_ns[name]


# ───────────────────────────── tables ─────────────────────────────
#
# A grid is a table or array seen as rows and columns. Rows are counted by their position in
# the data; which ones are shown, and in which order, is an array of positions (`at`), or a
# slice while that is all of them. Only what is on screen is ever read or copied.


def numbers(array):
    """Is this NumPy array one of numbers to line up on the right?"""
    return array.dtype.kind in "iufc"


def decimals_for(values):
    """How many decimals show these floats best; None for the scientific form."""
    sizes = [abs(v) for v in values if v and v - v == 0]  # not NaN, not infinite
    if not sizes:
        return 1
    if max(sizes) >= 1e10 or max(sizes) < 1e-3:
        return None
    if max(sizes) >= 1e4:
        most = 2
    else:  # two or three digits of all but the smallest tenth
        small = sorted(sizes)[min((len(sizes) + 9) // 10, len(sizes) - 1)]
        most = min(max(4, 2 - math.floor(math.log10(small))), 7)
    return next((d for d in range(1, most) if all(round(v, d) == v for v in sizes)), most)


def float_text(x, decimals):
    if x - x != 0:
        return "NaN" if x != x else str(x)
    if decimals is None:
        return f"{x:.3e}" if x else "0"
    text = f"{x:.{decimals}f}"
    return f"{x:.1e}" if x and not float(text) else text


def cell_text(x):
    if type(x) is str:
        return clean(x)
    if type(x) in SCALARS:
        return scalar_text(x) if x == x else "NaN"
    about = describe(x, False)
    if about["info"] and lineage(x) & {"torch.Tensor", "numpy.ndarray", *CONTAINERS}:
        return clean(f"{about['type']}  {about['info']}")
    try:
        return clean(str(x))
    except Exception:
        return about["type"]


class Grid:
    rows = cols = 0

    def __init__(self):
        self.decimals = {}  # column → decimals, so that they don't change while scrolling

    def column(self, name, dtype, values, right, nulls):
        """One column of what is on screen."""
        if values and all(type(v) is float for v in values):
            if name not in self.decimals:
                self.decimals[name] = decimals_for(values)
            cells = [float_text(v, self.decimals[name]) for v in values]
        else:
            cells = [cell_text(v) for v in values]
        return {"name": clean(name, 80), "dtype": str(dtype), "right": right, "cells": cells, "nulls": nulls}


class PandasGrid(Grid):
    def __init__(self, frame):
        super().__init__()
        self.frame = frame
        self.rows, self.cols = frame.shape

    def name(self, c):
        name = self.frame.columns[c]
        return " / ".join(map(str, name)) if type(name) is tuple else str(name)

    def labels(self, at):
        return [clean(" / ".join(map(str, x)) if type(x) is tuple else str(x), 60) for x in self.frame.index[at]]

    def block(self, at, first, last):
        import pandas as pd

        for c in range(first, last):
            part = self.frame.iloc[:, c].iloc[at]
            empty = part.isna().to_numpy().nonzero()[0].tolist()
            is_number = pd.api.types.is_numeric_dtype(part.dtype) and not pd.api.types.is_bool_dtype(part.dtype)
            yield self.column(self.name(c), part.dtype, part.tolist(), bool(is_number), empty)

    def values(self, c, at):
        return self.frame.iloc[:, c].iloc[at]

    def order(self, c, at, descending):
        s = self.values(c, at).reset_index(drop=True)
        options = {"ascending": not descending, "kind": "stable", "na_position": "last"}
        try:
            s = s.sort_values(**options)
        except TypeError:  # 1 and "a" have no order
            s = s.astype(str).sort_values(**options)
        return s.index.to_numpy()

    def matching(self, text, c):
        import pandas as pd

        s = self.frame.iloc[:, c]
        about_column = text[0] in "<>=!"
        if about_column or looks_like_condition(text):
            theirs = shell().user_ns
            options = {"local_dict": theirs, "global_dict": theirs, "resolvers": [{"this_column_": s}]}
            text = f"this_column_ {text}" if about_column else text
            try:
                mask = self.frame.eval(text, **options)
            except Exception:  # numexpr knows fewer functions
                mask = self.frame.eval(text, engine="python", **options)
            if not hasattr(mask, "dtype") or not pd.api.types.is_bool_dtype(mask.dtype):
                raise Refused("That isn't a condition: it is neither true nor false.")
            return mask.fillna(False).to_numpy(dtype=bool)
        return (s.notna() & s.astype(str).str.contains(unquoted(text), case=False, regex=False, na=False)).to_numpy()

    def stats(self, c, at):
        import pandas as pd

        s = self.values(c, at)
        out = [("nulls", f"{int(s.isna().sum()):,}")]
        if pd.api.types.is_bool_dtype(s.dtype):
            return out + [("true", f"{int(s.sum()):,}")]
        if pd.api.types.is_numeric_dtype(s.dtype) and s.notna().any():
            return out + [(name, total_text(as_python(getattr(s, name)()))) for name in ("min", "max", "mean")]
        if pd.api.types.is_datetime64_any_dtype(s.dtype) and s.notna().any():
            return out + [("min", str(s.min())), ("max", str(s.max()))]
        return out + distinct(len(s), s.nunique)

    def value(self, r, c):
        return self.frame.iloc[:, c].iloc[r]


class PolarsGrid(Grid):
    def __init__(self, frame):
        super().__init__()
        self.frame = frame
        self.rows, self.cols = frame.shape

    def labels(self, at):
        return row_numbers(at, self.rows)

    def values(self, c, at):
        s = self.frame.to_series(c)
        return s[at] if isinstance(at, slice) else s.gather(at)

    def block(self, at, first, last):
        for c in range(first, last):
            part = self.values(c, at)
            empty = part.is_null().arg_true().to_list()
            yield self.column(part.name, part.dtype, part.to_list(), part.dtype.is_numeric(), empty)

    def order(self, c, at, descending):
        return self.values(c, at).arg_sort(descending=descending, nulls_last=True).to_numpy()

    def matching(self, text, c):
        import polars as pl

        s = self.frame.to_series(c)
        about_column = text[0] in "<>=!"
        if about_column or looks_like_condition(text):
            if about_column:
                quoted = s.name.replace('"', '""')
                text = f'"{quoted}" {text}'
            mask = self.frame.select(pl.sql_expr(text.replace("==", "="))).to_series()
            if mask.dtype != pl.Boolean:
                raise Refused("That isn't a condition: it is neither true nor false.")
        else:
            mask = s.cast(pl.String, strict=False).str.to_lowercase().str.contains(unquoted(text).lower(), literal=True)
        return mask.fill_null(False).to_numpy()

    def stats(self, c, at):
        s = self.values(c, at)
        out = [("nulls", f"{s.null_count():,}")]
        if s.dtype.is_numeric() and s.null_count() < len(s):
            return out + [(name, total_text(as_python(getattr(s, name)()))) for name in ("min", "max", "mean")]
        if s.dtype.is_temporal() and s.null_count() < len(s):
            return out + [("min", str(s.min())), ("max", str(s.max()))]
        return out + distinct(len(s), s.n_unique)

    def value(self, r, c):
        return self.frame.to_series(c)[r]


class ArrayGrid(Grid):
    """A NumPy array or torch tensor. Of more than two dimensions, the two that are ":" in
    `index`; one dimension is a single column."""

    def __init__(self, array, index):
        super().__init__()
        self.torch = "torch.Tensor" in lineage(array)
        if self.torch:
            array = array.detach()
        elif "numpy.MaskedArray" not in lineage(array):
            array = sys.modules["numpy"].asarray(array)
        self.dtype = dtype_text(array.dtype)
        part = array[tuple(slice(None) if i == ":" else i for i in index)]
        self.single = len(part.shape) == 1
        self.part = part[:, None] if self.single else part
        self.rows, self.cols = self.part.shape
        self.shared = None  # [decimals], the same for all columns: they are all of a kind

    def numpy(self, part):
        if not self.torch:
            return part
        part = part.resolve_conj().resolve_neg().cpu()
        return part.float().numpy() if self.dtype in ("bfloat16", "float16") else part.numpy()

    def positions(self, at):
        return sys.modules["torch"].as_tensor(at, device=self.part.device) if self.torch else at

    def labels(self, at):
        return row_numbers(at, self.rows)

    def block(self, at, first, last):
        at = at if isinstance(at, slice) else self.positions(at)
        part = self.numpy(self.part[:, first:last][at])
        if part.dtype.kind == "f" and self.shared is None:
            self.shared = [decimals_for(part[:200].ravel().tolist())]
        for i, c in enumerate(range(first, last)):
            values = part[:, i].tolist()
            empty = [r for r, v in enumerate(values) if v is None or v != v]
            name = "value" if self.single else str(c)
            if self.shared:
                self.decimals[name] = self.shared[0]
            yield self.column(name, self.dtype, values, numbers(part), empty)

    def values(self, c, at):
        column = self.numpy(self.part[:, c])
        return column if isinstance(at, slice) else column[at]

    def order(self, c, at, descending):
        np = sys.modules["numpy"]
        column = self.values(c, at)
        nan = column != column
        there = np.flatnonzero(~nan)
        column = column[there]
        if descending:  # from the back, so that equal ones stay in their order
            order = len(column) - 1 - np.argsort(column[::-1], kind="stable")[::-1]
        else:
            order = np.argsort(column, kind="stable")
        return np.concatenate([there[order], np.flatnonzero(nan)])

    def matching(self, text, c):
        np = sys.modules["numpy"]
        column = self.values(c, slice(None))
        if text[0] in "<>=!" or looks_like_condition(text):
            if text[0] in "<>=!":
                text = f"value {text}"
            mask = eval(text, {**shell().user_ns, "value": column, "np": np})
            if getattr(mask, "dtype", None) != bool or mask.shape != column.shape:
                raise Refused("That isn't a condition on `value`, such as value > 0.5")
            return mask
        if numbers(column):
            try:
                return column == complex(text) if column.dtype.kind == "c" else column == float(text)
            except ValueError:
                raise Refused("Type a number, or a condition such as > 0.5") from None
        return np.char.find(np.char.lower(column.astype(str)), unquoted(text).lower()) >= 0

    def stats(self, c, at):
        np = sys.modules["numpy"]
        column = self.values(c, at)
        if not numbers(column):
            return [("true", f"{int(column.sum()):,}")] if column.dtype.kind == "b" else []
        nan = int(np.count_nonzero(column != column))
        out = [("NaN", f"{nan:,}")] if column.dtype.kind in "fc" else []
        if column.dtype.kind == "c" or nan == len(column):
            return out
        with np.errstate(all="ignore"):
            pick = (np.nanmin, np.nanmax, np.nanmean) if nan else (np.min, np.max, np.mean)
            mean = pick[2](column, dtype="float64")
            return out + [("min", total_text(pick[0](column).item())), ("max", total_text(pick[1](column).item())),
                          ("mean", total_text(float(mean)))]  # fmt: skip

    def value(self, r, c):
        return self.numpy(self.part[r : r + 1, c])[0]


def row_numbers(at, rows):
    return [str(i) for i in (range(rows)[at] if isinstance(at, slice) else at.tolist())]


def as_python(x):
    return x.item() if hasattr(x, "item") else x


def distinct(n, count):
    """How many different values there are, unless that takes long or they can't be compared."""
    try:
        return [("different", f"{count():,}")] if n <= 5_000_000 else []
    except Exception:
        return []


def looks_like_condition(text):
    """`age > 30` and `name in ["a", "b"]`, not `new york`. Text in quotes is always text."""
    if text[0] in "'\"" and text[-1] == text[0]:
        return False
    return any(c in text for c in "<>=!&|~(") or f" {text} ".find(" in ") > 0


def unquoted(text):
    return text[1:-1] if len(text) > 1 and text[0] in "'\"" and text[-1] == text[0] else text


class View:
    """The table that is open: a value, the part of it on show, and the order of the rows."""

    def __init__(self, target, obj):
        self.target, self.obj = target, obj
        self.kinds = lineage(obj)
        self.index = self.grid = None
        self.filter = self.filtered = self.keep = None
        self.sort = self.at = None

    def lay_out(self, index, filter, sort):
        if self.grid is None or index != self.index:
            self.grid, self.index = self.make_grid(index)
            self.filter = self.keep = self.sort = self.at = None
        np = sys.modules["numpy"]
        if filter != self.filter:
            keep = None
            if filter:
                text, c = filter["text"].strip(), filter["col"]
                keep = np.flatnonzero(self.grid.matching(text, c))
                self.filtered = clean(self.in_words(text, c), 60)
            self.filter, self.keep, self.sort, self.at = filter, keep, None, keep
        if sort != self.sort:
            at = self.keep
            if sort:
                order = self.grid.order(sort["col"], slice(None) if at is None else at, sort["descending"])
                at = order if at is None else at[order]
            self.sort, self.at = sort, at

    def in_words(self, text, c):
        name = next(iter(self.grid.block(slice(0, 0), c, c + 1)))["name"]
        if text[0] in "<>=!":
            return f"{name} {text}"
        return text if looks_like_condition(text) else f"{name} has {unquoted(text)}"

    def make_grid(self, index):
        obj, kinds = self.obj, self.kinds
        if not is_table(obj, kinds):
            if "polars.LazyFrame" in kinds:
                raise Refused("A LazyFrame has no rows yet: call .collect() first.")
            raise Refused(f"A {type(obj).__name__} can't be shown as a table.")
        import numpy  # noqa: F401  (pandas, polars and torch can do without)

        if "pandas.DataFrame" in kinds:
            return PandasGrid(obj), None
        if "pandas.Series" in kinds:
            return PandasGrid(obj.to_frame("value" if obj.name is None else obj.name)), None
        if "polars.DataFrame" in kinds:
            return PolarsGrid(obj), None
        if "polars.Series" in kinds:
            return PolarsGrid(obj.to_frame()), None
        if "torch.Tensor" in kinds and str(obj.layout) != "torch.strided":
            raise Refused("This tensor is sparse: call .to_dense() first.")
        n = len(obj.shape)
        if index is None and n > 2:
            index = [0] * (n - 2) + [":", ":"]
        if index is not None:
            if len(index) != n or index.count(":") not in (1, 2):
                raise Refused(f"Give {n} positions, two of them as : to show those dimensions.")
            for i, size in zip(index, obj.shape):
                if i != ":" and not -size <= i < size:
                    raise Refused(f"{i} is out of range: that dimension has {size}.")
        return ArrayGrid(obj, index or [":"] * n), index

    def rows_at(self, first, last):
        return slice(first, last) if self.at is None else self.at[first:last]

    def position(self, row):
        return row if self.at is None else int(self.at[row])


view = None


def find(target):
    """What to show: the result of a cell, or an expression such as `df` or `model.wte.weight`."""
    names = shell().user_ns
    if "out" in target:
        try:
            return names["_oh"][target["out"]]
        except KeyError:
            raise Refused("The result of this cell isn't there any more. Run it again.") from None
    try:
        return eval(target["name"], shell().user_global_ns, names)
    except NameError as e:
        raise Refused(f"{e}. Run the cell that makes it first.") from None


def table(target, rows, cols, small=0, reload=False, index=None, filter=None, sort=None):
    """The cells in `rows` and `cols` (from, to), sorted and filtered. A table with no more
    than `small` cells comes whole."""
    global view
    if view is None or reload or view.target != target:
        view = None  # let go of the old one first
        view = View(target, find(target))
    view.lay_out(index, filter, sort)
    grid = view.grid
    total = grid.rows if view.at is None else len(view.at)
    if grid.rows * grid.cols <= small:
        rows, cols = (0, total), (0, grid.cols)
    first = min(max(rows[0], 0), total)
    at = view.rows_at(first, min(rows[1], total))
    left = min(max(cols[0], 0), grid.cols)
    return {
        "type": type(view.obj).__name__, "shape": list(view.obj.shape), "index": view.index, "array": isinstance(grid, ArrayGrid), "filtered": view.filtered,
        "all_rows": grid.rows, "rows": total, "cols": grid.cols, "first": first, "left": left,
        "labels": grid.labels(at), "columns": list(grid.block(at, left, min(cols[1], grid.cols))),
    }  # fmt: skip


def opened():
    if view is None or view.grid is None:
        raise Refused("The table was closed. Open it again.")
    return view.grid


def table_stats(col):
    return opened().stats(col, view.rows_at(None, None))


def table_cell(row, col):
    """The whole value: `copy` is what one would type, `text` is for reading."""
    value = opened().value(view.position(row), col)
    return {"copy": str(value), "text": full_text(value)}


def table_row(row):
    grid, r = opened(), view.position(row)
    values = (str(grid.value(r, c)) for c in range(grid.cols))
    return "\t".join(v.replace("\t", " ").replace("\n", " ") for v in values)


def close():
    global view
    view = None


def tables_of(count, code):
    """What of a cell can be opened as a table: its result, and for `df.head()` all of df."""
    out = []
    names = shell().user_ns
    result = names.get("_oh", {}).get(count)
    try:
        last = ast.parse(code).body[-1].value
    except (SyntaxError, IndexError, AttributeError):  # a %magic; not an expression
        last = None
    text = ast.unparse(last) if last and hasattr(ast, "unparse") else ""
    title = text if 0 < len(text) <= 40 else f"Out[{count}]"
    if is_table(result):
        out.append({"title": title, "target": {"out": count}})
    source = None
    if isinstance(last, ast.Call):
        if isinstance(last.func, ast.Attribute) and last.func.attr in ("head", "tail", "sample"):
            source = last.func.value
        elif isinstance(last.func, ast.Name) and last.func.id in ("display", "print") and last.args:
            source = last.args[0]
    if isinstance(source, ast.Name) and is_table(names.get(source.id)):
        out.append({"title": source.id, "target": {"name": source.id}})
    return out


QUESTIONS = {f.__name__: f for f in (variables, details, delete, table, table_stats, table_cell,
                                     table_row, close, tables_of)}  # fmt: skip
