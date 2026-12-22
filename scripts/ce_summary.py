#!/usr/bin/env python3
"""Read-only counterexample diff summary projector for tla-formal-gate.

Consumes already-parsed and validated TLC -tool frames passed directly from
check_tla.sh's primary parser (no second protocol scanner). Never modifies
verdict, reason, RESULT line, or exit code. On any unknown format, missing
field, inconsistency, or size budget overflow, returns a safe fallback_raw
dictionary.

Pure Python 3 standard library; no bytecode generation expected when loaded
via PYTHONDONTWRITEBYTECODE=1 or sys.dont_write_bytecode = True.
"""

import json
import re

MAX_VALUE_BYTES = 512
MAX_STATES_KEPT = 20
KEEP_HEAD = 10
KEEP_TAIL = 10
MAX_SUMMARY_BYTES = 16384
MAX_TOTAL_SUMMARIES_BYTES = 131072

_STATE_HEADER_RE = re.compile(r"^(\d+):\s+<(.+)>$")
_BACK_EDGE_RE = re.compile(r"^(\d+):\s*Back to state:\s*<(.+)>$")
_STUTTER_RE = re.compile(r"^(\d+):\s*Stuttering$")
_ACTION_LOC_RE = re.compile(r"\s+line\s+\d+,\s+col\s+\d+\s+to\s+line\s+\d+,\s+col\s+\d+\s+of\s+module\s+[A-Za-z_][A-Za-z0-9_]*$")
_VAR_ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$")
_INV_2107_RE = re.compile(r"^Invariant\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated by the initial state:\s*$")
_INV_2110_RE = re.compile(r"Invariant\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated")
_PROP_2116_RE = re.compile(r"Temporal property\s+([A-Za-z_][A-Za-z0-9_]*)\s+was violated")
_PROP_2112_RE = re.compile(r"Action property\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated")


def fallback_raw(reason, out_path=""):
    return {
        "parse_status": "fallback_raw",
        "reason": str(reason),
        "out_path": str(out_path or ""),
    }


def _clean_action_label(raw_label):
    lbl = raw_label.strip()
    lbl = _ACTION_LOC_RE.sub("", lbl).strip()
    return lbl if lbl else raw_label.strip()


def _check_balanced_value(val):
    """Conservatively verify balanced double-quotes and brackets ({}, [], <<>>, ()) in a TLC value string.

    Does not evaluate TLA+ expressions; returns (ok, reason).
    """
    stack = []
    in_str = False
    i = 0
    n = len(val)
    while i < n:
        ch = val[i]
        if in_str:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            i += 1
            continue
        if ch == "<" and i + 1 < n and val[i + 1] == "<":
            stack.append("<<")
            i += 2
            continue
        if ch == ">" and i + 1 < n and val[i + 1] == ">":
            if not stack or stack[-1] != "<<":
                return (False, "unbalanced_close_angle")
            stack.pop()
            i += 2
            continue
        if ch in "{[(":
            stack.append(ch)
        elif ch == "}":
            if not stack or stack[-1] != "{":
                return (False, "unbalanced_close_brace")
            stack.pop()
        elif ch == "]":
            if not stack or stack[-1] != "[":
                return (False, "unbalanced_close_bracket")
            stack.pop()
        elif ch == ")":
            if not stack or stack[-1] != "(":
                return (False, "unbalanced_close_paren")
            stack.pop()
        i += 1
    if in_str:
        return (False, "unclosed_string_quote")
    if stack:
        return (False, "unclosed_delimiter:%s" % stack[-1])
    return (True, "")


def _parse_var_block(lines):
    """Parse TLC state variable assignments from body lines (supports multi-line record/set/tuple and '=' inside quotes).

    Returns (ok, vars_dict_or_reason).
    """
    non_empty = [ln for ln in lines if ln.strip() != ""]
    if not non_empty:
        return (False, "empty_state_body")

    has_conj = any(ln.lstrip().startswith("/\\ ") or ln.lstrip() == "/\\" for ln in non_empty)
    entries = []

    if has_conj:
        cur_name = None
        cur_val_lines = []
        for ln in lines:
            stripped_leading = ln.lstrip()
            if stripped_leading.startswith("/\\ "):
                if cur_name is not None:
                    entries.append((cur_name, "\n".join(cur_val_lines).strip()))
                rest = stripped_leading[3:]
                m = _VAR_ASSIGN_RE.match(rest)
                if not m:
                    return (False, "unparsed_conjunct_assignment")
                cur_name = m.group(1)
                cur_val_lines = [m.group(2)]
            elif stripped_leading == "/\\":
                return (False, "bare_conjunct_marker")
            elif cur_name is None:
                if ln.strip() == "":
                    continue
                return (False, "unexpected_line_before_first_var")
            else:
                if ln.strip() == "":
                    continue
                # Continuation line must only appear while a delimiter/quote is open
                ok_so_far, _ = _check_balanced_value("\n".join(cur_val_lines))
                if ok_so_far:
                    return (False, "unexpected_continuation_after_balanced_value")
                cur_val_lines.append(ln.rstrip())
        if cur_name is not None:
            entries.append((cur_name, "\n".join(cur_val_lines).strip()))
    else:
        # Single-variable bare assignment (e.g. `x = 2` or multi-line `x = [a |-> 1,\n b |-> 2]`)
        first_idx = None
        for idx, ln in enumerate(lines):
            if ln.strip() != "":
                first_idx = idx
                break
        if first_idx is None:
            return (False, "empty_state_body")
        m = _VAR_ASSIGN_RE.match(lines[first_idx].strip())
        if not m:
            return (False, "unparsed_single_var_assignment")
        name = m.group(1)
        val_lines = [m.group(2)]
        for ln in lines[first_idx + 1:]:
            if ln.strip() == "":
                continue
            ok_so_far, _ = _check_balanced_value("\n".join(val_lines))
            if ok_so_far:
                return (False, "unexpected_continuation_after_balanced_value")
            val_lines.append(ln.rstrip())
        entries.append((name, "\n".join(val_lines).strip()))

    if not entries:
        return (False, "no_vars_parsed")

    out = {}
    for name, val in entries:
        if name in out:
            return (False, "duplicate_var:%s" % name)
        if not val:
            return (False, "empty_var_value:%s" % name)
        bal_ok, bal_rsn = _check_balanced_value(val)
        if not bal_ok:
            return (False, bal_rsn)
        if len(val.encode("utf-8", "replace")) > MAX_VALUE_BYTES:
            return (False, "value_too_large:%s" % name)
        out[name] = val
    return (True, out)


def _compute_diff(prev_vars, cur_vars):
    changed_vars = []
    changes = {}
    for k in sorted(cur_vars.keys()):
        if prev_vars is None:
            changed_vars.append(k)
            changes[k] = {"from": None, "to": cur_vars[k]}
        elif prev_vars.get(k) != cur_vars[k]:
            changed_vars.append(k)
            changes[k] = {"from": prev_vars.get(k), "to": cur_vars[k]}
    return (changed_vars, changes)


def summarize_counterexample(ce_ctx, out_path="", remaining_budget=MAX_TOTAL_SUMMARIES_BYTES):
    """Build a bounded read-only counterexample_summary dict from parsed frames.

    ce_ctx keys:
      - frames: list of {"code": int, "cls": int, "start_line": int, "text": str}
      - rc: int
      - reason: "VIOLATION_INVARIANT" | "VIOLATION_TEMPORAL" | "DEADLOCK"
      - violated_name: str
      - timed_out: bool (optional, default False)
      - overflow: bool (optional, default False)
      - completed: bool (optional, default True)
    """
    try:
        if not isinstance(ce_ctx, dict):
            return fallback_raw("invalid_context", out_path)
        if ce_ctx.get("timed_out", False):
            return fallback_raw("timed_out", out_path)
        if ce_ctx.get("overflow", False):
            return fallback_raw("output_overflow", out_path)
        if not ce_ctx.get("completed", True):
            return fallback_raw("incomplete_run", out_path)
        if remaining_budget <= 256:
            return fallback_raw("summary_budget_exceeded", out_path)

        reason = ce_ctx.get("reason", "")
        if reason not in ("VIOLATION_INVARIANT", "VIOLATION_TEMPORAL", "DEADLOCK"):
            return fallback_raw("unsupported_reason:%s" % reason, out_path)

        frames = ce_ctx.get("frames")
        if not isinstance(frames, list) or not frames:
            return fallback_raw("missing_frames", out_path)

        rc = ce_ctx.get("rc")
        violated_name = ce_ctx.get("violated_name", "")

        # Verify lifecycle frames (2185 once, 2186 once, no 2193 success)
        starts = [i for i, f in enumerate(frames) if f.get("code") == 2185]
        finishes = [i for i, f in enumerate(frames) if f.get("code") == 2186]
        successes = [i for i, f in enumerate(frames) if f.get("code") == 2193]
        if len(starts) != 1 or len(finishes) != 1 or successes:
            return fallback_raw("invalid_lifecycle_frames", out_path)
        start_idx = starts[0]
        finish_idx = finishes[0]
        if not (start_idx < finish_idx):
            return fallback_raw("lifecycle_order_invalid", out_path)

        # Locate decisive error frame matching reason & target
        err_candidates = [
            (i, f) for i, f in enumerate(frames)
            if f.get("code") in (2107, 2110, 2112, 2114, 2116)
        ]
        # Reject ambiguous mixed error frames or 2108 confused as 2107
        if len(err_candidates) != 1:
            if not err_candidates:
                return fallback_raw("missing_decision_frame", out_path)
            return fallback_raw("multiple_decision_frames", out_path)

        err_idx, err_fr = err_candidates[0]
        if not (start_idx < err_idx < finish_idx):
            return fallback_raw("decision_frame_outside_lifecycle", out_path)
        if err_fr.get("cls") != 1:
            return fallback_raw("decision_frame_bad_class", out_path)

        # Reject if any unexpected cls==1 non-header error frame also appears
        other_cls1 = [
            f.get("code") for i, f in enumerate(frames)
            if i != err_idx and f.get("cls") == 1 and f.get("code") not in (2121, 2264)
        ]
        if other_cls1:
            return fallback_raw("conflicting_error_frames", out_path)

        ecode = err_fr.get("code")
        etxt = err_fr.get("text", "")
        err_line = err_fr.get("start_line")
        if not isinstance(err_line, int) or err_line < 1:
            return fallback_raw("missing_frame_line", out_path)

        violation_kind = ""
        target = ""

        if reason == "VIOLATION_INVARIANT":
            if ecode == 2107:
                if rc != 12:
                    return fallback_raw("unexpected_rc:%s" % rc, out_path)
                lines_2107 = etxt.splitlines()
                if not lines_2107:
                    return fallback_raw("empty_2107_frame", out_path)
                m = _INV_2107_RE.match(lines_2107[0].strip())
                if not m:
                    return fallback_raw("unparsed_2107_header", out_path)
                target = m.group(1)
                if violated_name and violated_name != target:
                    return fallback_raw("target_mismatch", out_path)
                violation_kind = "INVARIANT"
            elif ecode == 2110:
                if rc != 12:
                    return fallback_raw("unexpected_rc:%s" % rc, out_path)
                m = _INV_2110_RE.search(etxt)
                if not m:
                    return fallback_raw("unparsed_2110_header", out_path)
                target = m.group(1)
                if violated_name and violated_name != target:
                    return fallback_raw("target_mismatch", out_path)
                violation_kind = "INVARIANT"
            else:
                return fallback_raw("frame_code_mismatch:%s" % ecode, out_path)
        elif reason == "DEADLOCK":
            if ecode != 2114:
                return fallback_raw("frame_code_mismatch:%s" % ecode, out_path)
            if rc != 11:
                return fallback_raw("unexpected_rc:%s" % rc, out_path)
            if violated_name and violated_name != "DEADLOCK":
                return fallback_raw("target_mismatch", out_path)
            target = "DEADLOCK"
            violation_kind = "DEADLOCK"
        elif reason == "VIOLATION_TEMPORAL":
            if ecode == 2116:
                if rc != 13:
                    return fallback_raw("unexpected_rc:%s" % rc, out_path)
                m = _PROP_2116_RE.search(etxt)
                if not m:
                    return fallback_raw("unparsed_2116_header", out_path)
                target = m.group(1)
                if violated_name and violated_name != target:
                    return fallback_raw("target_mismatch", out_path)
                violation_kind = "TEMPORAL"
            elif ecode == 2112:
                if rc not in (12, 13):
                    return fallback_raw("unexpected_rc:%s" % rc, out_path)
                m = _PROP_2112_RE.search(etxt)
                if not m:
                    return fallback_raw("unparsed_2112_header", out_path)
                target = m.group(1)
                if violated_name and violated_name != target:
                    return fallback_raw("target_mismatch", out_path)
                violation_kind = "ACTION_PROPERTY"
            else:
                return fallback_raw("frame_code_mismatch:%s" % ecode, out_path)

        # Extract states
        raw_states = []
        loop_to = None
        loop_action = None
        stuttering = False
        termination_frame_line = None

        if ecode == 2107:
            # Initial state invariant violation embedded directly in 2107 (no 2217/2122/2218 frames allowed)
            extra_trace = [f for f in frames if f.get("code") in (2217, 2122, 2218)]
            if extra_trace:
                return fallback_raw("unexpected_trace_frames_with_2107", out_path)
            ok, parsed_vars = _parse_var_block(etxt.splitlines()[1:])
            if not ok:
                return fallback_raw(parsed_vars, out_path)
            raw_states.append({
                "step_index": 1,
                "action": "Initial predicate",
                "frame_line": err_line,
                "vars": parsed_vars,
            })
        else:
            # Strictly walk frames between decision frame (err_idx) and finish frame (finish_idx) in original order
            state_frames = []
            term_frame = None
            for pos_i, fr in enumerate(frames):
                fc = fr.get("code")
                if fc in (2217, 2122, 2218):
                    if not (err_idx < pos_i < finish_idx):
                        return fallback_raw("trace_frame_outside_decision_finish:%d" % fc, out_path)
                    if fr.get("cls") != 4:
                        return fallback_raw("trace_frame_bad_class:%d:%s" % (fc, fr.get("cls")), out_path)
                    if fc == 2217:
                        if term_frame is not None:
                            return fallback_raw("state_frame_after_termination", out_path)
                        state_frames.append(fr)
                    else:
                        if term_frame is not None:
                            return fallback_raw("duplicate_termination_frame", out_path)
                        term_frame = fr

            if not state_frames:
                return fallback_raw("missing_state_frames", out_path)

            # Finite safety traces (INVARIANT/DEADLOCK) MUST NOT carry cycle/stuttering termination frames
            if ecode in (2110, 2114) and term_frame is not None:
                return fallback_raw("unexpected_termination_on_safety_trace:%d" % term_frame.get("code"), out_path)
            if ecode == 2116 and term_frame is None:
                return fallback_raw("missing_temporal_termination", out_path)

            back_frames = [term_frame] if (term_frame is not None and term_frame.get("code") == 2122) else []
            stutter_frames = [term_frame] if (term_frame is not None and term_frame.get("code") == 2218) else []

            expected_idx = 1
            var_key_set = None
            for sf in state_frames:
                sline = sf.get("start_line")
                if not isinstance(sline, int) or sline < 1:
                    return fallback_raw("missing_state_frame_line", out_path)
                slines = sf.get("text", "").splitlines()
                # Trim leading blank lines if any
                first_non_empty = None
                for k, ln in enumerate(slines):
                    if ln.strip() != "":
                        first_non_empty = k
                        break
                if first_non_empty is None:
                    return fallback_raw("empty_2217_frame", out_path)
                mh = _STATE_HEADER_RE.match(slines[first_non_empty].strip())
                if not mh:
                    return fallback_raw("unparsed_2217_header", out_path)
                sidx = int(mh.group(1))
                if sidx != expected_idx:
                    return fallback_raw("non_consecutive_state_index:%d!=%d" % (sidx, expected_idx), out_path)
                expected_idx += 1
                action_label = _clean_action_label(mh.group(2))
                ok, parsed_vars = _parse_var_block(slines[first_non_empty + 1:])
                if not ok:
                    return fallback_raw(parsed_vars, out_path)
                if var_key_set is None:
                    var_key_set = set(parsed_vars.keys())
                elif set(parsed_vars.keys()) != var_key_set:
                    return fallback_raw("var_set_mismatch_at_state:%d" % sidx, out_path)
                raw_states.append({
                    "step_index": sidx,
                    "action": action_label,
                    "frame_line": sline,
                    "vars": parsed_vars,
                })

            if back_frames:
                bf = back_frames[0]
                bline = bf.get("start_line")
                if not isinstance(bline, int) or bline < 1:
                    return fallback_raw("missing_back_edge_line", out_path)
                btxt = bf.get("text", "").strip()
                mb = _BACK_EDGE_RE.match(btxt)
                if not mb:
                    return fallback_raw("unparsed_2122_frame", out_path)
                loop_to = int(mb.group(1))
                if loop_to < 1 or loop_to > len(raw_states):
                    return fallback_raw("loop_to_out_of_range:%d" % loop_to, out_path)
                loop_action = _clean_action_label(mb.group(2))
                termination_frame_line = bline
            elif stutter_frames:
                stf = stutter_frames[0]
                stline = stf.get("start_line")
                if not isinstance(stline, int) or stline < 1:
                    return fallback_raw("missing_stutter_line", out_path)
                sttxt = stf.get("text", "").strip()
                ms = _STUTTER_RE.match(sttxt)
                if not ms:
                    return fallback_raw("unparsed_2218_frame", out_path)
                st_idx = int(ms.group(1))
                if st_idx != len(raw_states) + 1:
                    return fallback_raw("stutter_index_mismatch:%d!=%d" % (st_idx, len(raw_states) + 1), out_path)
                stuttering = True
                termination_frame_line = stline

        total_states = len(raw_states)
        if total_states > MAX_STATES_KEPT:
            keep_indices = list(range(KEEP_HEAD)) + list(range(total_states - KEEP_TAIL, total_states))
            truncated = True
            omitted_range = [KEEP_HEAD + 1, total_states - KEEP_TAIL]
        else:
            keep_indices = list(range(total_states))
            truncated = False
            omitted_range = None

        steps = []
        for pos in keep_indices:
            st = raw_states[pos]
            prev_vars = raw_states[pos - 1]["vars"] if pos > 0 else None
            changed_vars, changes = _compute_diff(prev_vars, st["vars"])
            steps.append({
                "step_index": st["step_index"],
                "action": st["action"],
                "frame_line": st["frame_line"],
                "changed_vars": changed_vars,
                "changes": changes,
            })

        summary = {
            "parse_status": "ok",
            "violation_kind": violation_kind,
            "target": target,
            "step_count": total_states,
            "truncated": truncated,
            "omitted_range": omitted_range,
            "loop_to": loop_to,
            "loop_action": loop_action,
            "stuttering": stuttering,
            "termination_frame_line": termination_frame_line,
            "violation_frame_line": err_line,
            "out_path": str(out_path or ""),
            "steps": steps,
        }

        encoded_len = summary_byte_size(summary)
        cap = min(MAX_SUMMARY_BYTES, remaining_budget)
        if encoded_len > cap:
            return fallback_raw("summary_size_exceeded:%d>%d" % (encoded_len, cap), out_path)
        return summary
    except Exception as exc:
        return fallback_raw("helper_exception:%s" % type(exc).__name__, out_path)


def summary_byte_size(summary, indent_level=0):
    """Exact UTF-8 byte size of summary when serialized with check_tla.sh's indent=2 format."""
    try:
        raw = json.dumps(summary, indent=2, ensure_ascii=False)
        if indent_level > 0:
            pad = " " * indent_level
            lines = raw.splitlines()
            raw = "\n".join([lines[0]] + [pad + ln for ln in lines[1:]])
        return len(raw.encode("utf-8"))
    except Exception:
        return 0
