defmodule Toxic2.Parser do
  @moduledoc """
  Parser core (see `TOXIC_2.md` → Parser; Migration Phases #5–#8).

  Covers a top-level **expression list** of literals, identifiers/aliases, atoms, prefix/infix
  **operators**, parentheses, **lists `[...]`** (incl. keyword pairs), **tuples `{...}`**, **paren
  calls `f(...)`**, **dot/remote/anon calls** (`a.b`, `Foo.bar(...)`, `a.(...)`), **alias chains**
  (`Foo.Bar`), **maps/structs** (`%{...}`, `%Name{...}`, incl. `|` update), **bitstrings**
  (`<<...>>`), **access** (`a[b]`), and **no-parens calls** (`f a, b`, `f g a, b` → `f(g(a,b))`,
  `f -1` vs `f - 1`). It builds a **green CST only** (`Toxic2.CST`) — never the Elixir AST, and no
  AST quirks (those belong to lowering, phase 6).

  Expression-class context (`ctx`) is load-bearing for no-parens calls: `:no_parens` (statement /
  paren-call arg) permits many comma-separated args; `:matched` (operator operands, container
  elements) permits a single arg.

  Design (per the spec):

  - **Pratt for operators only** (P8). Precedences come from `Toxic2.Precedence` (pinned to
    `elixir_parser.yrl`). Left-assoc parses its RHS at `prec + 1`, right-assoc at `prec`.
  - **Cursor = integer index** over `Toxic2.Tokens` (P6). All state — `i`, the diagnostics
    accumulator, `next_id`, and a `fuel` backstop — is threaded as plain scalars/lists (P7).
    Returns are the fixed tuple `{cst, i, diags, next_id, fuel}`.
  - **Tolerant-only** (P1): every path produces a node. An unexpected token becomes an error
    leaf (consumed for forward progress) or a `:missing` node, plus one diagnostic — never a
    raise, never a second diagnostic for the same lexer `:error` token (sole transport, P3).
  - **No speculation yet**: phase 5 is single-pass; a checkpoint would be just a saved `i`.

  Newlines: a newline is allowed *after* a binary operator (RHS may be on the next line), but is
  **not** skipped when looking for the next infix operator — a newline there ends the expression
  (matching Elixir). EOE (`:eol` / `:";"`) separates top-level expressions.

  Also covers anonymous functions **`fn ... -> ... end`** and **`do`/`end` blocks** (`if`, `case`,
  `cond`, `receive`, `try`, `with`, `foo do ... end`) — multi-clause, `when` guards, block labels
  (`else`/`catch`/`rescue`/`after`), and statement-or-stab-clause bodies. The do-block attaches to
  the outer call (`foo bar do end` => `foo(bar, do: ...)`).

  Also: **`&` capture** — `&N` (the atomic `:capture_int` leaf → `{:&, _, [N]}`) and `&<expr>`
  (a low-precedence unary, family `capture_op` at 90 → `{:&, _, [operand]}`), so `&foo/1`,
  `&Mod.fun/2`, `&(&1 + &2)` work.

  Chained/double-parens calls `f(a)(b)` / `a.b()()` are handled with Elixir's "at most two paren
  groups per base" rule (a third, or a call on an alias/access/container, is an error).

  Also: multi-statement parens `(a; b)` => block; maps/structs with bare-expression entries
  (`%{x}`, `%Foo{x}`); struct bases beyond aliases (`%mod{}`, `%nil{}`, spaced `% (){}`);
  dot-quoted remote calls (`a."foo"`); quoted keyword keys (`"foo": 1`); operator-named keyword
  keys (`<<>>: 1`, `+: 1`); unicode identifiers/atoms (`café`, `:αβγ` — the lexer carries the NFC
  name); a no-parens-call keyword value must be last (`f(a: g b, c)` rejected); `&` capture;
  `..//` step range.
  """

  alias Toxic2.{CST, Diagnostics, LexError, Precedence, Tokens}

  @elixir_1_21 Version.match?(System.version(), ">= 1.21.0-dev")

  # Narrow inlining of the tiny LOCAL span builders on the hot node-construction path (A/B-measured).
  @compile {:inline, merge: 2, merge_tt: 3, merge_ct: 3, merge_tc: 3}

  # Parser-LOCAL token-view reads. `Tokens.kind/value/token/at_eof?` are cross-module, so a callee-
  # module `@compile :inline` can't reach them — and `Tokens.kind/2` alone was ~12 % of ALL calls.
  # These read the view tuple `{toks, size, _cont}` directly and inline into the hot dispatch.
  @compile {:inline, tk: 2, tv: 2, tt: 2, t_eof?: 2}

  defp tk({toks, size, _cont}, i) when i >= 0 and i < size, do: elem(elem(toks, i), 0)
  defp tk(_t, _i), do: :eof

  defp tv({toks, size, _cont}, i) when i >= 0 and i < size, do: elem(elem(toks, i), 5)
  defp tv(_t, _i), do: nil

  defp tt({toks, size, _cont}, i) when i >= 0 and i < size, do: elem(toks, i)
  defp tt(_t, _i), do: :eof

  defp t_eof?({_toks, size, _cont}, i), do: i >= size

  # Parser-LOCAL CST reads + the two hottest tiny remote helpers (`Tokens.span/2` was ~97k calls,
  # `CST.token/1` ~79k — both trivial bodies). Constructors that do real work (`CST.node`,
  # `CST.missing`) stay remote.
  @compile {:inline, tspan: 2, ctoken: 1, ctag: 1, ckind: 1, cchildren: 1, ctoki: 1, cspan: 1}

  defp tspan(t, i) do
    case tt(t, i) do
      :eof -> nil
      tok -> {elem(tok, 1), elem(tok, 2), elem(tok, 3), elem(tok, 4)}
    end
  end

  defp ctoken(index), do: {:token, index, 0, []}

  defp ctag(cst), do: elem(cst, 0)

  defp ckind({:node, kind, _sp, _ch, _f, _d}), do: kind
  defp ckind({:missing, expected, _ai, _f, _d}), do: expected
  defp ckind({:token, _i, _f, _d}), do: :token

  defp cchildren({:node, _k, _sp, ch, _f, _d}), do: ch
  defp cchildren(_leaf), do: []

  defp ctoki({:token, i, _f, _d}), do: i
  defp ctoki(_cst), do: nil

  defp cspan({:node, _k, sp, _ch, _f, _d}), do: sp
  defp cspan(_leaf), do: nil

  @fuel_base 1_000

  @atomic_kinds [:int, :flt, :char, :atom, :literal, :identifier, :capture_int]

  # A map key / update base is parsed stopping before `|` (pipe_op 70) so the update separator
  # isn't swallowed as a binary operator.
  @map_key_bp 71

  # A struct name is a primary (alias chain / var); parse it above all operator precedences so
  # only nud + dot postfixes apply, never a trailing binary op or the `{`.
  @struct_name_bp 1_000

  # A clause pattern is parsed stopping before `when` (when_op 50), so the guard isn't swallowed.
  @clause_pattern_bp 51

  @type result :: {CST.t(), [Toxic2.Diagnostic.t()]}

  @doc """
  Tokenize `source` and parse it. Returns `{cst, diagnostics}` where `diagnostics` is the single
  combined stream (lexer warnings + parser diagnostics), ordered by source position. The lowerer
  contributes its diagnostics in phase 6.
  """
  @spec parse(binary(), keyword()) :: result()
  def parse(source, opts \\ []) when is_binary(source) do
    {view, lex_notices} = Tokens.from_source(source, opts)
    {cst, parser_diags} = parse_tokens(view)
    {lex_diags, _nid} = Diagnostics.number(lex_notices, Diagnostics.next_id(parser_diags))
    {cst, Diagnostics.merge_sorted([lex_diags, parser_diags])}
  end

  @doc "Parse a prepared `Toxic2.Tokens` view into `{cst, diagnostics}`."
  @spec parse_tokens(Tokens.t()) :: result()
  def parse_tokens(view) do
    {diags, nid} = Diagnostics.new()
    fuel = Tokens.size(view) * 4 + @fuel_base
    {cst, _i, diags, _nid, _fuel} = parse_expr_list(view, 0, diags, nid, fuel)
    {cst, Diagnostics.to_list(diags)}
  end

  # --- expression list (top level) ---------------------------------------

  defp parse_expr_list(t, i, diags, nid, fuel) do
    i = skip_eoe(t, i)
    {exprs, i, diags, nid, fuel} = collect(t, i, [], diags, nid, fuel)
    {CST.node(:expr_list, list_span(t, exprs), exprs, nil, nil), i, diags, nid, fuel}
  end

  defp collect(t, i, acc, diags, nid, fuel) do
    cond do
      fuel <= 0 -> {:lists.reverse(acc), i, diags, nid, fuel}
      t_eof?(t, i) -> {:lists.reverse(acc), i, diags, nid, fuel}
      true -> collect_one(t, i, acc, diags, nid, fuel)
    end
  end

  defp collect_one(t, i, acc, diags, nid, fuel) do
    # Statement position is a `:no_parens` context: `f a, b` is a multi-arg no-parens call.
    {expr, i2, diags, nid, fuel} = parse_expr(t, i, 0, :no_parens, diags, nid, fuel - 1)
    # Forward-progress guard: parse_expr always advances on real input, but never loop.
    i2 = if i2 > i, do: i2, else: i + 1
    {i3, diags, nid} = end_statement(t, i2, diags, nid)
    collect(t, i3, [expr | acc], diags, nid, fuel)
  end

  # A statement must end at EOE / EOF. Anything else is a leftover token on the same line that
  # no grammar routine consumed (`1 2`, `Foo bar`) — an error; skip to the next boundary.
  defp end_statement(t, i, diags, nid) do
    case tk(t, i) do
      k when k in [:eol, :";"] ->
        {skip_eoe(t, i), diags, nid}

      :eof ->
        {i, diags, nid}

      # A leftover lexer error token: report the lexer error (sole transport, P3), don't restate.
      :error ->
        {_id, diags, nid} = emit_lex_error(t, i, diags, nid)
        {skip_to_eoe(t, i + 1), diags, nid}

      k ->
        {_id, diags, nid} =
          Diagnostics.emit(diags, nid, :parser, :error, :unexpected_token, tok_span(t, i), %{
            kind: k
          })

        # Don't discard the leftover tokens — leave the cursor in place so the caller's collect
        # loop re-parses them as the next statement (`1 2` recovers as two statements). The
        # leftover may carry meaning (an IDE cursor marker, a half-typed expression).
        {i, diags, nid}
    end
  end

  defp skip_to_eoe(t, i) do
    case tk(t, i) do
      k when k in [:eol, :";"] -> skip_eoe(t, i)
      :eof -> i
      _ -> skip_to_eoe(t, i + 1)
    end
  end

  # --- Pratt ------------------------------------------------------------

  # `parse_expr` is the hottest path. Each of the three post-prefix combinators (`postfix`,
  # `maybe_no_parens`, `maybe_do_block`) returns a fresh `{lhs, i, diags, nid, fuel}` state tuple
  # EVEN WHEN IT DOES NOTHING — tprof showed those no-op tuples are a big share of parser allocation.
  # `postfix` loops internally so we keep it unguarded, but the other two are gated by their exact
  # entry predicate and only CALLED when they'll do work; otherwise we tail-call onward with the
  # variables unchanged, allocating nothing. Behaviour-preserving (the guards equal the combinators'
  # own `if`/`cond` conditions).
  defp parse_expr(t, i, min_bp, ctx, diags, nid, fuel) do
    {lhs, i, diags, nid, fuel} = parse_prefix(t, i, ctx, diags, nid, fuel)

    # `postfix` loops internally and applies often (every paren call), so guarding its entry only
    # double-evaluates its predicate — left unguarded. The next two combinators ARE worth gating.
    {lhs, i, diags, nid, fuel} = postfix(t, i, lhs, ctx, diags, nid, fuel)
    parse_expr_np(t, i, lhs, min_bp, ctx, diags, nid, fuel)
  end

  defp parse_expr_np(t, i, lhs, min_bp, ctx, diags, nid, fuel) do
    if np_callee?(lhs, t) and np_arg_start?(t, lhs, i, ctx) do
      {lhs, i, diags, nid, fuel} = maybe_no_parens(t, i, lhs, ctx, diags, nid, fuel)
      parse_expr_do(t, i, lhs, min_bp, ctx, diags, nid, fuel)
    else
      parse_expr_do(t, i, lhs, min_bp, ctx, diags, nid, fuel)
    end
  end

  defp parse_expr_do(t, i, lhs, min_bp, ctx, diags, nid, fuel) do
    if ctx not in [:no_parens_arg, :struct_name] and do_block_ahead?(t, i) do
      {lhs, i, diags, nid, fuel} = maybe_do_block(t, i, lhs, ctx, diags, nid, fuel)
      led(t, i, lhs, min_bp, ctx, diags, nid, fuel)
    else
      led(t, i, lhs, min_bp, ctx, diags, nid, fuel)
    end
  end

  defp do_block_ahead?(t, i),
    do: tk(t, i) == :do or tk(t, skip_eols(t, i)) == :do

  # `<call> do ... end`: the do-block attaches to the call as a trailing `[do: ..., else: ...]`
  # keyword list. Suppressed in `:no_parens_arg` so the do attaches to the OUTER call:
  # `foo bar do end` => `foo(bar, do: ...)`, not `foo(bar(do: ...))`. The `do` may sit on the NEXT
  # line after a multi-line head (`def f(x) when g\ndo … end`), but only for a call that already
  # has args (a node) — a bare callee on its own line does not take a newline `do` (`foo\ndo` is
  # invalid), so a same-line `do` is needed there.
  defp maybe_do_block(t, i, lhs, ctx, diags, nid, fuel) do
    cond do
      # `:struct_name`: upstream's `map_base_expr` has no block member, so `%if a do b end{}`
      # must leave the `do` unconsumed and fail the struct-body check (K5).
      ctx in [:no_parens_arg, :struct_name] ->
        {lhs, i, diags, nid, fuel}

      tk(t, i) == :do and do_attachable?(lhs, t) ->
        attach_do_block(t, i, lhs, diags, nid, fuel)

      tk(t, skip_eols(t, i)) == :do and do_attachable_node?(lhs) ->
        attach_do_block(t, skip_eols(t, i), lhs, diags, nid, fuel)

      true ->
        {lhs, i, diags, nid, fuel}
    end
  end

  defp attach_do_block(t, do_i, lhs, diags, nid, fuel) do
    {db, j, diags, nid, fuel} = parse_do_block(t, do_i, diags, nid, fuel)
    {attach_do(t, lhs, db, j), j, diags, nid, fuel}
  end

  defp do_attachable?({:token, idx, _f, _d}, t), do: tk(t, idx) == :identifier
  defp do_attachable?(lhs, _t), do: do_attachable_node?(lhs)

  # A call NODE (has args / parens) — the only form that takes a `do` on a following line.
  defp do_attachable_node?({:node, k, _sp, _ch, _f, _d})
       when k in [:call, :np_call, :remote_call, :anon_call],
       do: true

  defp do_attachable_node?(_lhs), do: false

  defp attach_do(t, lhs, db, end_i) do
    span = merge_ct(t, lhs, end_i - 1)

    case lhs do
      {:token, _idx, _f, _d} ->
        CST.node(:call, span, [lhs, db], :matched, nil)

      {:node, k, _sp, children, _f, _d} ->
        CST.node(k, span, Enum.concat(children, [db]), :matched, nil)
    end
  end

  # No-parens call: a bare identifier callee followed (with a space, same line) by an argument.
  # In a `:no_parens` context (statement / paren-call arg) it takes many comma-separated args;
  # elsewhere (`:matched`: operator operands, container elements) it takes a single arg. Args are
  # themselves parsed in `:no_parens`, so `f g a, b` makes the inner call absorb the commas
  # (`f(g(a, b))`, outer arity 1).
  defp maybe_no_parens(t, i, lhs, ctx, diags, nid, fuel) do
    if np_callee?(lhs, t) and np_arg_start?(t, lhs, i, ctx) do
      {arg, j, is_kw, diags, nid, fuel} = parse_np_arg(t, i, diags, nid, fuel)

      # `:matched` normally caps a no-parens call at one arg, but a trailing `do` block makes a
      # multi-arg call unambiguous even there (`[for x <- a, y <- b do … end]`), so collect many.
      {args, k, diags, nid, fuel} =
        if ctx in [:no_parens, :no_parens_arg] or np_call_has_do?(t, j, 0),
          do: np_more_args(t, j, [arg], is_kw, diags, nid, fuel),
          else: {[arg], j, diags, nid, fuel}

      {build_np_call(t, lhs, args, k), k, diags, nid, fuel}
    else
      {lhs, i, diags, nid, fuel}
    end
  end

  # Is this no-parens call (args starting at `i`) terminated by a depth-0 `do` block before any
  # closer / end-of-expression? Such a call may carry many args even in a `:matched` position.
  defp np_call_has_do?(t, i, depth), do: np_call_has_do?(t, i, depth, :eol)

  defp np_call_has_do?(t, i, depth, prev) do
    k = tk(t, i)

    cond do
      # A reserved word as a dot member (`a.do`, `a.end`) is a name, not a block delimiter.
      prev == :dot and k in [:end, :do, :fn, :block_label] -> np_call_has_do?(t, i + 1, depth, k)
      k == :do and depth == 0 -> true
      k == :eof -> false
      depth == 0 and k in [:eol, :";", :")", :"]", :"}", :">>", :end, :stab_op] -> false
      true -> np_call_has_do?(t, i + 1, depth + depth_delta(k), k)
    end
  end

  # Additional comma-separated args. A newline is allowed after the comma (`f a,\n b`), and
  # keyword pairs must come last.
  defp np_more_args(t, i, args, seen_kw, diags, nid, fuel) do
    if tk(t, i) == :"," do
      {arg, j, is_kw, diags, nid, fuel} = parse_np_arg(t, skip_eols(t, i + 1), diags, nid, fuel)

      pending =
        []
        |> cons_check(no_parens_strict_error(t, arg))
        |> cons_check(kw_last_error(seen_kw, is_kw, t, arg))

      case pending do
        [] ->
          np_more_args(t, j, [arg | args], seen_kw or is_kw, diags, nid, fuel)

        _ ->
          {diags, nid} = emit_checks(pending, diags, nid)
          np_more_args(t, j, [arg | args], seen_kw or is_kw, diags, nid, fuel)
      end
    else
      {:lists.reverse(args), i, diags, nid, fuel}
    end
  end

  # A non-first argument of a no-parens call may not itself be a no-parens MANY / ambiguous-one call
  # (`foo a, bar b, c` is ambiguous between `foo(a, bar(b, c))` and `foo(a, bar(b), c)`). Elixir's
  # grammar rejects it via `error_no_parens_many_strict`; parentheses are required. We diagnose it
  # (tolerant: the best-effort AST still nests the inner call). The call may also sit under
  # operator chains (`assert x == y, "e " <> inspect x, label: "x"` — the inner `inspect` absorbed
  # the comma), hence the rightmost-operand descent.
  defp no_parens_strict_error(t, arg) do
    if embedded_no_parens_many?(arg),
      do: {:error, :ambiguous_no_parens, cst_span(t, arg), %{}}
  end

  # The rightmost operand through binary/unary operator chains — the position where upstream's
  # greedy no-parens call would have absorbed a following comma. A paren, container, or do-block
  # call seals the chain (they are their own leaf).
  defp rightmost_operand({:node, :binary_op, _sp, [_l, _op, rhs], _f, _d}),
    do: rightmost_operand(rhs)

  defp rightmost_operand({:node, :unary_op, _sp, [_op, operand], _f, _d}),
    do: rightmost_operand(operand)

  # The fused `not in` comparison is a binary op with its own CST kind — descend like one, so
  # keyword absorption and the strict ambiguity checks see through `a not in f x: 1`.
  defp rightmost_operand({:node, :not_in_op, _sp, [_l, rhs], _f, _d}),
    do: rightmost_operand(rhs)

  defp rightmost_operand(node), do: node

  # Does the expression END in a bare no-parens call (any arity)? In a `:matched` position
  # (container element, map entry) upstream absorbs a following comma into that call and then
  # rejects, so `[1, 2 + bar 3, 4]` is an error even though toxic2 parses `bar 3` as one arg.
  defp trailing_np_call?(node) do
    leaf = rightmost_operand(node)
    CST.category(leaf) == :no_parens and not has_do_block?(leaf)
  end

  # Does the expression END in a no-parens MANY / ambiguous-one call? In an absorbing position
  # (parens-call / no-parens-call argument, fn head) the inner call has already taken the commas,
  # so a multi-arg inner call marks upstream's `error_no_parens_many_strict`. A `when` with a bare
  # keyword RHS is itself a `no_parens_expr` (`no_parens_expr -> matched_expr when_op
  # call_args_no_parens_kw`), and `when` binds loosest, so it can only sit at the ROOT (K6).
  defp embedded_no_parens_many?(node),
    do: when_kw_root?(node) or no_parens_expr?(rightmost_operand(node))

  # The `x when a: 1` shape — a binary node whose RHS is the synthesized bare-keyword `:kw_list`
  # (built only by `when_kw_rhs`).
  defp when_kw_root?({:node, :binary_op, _sp, [_l, _op, {:node, :kw_list, _, _, _, _}], _f, _d}),
    do: true

  defp when_kw_root?(_node), do: false

  # A `no_parens_expr` in the grammar: a no-parens call with several args (`a, b` → no_parens_many)
  # or a single argument that is itself a no-parens expr (`g a, b` → no_parens_one_ambig). A plain
  # single-arg call (`f a`) is a `matched_expr`, which is fine.
  defp no_parens_expr?(arg) do
    kind = ctag(arg) == :node and ckind(arg)

    if kind in [:np_call, :remote_call] and CST.category(arg) == :no_parens do
      args = np_call_args(kind, cchildren(arg))

      # a trailing run of keyword pairs is ONE argument (`f a: 1, b: 2` is `call_args_no_parens_kw`,
      # a single kw-list arg), so it is NOT `no_parens_many`; only ≥2 positional groups are.
      {kws, positional} = Enum.split_with(args, &kw_pair_node?/1)
      groups = length(positional) + if kws == [], do: 0, else: 1

      cond do
        positional != [] and groups >= 2 -> true
        match?([_], positional) and kws == [] -> no_parens_expr?(hd(positional))
        true -> false
      end
    else
      false
    end
  end

  defp np_call_args(:np_call, [_callee | args]), do: args
  defp np_call_args(:remote_call, [_base, _name | args]), do: args
  defp np_call_args(_kind, _children), do: []

  # The two per-operator ambiguity warnings, in emit order.
  defp infix_warnings(t, i, lhs, rhs) do
    []
    |> cons_check(no_parens_after_do_warning(t, i, lhs, rhs))
    |> cons_check(ambiguous_pipe_warning(t, i, rhs))
  end

  # `a |> b c` — piping into a no-parens CALL is ambiguous (does `c` belong to `b` or the pipe?);
  # Elixir warns. `a |> b` (no call) and `a |> b(c)` (parens) are fine. Fires for any arrow op.
  defp ambiguous_pipe_warning(t, i, rhs) do
    if tk(t, i) == :arrow_op and np_call?(rhs),
      do: {:warning, :ambiguous_pipe, tspan(t, i), %{}}
  end

  defp np_call?(node) do
    kind = ctag(node) == :node and ckind(node)

    kind in [:np_call, :remote_call] and CST.category(node) == :no_parens and
      np_call_args(kind, cchildren(node)) != []
  end

  # `foo do end <- bar baz, x` — an expression ending in a `do…end` block, followed by an operator
  # whose RHS is a multi-arg no-parens call, is ambiguous; Elixir warns to add parentheses. The RHS
  # must be a `no_parens_expr` (so `foo do end <- bar baz` with a single arg does NOT warn), and the
  # LHS must carry a do-block (so `fn -> x end <- …`, which is not a do-block call, is excluded).
  defp no_parens_after_do_warning(t, i, lhs, rhs) do
    if has_do_block?(lhs) and no_parens_expr?(rhs),
      do: {:warning, :no_parens_after_do_op, tspan(t, i), %{}}
  end

  # Build the no-parens call, marking it `:no_parens` (so a container can detect the ambiguous
  # `[f a, b]`). A plain identifier callee becomes `:np_call`; a bare remote (`a.b`) gains args.
  defp build_np_call(t, lhs, args, end_i) do
    span = merge_ct(t, lhs, end_i - 1)

    case lhs do
      {:node, :remote_call, _sp, [base, name], _f, _d} ->
        CST.node(:remote_call, span, [base, name | args], :no_parens, nil)

      _ ->
        CST.node(:np_call, span, [lhs | args], :no_parens, nil)
    end
  end

  # A no-parens argument is a keyword pair or a full expression, parsed in `:no_parens`. Returns
  # the node, next index, and whether it was a keyword pair (for keyword-last enforcement).
  defp parse_np_arg(t, i, diags, nid, fuel) do
    if tk(t, i) == :kw_identifier do
      key = ctoken(i)
      # A newline is allowed after `key:` before the value (`[a:\n1]`, `f(a:\n1)`).
      {val, j, diags, nid, fuel} =
        parse_expr(t, skip_eols(t, i + 1), 0, :no_parens_arg, diags, nid, fuel - 1)

      node =
        CST.node(:kw_pair, merge_tc(t, i, val), [key, val], :matched, nil)

      {node, j, true, diags, nid, fuel}
    else
      {expr, j, diags, nid, fuel} = parse_expr(t, i, 0, :no_parens_arg, diags, nid, fuel - 1)

      if quoted_kw?(t, j) do
        {node, k, diags, nid, fuel} =
          parse_quoted_kw(t, expr, j, :no_parens_arg, diags, nid, fuel)

        {node, k, true, diags, nid, fuel}
      else
        {expr, j, false, diags, nid, fuel}
      end
    end
  end

  # A no-parens callee is a bare identifier, or a bare remote (`a.b` with no args yet).
  # Operator families that may name a function reference (`op/arity`). `->`, `=>` and the structural
  # `.` are excluded (`->/2` etc. are not captures). `..`/`...` (`range_op`/`ellipsis_op`) ARE valid
  # here: Elixir's tokenizer re-emits an operator followed by `/arity` in capture position as an
  # identifier, so `&../2` yields the identifier-shaped `{:.., _, nil}` (args nil), exactly as the
  # other op refs lower (`op_ref` => `{op_atom, meta, nil}`).
  @op_ref_kinds [
    :dual_op,
    :mult_op,
    :concat_op,
    :comp_op,
    :rel_op,
    :arrow_op,
    :and_op,
    :or_op,
    :xor_op,
    :power_op,
    :in_op,
    :when_op,
    :unary_op,
    :pipe_op,
    :type_op,
    :match_op,
    :in_match_op,
    :ternary_op,
    :range_op,
    :ellipsis_op,
    # `&/1` is a reference to the capture operator itself (`& &/1` => `&(&/1)`); upstream
    # accepts it anywhere an operator ref is legal (`f(&/1)`).
    :capture_op
  ]

  defp op_ref_slash?(t, i), do: tk(t, i) == :mult_op and tv(t, i) == :/

  defp np_callee?({:token, idx, _f, _d}, t), do: tk(t, idx) == :identifier

  # A bare `a.b` (dot_identifier) may take no-parens args; a COMPLETED zero-arg parens call
  # `a.b()` has the same two-child shape but its span extends past the name to the `)` — the yrl
  # only admits dot_identifier/dot_op_identifier as no-parens callees, never a parens_call, so
  # `a.b() 1` must stay an error rather than silently become `a.b(1)`.
  # Positions are compared field by field: a span-less node falls through to `false` exactly as
  # the old `span_end/1` nil check did, and neither side builds a throwaway end-position tuple.
  defp np_callee?({:node, :remote_call, {_, _, el, ec}, [_base, name], _f, _d}, t),
    do: cst_ends_at?(t, name, el, ec)

  defp np_callee?(_lhs, _t), do: false

  # Can a no-parens argument start at `i`, given the callee `lhs`? Once the tokenizer has emitted a
  # separate primary/prefix token, the yrl does not require whitespace (`f{1}`, `f%{}`, `f~s(x)`,
  # `f!x`, `Kernel.+1`). Leading adjacent `+`/`-` remain infix (`f-1`), while `(` and `[` have
  # already been reserved for paren-call/access postfixes.
  # The callee's end and the token's start are read field by field (this runs for every candidate
  # no-parens call): the old `{cst_span(t, lhs), tspan(t, i)}` match built two span tuples plus the
  # pair holding them, on a path that only ever compares four integers.
  defp np_arg_start?(t, lhs, i, ctx) do
    case tt(t, i) do
      :eof -> false
      tok -> np_callee_end(t, lhs, i, ctx, elem(tok, 1), elem(tok, 2))
    end
  end

  defp np_callee_end(t, {:token, li, _f, _d} = lhs, i, ctx, sl, sc) do
    case tt(t, li) do
      :eof -> false
      ltok -> np_arg_at(t, lhs, i, ctx, elem(ltok, 3), elem(ltok, 4), sl, sc)
    end
  end

  defp np_callee_end(t, {:node, _k, {_, _, el, ec}, _ch, _f, _d} = lhs, i, ctx, sl, sc),
    do: np_arg_at(t, lhs, i, ctx, el, ec, sl, sc)

  defp np_callee_end(t, lhs, i, ctx, sl, sc) do
    case cst_span(t, lhs) do
      {_, _, el, ec} -> np_arg_at(t, lhs, i, ctx, el, ec, sl, sc)
      nil -> false
    end
  end

  # `el`/`ec` end the callee, `sl`/`sc` start the candidate argument token.
  defp np_arg_at(t, lhs, i, ctx, el, ec, sl, sc) do
    cond do
      el == sl and ec <= sc ->
        np_same_line_arg?(t, i, ec == sc, ctx, lhs)

      # The arg sits on a LATER line than the callee yet the cursor reached it with no `:eol` token
      # between — only a `\`-newline line continuation does that, which joins them into one logical
      # line: `@x \⏎ File.foo()` => `x(File.foo())`.
      #
      # A leading `+`/`-` is the case Elixir 1.20 split: a SPACE-preceded `\`-newline is whitespace,
      # so `foo \⏎+1` => `foo(+1)` (like `foo +1`); the no-space `foo\⏎+1` stays `foo + 1`. The
      # lexer records the space-preceded continuation, so `cont_before?/2` distinguishes them: a
      # `:dual_op` is an argument start only across a space-preceded continuation (and only when its
      # operand is adjacent, just like the same-line case).
      el < sl ->
        case tk(t, i) do
          :dual_op -> Tokens.cont_before?(t, i) and np_arg_kind?(t, i, :dual_op)
          :unary_op -> not not_in?(t, i)
          k -> np_first_kind?(k)
        end

      true ->
        false
    end
  end

  # Same-line argument start. `adjacent?` = no space between callee and token. Any separate
  # primary/prefix token may begin the argument; the tokenizer has already resolved identifier
  # suffixes and dot-context operator names. `+`/`-` are the exception: adjacent they remain infix
  # unless followed by `/arity` (`f+/2`). Paren/access openers are handled by `postfix/8`.
  defp np_same_line_arg?(t, i, adjacent?, ctx, lhs) do
    case tk(t, i) do
      k when adjacent? -> np_adjacent_arg_kind?(t, i, k, ctx, lhs)
      k -> np_arg_kind?(t, i, k)
    end
  end

  defp np_adjacent_arg_kind?(_t, _i, :"{", :struct_name, _lhs), do: false

  defp np_adjacent_arg_kind?(_t, _i, k, _ctx, _lhs) when k in [:"(", :"["],
    do: false

  defp np_adjacent_arg_kind?(t, i, :dual_op, _ctx, _lhs), do: op_ref_slash?(t, i + 1)
  defp np_adjacent_arg_kind?(t, _i, :at_op, _ctx, lhs), do: adjacent_at_arg?(lhs, t)
  defp np_adjacent_arg_kind?(t, i, k, _ctx, _lhs), do: np_arg_kind?(t, i, k)

  # `foo@bar` is one invalid identifier upstream, while a suffix/operator boundary makes `@` a
  # separate adjacent arg (`foo!@bar`, `Kernel.+@bar`). Toxic2 deliberately keeps source-derived
  # names unatomized in the lexer, so reproduce that tokenizer boundary here.
  defp adjacent_at_arg?({:token, idx, _f, _d}, t), do: bang_or_question_name?(tv(t, idx))

  defp adjacent_at_arg?({:node, :remote_call, _sp, [_base, name], _f, _d}, t) do
    case name do
      {:token, idx, _tf, _td} ->
        tk(t, idx) in @op_ref_kinds or bang_or_question_name?(tv(t, idx))

      _ ->
        false
    end
  end

  defp adjacent_at_arg?(_lhs, _t), do: false

  defp bang_or_question_name?(name) when is_binary(name),
    do: String.ends_with?(name, "!") or String.ends_with?(name, "?")

  defp bang_or_question_name?(_name), do: false

  # The operand may itself be a stacked `+`/`-` (`f +-var` => `f(+(-var))`) — only the FIRST
  # dual op needs the space-before/adjacent-after shape; the rest is an ordinary unary chain
  # (`f +- var` is still a call). A following `/` makes it an op-ref arg instead, where the
  # adjacency rule does NOT apply (`f +/2` and `f + / 2` are both `f(+/2)`).
  defp np_arg_kind?(t, i, :dual_op) do
    # A signed NULLARY range is a valid operand too: `f +..` => `f(+(..))` (R12).
    op_ref_slash?(t, i + 1) or
      (Tokens.adjacent?(t, i, i + 1) and
         (np_first_kind?(tk(t, i + 1)) or tk(t, i + 1) in [:dual_op, :range_op]))
  end

  # `not` starts an arg (`f not x`) unless it is the `not in` operator (`a not in b`).
  defp np_arg_kind?(t, i, :unary_op), do: not not_in?(t, i)

  # Any operator followed by `/arity` is an op-ref, which may be a no-parens argument
  # (`f |/2` => `f(|/2)`, `misplaced operator |/2`) even though the bare operator could not.
  defp np_arg_kind?(t, i, k),
    do: np_first_kind?(k) or (k in @op_ref_kinds and op_ref_slash?(t, i + 1))

  # `not in` is only fused when both words are on the same line — upstream's tokenizer rewrites
  # `not` + `in` to a single `in_op` only without an intervening newline; `a not\nin b` is a syntax
  # error (recovered tolerantly downstream).
  defp not_in?(t, i) do
    tk(t, i) == :unary_op and tv(t, i) == :not and tk(t, i + 1) == :in_op
  end

  defp np_first_kind?(kind)
       when kind in [
              :int,
              :flt,
              :char,
              :atom,
              :literal,
              :identifier,
              :alias,
              :"(",
              :"[",
              :"{",
              :"<<",
              :percent,
              :at_op,
              :capture_op,
              :capture_int,
              :unary_op,
              :kw_identifier,
              :string_start,
              :charlist_start,
              :sigil_start,
              :quoted_atom,
              :ellipsis_op,
              :fn
            ],
       do: true

  defp np_first_kind?(_kind), do: false

  # Postfix operations bind tightest (yecc 310): a paren call `f(...)` (adjacent `(`), and dot
  # forms `a.b` / `a.b(...)` / `a.(...)` / `Foo.Bar` (alias chain). `pdepth` counts paren-call
  # groups already applied to the CURRENT call base: Elixir's "double parens" rule allows at most
  # two (`foo(a)(b)`, `a.b()()`), so a third is rejected. A dot / access / alias starts a fresh
  # base (`pdepth` resets to 0); a consumed first group (remote/anon call) continues at 1.
  defp postfix(t, i, lhs, ctx, diags, nid, fuel), do: postfix(t, i, lhs, ctx, diags, nid, fuel, 0)

  defp postfix(t, i, lhs, ctx, diags, nid, fuel, pdepth) do
    cond do
      # A unary node whose operand (chain) carries a do-block is an UNMATCHED expr (yrl keeps
      # `unary_op_eol unmatched_expr` unmatched); dot/access/paren postfixes need a matched lhs,
      # so `!f do x end.foo` / `@f do x end.(1)` must error like the unwrapped forms (R16).
      # `@x.y` (no do-block) keeps its postfix chain.
      unmatched_unary?(lhs) ->
        {lhs, i, diags, nid, fuel}

      paren_call?(t, lhs, i, pdepth) ->
        {args, j, diags, nid, fuel} = parse_seq(t, i + 1, :")", :call, diags, nid, fuel)

        call =
          CST.node(
            :call,
            merge_ct(t, lhs, j - 1),
            [lhs | args],
            :matched,
            nil
          )

        postfix(t, j, call, ctx, diags, nid, fuel, pdepth + 1)

      access?(t, lhs, i) ->
        access(t, i, lhs, ctx, diags, nid, fuel)

      # A dot may follow on the next line (`a\n.b`); skip eols only to reach a dot, not past one.
      dot_continuation?(t, i) ->
        dot(t, skip_eols(t, i), lhs, ctx, diags, nid, fuel)

      true ->
        {lhs, i, diags, nid, fuel}
    end
  end

  defp dot_continuation?(t, i), do: tk(t, skip_eols(t, i)) == :dot

  defp unmatched_unary?({:node, :unary_op, _sp, [_op, operand], _f, _d}),
    do: unmatched_operand?(operand)

  defp unmatched_unary?(_lhs), do: false

  defp unmatched_operand?({:node, :unary_op, _sp, [_op, operand], _f, _d}),
    do: unmatched_operand?(operand)

  defp unmatched_operand?(node), do: has_do_block?(node)

  # Token kinds that may name a remote-call member after a `.` (besides identifier/alias/quoted):
  # the reserved words (`true`/`false`/`nil`, `do`/`end`/`fn`, block labels, `when`/`and`/`or`/
  # `in`/`not`) and all operators EXCEPT `->`/`=>`/`//` and the structural `.`/`..`/`...`.
  @dot_member_kinds [
    :literal,
    :do,
    :end,
    :fn,
    :block_label,
    :type_op,
    :pipe_op,
    :match_op,
    :capture_op,
    :at_op,
    :arrow_op,
    :unary_op,
    :in_match_op,
    :in_op,
    :when_op,
    :power_op,
    :and_op,
    :or_op,
    :concat_op,
    :comp_op,
    :rel_op,
    :mult_op,
    :dual_op,
    :xor_op
  ]

  # `a[b]` access. The yrl's `bracket_expr -> access_expr bracket_arg` does not require the `[`
  # to be adjacent — `f() [0]`, `Foo [0]`, `%{} [0]` are all access (an eol still ends the
  # expression: `[` after `:eol` never reaches here). Adjacency only matters for identifier-like
  # callees, where the TOKENIZER decides: `f[0]`/`a.b[0]` are bracket_identifier access while
  # spaced `f [0]`/`a.b [0]` are no-parens calls with a list argument.
  defp access?(t, lhs, i) do
    tk(t, i) == :"[" and
      access_base?(t, lhs, cst_ends_at_token?(t, lhs, i))
  end

  # A nullary `..`/`...` (one-child unary node) is not an `access_expr`: `..[0]` is an error
  # upstream, `(..)[0]` is fine.
  defp access_base?(_t, {:node, :unary_op, _sp, [_op], _f, _d}, _adjacent?), do: false

  defp access_base?(_t, {:node, :unary_op, _sp, _ch, _f, _d}, adjacent?), do: adjacent?

  defp access_base?(t, {:token, idx, _f, _d}, adjacent?) do
    case tk(t, idx) do
      :identifier -> adjacent?
      # `&1` is one atomic `capture_int` token and IS an access_expr (`&1 [0]` is access)
      k when k in [:int, :flt, :char, :atom, :literal, :alias, :capture_int] -> true
      _ -> false
    end
  end

  defp access_base?(t, {:node, :remote_call, _sp, [_base, _name], _f, _d} = node, adjacent?) do
    # Bare `a.b` (dot_identifier) is a no-parens callee — access needs adjacency; a completed
    # `a.b()` parens call is an ordinary matched base.
    if np_callee?(node, t), do: adjacent?, else: true
  end

  defp access_base?(_t, {:node, kind, _sp, _ch, _f, _d} = node, _adjacent?)
       when kind in [
              :call,
              :anon_call,
              :remote_call,
              :access,
              :alias,
              :paren,
              :list,
              :tuple,
              :map,
              :map_update,
              :struct,
              :bitstring,
              :string,
              :charlist,
              :heredoc,
              :sigil,
              :quoted_atom,
              :fn
            ] do
    not has_do_block?(node)
  end

  defp access_base?(_t, _lhs, _adjacent?), do: false

  defp adjacent_after?({_, _, el, ec}, {sl, sc, _, _}), do: el == sl and ec == sc
  defp adjacent_after?(_, _), do: false

  # True iff `cst` ends exactly where token `i` begins (no gap). Reads positions with `elem` so
  # neither side builds a transient span 4-tuple — this runs in `postfix` for every `(`/`[`.
  defp cst_ends_at_token?(t, cst, i) do
    case Tokens.token(t, i) do
      :eof -> false
      tok -> cst_ends_at?(t, cst, elem(tok, 1), elem(tok, 2))
    end
  end

  # Also the CST-vs-CST end comparison (`np_callee?`): matching the position fields out of the
  # leaf/node keeps both sides allocation-free. A missing token (or a span-less node) falls back
  # to `cst_span/2`, which resolves the anchor.
  defp cst_ends_at?(t, {:token, i, _f, _d}, sl, sc) do
    case tt(t, i) do
      :eof -> false
      tok -> elem(tok, 3) == sl and elem(tok, 4) == sc
    end
  end

  defp cst_ends_at?(_t, {:node, _k, {_, _, el, ec}, _ch, _f, _d}, sl, sc),
    do: el == sl and ec == sc

  defp cst_ends_at?(t, cst, sl, sc) do
    case cst_span(t, cst) do
      {_, _, el, ec} -> el == sl and ec == sc
      nil -> false
    end
  end

  # `a[b]`. A keyword-list index (`a[k: 1, j: 2]`) is the index `[k: 1, j: 2]`: parse the bracket
  # as a list sequence and use that list node as the single index.
  defp access(t, open, lhs, ctx, diags, nid, fuel) do
    {node, j, diags, nid, fuel} = access_node(t, open, lhs, diags, nid, fuel)
    postfix(t, j, node, ctx, diags, nid, fuel)
  end

  # The access node itself, WITHOUT the trailing postfix pass (the `@`-operand path must not let
  # a following `.`/`(` bind inside the `@`).
  defp access_node(t, open, lhs, diags, nid, fuel) do
    # `a[foo: 1]` / `a['foo': 1]` — a keyword (bare or quoted key) index is a keyword-list arg.
    if kw_data_start?(t, skip_eols(t, open + 1)) do
      {elems, j, diags, nid, fuel} = parse_seq(t, open + 1, :"]", :list, diags, nid, fuel)
      idx = CST.node(:list, merge_tt(t, open, j - 1), elems, :matched, nil)

      node =
        CST.node(:access, merge_ct(t, lhs, j - 1), [lhs, idx], :matched, nil)

      {node, j, diags, nid, fuel}
    else
      access_index(t, open, lhs, diags, nid, fuel)
    end
  end

  defp access_index(t, open, lhs, diags, nid, fuel) do
    # A newline after `[` is allowed before the index (`foo[\n:bar]`).
    {idx, j, diags, nid, fuel} =
      parse_expr(t, skip_eols(t, open + 1), 0, :matched, diags, nid, fuel - 1)

    # An index ending in a kw-only no-parens call absorbs the trailing keyword run
    # (`m[foo x: 1, y: 2]` => `m[foo(x: 1, y: 2)]`).
    {idx, j, diags, nid, fuel} = absorb_kw_run(t, idx, j, diags, nid, fuel)

    # A bracket_arg is a container position: `m[a when b: 1]` is invalid upstream (K6).
    {diags, nid} = emit_check(assoc_value_when_error(t, idx), diags, nid)

    # A single trailing comma is allowed (`foo[1,]`); `foo[a, b]` (a real second index) is not.
    jj0 = skip_eols(t, j)
    eol_comma = if tk(t, jj0) == :",", do: eol_comma_error(t, j, jj0)

    case eol_comma do
      nil ->
        access_close(t, lhs, idx, jj0, diags, nid, fuel)

      pending ->
        {diags, nid} = emit_check(pending, diags, nid)
        access_close(t, lhs, idx, jj0, diags, nid, fuel)
    end
  end

  # The `]` (or its recovery) after an access index. `jj0` is the first token past the index.
  defp access_close(t, lhs, idx, jj0, diags, nid, fuel) do
    jj =
      if tk(t, jj0) == :"," and tk(t, skip_eols(t, jj0 + 1)) == :"]",
        do: skip_eols(t, jj0 + 1),
        else: jj0

    if tk(t, jj) == :"]" do
      node =
        CST.node(:access, merge_ct(t, lhs, jj), [lhs, idx], :matched, nil)

      {node, jj + 1, diags, nid, fuel}
    else
      {id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :expected_rbracket, tok_span(t, jj), %{})

      node =
        CST.node(
          :access,
          merge_ct(t, lhs, jj),
          [lhs, idx, CST.missing(:"]", jj, diag: id)],
          :matched,
          nil
        )

      {node, jj, diags, nid, fuel}
    end
  end

  # A paren-call needs an adjacent `(` and an eligible callee for the current depth: at depth 0 a
  # bare local-call identifier (`foo(`), at depth 1 the call node it produced (the double
  # `foo()(`); never deeper, and never an alias / access / container / literal callee.
  defp paren_call?(t, lhs, i, pdepth) do
    tk(t, i) == :"(" and paren_callee?(t, lhs, pdepth) and
      cst_ends_at_token?(t, lhs, i)
  end

  defp paren_callee?(t, lhs, 0),
    do: ctag(lhs) == :token and tk(t, ctoki(lhs)) == :identifier

  defp paren_callee?(_t, {:node, k, _sp, _ch, _f, _d}, 1)
       when k in [:call, :remote_call, :anon_call],
       do: true

  defp paren_callee?(_t, _lhs, _pdepth), do: false

  # `.` after a primary: alias-chain extension (`.Alias`), remote call (`.name` / `.name(...)`),
  # or anonymous call (`.(...)`). A newline is allowed after the dot.
  defp dot(t, dot_i, lhs, ctx, diags, nid, fuel) do
    j = skip_eols(t, dot_i + 1)

    case tk(t, j) do
      :alias ->
        segs = if alias_node?(lhs), do: cchildren(lhs), else: [lhs]

        # Take the WHOLE contiguous `.Alias` run in one go. Extending the chain one segment at a
        # time re-copied the accumulated segment list and re-inherited every child's flags per
        # segment (quadratic in the chain length); the run's indices are gathered in reverse and
        # the node is built once. The span, the flags and the child order are identical either
        # way: `merge_ct` keeps the (already merged) start and takes the LAST segment's end, and
        # `inherit/2` ORs the same children.
        {rev_idx, last_j} = alias_run(t, j, [j])

        node =
          CST.node(
            :alias,
            merge_ct(t, lhs, last_j),
            Enum.concat(segs, alias_segments(rev_idx, [])),
            :matched,
            nil
          )

        # An alias chain (`Foo.Bar`) is a fresh base that does NOT take a paren-call (`Foo.Bar()`
        # is rejected by Elixir), so depth 0.
        postfix(t, last_j + 1, node, ctx, diags, nid, fuel, 0)

      :identifier ->
        remote_call(t, j, lhs, ctx, diags, nid, fuel)

      :"(" ->
        {args, k, diags, nid, fuel} = parse_seq(t, j + 1, :")", :call, diags, nid, fuel)

        node =
          CST.node(
            :anon_call,
            merge_ct(t, lhs, k - 1),
            [lhs | args],
            :matched,
            nil
          )

        # Anon call `a.(...)` consumed its first paren group; one more (`a.()()`) is allowed.
        postfix(t, k, node, ctx, diags, nid, fuel, 1)

      # Dot-tuple multi-alias `Foo.{A, B}` (the `alias Foo.{Bar, Baz}` form): the brace contents
      # are a comma-separated sequence; lowers to `{{:., _, [base, :{}]}, _, [elems]}`.
      :"{" ->
        {elems, k, diags, nid, fuel} = parse_seq(t, j + 1, :"}", :tuple, diags, nid, fuel)
        {diags, nid} = emit_check(container_lead_error(:dot_tuple, t, elems), diags, nid)

        node =
          CST.node(
            :dot_tuple,
            merge_ct(t, lhs, k - 1),
            [lhs | elems],
            :matched,
            nil
          )

        postfix(t, k, node, ctx, diags, nid, fuel, 0)

      # Dot-quoted remote call `a."foo"` / `a.'foo'`: the quoted string is the function name (an
      # atom; lowering rejects interpolation). `a."foo"(args)` takes an adjacent arg list.
      qk when qk in [:string_start, :charlist_start] ->
        qkind = if qk == :charlist_start, do: :charlist, else: :string
        {qname, k, diags, nid, fuel} = parse_quoted(t, j, qkind, diags, nid, fuel)
        remote_quoted_call(t, k, lhs, qname, ctx, diags, nid, fuel)

      # A reserved word or operator is a valid member name: `flags.true`, `a.when`, `conn.do`,
      # `Kernel.+`, `foo.++`, `foo.<>`. (`->`, `=>`, `//`, `.`, `..`, `...` are NOT members.)
      k when k in @dot_member_kinds ->
        remote_call(t, j, lhs, ctx, diags, nid, fuel)

      _ ->
        {id, diags, nid} =
          Diagnostics.emit(
            diags,
            nid,
            :parser,
            :error,
            :unexpected_after_dot,
            tok_span(t, j),
            %{}
          )

        node =
          CST.node(
            :remote_call,
            merge_ct(t, lhs, dot_i),
            [lhs, CST.missing(:identifier, j, diag: id)],
            :matched,
            nil
          )

        {node, j, diags, nid, fuel}
    end
  end

  defp remote_call(t, name_i, lhs, ctx, diags, nid, fuel) do
    name = ctoken(name_i)

    if tk(t, name_i + 1) == :"(" and Tokens.adjacent?(t, name_i, name_i + 1) do
      {args, k, diags, nid, fuel} = parse_seq(t, name_i + 2, :")", :call, diags, nid, fuel)

      node =
        CST.node(
          :remote_call,
          merge_ct(t, lhs, k - 1),
          [lhs, name | args],
          :matched,
          nil
        )

      # `a.b(...)` consumed its first paren group; the double `a.b()()` is allowed.
      postfix(t, k, node, ctx, diags, nid, fuel, 1)
    else
      node =
        CST.node(
          :remote_call,
          merge_ct(t, lhs, name_i),
          [lhs, name],
          :matched,
          nil
        )

      # `a.b` (no adjacent parens) is a fresh base; a following `(` would have been consumed above.
      postfix(t, name_i + 1, node, ctx, diags, nid, fuel, 0)
    end
  end

  # `a."foo"` (quoted function name). An adjacent `(` makes it a call with args, else a 0-arg
  # remote call — same `:remote_call` node, but the name child is a `:string`/`:charlist` node.
  defp remote_quoted_call(t, after_q, lhs, qname, ctx, diags, nid, fuel) do
    if tk(t, after_q) == :"(" and cst_ends_at_token?(t, qname, after_q) do
      {args, k, diags, nid, fuel} = parse_seq(t, after_q + 1, :")", :call, diags, nid, fuel)
      span = merge_ct(t, lhs, k - 1)
      node = CST.node(:remote_call, span, [lhs, qname | args], :matched, nil)
      postfix(t, k, node, ctx, diags, nid, fuel, 1)
    else
      span = merge(cst_span(t, lhs), cst_span(t, qname))
      node = CST.node(:remote_call, span, [lhs, qname], :matched, nil)
      postfix(t, after_q, node, ctx, diags, nid, fuel, 0)
    end
  end

  defp alias_node?(cst), do: ctag(cst) == :node and ckind(cst) == :alias

  # Indices of the `.Alias` segments that follow segment `j`, newest first. The loop reproduces
  # exactly what `postfix/8` + `dot/7` would do on the alias node: an alias never takes a
  # paren-call (`paren_callee?` needs a token/call lhs) and is never an unmatched unary, so the
  # only postfixes that can win are an ADJACENT-or-not `[` access (`access_base?` admits any
  # alias, so a `[` at `i` always ends the run) and a `.` (newlines allowed) before an `:alias`.
  defp alias_run(t, j, acc) do
    i = j + 1
    dot_i = skip_eols(t, i)

    if tk(t, i) != :"[" and tk(t, dot_i) == :dot do
      k = skip_eols(t, dot_i + 1)

      if tk(t, k) == :alias, do: alias_run(t, k, [k | acc]), else: {acc, j}
    else
      {acc, j}
    end
  end

  # Reversed segment indices => token leaves in source order (one pass, no intermediate list).
  defp alias_segments([j | rest], acc), do: alias_segments(rest, [ctoken(j) | acc])
  defp alias_segments([], acc), do: acc

  defp led(_t, i, lhs, _min_bp, _ctx, diags, nid, fuel) when fuel <= 0,
    do: {lhs, i, diags, nid, fuel}

  defp led(t, i, lhs, min_bp, ctx, diags, nid, fuel) do
    # A newline before a binding infix continues the expression (`a\n|> b`, the multi-line pipe
    # idiom) — for EVERY operator except `+`/`-` (dual_op, ambiguous with the unary forms, where a
    # leading newline starts a new statement). Dot continuation (`a\n.b`) is handled in postfix.
    i = led_skip_eol(t, i, min_bp)

    # `a not in b`: the two-token `not in` operator (in_op precedence 170, left-assoc). Built as a
    # faithful :not_in_op CST; the rewrite to `not(a in b)` happens only in lowering (P: no
    # rewrite-ish work in Pratt).
    if not_in?(t, i) and 170 >= min_bp do
      led_not_in(t, i, lhs, min_bp, ctx, diags, nid, fuel)
    else
      led_infix(t, i, lhs, min_bp, ctx, diags, nid, fuel)
    end
  end

  defp led_skip_eol(t, i, min_bp) do
    if tk(t, i) == :eol do
      j = skip_eols(t, i)
      if continues_after_eol?(t, j, min_bp), do: j, else: i
    else
      i
    end
  end

  # The post-newline token continues the expression iff it's a binding infix that isn't `+`/`-`
  # (dual_op), or the two-token `not in`. "Binding" uses led_infix's threshold (`prec >= min_bp`).
  # At a depth-0 newline mid-head: keep scanning for the `->` only if the head continues across it
  # (the next line leads with an infix op / `when`, or the previous token expected more).
  defp head_eol_ahead?(t, nxt, stop, prev) do
    # The `->` itself may sit on the next line (`n when is_number(n)\n  -> …`), so a leading
    # `:stab_op` after the newline also continues the head.
    if tk(t, nxt) == :stab_op or continues_after_eol?(t, nxt, 0) or
         head_expects_more?(prev),
       do: clause_head_ahead?(t, nxt, 0, stop, prev),
       else: false
  end

  # Does a token at the end of a line leave a clause head incomplete (so the next line continues
  # it)? True for an infix op (`a &&\n…`), a prefix op (`-\n…`), or a pattern comma (`a,\n…`).
  defp head_expects_more?(kind) do
    Precedence.infix(kind) != nil or Precedence.prefix(kind) != nil or kind == :","
  end

  defp continues_after_eol?(t, j, min_bp) do
    if not_in?(t, j) do
      170 >= min_bp
    else
      kind = tk(t, j)

      case Precedence.infix(kind) do
        {prec, _assoc} -> kind != :dual_op and prec >= min_bp
        nil -> false
      end
    end
  end

  defp led_not_in(t, not_i, lhs, min_bp, ctx, diags, nid, fuel) do
    in_i = skip_eols(t, not_i + 1)
    rhs_start = skip_eols(t, in_i + 1)
    # Propagate the no-parens context (like `led_infix`) so a `do` after the RHS attaches to the
    # enclosing call, not the RHS operand — `def f(h) when h not in @x do … end`.
    rhs_ctx = if ctx in [:no_parens, :no_parens_arg], do: ctx, else: :matched
    {rhs, k, diags, nid, fuel} = parse_expr(t, rhs_start, 171, rhs_ctx, diags, nid, fuel - 1)

    node =
      CST.node(:not_in_op, merge(cst_span(t, lhs), cst_span(t, rhs)), [lhs, rhs], :matched, nil)

    led(t, k, node, min_bp, ctx, diags, nid, fuel)
  end

  defp led_infix(t, i, lhs, min_bp, ctx, diags, nid, fuel) do
    case Precedence.infix(tk(t, i)) do
      {prec, assoc} when prec >= min_bp ->
        op_leaf = ctoken(i)
        next_min = if assoc == :left, do: prec + 1, else: prec
        rhs_start = skip_eols(t, i + 1)

        {rhs, k, diags, nid, fuel} =
          cond do
            # `when` uniquely takes a bare keyword list on the right (`x when foo: 1, bar: 2`),
            # incl. quoted keys (`x when 'foo': 1`).
            tk(t, i) == :when_op and kw_data_start?(t, rhs_start) ->
              when_kw_rhs(t, rhs_start, diags, nid, fuel)

            # In a no-parens context the RIGHTMOST operand may be a no-parens call with several
            # args (`1 + foo 2, 3` => `1 + foo(2, 3)`). The context is PRESERVED, not flattened to
            # `:no_parens`: at top level (`:no_parens`) a `do` block attaches to the operand
            # (`1 + if x do … end`), but inside a no-parens ARG (`:no_parens_arg`) it stays
            # suppressed so the `do` attaches to the enclosing call (`def f when g do … end`).
            true ->
              rhs_ctx = if ctx in [:no_parens, :no_parens_arg], do: ctx, else: :matched
              parse_expr(t, rhs_start, next_min, rhs_ctx, diags, nid, fuel - 1)
          end

        node =
          CST.node(
            :binary_op,
            merge(cst_span(t, lhs), cst_span(t, rhs)),
            [lhs, op_leaf, rhs],
            :matched,
            nil
          )

        # Both ambiguity warnings are rare; skip the emit (and its accumulator pair) entirely
        # when neither fires — this runs for EVERY infix operator.
        case infix_warnings(t, i, lhs, rhs) do
          [] ->
            led(t, k, node, min_bp, ctx, diags, nid, fuel)

          pending ->
            {diags, nid} = emit_checks(pending, diags, nid)
            led(t, k, node, min_bp, ctx, diags, nid, fuel)
        end

      _ ->
        {lhs, i, diags, nid, fuel}
    end
  end

  # Does a keyword list start at `i` — a bare `key:` or a quoted `"key":` key? (Used for the `when`
  # right operand, keyword-list clause guards, and keyword indices in access `a[k: v]`.)
  defp kw_data_start?(t, i) do
    case tk(t, i) do
      :kw_identifier -> true
      k when k in [:string_start, :charlist_start] -> quoted_kw?(t, quote_end(t, i + 1, 0))
      _ -> false
    end
  end

  # Index just past a quoted literal's closing `string_end`/`charlist_end` (interpolation-aware).
  defp quote_end(t, i, depth) do
    case tk(t, i) do
      :eof -> i
      k when k in [:string_end, :charlist_end] and depth == 0 -> i + 1
      :begin_interpolation -> quote_end(t, i + 1, depth + 1)
      :end_interpolation -> quote_end(t, i + 1, depth - 1)
      _ -> quote_end(t, i + 1, depth)
    end
  end

  # The keyword-list right operand of `when` (`x when foo: 1, bar: 2` => `x when [foo: 1, …]`).
  # Collected like no-parens keyword args, then wrapped in a list node (lowers to a keyword list).
  defp when_kw_rhs(t, i, diags, nid, fuel) do
    {first, j, is_kw, diags, nid, fuel} = parse_np_arg(t, i, diags, nid, fuel)
    {pairs, k, diags, nid, fuel} = np_more_args(t, j, [first], is_kw, diags, nid, fuel)

    # `:kw_list`, not `:list` — this keyword list is synthesized from a bare `when a: t` guard (no
    # brackets in source), so it must NOT be treated as a list literal by the literal encoder.
    {CST.node(:kw_list, list_span(t, pairs), pairs, :matched, nil), k, diags, nid, fuel}
  end

  defp parse_prefix(t, i, ctx, diags, nid, fuel) do
    kind = tk(t, i)
    prefix_bp = Precedence.prefix(kind)

    cond do
      kind in @atomic_kinds ->
        {ctoken(i), i + 1, diags, nid, fuel}

      # An alias is a 1-segment alias node; `.Alias` postfixes extend its segments.
      kind == :alias ->
        {CST.node(:alias, tok_span(t, i), [ctoken(i)], :matched, nil), i + 1, diags, nid, fuel}

      kind == :error ->
        {id, diags, nid} = emit_lex_error(t, i, diags, nid)
        {CST.token(i, error: true, diag: id), i + 1, diags, nid, fuel}

      # An operator function reference: `+/2`, `>=/2`, `&++/2`. In nud position an operator name
      # immediately followed by `/` is a bare operator value (`{:+, [], nil}`); the trailing
      # `/arity` is an ordinary division in the led loop. The `/` guard keeps this from changing
      # any other use of these operators. `&` yields to a following `/`-ref (upstream's
      # tokenizer rule): `&/1` refs `&` itself, but in `&//2` / `&/ /2` the `/` after the slash
      # means the ref is `/` and `&` stays a capture (`&(//2)`).
      kind in @op_ref_kinds and op_ref_slash?(t, i + 1) and
          not (kind == :capture_op and op_ref_slash?(t, i + 2)) ->
        {CST.node(:op_ref, tok_span(t, i), [ctoken(i)], :matched, nil), i + 1, diags, nid, fuel}

      # `..` / `...` with no left operand: `..` is nullary only (`{:.., [], []}`); `...` is nullary
      # (`{:..., [], []}`) or unary when an operand follows (`...x` => `{:..., [], [x]}`).
      kind in [:range_op, :ellipsis_op] ->
        parse_dotdot(t, i, kind, ctx, diags, nid, fuel)

      prefix_bp != nil ->
        parse_unary(t, i, prefix_bp, ctx, diags, nid, fuel)

      true ->
        parse_primary(kind, t, i, ctx, diags, nid, fuel)
    end
  end

  # Structural prefixes (one trivial clause per opener; keeps `parse_prefix` under the complexity
  # budget). `ctx` is only load-bearing for parens; the rest ignore it.
  defp parse_primary(:"(", t, i, ctx, diags, nid, fuel),
    do: parse_paren(t, i, ctx, diags, nid, fuel)

  defp parse_primary(:"[", t, i, _ctx, diags, nid, fuel),
    do: parse_container(t, i, :"]", :list, diags, nid, fuel)

  defp parse_primary(:"{", t, i, _ctx, diags, nid, fuel),
    do: parse_container(t, i, :"}", :tuple, diags, nid, fuel)

  defp parse_primary(:"<<", t, i, _ctx, diags, nid, fuel),
    do: parse_container(t, i, :">>", :bitstring, diags, nid, fuel)

  defp parse_primary(:percent, t, i, _ctx, diags, nid, fuel),
    do: parse_percent(t, i, diags, nid, fuel)

  defp parse_primary(:fn, t, i, _ctx, diags, nid, fuel), do: parse_fn(t, i, diags, nid, fuel)

  defp parse_primary(:string_start, t, i, _ctx, diags, nid, fuel),
    do: parse_quoted(t, i, :string, diags, nid, fuel)

  defp parse_primary(:charlist_start, t, i, _ctx, diags, nid, fuel),
    do: parse_quoted(t, i, :charlist, diags, nid, fuel)

  defp parse_primary(:sigil_start, t, i, _ctx, diags, nid, fuel),
    do: parse_sigil(t, i, diags, nid, fuel)

  # `:"..."` / `:'...'` — a `:quoted_atom` marker at `i`, then the quoted literal's tokens at i+1.
  defp parse_primary(:quoted_atom, t, i, _ctx, diags, nid, fuel) do
    kind = if tk(t, i + 1) == :charlist_start, do: :charlist, else: :string
    {inner, j, diags, nid, fuel} = parse_quoted(t, i + 1, kind, diags, nid, fuel)
    span = merge_tc(t, i, inner)
    {CST.node(:quoted_atom, span, [inner], :matched, nil), j, diags, nid, fuel}
  end

  defp parse_primary(_kind, t, i, _ctx, diags, nid, fuel),
    do: parse_unexpected(t, i, diags, nid, fuel)

  # A sigil is `:sigil_start <part>* :sigil_end`. The CST `:sigil` node keeps the start leaf
  # (carries the name), the parts (fragments / interpolations), and the end leaf (carries the
  # trailing modifiers) — lowering reads name + modifiers from those leaves.
  defp parse_sigil(t, start_i, diags, nid, fuel) do
    {children, j, diags, nid, fuel} =
      sigil_parts(t, start_i + 1, [ctoken(start_i)], diags, nid, fuel)

    span = merge_tt(t, start_i, j - 1)
    {CST.node(:sigil, span, children, :matched, nil), j, diags, nid, fuel}
  end

  defp sigil_parts(t, i, acc, diags, nid, fuel) do
    cond do
      fuel <= 0 -> {:lists.reverse(acc), i, diags, nid, fuel}
      true -> sigil_part(tk(t, i), t, i, acc, diags, nid, fuel)
    end
  end

  defp sigil_part(:string_fragment, t, i, acc, diags, nid, fuel),
    do: sigil_parts(t, i + 1, [ctoken(i) | acc], diags, nid, fuel)

  defp sigil_part(:begin_interpolation, t, i, acc, diags, nid, fuel) do
    {interp, j, diags, nid, fuel} = parse_interp(t, i, diags, nid, fuel)
    sigil_parts(t, j, [interp | acc], diags, nid, fuel)
  end

  defp sigil_part(:sigil_end, _t, i, acc, diags, nid, fuel),
    do: {:lists.reverse([ctoken(i) | acc]), i + 1, diags, nid, fuel}

  defp sigil_part(:error, t, i, acc, diags, nid, fuel) do
    {id, diags, nid} = emit_lex_error(t, i, diags, nid)
    sigil_parts(t, i + 1, [CST.token(i, error: true, diag: id) | acc], diags, nid, fuel)
  end

  defp sigil_part(_other, _t, i, acc, diags, nid, fuel),
    do: {:lists.reverse(acc), i, diags, nid, fuel}

  # --- strings / charlists / interpolation -------------------------------

  # A quoted literal is a linear run `<start> <part>* <end>`, where each part is a fragment leaf
  # or a `:begin_interpolation ... :end_interpolation` interpolation. `node_kind` (`:string` or
  # `:charlist`) is set from the opener; lowering decides the concrete shape from it.
  defp parse_quoted(t, start_i, node_kind, diags, nid, fuel) do
    {parts, j, diags, nid, fuel} = quoted_parts(t, start_i + 1, [], diags, nid, fuel)
    span = merge_tt(t, start_i, j - 1)
    {CST.node(node_kind, span, parts, :matched, nil), j, diags, nid, fuel}
  end

  defp quoted_parts(t, i, acc, diags, nid, fuel) do
    cond do
      fuel <= 0 -> {:lists.reverse(acc), i, diags, nid, fuel}
      true -> quoted_part(tk(t, i), t, i, acc, diags, nid, fuel)
    end
  end

  defp quoted_part(frag, t, i, acc, diags, nid, fuel)
       when frag in [:string_fragment, :charlist_fragment],
       do: quoted_parts(t, i + 1, [ctoken(i) | acc], diags, nid, fuel)

  defp quoted_part(:begin_interpolation, t, i, acc, diags, nid, fuel) do
    {interp, j, diags, nid, fuel} = parse_interp(t, i, diags, nid, fuel)
    quoted_parts(t, j, [interp | acc], diags, nid, fuel)
  end

  defp quoted_part(close, _t, i, acc, diags, nid, fuel)
       when close in [:string_end, :charlist_end],
       do: {:lists.reverse(acc), i + 1, diags, nid, fuel}

  # The lexer's unterminated marker (sole transport, P3): record and keep going; a synthetic end
  # follows it.
  defp quoted_part(:error, t, i, acc, diags, nid, fuel) do
    {id, diags, nid} = emit_lex_error(t, i, diags, nid)
    quoted_parts(t, i + 1, [CST.token(i, error: true, diag: id) | acc], diags, nid, fuel)
  end

  # No closer (truncated stream): stop without consuming.
  defp quoted_part(_other, _t, i, acc, diags, nid, fuel),
    do: {:lists.reverse(acc), i, diags, nid, fuel}

  # `#{ <block> }` — the inner is a statement block (0 → empty, 1 → expr, n → block at lowering).
  defp parse_interp(t, begin_i, diags, nid, fuel) do
    {exprs, j, diags, nid, fuel} = collect_interp(t, begin_i + 1, [], diags, nid, fuel - 1)

    {end_i, diags, nid} =
      if tk(t, j) == :end_interpolation do
        {j + 1, diags, nid}
      else
        {_id, diags, nid} =
          Diagnostics.emit(
            diags,
            nid,
            :parser,
            :error,
            :unclosed_interpolation,
            tok_span(t, j),
            %{}
          )

        {j, diags, nid}
      end

    span = merge_tt(t, begin_i, end_i - 1)
    {CST.node(:interp, span, exprs, :matched, nil), end_i, diags, nid, fuel}
  end

  defp collect_interp(t, i, acc, diags, nid, fuel) do
    cond do
      fuel <= 0 ->
        {:lists.reverse(acc), i, diags, nid, fuel}

      tk(t, i) in [:end_interpolation, :eof] ->
        {:lists.reverse(acc), i, diags, nid, fuel}

      tk(t, i) in [:eol, :";"] ->
        collect_interp(t, skip_eoe(t, i), acc, diags, nid, fuel)

      true ->
        collect_interp_one(t, i, acc, diags, nid, fuel)
    end
  end

  defp collect_interp_one(t, i, acc, diags, nid, fuel) do
    {expr, i2, diags, nid, fuel} = parse_expr(t, i, 0, :no_parens, diags, nid, fuel - 1)
    i2 = if i2 > i, do: i2, else: i + 1
    {i3, diags, nid} = end_interp_stmt(t, i2, diags, nid)
    collect_interp(t, i3, [expr | acc], diags, nid, fuel)
  end

  # A statement inside `#{...}` ends at EOE or the closing `}`; anything else is leftover.
  defp end_interp_stmt(t, i, diags, nid) do
    case tk(t, i) do
      k when k in [:eol, :";"] ->
        {skip_eoe(t, i), diags, nid}

      k when k in [:end_interpolation, :eof] ->
        {i, diags, nid}

      :error ->
        {_id, diags, nid} = emit_lex_error(t, i, diags, nid)
        {skip_to_interp_eoe(t, i + 1), diags, nid}

      k ->
        {_id, diags, nid} =
          Diagnostics.emit(diags, nid, :parser, :error, :unexpected_token, tok_span(t, i), %{
            kind: k
          })

        {skip_to_interp_eoe(t, i + 1), diags, nid}
    end
  end

  defp skip_to_interp_eoe(t, i) do
    case tk(t, i) do
      k when k in [:eol, :";", :end_interpolation, :eof] -> i
      _ -> skip_to_interp_eoe(t, i + 1)
    end
  end

  # --- fn / stab clauses -------------------------------------------------

  # `fn <clause>+ end`, each clause `<patterns> [when guard] -> <body>`.
  defp parse_fn(t, fn_i, diags, nid, fuel) do
    {clauses, j, diags, nid, fuel} = parse_clauses(t, fn_i + 1, [], diags, nid, fuel)

    {CST.node(:fn, merge_tt(t, fn_i, j - 1), clauses, :matched, nil), j, diags, nid, fuel}
  end

  defp parse_clauses(t, i, acc, diags, nid, fuel) do
    i = skip_eoe(t, i)

    cond do
      tk(t, i) == :end ->
        # `fn end` (no clauses) is invalid in Elixir.
        {diags, nid} =
          if acc == [] do
            {_id, d, n} =
              Diagnostics.emit(diags, nid, :parser, :error, :missing_clauses, tok_span(t, i), %{})

            {d, n}
          else
            {diags, nid}
          end

        {:lists.reverse(acc), i + 1, diags, nid, fuel}

      t_eof?(t, i) ->
        {id, diags, nid} =
          Diagnostics.emit(diags, nid, :parser, :error, :expected_end, eof_span(t), %{})

        {:lists.reverse([CST.missing(:end, i, diag: id) | acc]), i, diags, nid, fuel}

      true ->
        paren_head? = stab_parens_head?(t, i)
        {clause, j, diags, nid, fuel} = parse_clause(t, i, :end, diags, nid, fuel)
        {diags, nid} = check_fn_head_strict(t, clause, paren_head?, diags, nid)
        j = if j > i, do: j, else: i + 1
        parse_clauses(t, j, [clause | acc], diags, nid, fuel)
    end
  end

  # `fn` clause heads use upstream's STRICT no-parens rule (`error_no_parens_many_strict`): a
  # NON-FIRST pattern — or the `when` guard — that is (or ends in) a multi-arg no-parens call is
  # ambiguous (`fn a, bar 2, c -> x end`, `fn a, b when bar 2, c -> x end`); the absorption makes
  # these parse as ONE pattern/guard, so only this check distinguishes them. As the FIRST pattern
  # the absorption is the meaning (`fn bar 2, c -> x end` = one `bar(2, c)` pattern) — and
  # do-block clause heads (`case … do y when bar 2, c -> 1 end`) are NOT strict upstream, which is
  # why this runs in `parse_clauses` (fn) and not `parse_block_clauses`.
  defp check_fn_head_strict(
         t,
         {:node, :stab, _sp, [head, _body], _f, _d},
         paren_head?,
         diags,
         nid
       ) do
    case head do
      # `stab_when` children are patterns ++ [guard]; the guard belongs to the LAST pattern's
      # comma-item, so a SINGLE-pattern head (`fn a when bar 2, c -> x end`) is ONE item — first
      # position, absorption allowed. With ≥2 patterns, items 2..n (and the guard) are strict.
      # A PAREN head's outer guard (`stab_parens_many when_op expr`) is a full `expr` — any
      # no-parens call or `x when k: v` is fine there (`fn (a, b) when bar 2, c -> x end`), so
      # only the patterns inside the parens are strict.
      {:node, :stab_args, _s, [{:node, :stab_when, _sw, [_, _, _ | _] = parts, _fw, _dw}], _f2,
       _d2} ->
        parts = if paren_head?, do: Enum.drop(parts, -1), else: parts
        check_fn_head_parts(t, parts, diags, nid)

      {:node, :stab_args, _s, [{:node, :stab_when, _sw, _parts, _fw, _dw}], _f2, _d2} ->
        {diags, nid}

      {:node, :stab_args, _s, patterns, _f2, _d2} ->
        check_fn_head_parts(t, patterns, diags, nid)

      _ ->
        {diags, nid}
    end
  end

  defp check_fn_head_strict(_t, _clause, _paren_head?, diags, nid), do: {diags, nid}

  # `parts` is the pattern list (for a `when` head: patterns ++ [guard]) — everything but the
  # first pattern is strict.
  defp check_fn_head_parts(t, [_first | rest], diags, nid) do
    Enum.reduce(rest, {diags, nid}, fn part, {diags, nid} ->
      if embedded_no_parens_many?(part) do
        {_id, diags, nid} =
          Diagnostics.emit(
            diags,
            nid,
            :parser,
            :error,
            :ambiguous_no_parens,
            cst_span(t, part),
            %{}
          )

        {diags, nid}
      else
        {diags, nid}
      end
    end)
  end

  defp check_fn_head_parts(_t, _parts, diags, nid), do: {diags, nid}

  defp parse_clause(t, i, stop, diags, nid, fuel) do
    {head, arrow_i, diags, nid, fuel} = parse_clause_head(t, i, diags, nid, fuel)

    if tk(t, arrow_i) == :stab_op do
      {body, k, diags, nid, fuel} = parse_clause_body(t, arrow_i + 1, [], stop, diags, nid, fuel)
      {diags, nid} = maybe_empty_stab_warn(t, arrow_i, body, diags, nid)

      {CST.node(:stab, merge(cst_span(t, head), cst_span(t, body)), [head, body], :matched, nil),
       k, diags, nid, fuel}
    else
      {id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :expected_stab, tok_span(t, arrow_i), %{})

      {CST.node(
         :stab,
         cst_span(t, head),
         [head, CST.missing(:->, arrow_i, diag: id)],
         :matched,
         nil
       ), arrow_i, diags, nid, fuel}
    end
  end

  # `1 ->` with no expression after the `->` (`case x do 1 -> end`, `fn -> end`) — Elixir warns an
  # expression is always required on the right side of `->`. The body is an empty `:stab_body`.
  # Fires for a fully empty body AND for a leading `;` (`fn x -> ; end`, `fn x -> ; 1 end`) —
  # upstream warns for the implicit-nil first expression in both shapes (F7).
  defp maybe_empty_stab_warn(t, arrow_i, body, diags, nid) do
    if ctag(body) == :node and ckind(body) == :stab_body and empty_or_semi_body?(cchildren(body)) do
      {_id, diags, nid} =
        Diagnostics.emit(
          diags,
          nid,
          :parser,
          :warning,
          :empty_stab_clause,
          tok_span(t, arrow_i),
          %{}
        )

      {diags, nid}
    else
      {diags, nid}
    end
  end

  # Returns {head_node, arrow_index, ...}. The head is the patterns (with optional `when` guard);
  # `arrow_index` is where the `->` should be.
  defp parse_clause_head(t, i, diags, nid, fuel) do
    i = skip_eols(t, i)

    cond do
      tk(t, i) == :stab_op ->
        {CST.node(:stab_args, tok_span(t, i), [], :matched, nil), i, diags, nid, fuel}

      # A parenthesised multi-arg head — `(a, b) -> …`, `(x, a: 1) when g -> …`: the parens wrap
      # the comma-separated arg list (`stab_parens_many`), so parse the interior as the patterns.
      # A guard may also sit INSIDE the parens (`(a when b, c) -> …` — the interior is ordinary
      # no-parens args, K1); the OUTER `stab_parens_many when_op expr` guard admits no comma.
      stab_parens_head?(t, i) ->
        {head, j, diags, nid, fuel} = head_with_guards(t, i + 1, diags, nid, fuel)
        close = skip_eols(t, j)
        after_close = if tk(t, close) == :")", do: close + 1, else: close
        k = skip_eols(t, after_close)
        head = maybe_single_paren_pattern(t, i, close, head)

        if tk(t, k) == :when_op do
          clause_outer_guard(t, k, cchildren(head), diags, nid, fuel)
        else
          {head, k, diags, nid, fuel}
        end

      true ->
        head_with_guards(t, i, diags, nid, fuel)
    end
  end

  # `fn (f a, b) -> 1 end` — the depth-0 comma belonged to the nested no-parens call, so the
  # interior collapsed to ONE pattern: this is really a PARENTHESISED single pattern, and the
  # parens meta belongs on the call, not on the `->` (R19). Rebuild it as a `:paren` pattern
  # (the same shape the non-comma `(a)` head takes). Keyword-only (`(a: 1)`) and guarded
  # (`(a, b when c)`) heads keep their `stab_parens_many` treatment.
  defp maybe_single_paren_pattern(t, open, close, head) do
    with :")" <- tk(t, close),
         {:node, :stab_args, _sp, [single], _f, _d} <- head,
         {:node, kind, _ssp, _ch, _sf, _sd} when kind not in [:kw_pair, :stab_when] <- single do
      paren = CST.node(:paren, merge_tt(t, open, close), [single], :matched, nil)
      CST.node(:stab_args, cst_span(t, paren), [paren], :matched, nil)
    else
      _ -> head
    end
  end

  defp head_with_guards(t, i, diags, nid, fuel) do
    {patterns, j, diags, nid, fuel} = head_patterns(t, i, [], diags, nid, fuel)
    clause_head_guard(t, skip_eols(t, j), :lists.reverse(patterns), diags, nid, fuel)
  end

  # Is the head a single parenthesised arg list (`(a, b) ->`, `(a: 1) ->`)? True when a `(` opens,
  # its body carries a depth-0 comma or keyword (so it can't be a plain single-pattern paren), and
  # the matching `)` is immediately followed by `->`/`when`. Single-arg `(a)` and empty `()` keep
  # their existing paren-expr path (same resulting AST).
  defp stab_parens_head?(t, i) do
    tk(t, i) == :"(" and
      case scan_paren(t, i + 1, 1, false) do
        {true, close} ->
          tk(t, close) == :")" and
            tk(t, skip_eols(t, close + 1)) in [:stab_op, :when_op]

        {false, _} ->
          false
      end
  end

  # Scan a paren whose `(` precedes `i`; returns {arg_list?, matching_close_index}, where
  # `arg_list?` is true if a depth-0 comma or keyword key was seen (marks a multi/keyword arg list).
  defp scan_paren(t, i, depth, args?), do: scan_paren(t, i, depth, args?, :eol)

  defp scan_paren(t, i, depth, args?, prev) do
    k = tk(t, i)

    cond do
      k == :eof ->
        {args?, i}

      # A reserved word as a dot member (`a.end`) is a name, not a block delimiter.
      prev == :dot and k in [:end, :do, :fn, :block_label] ->
        scan_paren(t, i + 1, depth, args?, k)

      depth == 1 and k == :")" ->
        {args?, i}

      depth == 1 and k in [:",", :kw_identifier, :kw_quote] ->
        scan_paren(t, i + 1, depth, true, k)

      true ->
        scan_paren(t, i + 1, depth + depth_delta(k), args?, k)
    end
  end

  # `rev_patterns` arrives REVERSED (most recent first) so the `unwrap_when` fold below can pop
  # the last pattern and splice continuations with `:lists.reverse/2` prepends — no appends.
  defp clause_head_guard(t, i, rev_patterns, diags, nid, fuel) do
    if tk(t, i) == :when_op do
      guard_start = skip_eols(t, i + 1)

      {guard, j, diags, nid, fuel} =
        if kw_data_start?(t, guard_start) do
          # `fn (a) when foo: 1 -> …`: a keyword-list guard, like the expression-level `when`.
          when_kw_rhs(t, guard_start, diags, nid, fuel)
        else
          # `:no_parens_arg`: a guard that is a no-parens call still takes several args
          # (`when baz a, b`), but a do-block cannot attach — a non-paren head is upstream's
          # `call_args_no_parens_all`, whose `when` is an ordinary operator inside a no-parens
          # arg, which admits no block_expr (K4). The `()` head is the exception: upstream's
          # `empty_paren when_op expr` takes a full `expr` guard (`fn () when if a do b end ->`),
          # like the `stab_parens_many` guard in `clause_outer_guard`.
          ctx = if empty_paren_head?(rev_patterns), do: :no_parens, else: :no_parens_arg
          parse_expr(t, guard_start, 0, ctx, diags, nid, fuel - 1)
        end

      jj = skip_eols(t, j)

      # `a when b, c -> …` (yrl `unwrap_when`): the head is ordinary no-parens args, so a comma
      # after the guard means this `when` is NOT trailing — it binds only the pattern before it
      # (`{:when, _, [a, b]}` stays a plain first arg) and more patterns follow. Only a TRAILING
      # `when` becomes the multi-arg clause guard (`a, b when c` => `when(a, b, c)`).
      # `head_patterns` always yields at least one pattern, so `rev_patterns` is never empty.
      if tk(t, jj) == :"," do
        [last | rev_init] = rev_patterns

        when_pat =
          CST.node(
            :binary_op,
            merge(cst_span(t, last), cst_span(t, guard)),
            [last, ctoken(i), guard],
            :matched,
            nil
          )

        {more, j2, diags, nid, fuel} = head_patterns(t, jj + 1, [], diags, nid, fuel)

        clause_head_guard(
          t,
          skip_eols(t, j2),
          :lists.reverse(more, [when_pat | rev_init]),
          diags,
          nid,
          fuel
        )
      else
        build_stab_when(t, :lists.reverse(rev_patterns), guard, jj, diags, nid, fuel)
      end
    else
      patterns = :lists.reverse(rev_patterns)

      {CST.node(:stab_args, head_span(t, patterns, nil), patterns, :matched, nil), i, diags, nid,
       fuel}
    end
  end

  # The outer guard of a parenthesised head (`(a, b) when g -> …`, `stab_parens_many when_op
  # expr`) — no comma continuation exists in that production.
  defp empty_paren_head?([{:node, :paren, _sp, [], _f, _d}]), do: true
  defp empty_paren_head?(_rev_patterns), do: false

  defp clause_outer_guard(t, i, patterns, diags, nid, fuel) do
    guard_start = skip_eols(t, i + 1)

    {guard, j, diags, nid, fuel} =
      if kw_data_start?(t, guard_start) do
        # `stab_parens_many when_op expr`: a bare keyword list is NOT an `expr` here —
        # `fn (a, b) when c: 1 -> 2 end` is upstream's syntax error (F4). Parse it anyway for a
        # tolerant tree, but diagnose.
        {guard, j, diags, nid, fuel} = when_kw_rhs(t, guard_start, diags, nid, fuel)

        {_id, diags, nid} =
          Diagnostics.emit(
            diags,
            nid,
            :parser,
            :error,
            :unexpected_token,
            tok_span(t, guard_start),
            %{kind: tk(t, guard_start)}
          )

        {guard, j, diags, nid, fuel}
      else
        # `:no_parens`: upstream's paren-head guard is a full `expr` (`stab_parens_many when_op
        # expr` / `empty_paren when_op expr`), so a no-parens call guard takes several args AND a
        # do-block attaches (`fn () when if a do :ok end -> b end`). A non-paren head cannot (K4).
        parse_expr(t, guard_start, 0, :no_parens, diags, nid, fuel - 1)
      end

    build_stab_when(t, patterns, guard, skip_eols(t, j), diags, nid, fuel)
  end

  defp build_stab_when(t, patterns, guard, next_i, diags, nid, fuel) do
    when_node =
      CST.node(
        :stab_when,
        head_span(t, patterns, guard),
        Enum.concat(patterns, [guard]),
        :matched,
        nil
      )

    {CST.node(:stab_args, cst_span(t, when_node), [when_node], :matched, nil), next_i, diags, nid,
     fuel}
  end

  # Comma-separated patterns, each parsed stopping before `when` (50) and `->` (not infix). A
  # trailing run of keyword pairs (`fn x, a: 1 -> …`) is collected like call/list args — kept as
  # `:kw_pair` nodes here and grouped into one keyword-list arg at lowering.
  defp head_patterns(t, i, acc, diags, nid, fuel) do
    i = skip_eols(t, i)
    {pat, j, diags, nid, fuel} = head_pattern(t, i, diags, nid, fuel)

    # `call_args_no_parens_many` requires a keyword run to be LAST: a positional pattern after a
    # keyword pair (`fn a: 1, b -> c end`) is upstream's "unexpected expression after keyword
    # list" error (K7). The kw-ness check is on the pattern node itself, so a `when`-folded
    # binary pattern (K1) counts as positional.
    case kw_last_error(kw_pair_seen?(acc), kw_pair_node?(pat), t, pat) do
      nil ->
        head_patterns_rest(t, i, j, pat, acc, diags, nid, fuel)

      pending ->
        {diags, nid} = emit_check(pending, diags, nid)
        head_patterns_rest(t, i, j, pat, acc, diags, nid, fuel)
    end
  end

  defp head_patterns_rest(t, i, j, pat, acc, diags, nid, fuel) do
    j = if j > i, do: j, else: i + 1
    jj = skip_eols(t, j)

    if tk(t, jj) == :"," do
      case eol_comma_error(t, j, jj) do
        nil ->
          head_patterns(t, jj + 1, [pat | acc], diags, nid, fuel)

        pending ->
          {diags, nid} = emit_check(pending, diags, nid)
          head_patterns(t, jj + 1, [pat | acc], diags, nid, fuel)
      end
    else
      {:lists.reverse([pat | acc]), j, diags, nid, fuel}
    end
  end

  defp kw_pair_seen?([prev | _]), do: kw_pair_node?(prev)
  defp kw_pair_seen?([]), do: false

  # One stab-head pattern: a keyword pair (`a: 1`) or an ordinary pattern (stopping before `when`).
  # Parsed in `:no_parens_arg` so a pattern that is a no-parens call takes several args — the
  # whole `x 1, 2, 3` is ONE pattern (`x(1, 2, 3)`), a keyword value may be one too (`a: b c, d`)
  # — while a do-block cannot attach to a pattern (`fn if x do y end -> z end` is upstream\'s
  # syntax error before `->`; block_expr is never a head element, K4).
  defp head_pattern(t, i, diags, nid, fuel) do
    if tk(t, i) == :kw_identifier do
      key = ctoken(i)

      {val, j, diags, nid, fuel} =
        parse_expr(t, skip_eols(t, i + 1), 0, :no_parens_arg, diags, nid, fuel - 1)

      node =
        CST.node(:kw_pair, merge_tc(t, i, val), [key, val], :matched, nil)

      {node, j, diags, nid, fuel}
    else
      {expr, j, diags, nid, fuel} =
        parse_expr(t, i, @clause_pattern_bp, :no_parens_arg, diags, nid, fuel - 1)

      # A quoted keyword key in a stab head (`('a': 1) -> …`).
      if quoted_kw?(t, j) do
        parse_quoted_kw(t, expr, j, :matched, diags, nid, fuel)
      else
        {expr, j, diags, nid, fuel}
      end
    end
  end

  # Clause body: statements until the section terminator (`end`, or `)` for a parenthesised stab),
  # EOF, or the next clause head (a `->` on the line ahead).
  defp parse_clause_body(t, i, acc, stop, diags, nid, fuel) do
    # A single `;` at the very START of a stab body is an empty first statement: `-> ;t` =>
    # `__block__([nil, t])`, `-> ;` => `nil`. This is stab-specific (a paren block drops a leading
    # `;`). Newlines before it are insignificant; after the first statement `;`/newlines are plain
    # separators handled by `body_boundary`/`skip_eoe`.
    if acc == [] and tk(t, skip_eols(t, i)) == :";" do
      semi = skip_eols(t, i)
      # The `;` IS a crossed boundary: `-> ;e -> 1` ends the (nil) body before the next clause
      # head, exactly like `-> y; e -> 1` does after a statement.
      j = skip_eoe(t, semi + 1)
      {diags, nid} = check_bare_arrow(t, j, diags, nid)
      parse_clause_body_cont(t, j, [empty_stmt(t, semi)], stop, true, diags, nid, fuel)
    else
      j = skip_eoe(t, i)
      {diags, nid} = check_bare_arrow(t, j, diags, nid)
      parse_clause_body_cont(t, j, acc, stop, j > i, diags, nid, fuel)
    end
  end

  # A `->` where a body statement should start is only a NEW zero-pattern clause after an explicit
  # `;` (`fn x -> y; -> z end` is valid). Reached across nothing (`1 -> 2 -> 3`, the classic
  # doubled-arrow typo, OX1) or only newlines (`fn x -> y\n-> z end`), it is upstream's syntax
  # error before `->`; the tolerant clause split still happens, but with a diagnostic.
  defp check_bare_arrow(t, j, diags, nid) do
    if tk(t, j) == :stab_op and tk(t, prev_non_eol(t, j - 1)) != :";" do
      {_id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :unexpected_token, tok_span(t, j), %{
          kind: :stab_op
        })

      {diags, nid}
    else
      {diags, nid}
    end
  end

  defp prev_non_eol(t, i) when i > 0 do
    if tk(t, i) == :eol, do: prev_non_eol(t, i - 1), else: i
  end

  defp prev_non_eol(_t, i), do: i

  # The yrl admits newlines after open delimiters, before close delimiters, and after commas —
  # never between a completed element and its `,`: `[1\n, 2]`, `%{a: 1\n, b: 2}`, `f(1\n, 2)`,
  # `fn a\n, b -> …` are all syntax errors (F3). Comments are dropped at lexing but their `:eol`
  # tokens remain, so the comment-interleaved variant (`%{a: 1 # ,\n, b: 2}`, K8) is caught by
  # the same token-level test.
  defp eol_comma_error(t, pre, at_comma) do
    if at_comma > pre,
      do: {:error, :unexpected_token, tok_span(t, at_comma), %{kind: :","}}
  end

  defp empty_stmt(t, i), do: CST.node(:empty_stmt, tok_span(t, i), [], :matched, nil)

  defp empty_or_semi_body?([]), do: true
  defp empty_or_semi_body?([{:node, :empty_stmt, _sp, _ch, _f, _d} | _rest]), do: true
  defp empty_or_semi_body?(_children), do: false

  # `crossed?` = an EOE (newline / `;`) was crossed to reach `i`. A NEW clause head on the SAME
  # line as the previous arrow/statement is upstream's doubled-arrow error (OX1): without a
  # boundary, `y -> z` after `fn x -> ` is body content whose trailing `->` then errors in
  # `check_bare_arrow` — only a bare `->` (already diagnosed unless after `;`) still splits.
  defp parse_clause_body_cont(t, i, acc, stop, crossed?, diags, nid, fuel) do
    cond do
      clause_section_end?(t, i, stop) or tk(t, i) == :stab_op or
          (crossed? and clause_head_ahead?(t, i, 0, stop)) ->
        {CST.node(
           :stab_body,
           list_span(t, :lists.reverse(acc)),
           :lists.reverse(acc),
           :matched,
           nil
         ), i, diags, nid, fuel}

      true ->
        {stmt, j, diags, nid, fuel} = parse_expr(t, i, 0, :no_parens, diags, nid, fuel - 1)
        j = if j > i, do: j, else: i + 1
        {j, diags, nid} = body_boundary(t, j, stop, diags, nid)
        parse_clause_body(t, j, [stmt | acc], stop, diags, nid, fuel)
    end
  end

  # A clause body ends at the section terminator: `end` / block label / EOF (always), plus the
  # caller's `stop` token — `:end` for `fn`/`do` (already covered) or `:")"` for a paren stab.
  defp clause_section_end?(t, i, stop),
    do: at_section_end?(t, i) or tk(t, i) == stop

  # After a body statement, the cursor must be at a boundary (EOE / `end` / block label / EOF /
  # next clause head). A same-line leftover token (`fn -> 1 2 end`) is an error; skip to a boundary.
  defp body_boundary(t, i, stop, diags, nid) do
    cond do
      clause_section_end?(t, i, stop) or tk(t, i) in [:eol, :";"] or
          clause_head_ahead?(t, i, 0, stop) ->
        {i, diags, nid}

      true ->
        {_id, diags, nid} =
          Diagnostics.emit(diags, nid, :parser, :error, :unexpected_token, tok_span(t, i), %{
            kind: tk(t, i)
          })

        # As in `end_statement`: keep the leftover tokens so the body collect loop re-parses
        # them as the next statement instead of silently dropping them.
        {i, diags, nid}
    end
  end

  # A clause/section body ends at `end`, a block label (`else`/`catch`/`rescue`/`after`), or EOF.
  defp at_section_end?(t, i),
    do: tk(t, i) in [:end, :block_label] or t_eof?(t, i)

  defp clause_head_ahead?(t, i, depth, stop), do: clause_head_ahead?(t, i, depth, stop, :eol)

  # Is the upcoming line a clause head? True if a depth-0 `->` precedes the section terminator
  # (`stop` — `:end` or `)` for a paren stab), a hard statement boundary, or EOF. A clause head may
  # span several physical lines (`pattern\nwhen g ->`, `a &&\n b ->`), so a depth-0 NEWLINE only
  # stops the scan when the head is COMPLETE there — i.e. neither the previous token expects more
  # (an infix/prefix op or `,`) nor the next one continues it (a leading infix op / `when`). `prev`
  # is the last significant token kind. The depth-0 `stop` check comes first so a paren stab body
  # (`(-> 1) | (-> 2)`) doesn't scan past its `)` into a later clause.
  defp clause_head_ahead?(t, i, depth, stop, prev) do
    k = tk(t, i)

    cond do
      k == :eof ->
        false

      # A reserved word used as a dot member (`r.end`, `r.do`, `r.else`) is a NAME, not a section
      # terminator or a bracket — it must not move the depth or end the scan.
      prev == :dot and k in [:end, :do, :fn, :block_label] ->
        clause_head_ahead?(t, i + 1, depth, stop, k)

      depth == 0 and k == :stab_op ->
        true

      # The section terminator (`stop`/`end`), a block label, or a `;` ends the scan at depth 0.
      depth == 0 and k in [stop, :end, :block_label, :";"] ->
        false

      depth == 0 and k == :eol ->
        head_eol_ahead?(t, skip_eols(t, i), stop, prev)

      true ->
        clause_head_ahead?(t, i + 1, depth + depth_delta(k), stop, k)
    end
  end

  # Bracket/`fn`/`do`/`end` depth change for the clause-head scan (other tokens are depth-neutral).
  # Explicit per-atom clauses (not `k in [list]`) so the BEAM dispatches via a single atom select
  # rather than ~11 sequential `=:=` checks per token — `depth_delta` runs once per scanned token in
  # the `clause_head_ahead?` lookahead, which is hot on do-block-dense code.
  defp depth_delta(:"("), do: 1
  defp depth_delta(:"["), do: 1
  defp depth_delta(:"{"), do: 1
  defp depth_delta(:"<<"), do: 1
  defp depth_delta(:fn), do: 1
  defp depth_delta(:do), do: 1
  defp depth_delta(:")"), do: -1
  defp depth_delta(:"]"), do: -1
  defp depth_delta(:"}"), do: -1
  defp depth_delta(:">>"), do: -1
  defp depth_delta(:end), do: -1
  defp depth_delta(_k), do: 0

  # `head_patterns` always returns at least one pattern, so `patterns` is non-empty here.
  defp head_span(t, patterns, nil), do: list_span(t, patterns)
  defp head_span(t, patterns, guard), do: merge(cst_span(t, hd(patterns)), cst_span(t, guard))

  # --- do/end blocks -----------------------------------------------------

  # `do <section>+ end`, where the first section is `do` and later sections are block labels
  # (`else`/`catch`/`rescue`/`after`). Each section body is statements or stab clauses.
  defp parse_do_block(t, do_i, diags, nid, fuel) do
    {sections, j, diags, nid, fuel} = parse_sections(t, do_i, [], diags, nid, fuel)

    {CST.node(:do_block, merge_tt(t, do_i, j - 1), sections, :matched, nil), j, diags, nid, fuel}
  end

  defp parse_sections(t, i, acc, diags, nid, fuel) do
    label = ctoken(i)
    {body, j, diags, nid, fuel} = parse_section_body(t, i + 1, diags, nid, fuel)

    section =
      CST.node(
        :do_section,
        merge_tc(t, i, body),
        [label, body],
        :matched,
        nil
      )

    cond do
      tk(t, j) == :block_label ->
        parse_sections(t, j, [section | acc], diags, nid, fuel)

      tk(t, j) == :end ->
        {:lists.reverse([section | acc]), j + 1, diags, nid, fuel}

      true ->
        {id, diags, nid} =
          Diagnostics.emit(diags, nid, :parser, :error, :expected_end, tok_span(t, j), %{})

        {:lists.reverse([CST.missing(:end, j, diag: id), section | acc]), j, diags, nid, fuel}
    end
  end

  # A section body is stab clauses (if a `->` heads the line) or a statement sequence.
  defp parse_section_body(t, i, diags, nid, fuel) do
    i = skip_eoe(t, i)

    if not at_section_end?(t, i) and clause_head_ahead?(t, i, 0, :end) do
      {clauses, j, diags, nid, fuel} = parse_block_clauses(t, i, [], diags, nid, fuel)
      {CST.node(:do_clauses, list_span(t, clauses), clauses, :matched, nil), j, diags, nid, fuel}
    else
      {stmts, j, diags, nid, fuel} = parse_block_stmts(t, i, [], diags, nid, fuel)
      {CST.node(:do_body, list_span(t, stmts), stmts, :matched, nil), j, diags, nid, fuel}
    end
  end

  defp parse_block_clauses(t, i, acc, diags, nid, fuel) do
    i = skip_eoe(t, i)

    if at_section_end?(t, i) do
      {:lists.reverse(acc), i, diags, nid, fuel}
    else
      {clause, j, diags, nid, fuel} = parse_clause(t, i, :end, diags, nid, fuel)
      j = if j > i, do: j, else: i + 1
      parse_block_clauses(t, j, [clause | acc], diags, nid, fuel)
    end
  end

  defp parse_block_stmts(t, i, acc, diags, nid, fuel) do
    i = skip_eoe(t, i)

    if at_section_end?(t, i) do
      {:lists.reverse(acc), i, diags, nid, fuel}
    else
      {stmt, j, diags, nid, fuel} = parse_expr(t, i, 0, :no_parens, diags, nid, fuel - 1)
      j = if j > i, do: j, else: i + 1
      {j, diags, nid} = body_boundary(t, j, :end, diags, nid)
      parse_block_stmts(t, j, [stmt | acc], diags, nid, fuel)
    end
  end

  # `%{...}` map or `%Name{...}` struct.
  defp parse_percent(t, i, diags, nid, fuel) do
    j = i + 1

    cond do
      tk(t, j) == :"{" ->
        parse_map_body(t, j, i, diags, nid, fuel)

      struct_base_start?(tk(t, j)) ->
        parse_struct(t, i, diags, nid, fuel)

      # A `(`/`[` base is valid only when SPACED from `%`: `% (){}` is a struct on `()`, but the
      # adjacent `%(...)` / `%[...]` is rejected by Elixir.
      tk(t, j) in [:"(", :"["] and not adjacent_after?(tok_span(t, i), tok_span(t, j)) ->
        parse_struct(t, i, diags, nid, fuel)

      true ->
        {id, diags, nid} =
          Diagnostics.emit(
            diags,
            nid,
            :parser,
            :error,
            :expected_map_or_struct,
            tok_span(t, j),
            %{}
          )

        {CST.token(i, error: true, diag: id), i + 1, diags, nid, fuel}
    end
  end

  # A struct base is a (non-paren, non-bracket) primary expression — `%Alias{}`, `%var{}`,
  # `%nil{}`, `%@attr{}`, `%"s"{}`, `%-a{}`, `%//a{}`, `%<<x>>{}`, `%%{}{}`. Notably
  # `%(...)`/`%[...]`/`%&x` are NOT valid struct bases (Elixir rejects them), so `(`/`[`/capture
  # are excluded. `map_base_expr` admits the same unary chains as bare map entries, incl. the
  # prefix `//` (`ternary_op`).
  defp struct_base_start?(kind)
       when kind in [
              :alias,
              :identifier,
              :int,
              :flt,
              :char,
              :atom,
              :literal,
              :quoted_atom,
              :string_start,
              :charlist_start,
              :sigil_start,
              :at_op,
              :unary_op,
              :dual_op,
              :ternary_op,
              :ellipsis_op,
              :"<<",
              :percent
            ],
       do: true

  defp struct_base_start?(_kind), do: false

  defp parse_struct(t, pct, diags, nid, fuel) do
    {name, j0, diags, nid, fuel} =
      parse_expr(t, pct + 1, @struct_name_bp, :struct_name, diags, nid, fuel - 1)

    # `map -> '%' map_base_expr eol map_args` admits an eol between the base and `{` (the lexer
    # collapses consecutive newlines into one eol token, so `%Foo\n{}` and `%Foo\n\n{}` both work).
    j = if tk(t, j0) == :eol and tk(t, skip_eols(t, j0)) == :"{", do: skip_eols(t, j0), else: j0

    if tk(t, j) == :"{" do
      {map, k, diags, nid, fuel} = parse_map_body(t, j, j, diags, nid, fuel)

      {CST.node(:struct, merge_tc(t, pct, map), [name, map], :matched, nil), k, diags, nid, fuel}
    else
      {id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :expected_struct_body, tok_span(t, j), %{})

      {CST.node(
         :struct,
         merge_tc(t, pct, name),
         [name, CST.missing(:"{", j, diag: id)],
         :matched,
         nil
       ), j, diags, nid, fuel}
    end
  end

  # Map body after `{`. Detects `%{base | ...}` update; otherwise a comma-separated list of
  # `key => value` assoc entries and `key: value` keyword pairs.
  defp parse_map_body(t, brace, span_start, diags, nid, fuel) do
    i = skip_eols(t, brace + 1)

    cond do
      tk(t, i) == :"}" ->
        {CST.node(:map, merge_tt(t, span_start, i), [], :matched, nil), i + 1, diags, nid, fuel}

      tk(t, i) == :kw_identifier ->
        {entries, j, diags, nid, fuel} = map_entries(t, i, [], false, diags, nid, fuel)

        {CST.node(
           :map,
           merge_tt(t, span_start, j - 1),
           entries,
           :matched,
           nil
         ), j, diags, nid, fuel}

      true ->
        map_lead(t, i, span_start, diags, nid, fuel)
    end
  end

  # First non-keyword segment: an update base (`base | ...`) or the first `=>` assoc entry.
  defp map_lead(t, i, span_start, diags, nid, fuel) do
    {key, j, diags, nid, fuel} = parse_expr(t, i, @map_key_bp, :matched, diags, nid, fuel - 1)
    # A map KEY may end in a kw-only no-parens call that absorbs the trailing keyword run
    # (`%{f a: 1, b: 2 => 1}` — upstream permits a matched_expr on BOTH sides of `=>`, R10).
    {key, j, diags, nid, fuel} = absorb_kw_run(t, key, j, diags, nid, fuel)
    jj = skip_eols(t, j)

    cond do
      tk(t, jj) == :pipe_op ->
        {entries, k, diags, nid, fuel} =
          map_entries(t, skip_eols(t, jj + 1), [], false, diags, nid, fuel)

        {diags, nid} =
          if entries == [] do
            {_id, d, n} =
              Diagnostics.emit(
                diags,
                nid,
                :parser,
                :error,
                :empty_map_update,
                tok_span(t, jj),
                %{}
              )

            {d, n}
          else
            {diags, nid}
          end

        {CST.node(
           :map_update,
           merge_tt(t, span_start, k - 1),
           [key | entries],
           :matched,
           nil
         ), k, diags, nid, fuel}

      tk(t, jj) == :assoc_op ->
        {val, k, diags, nid, fuel} =
          parse_expr(t, skip_eols(t, jj + 1), 0, :matched, diags, nid, fuel - 1)

        {val, k, diags, nid, fuel} = absorb_kw_run(t, val, k, diags, nid, fuel)
        {diags, nid} = emit_check(assoc_value_when_error(t, val), diags, nid)

        first =
          CST.node(:assoc, merge(cst_span(t, key), cst_span(t, val)), [key, val], :matched, nil)

        {entries, m, diags, nid, fuel} = map_rest(t, k, [first], false, diags, nid, fuel)

        {CST.node(
           :map,
           merge_tt(t, span_start, m - 1),
           entries,
           :matched,
           nil
         ), m, diags, nid, fuel}

      # `%{"k": v}` — a quoted keyword key as the first entry (kw, so seen_kw is now true).
      quoted_kw?(t, j) ->
        {first, k, diags, nid, fuel} = parse_quoted_kw(t, key, j, :matched, diags, nid, fuel)
        {first, k, diags, nid, fuel} = absorb_kw_pair_run(t, first, k, diags, nid, fuel)
        {entries, m, diags, nid, fuel} = map_rest(t, k, [first], true, diags, nid, fuel)

        {CST.node(
           :map,
           merge_tt(t, span_start, m - 1),
           entries,
           :matched,
           nil
         ), m, diags, nid, fuel}

      # No `|` and no `=>`: a BARE first entry (`%{x}`, `%{1, 2}`). Continue with the rest.
      true ->
        {diags, nid} = check_bare_map_entry(t, key, diags, nid)
        {entries, m, diags, nid, fuel} = map_rest(t, j, [key], false, diags, nid, fuel)

        {CST.node(
           :map,
           merge_tt(t, span_start, m - 1),
           entries,
           :matched,
           nil
         ), m, diags, nid, fuel}
    end
  end

  # After an entry: finish at `}` (trailing comma allowed), continue at `,`, else unterminated.
  defp map_rest(t, i, [entry | _] = acc, seen_kw, diags, nid, fuel) do
    {diags, nid} = emit_check(map_entry_embedded_many_error(t, entry), diags, nid)
    i2 = skip_eols(t, i)

    cond do
      tk(t, i2) == :"}" ->
        {:lists.reverse(acc), i2 + 1, diags, nid, fuel}

      tk(t, i2) == :"," ->
        {diags, nid} = emit_check(eol_comma_error(t, i, i2), diags, nid)
        {diags, nid} = emit_check(map_entry_np_comma_error(t, hd(acc), i2), diags, nid)
        map_entries(t, skip_eols(t, i2 + 1), acc, seen_kw, diags, nid, fuel)

      true ->
        map_unterminated(t, i2, acc, diags, nid, fuel)
    end
  end

  # The absorbed-comma analogue of `map_entry_np_comma_error` (and of
  # `container_elem_strict_error`): a NESTED inner call may have taken the separating comma
  # itself (`%{a => foo bar 1, 2}` parses as one entry, `foo(bar(1, 2))`), so the comma check
  # below never fires. Runs once per completed entry, on any terminator.
  defp map_entry_embedded_many_error(t, entry) do
    leaf =
      case map_entry_value(entry) do
        nil -> nil
        val -> rightmost_operand(val)
      end

    if leaf != nil and no_parens_expr?(leaf) and not has_do_block?(leaf) and
         not (ckind(entry) == :kw_pair and kw_only_np_call?(leaf)),
       do: {:error, :ambiguous_no_parens, cst_span(t, entry), %{}}
  end

  # `assoc_expr` admits only matched/unmatched exprs — a no-parens MANY call (`g b, c`) in an assoc
  # key or value (or a bare entry) position is rejected (`%{f(a) => g b, c}`, `%{g b, c}`). The
  # signal is the entry's value being a bare no-parens call immediately followed by `,` (it would
  # otherwise absorb the comma into a `no_parens_many`). Mirrors `np_comma_error` for containers.
  defp map_entry_np_comma_error(t, entry, comma_i) do
    leaf =
      case map_entry_value(entry) do
        nil -> nil
        val -> rightmost_operand(val)
      end

    # A kw-pair value whose rightmost call is kw-ONLY already absorbed the keyword run
    # (`absorb_kw_run`) — what follows the comma is the ordinary keyword-not-last error. An ASSOC
    # value gets no such exemption: `%{k => g x: 1, j => 2}` is rejected upstream, and no
    # keyword-not-last fires for it here (an assoc entry is not a keyword).
    if leaf != nil and CST.category(leaf) == :no_parens and not has_do_block?(leaf) and
         not (ckind(entry) == :kw_pair and kw_only_np_call?(leaf)),
       do: {:error, :ambiguous_no_parens, tok_span(t, comma_i), %{}}
  end

  # The node whose trailing no-parens call would illegally swallow the following comma: an assoc's
  # or kw pair's value (2nd child), or a bare expression entry itself. A kw-ONLY no-parens kw value
  # is exempt above — it has already absorbed the keyword run (`absorb_kw_run`), and what follows
  # is the ordinary keyword-not-last error; a POSITIONAL no-parens kw value (`%{a: g b, c: 1}`)
  # is the same ambiguity as everywhere else and is diagnosed here.
  defp map_entry_value(entry) do
    case entry do
      {:node, :assoc, _sp, [_key, val], _f, _d} -> val
      {:node, :kw_pair, _sp, [_key, val], _f, _d} -> val
      {:node, _kind, _sp, _ch, _f, _d} = node -> node
      _ -> nil
    end
  end

  # Comma-separated map entries (assoc or keyword pair) until `}`; keyword pairs must come last.
  defp map_entries(t, i, acc, seen_kw, diags, nid, fuel) do
    i = skip_eols(t, i)

    if tk(t, i) == :"}" do
      {:lists.reverse(acc), i + 1, diags, nid, fuel}
    else
      {entry, j, diags, nid, fuel} = parse_map_entry(t, i, diags, nid, fuel)
      is_kw = ckind(entry) == :kw_pair
      {diags, nid} = emit_check(kw_last_error(seen_kw, is_kw, t, entry), diags, nid)
      map_rest(t, j, [entry | acc], seen_kw or is_kw, diags, nid, fuel)
    end
  end

  # A `x when a: 1` keyword-pair VALUE is invalid in bracketed keyword lists, paren-call keyword
  # args, and map keyword entries (upstream: kw values there are not `no_parens_expr`); a
  # NO-PARENS call keyword value (`g k: a when b: 1`) is valid and never comes through here.
  defp kw_value_when_error({:node, :kw_pair, _sp, [_key, val], _f, _d} = el, t) do
    if when_kw_root?(val),
      do: {:error, :ambiguous_no_parens, cst_span(t, el), %{}}
  end

  defp kw_value_when_error(_el, _t), do: nil

  # A map association VALUE may not be `x when a: 1` either (`%{a => a when b: 1}` errors).
  defp assoc_value_when_error(t, val) do
    if when_kw_root?(val),
      do: {:error, :ambiguous_no_parens, cst_span(t, val), %{}}
  end

  defp parse_map_entry(t, i, diags, nid, fuel) do
    if tk(t, i) == :kw_identifier do
      key = ctoken(i)

      {val, j, diags, nid, fuel} =
        parse_expr(t, skip_eols(t, i + 1), 0, :matched, diags, nid, fuel - 1)

      {val, j, diags, nid, fuel} = absorb_kw_run(t, val, j, diags, nid, fuel)
      node = CST.node(:kw_pair, merge_tc(t, i, val), [key, val], :matched, nil)
      {diags, nid} = emit_check(kw_value_when_error(node, t), diags, nid)

      {node, j, diags, nid, fuel}
    else
      {key, j, diags, nid, fuel} = parse_expr(t, i, @map_key_bp, :matched, diags, nid, fuel - 1)
      # A map KEY may also end in a kw-only no-parens call that absorbs the trailing keyword run
      # (`%{f a: 1, b: 2 => 1}` — upstream permits a matched_expr on BOTH sides of `=>`, R10).
      {key, j, diags, nid, fuel} = absorb_kw_run(t, key, j, diags, nid, fuel)
      jj = skip_eols(t, j)

      cond do
        tk(t, jj) == :assoc_op ->
          {val, k, diags, nid, fuel} =
            parse_expr(t, skip_eols(t, jj + 1), 0, :matched, diags, nid, fuel - 1)

          {val, k, diags, nid, fuel} = absorb_kw_run(t, val, k, diags, nid, fuel)
          {diags, nid} = emit_check(assoc_value_when_error(t, val), diags, nid)

          {CST.node(:assoc, merge(cst_span(t, key), cst_span(t, val)), [key, val], :matched, nil),
           k, diags, nid, fuel}

        # `%{"k": v}` — a quoted keyword key (the `:kw_quote` sits right after the close quote).
        quoted_kw?(t, j) ->
          {node, k, diags, nid, fuel} = parse_quoted_kw(t, key, j, :matched, diags, nid, fuel)
          absorb_kw_pair_run(t, node, k, diags, nid, fuel)

        true ->
          # A map entry without `=>` is a BARE expression (`%{x}`, `%{user.id}`, `%{&1}`) — valid
          # when `map_base_expr`-shaped (used in quoted/macro code); see `check_bare_map_entry`.
          {diags, nid} = check_bare_map_entry(t, key, diags, nid)
          {key, j, diags, nid, fuel}
      end
    end
  end

  # A bare map/struct entry (no `=>`, no `key:`) must be `map_base_expr`-shaped (upstream
  # `assoc_expr -> map_base_expr`): a sub-matched expression, optionally under a chain of
  # at/unary/dual/`//`/`...` prefix operators. Anything rooted at a BINARY operator (`%{count + 1}`,
  # `%{name = "x"}` — the classic `=`-for-`:` typo), a no-parens call (`%{foo bar}`), a capture
  # (`%{&x}`; the numeric `&1` is fine), or a do-block call is rejected by Elixir. Applies to
  # update entries too (`%{state | count + 1}`); the update BASE is a full `matched_expr` and is
  # not checked.
  defp check_bare_map_entry(t, entry, diags, nid) do
    if map_base_entry?(entry, t) do
      {diags, nid}
    else
      {_id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :invalid_map_entry, cst_span(t, entry), %{})

      {diags, nid}
    end
  end

  defp map_base_entry?({:token, _i, _f, _d}, _t), do: true

  defp map_base_entry?({:node, :unary_op, _sp, children, _f, _d}, t) do
    case children do
      [op, operand] -> tk(t, CST.token_index(op)) != :capture_op and map_base_entry?(operand, t)
      # dangling unary (no operand) — already diagnosed by the expression parser
      _ -> true
    end
  end

  defp map_base_entry?({:node, kind, _sp, _ch, _f, _d} = node, _t) do
    kind not in [:binary_op, :np_call, :not_in_op] and CST.category(node) != :no_parens and
      not has_do_block?(node)
  end

  # `:missing` placeholders already carry their own error.
  defp map_base_entry?(_other, _t), do: true

  defp map_unterminated(t, i, acc, diags, nid, fuel) do
    {id, diags, nid} =
      Diagnostics.emit(diags, nid, :parser, :error, :expected_comma_or_close, tok_span(t, i), %{
        close: :"}"
      })

    {:lists.reverse([CST.missing(:"}", i, diag: id) | acc]), i, diags, nid, fuel}
  end

  # `[ ... ]` / `{ ... }` / `<< ... >>`: a comma-separated sequence; `kind` is also the seq `mode`.
  defp parse_container(t, open, close, kind, diags, nid, fuel) do
    {elems, j, diags, nid, fuel} = parse_seq(t, open + 1, close, kind, diags, nid, fuel)
    {diags, nid} = emit_check(container_lead_error(kind, t, elems), diags, nid)

    {CST.node(kind, merge_tt(t, open, j - 1), elems, :matched, nil), j, diags, nid, fuel}
  end

  # A tuple/bitstring/dot-tuple may carry trailing keywords (`{1, a: 1}` => `{1, [a: 1]}`) but its
  # FIRST element must be positional — Elixir's `container_args` requires a positional lead, so an
  # all-keyword `{a: 1}` / `<<a: 1>>` / `Foo.{a: 1}` is rejected.
  defp container_lead_error(kind, t, [first | _])
       when kind in [:tuple, :bitstring, :dot_tuple] do
    if kw_pair_node?(first),
      do: {:error, :keyword_not_allowed, cst_span(t, first), %{in: kind}}
  end

  defp container_lead_error(_kind, _t, _elems), do: nil

  defp kw_pair_node?(cst), do: ctag(cst) == :node and ckind(cst) == :kw_pair

  # Comma-separated elements up to `close`. `mode` (`:list | :tuple | :bitstring | :call`) controls
  # the permissive-grammar edges: a trailing comma is allowed everywhere except calls; keyword
  # pairs are allowed only in lists and calls; and keyword pairs must come last.
  defp parse_seq(t, i, close, mode, diags, nid, fuel) do
    i = skip_eols(t, i)

    if tk(t, i) == close do
      {[], i + 1, diags, nid, fuel}
    else
      seq_elems(t, i, [], false, close, mode, diags, nid, fuel)
    end
  end

  defp seq_elems(t, i, acc, seen_kw, close, mode, diags, nid, fuel) do
    {el, i, is_kw, diags, nid, fuel} = parse_element(t, i, mode, diags, nid, fuel)

    # The four per-element grammar checks are collected as pending diagnostics and emitted only if
    # any fired: this is the hottest check site in the parser (every call arg, list/tuple/bitstring
    # element) and the checks pass on essentially all real code.
    case seq_elem_errors(t, el, seen_kw, is_kw, acc, mode) do
      [] ->
        seq_elems_rest(t, i, [el | acc], seen_kw or is_kw, close, mode, diags, nid, fuel)

      pending ->
        {diags, nid} = emit_checks(pending, diags, nid)
        seq_elems_rest(t, i, [el | acc], seen_kw or is_kw, close, mode, diags, nid, fuel)
    end
  end

  defp seq_elem_errors(t, el, seen_kw, is_kw, acc, mode) do
    []
    |> cons_check(container_elem_strict_error(mode, el, t))
    |> cons_check(call_arg_strict_error(mode, el, acc, t))
    |> cons_check(kw_value_when_error(el, t))
    |> cons_check(kw_last_error(seen_kw, is_kw, t, el))
  end

  # `acc` already carries the just-parsed element as its head (`el`).
  defp seq_elems_rest(t, i, [el | _] = acc, seen_kw, close, mode, diags, nid, fuel) do
    i2 = skip_eols(t, i)

    cond do
      tk(t, i2) == close ->
        {:lists.reverse(acc), i2 + 1, diags, nid, fuel}

      tk(t, i2) == :"," ->
        pending =
          []
          |> cons_check(np_comma_error(mode, el, t, i2))
          |> cons_check(eol_comma_error(t, i, i2))

        case pending do
          [] ->
            seq_after_comma(t, i2, acc, seen_kw, close, mode, diags, nid, fuel)

          _ ->
            {diags, nid} = emit_checks(pending, diags, nid)
            seq_after_comma(t, i2, acc, seen_kw, close, mode, diags, nid, fuel)
        end

      true ->
        {id, diags, nid} =
          Diagnostics.emit(
            diags,
            nid,
            :parser,
            :error,
            :expected_comma_or_close,
            tok_span(t, i2),
            %{close: close}
          )

        {:lists.reverse([CST.missing(close, i2, diag: id) | acc]), i2, diags, nid, fuel}
    end
  end

  # After a comma: a trailing comma before `close` is allowed in lists/tuples/bitstrings, but is
  # an error in calls (`f(1,)`). Otherwise parse the next element.
  defp seq_after_comma(t, comma_i, acc, seen_kw, close, mode, diags, nid, fuel) do
    nxt = skip_eols(t, comma_i + 1)

    cond do
      tk(t, nxt) != close ->
        seq_elems(t, nxt, acc, seen_kw, close, mode, diags, nid, fuel)

      # Lists/tuples/bitstrings allow a trailing comma freely (no warning). A paren call allows it
      # only after a keyword arg (`foo(a: 1,)`; `foo(1,)` is the error below) — and even then Elixir
      # warns that trailing commas are not allowed inside call arguments.
      mode != :call or seen_kw ->
        {diags, nid} =
          if mode == :call,
            do: trailing_comma_warn(t, comma_i, diags, nid),
            else: {diags, nid}

        {:lists.reverse(acc), nxt + 1, diags, nid, fuel}

      true ->
        {id, diags, nid} =
          Diagnostics.emit(
            diags,
            nid,
            :parser,
            :error,
            :unexpected_trailing_comma,
            tok_span(t, comma_i),
            %{}
          )

        {:lists.reverse([CST.missing(close, nxt, diag: id) | acc]), nxt + 1, diags, nid, fuel}
    end
  end

  defp trailing_comma_warn(t, comma_i, diags, nid) do
    {_id, diags, nid} =
      Diagnostics.emit(diags, nid, :parser, :warning, :trailing_comma, tok_span(t, comma_i), %{})

    {diags, nid}
  end

  # An element is a `key: value` keyword pair (only in lists/calls) or an expression. Returns the
  # node, the next index, and whether it was a keyword pair (for keyword-last enforcement).
  defp parse_element(t, i, mode, diags, nid, fuel) do
    # Call args are a `:no_parens` context (so `f(g a, b)` makes `g` absorb the commas, arity 1);
    # list/tuple/bitstring elements are `:matched` (a no-parens element may take only one arg).
    ctx = if mode == :call, do: :no_parens, else: :matched

    if tk(t, i) == :kw_identifier do
      key = ctoken(i)

      # A keyword VALUE is a single `matched_expr` (`f(a: g b)` => `g(b)`), NOT a `:no_parens`
      # call that grabs the outer commas — `f(a: g b, c)` is rejected (keyword-not-last). But a
      # kw-ONLY no-parens value absorbs the rest of the keyword run (see `absorb_kw_run`).
      {val, j, diags, nid, fuel} =
        parse_expr(t, skip_eols(t, i + 1), 0, :matched, diags, nid, fuel - 1)

      {val, j, diags, nid, fuel} = absorb_kw_run(t, val, j, diags, nid, fuel)

      node =
        CST.node(:kw_pair, merge_tc(t, i, val), [key, val], :matched, nil)

      pending =
        []
        |> cons_check(np_kw_last_error(val, t, j))
        |> cons_check(kw_allowed_error(mode, t, i))

      case pending do
        [] ->
          {node, j, true, diags, nid, fuel}

        _ ->
          {diags, nid} = emit_checks(pending, diags, nid)
          {node, j, true, diags, nid, fuel}
      end
    else
      {expr, j, diags, nid, fuel} = parse_expr(t, i, 0, ctx, diags, nid, fuel)

      if quoted_kw?(t, j) do
        {node, k, diags, nid, fuel} = parse_quoted_kw(t, expr, j, :matched, diags, nid, fuel)
        {node, k, diags, nid, fuel} = absorb_kw_pair_run(t, node, k, diags, nid, fuel)
        {diags, nid} = emit_check(kw_allowed_error(mode, t, i), diags, nid)
        {diags, nid} = emit_check(np_kw_last_error(kw_pair_value(node), t, k), diags, nid)
        {node, k, true, diags, nid, fuel}
      else
        # A bare element ending in a kw-only no-parens call absorbs the trailing keyword run
        # (`[render x: 1, y: 2]` => `[render(x: 1, y: 2)]`) — in a parens call the `:no_parens`
        # ctx already absorbed it, so this only acts in list/tuple/bitstring elements.
        {expr, j, diags, nid, fuel} = absorb_kw_run(t, expr, j, diags, nid, fuel)
        {expr, j, false, diags, nid, fuel}
      end
    end
  end

  defp kw_pair_value({:node, :kw_pair, _sp, [_key, val], _f, _d}), do: val

  # `f(a: g x: 1, y: 2)` / `[a: g x: 1, y: 2]` / `%{a: g x: 1, y: 2}` — when a keyword VALUE (or a
  # bare container element, or an assoc value) ENDS in a kw-ONLY no-parens call, the rest of the
  # trailing keyword run belongs to that INNER call (upstream `call_args_no_parens_kw` is
  # greedy-innermost): `quote(do: defstruct a: 1, b: 2)` is `quote(do: defstruct(a: 1, b: 2))`,
  # the parenthesised twin of the no-parens absorption in `parse_np_arg`. The call may sit under
  # operator chains (`f(a: 2 + g x: 1, b: 2)` => `g(x: 1, b: 2)`), hence the rightmost descent.
  # Absorb `, key: val` pairs into it until the run ends.
  # The whole run is collected FIRST and appended once: appending pair by pair re-copied the
  # target call's child list and rebuilt the enclosing operator spine per pair (quadratic in the
  # run length). Absorbing a keyword pair leaves the target a kw-only no-parens call, so the
  # `kw_only_np_call?`/`rightmost_operand` gate is invariant across the run and is tested once.
  defp absorb_kw_run(t, val, j, diags, nid, fuel) do
    jj = skip_eols(t, j)

    if fuel > 0 and tk(t, jj) == :"," and kw_only_np_call?(rightmost_operand(val)) do
      absorb_kw_run_from(t, val, j, skip_eols(t, jj + 1), diags, nid, fuel)
    else
      {val, j, diags, nid, fuel}
    end
  end

  defp absorb_kw_run_from(t, val, j, nxt, diags, nid, fuel) do
    if kw_data_start?(t, nxt) do
      {rev_pairs, k, diags, nid, fuel} = absorb_kw_pairs(t, nxt, [], diags, nid, fuel)
      {append_trailing_kws(t, val, :lists.reverse(rev_pairs)), k, diags, nid, fuel}
    else
      {val, j, diags, nid, fuel}
    end
  end

  # The `, key: val` pairs of one run, newest first.
  defp absorb_kw_pairs(t, i, acc, diags, nid, fuel) do
    {pair, k, diags, nid, fuel} = parse_absorbed_kw(t, i, diags, nid, fuel)
    acc = [pair | acc]
    jj = skip_eols(t, k)

    if fuel > 0 and tk(t, jj) == :"," do
      nxt = skip_eols(t, jj + 1)

      if kw_data_start?(t, nxt),
        do: absorb_kw_pairs(t, nxt, acc, diags, nid, fuel),
        else: {acc, k, diags, nid, fuel}
    else
      {acc, k, diags, nid, fuel}
    end
  end

  # One absorbed pair (`k: v` or `"k": v`); its own value may absorb the rest of the run first
  # (innermost-greedy).
  defp parse_absorbed_kw(t, i, diags, nid, fuel) do
    if tk(t, i) == :kw_identifier do
      key = ctoken(i)

      {v, k, diags, nid, fuel} =
        parse_expr(t, skip_eols(t, i + 1), 0, :matched, diags, nid, fuel - 1)

      {v, k, diags, nid, fuel} = absorb_kw_run(t, v, k, diags, nid, fuel)
      {CST.node(:kw_pair, merge_tc(t, i, v), [key, v], :matched, nil), k, diags, nid, fuel}
    else
      # a quoted key (`"k": v`) — `kw_data_start?` guaranteed the `:kw_quote` after the literal
      {key, j, diags, nid, fuel} = parse_expr(t, i, 0, :matched, diags, nid, fuel - 1)
      {node, k, diags, nid, fuel} = parse_quoted_kw(t, key, j, :matched, diags, nid, fuel)
      absorb_kw_pair_run(t, node, k, diags, nid, fuel)
    end
  end

  # Absorb the keyword run into an already-built pair's VALUE (quoted-key pairs come pre-built
  # from `parse_quoted_kw`), rebuilding the pair if the value grew.
  defp absorb_kw_pair_run(t, {:node, :kw_pair, sp, [key, val], _f, d} = pair, j, diags, nid, fuel) do
    case absorb_kw_run(t, val, j, diags, nid, fuel) do
      {^val, ^j, diags, nid, fuel} ->
        {pair, j, diags, nid, fuel}

      {val2, k, diags, nid, fuel} ->
        {CST.node(:kw_pair, merge(sp, cst_span(t, val2)), [key, val2], :matched, d), k, diags,
         nid, fuel}
    end
  end

  # Append the absorbed keyword run to the RIGHTMOST no-parens call, rebuilding the operator
  # spine's spans on the way down (`2 + g x: 1` growing to `2 + g(x: 1, b: 2)` widens the
  # `binary_op` node too). The run's end is the LAST pair's end (pair spans grow monotonically),
  # so it is resolved once instead of per rebuilt node.
  defp append_trailing_kws(t, node, pairs),
    do: append_kws(node, pairs, cst_span(t, List.last(pairs)))

  defp append_kws({:node, :binary_op, sp, [l, op, rhs], _f, d}, pairs, kw_end) do
    rhs = append_kws(rhs, pairs, kw_end)
    CST.node(:binary_op, merge(sp, kw_end), [l, op, rhs], :matched, d)
  end

  defp append_kws({:node, :unary_op, sp, [op, operand], _f, d}, pairs, kw_end) do
    operand = append_kws(operand, pairs, kw_end)
    CST.node(:unary_op, merge(sp, kw_end), [op, operand], :matched, d)
  end

  defp append_kws({:node, :not_in_op, sp, [l, rhs], _f, d}, pairs, kw_end) do
    rhs = append_kws(rhs, pairs, kw_end)
    CST.node(:not_in_op, merge(sp, kw_end), [l, rhs], :matched, d)
  end

  defp append_kws({:node, kind, sp, children, _f, d}, pairs, kw_end) do
    CST.node(kind, merge(sp, kw_end), Enum.concat(children, pairs), :no_parens, d)
  end

  # A no-parens call whose args are entirely keyword pairs (`g x: 1, y: 2`) — the shape that
  # absorbs the rest of a keyword run when used as a keyword value.
  defp kw_only_np_call?(node) do
    kind = ctag(node) == :node and ckind(node)

    if kind in [:np_call, :remote_call] and CST.category(node) == :no_parens do
      args = np_call_args(kind, cchildren(node))
      args != [] and Enum.all?(args, &kw_pair_node?/1)
    else
      false
    end
  end

  # A keyword value that is a no-parens call (`a: g b`) must be the LAST element — Elixir rejects
  # `f(a: g b, c)` / `f(a: if e, do: x)`. (A parenthesised value `a: g(b)` is a `:call`, not
  # `:np_call`, so it may be followed by more.)
  defp np_kw_last_error(val, t, j) do
    # A no-parens-call value ending in a `do … end` block is unambiguous, so it may be followed by
    # more keywords (`f(a: case x do … end, b: 1)`); only a bare no-parens call is keyword-last.
    # The call may sit under operator chains (`f(a: 2 + g b, c: 1)`) — same rejection upstream —
    # hence the rightmost descent. A kw-ONLY no-parens value has already absorbed the whole
    # trailing keyword run (`absorb_kw_run`), so whatever follows the comma is positional — that
    # is the ordinary keyword-not-last error, diagnosed by the element loop, not here.
    leaf = rightmost_operand(val)

    cond do
      # A value whose inner call already ABSORBED the separating comma (`[a: foo bar 1, 2]` —
      # one pair, value `foo(bar(1, 2))`) is invalid with no comma left to see; same
      # absorbed-comma rule as `container_elem_strict_error` / `map_entry_embedded_many_error`.
      no_parens_expr?(leaf) and not has_do_block?(leaf) and not kw_only_np_call?(leaf) ->
        {:error, :ambiguous_no_parens, cst_span(t, val), %{}}

      CST.category(leaf) == :no_parens and not has_do_block?(leaf) and
        not kw_only_np_call?(leaf) and tk(t, skip_eols(t, j)) == :"," ->
        {:error, :no_parens_kw_not_last, cst_span(t, val), %{}}

      true ->
        nil
    end
  end

  # Does a call node end in an attached `do … end` block (its last child is a `:do_block`)?
  defp has_do_block?({:node, _k, _sp, children, _f, _d}) do
    match?({:node, :do_block, _, _, _, _}, List.last(children))
  end

  defp has_do_block?(_), do: false

  # A quoted keyword key (`"foo": v`): the lexer marks the colon as `:kw_quote` right after the
  # close quote, so an expression that's a quoted literal followed by `:kw_quote` is a kw pair
  # whose key is the literal (atomized like a quoted atom in lowering).
  defp quoted_kw?(t, j), do: tk(t, j) == :kw_quote

  defp parse_quoted_kw(t, key, kw_i, ctx, diags, nid, fuel) do
    {val, k, diags, nid, fuel} =
      parse_expr(t, skip_eols(t, kw_i + 1), 0, ctx, diags, nid, fuel - 1)

    node =
      CST.node(:kw_pair, merge(cst_span(t, key), cst_span(t, val)), [key, val], :matched, nil)

    {node, k, diags, nid, fuel}
  end

  # The per-element grammar checks below answer with a PENDING DIAGNOSTIC — `{severity, code,
  # span, details}`, or `nil` / `[]` when they do not fire — instead of returning a fresh
  # `{diags, nid}` pair. They run on every element/argument/operator and almost never fire, so the
  # no-op path must not allocate; only a firing check builds anything, and the callers pattern-
  # match to skip the emit entirely.
  # Hot callers match on `nil` themselves and skip this call; the `nil` clause is for the cold
  # sites that thread the pair onward regardless.
  defp emit_check(nil, diags, nid), do: {diags, nid}

  defp emit_check({sev, code, span, details}, diags, nid) do
    {_id, diags, nid} = Diagnostics.emit(diags, nid, :parser, sev, code, span, details)
    {diags, nid}
  end

  # Emits in list order, so a call site's descriptor list must be in the original emit order.
  defp emit_checks([{sev, code, span, details} | rest], diags, nid) do
    {_id, diags, nid} = Diagnostics.emit(diags, nid, :parser, sev, code, span, details)
    emit_checks(rest, diags, nid)
  end

  defp emit_checks([], diags, nid), do: {diags, nid}

  # Prepend a pending diagnostic unless the check passed. Callers build their lists back-to-front
  # so the result comes out in emit order.
  defp cons_check(pending, nil), do: pending
  defp cons_check(pending, check), do: [check | pending]

  # A no-parens call as a non-last container element (`[f a, b]`) is ambiguous — Elixir requires
  # parens. (In call args the comma is absorbed by the inner call, so this only fires in
  # list/tuple/bitstring.)
  defp np_comma_error(mode, el, t, comma_i) when mode != :call do
    # A no-parens call ending in a `do … end` block is unambiguous, so it's a valid element even
    # when not last (`[a, for x <- xs, into: [] do … end]`); only a bare no-parens call is
    # ambiguous — including under operator chains (`[1, 2 + bar 3, 4]`), where upstream would
    # have absorbed the comma into the call and then rejected. A kw-pair element is exempt (its
    # value is handled by `np_kw_last_error`); a kw-only element with a REMAINING comma means the
    # keyword-run absorption stopped (`[foo x: 1, 2]`), which upstream also rejects.
    if trailing_np_call?(el),
      do: {:error, :ambiguous_no_parens, tok_span(t, comma_i), %{}}
  end

  defp np_comma_error(_mode, _el, _t, _comma_i), do: nil

  # A container element may not be a no-parens MANY / ambiguous-one call even when no comma
  # FOLLOWS it — a nested inner call may have already absorbed the separating comma
  # (`{foo bar 1, 2}` parses as `{foo(bar(1, 2))}`), so `np_comma_error` never sees one.
  # Upstream rejects via `error_no_parens_container_strict` (`container_expr -> no_parens_expr`).
  # A do-block seals the call (`[for x <- a, y <- b do … end]` is fine).
  defp container_elem_strict_error(mode, el, t)
       when mode in [:list, :tuple, :bitstring] do
    leaf = rightmost_operand(el)

    if when_kw_root?(el) or (no_parens_expr?(leaf) and not has_do_block?(leaf)),
      do: {:error, :ambiguous_no_parens, cst_span(t, el), %{}}
  end

  defp container_elem_strict_error(_mode, _el, _t), do: nil

  # A NON-FIRST parenthesised call argument may not be a no-parens MANY / ambiguous-one call (`foo(a,
  # bar b, c)` — `bar b, c` absorbs the comma into a `no_parens_many`) — including under operator
  # chains (`f(1, 2 + bar 3, 4)`, where `bar` absorbed the comma). Elixir rejects it via
  # `error_no_parens_many_strict` on `call_args_parens_expr`. As the sole/first arg it is fine
  # (`foo(bar b, c)` = `foo(bar(b, c))`, a `call_args_parens_one`), hence the non-empty `acc` guard.
  defp call_arg_strict_error(:call, el, [_ | _] = _acc, t) do
    if embedded_no_parens_many?(el),
      do: {:error, :ambiguous_no_parens, cst_span(t, el), %{}}
  end

  defp call_arg_strict_error(_mode, _el, _acc, _t), do: nil

  # A non-keyword element after a keyword pair: keyword lists must come last.
  defp kw_last_error(true, false, t, el),
    do: {:error, :keyword_not_last, cst_span(t, el) || {1, 1, 1, 1}, %{}}

  defp kw_last_error(_seen, _is_kw, _t, _el), do: nil

  # Keyword pairs are not allowed inside tuples / bitstrings.
  # Keyword pairs are allowed in lists, calls, tuples, and bitstrings (tuples/bitstrings
  # additionally require a leading positional element — see `container_lead_error`).
  defp kw_allowed_error(mode, _t, _i) when mode in [:list, :call, :tuple, :bitstring], do: nil

  defp kw_allowed_error(mode, t, i),
    do: {:error, :keyword_not_allowed, tok_span(t, i), %{in: mode}}

  # `..` / `...` in prefix (nud) position. `...` takes a low-precedence operand when one follows
  # (`...a + b` => `...(a + b)`); otherwise — and always for `..` — it's nullary (`{:.., [], []}`).
  @ellipsis_operand_bp 90

  defp prefix_operand_ctx(ctx) when ctx in [:no_parens, :no_parens_arg, :struct_name], do: ctx
  defp prefix_operand_ctx(_ctx), do: :matched

  defp parse_dotdot(t, i, kind, ctx, diags, nid, fuel) do
    op_leaf = ctoken(i)
    # NO eol skip: the grammar has no `ellipsis_op eol` production, so `...\nx` is nullary `...`
    # followed by a new statement (R11).
    operand_start = i + 1
    op_ctx = prefix_operand_ctx(ctx)

    if kind == :ellipsis_op and dotdot_operand?(t, operand_start) do
      result = parse_expr(t, operand_start, @ellipsis_operand_bp, op_ctx, diags, nid, fuel - 1)

      {operand, k, diags, nid, fuel} =
        continue_unmatched_unary(result, t, @ellipsis_operand_bp, op_ctx)

      span = merge(cst_span(t, op_leaf), cst_span(t, operand))
      {CST.node(:unary_op, span, [op_leaf, operand], :matched, nil), k, diags, nid, fuel}
    else
      {CST.node(:unary_op, tok_span(t, i), [op_leaf], :matched, nil), i + 1, diags, nid, fuel}
    end
  end

  # Does an operand for a prefix `...` start at `i`? (`+`/`-` lead a unary operand here: `... + 1`.)
  defp dotdot_operand?(t, i) do
    case tk(t, i) do
      # `+`/`-` lead a unary operand (`... + 1`); a following `..` is NOT an operand — it's a
      # binary range whose left side is the nullary `...` (`... .. 1` => `(...) .. 1`).
      :dual_op -> true
      :ellipsis_op -> true
      # a fused `not in` is the infix operator, not a `not …` operand (`... not in x`, R11)
      :unary_op -> not not_in?(t, i)
      k -> np_first_kind?(k)
    end
  end

  defp parse_unary(t, i, prefix_bp, ctx, diags, nid, fuel) do
    op_leaf = ctoken(i)
    operand_start = skip_eols(t, i + 1)
    # In a no-parens context the operand may itself be a multi-arg no-parens call: `@foo 1, 2`,
    # `-foo 1, 2`, `not bar :a, :b`. Inside brackets/parens it stays a single-arg `matched_expr`.
    # Context is preserved (`:no_parens_arg` keeps a `do` attaching to the enclosing call;
    # `:struct_name` keeps the following `{` as the struct-body delimiter through unary chains).
    op_ctx = prefix_operand_ctx(ctx)

    result = parse_unary_operand(prefix_bp, t, operand_start, op_ctx, diags, nid, fuel)
    {operand, k, diags, nid, fuel} = continue_unmatched_unary(result, t, prefix_bp, op_ctx)

    node =
      CST.node(
        :unary_op,
        merge(cst_span(t, op_leaf), cst_span(t, operand)),
        [op_leaf, operand],
        :matched,
        nil
      )

    {node, k, diags, nid, fuel}
  end

  # The operand parse stops at a do-block. Resume the infix loop at the unary's binding
  # power so a tighter operator still binds inside the unary, including across nested prefixes.
  defp continue_unmatched_unary({operand, k, diags, nid, fuel} = result, t, prefix_bp, ctx) do
    if unmatched_operand?(operand) do
      # Older grammars consume the full downstream expression once the operand has a do-block.
      min_bp = if @elixir_1_21, do: prefix_bp, else: 0
      led(t, k, operand, min_bp, ctx, diags, nid, fuel)
    else
      result
    end
  end

  # `@` (at_op, 320) binds TIGHTER than the dot/access postfixes (310), so they attach to the
  # `@x` result — `@x.y` => `(@x).y`, `@x[i]` => `(@x)[i]`. But an ADJACENT paren call IS part of
  # the operand (`@callback(spec)` => `@(callback(spec))`), and `@` still takes a NO-PARENS operand
  # (`@moduledoc false`, `@spec f() :: t`). So its operand is prefix, then an adjacent paren call,
  # then a no-parens call, then a do-block. Lower unaries (`!`/`^`/`+`/`-`/`not`, 300) bind LOOSER
  # than postfix — their operand is a full matched_expr (`!x.y` => `!(x.y)`).
  defp parse_unary_operand(prefix_bp, t, i, op_ctx, diags, nid, fuel) when prefix_bp >= 310 do
    prefix_ctx = if op_ctx == :struct_name, do: :struct_name, else: :matched
    {lhs, j, diags, nid, fuel} = parse_prefix(t, i, prefix_ctx, diags, nid, fuel)
    # `@@f[x]` — the inner `@f[x]` is a `bracket_at_expr` (an access_expr), so the bracket binds
    # INSIDE the outer `@`: `@(Access.get(@f, x))` (R9). Only for an at/unary operand node; the
    # ordinary `@f[x]` bracket attaches in the caller's postfix pass as before.
    {lhs, j, diags, nid, fuel} = maybe_at_bracket(t, j, lhs, diags, nid, fuel)
    {lhs, j, diags, nid, fuel} = maybe_paren_call(t, j, lhs, diags, nid, fuel)
    # `parens_call` allows a SECOND adjacent group (`@f()(1)`, `@f(1)(2)`) — R8.
    {lhs, j, diags, nid, fuel} = maybe_second_paren_group(t, j, lhs, diags, nid, fuel)
    {lhs, j, diags, nid, fuel} = maybe_no_parens(t, j, lhs, op_ctx, diags, nid, fuel)
    maybe_do_block(t, j, lhs, op_ctx, diags, nid, fuel)
  end

  defp parse_unary_operand(prefix_bp, t, i, op_ctx, diags, nid, fuel),
    do: parse_expr(t, i, prefix_bp, op_ctx, diags, nid, fuel - 1)

  defp maybe_at_bracket(t, i, {:node, :unary_op, _, _, _, _} = lhs, diags, nid, fuel) do
    if tk(t, i) == :"[" and cst_ends_at_token?(t, lhs, i) do
      access_node(t, i, lhs, diags, nid, fuel)
    else
      {lhs, i, diags, nid, fuel}
    end
  end

  defp maybe_at_bracket(_t, i, lhs, diags, nid, fuel), do: {lhs, i, diags, nid, fuel}

  defp maybe_second_paren_group(t, i, lhs, diags, nid, fuel) do
    if paren_call?(t, lhs, i, 1) do
      {args, j, diags, nid, fuel} = parse_seq(t, i + 1, :")", :call, diags, nid, fuel)
      span = merge_ct(t, lhs, j - 1)
      {CST.node(:call, span, [lhs | args], :matched, nil), j, diags, nid, fuel}
    else
      {lhs, i, diags, nid, fuel}
    end
  end

  # One adjacent paren call (`callback(spec)`), used by the `@` operand — `@foo(x)` => `@(foo(x))`.
  defp maybe_paren_call(t, i, lhs, diags, nid, fuel) do
    if paren_call?(t, lhs, i, 0) do
      {args, j, diags, nid, fuel} = parse_seq(t, i + 1, :")", :call, diags, nid, fuel)
      span = merge_ct(t, lhs, j - 1)
      {CST.node(:call, span, [lhs | args], :matched, nil), j, diags, nid, fuel}
    else
      {lhs, i, diags, nid, fuel}
    end
  end

  defp semicolon_between?(_t, i, close) when i >= close, do: false

  defp semicolon_between?(t, i, close),
    do: tk(t, i) == :";" or semicolon_between?(t, i + 1, close)

  # A single parenthesised expression. Multi-statement parens `(a; b)` are deferred; here a `;`
  # before `)` is reported as a missing `)` and recovered by the expr-list loop.
  # A paren resets to a fresh `:matched` context, so the caller's `ctx` is not threaded inside.
  # A parenthesised expression is a statement block: 0 statements => `{:__block__, [], []}` (`()`,
  # `(;)`), 1 => the statement (transparent, `(a)` => a), n => a block (`(a; b)` => block). Inner
  # statements are a `:no_parens` context (`(f a, b)` => `f(a, b)`), separated by `;` / newline.
  defp parse_paren(t, open, _ctx, diags, nid, fuel) do
    # A paren holding a depth-0 `->` is a stab-clause list (`(a -> b)`, `(a, b -> c; d -> e)`) —
    # used for anonymous-fn-style clauses and typespecs; otherwise it's a statement group.
    if paren_stab?(t, open + 1, 0) do
      {clauses, close, diags, nid, fuel} =
        paren_clauses(t, skip_eoe(t, open + 1), [], diags, nid, fuel)

      close_paren(t, open, close, clauses, diags, nid, fuel)
    else
      {stmts, close, diags, nid, fuel} =
        paren_stmts(t, skip_eoe(t, open + 1), [], diags, nid, fuel)

      close_paren(t, open, close, stmts, diags, nid, fuel)
    end
  end

  defp close_paren(t, open, close, children, diags, nid, fuel) do
    if tk(t, close) == :")" do
      span = merge_tt(t, open, close)
      node = CST.node(:paren, span, children, :matched, nil)

      # `(;)` vs `()`: only an EMPTY paren needs the distinction (the lowerer's empty-paren warning
      # and tm `closing:` shape), and its interior is nothing but eol/`;` tokens — a short scan.
      node =
        if children == [] and semicolon_between?(t, open + 1, close),
          do: CST.mark_semicolon(node),
          else: node

      {node, close + 1, diags, nid, fuel}
    else
      {id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :expected_rparen, tok_span(t, close))

      miss = CST.missing(:")", close, diag: id)
      span = merge_tt(t, open, close)

      {CST.node(:paren, span, Enum.concat(children, [miss]), :matched, nil), close, diags, nid,
       fuel}
    end
  end

  # Does the paren body (starting at `i`) hold a depth-0 `->` before its matching `)`?
  defp paren_stab?(t, i, depth), do: paren_stab?(t, i, depth, :eol)

  defp paren_stab?(t, i, depth, prev) do
    k = tk(t, i)

    cond do
      k == :eof -> false
      # A reserved word as a dot member (`a.end`, `a.do`) is a name, not a block delimiter.
      prev == :dot and k in [:end, :do, :fn, :block_label] -> paren_stab?(t, i + 1, depth, k)
      depth == 0 and k == :stab_op -> true
      depth == 0 and k == :")" -> false
      true -> paren_stab?(t, i + 1, depth + depth_delta(k), k)
    end
  end

  # Stab clauses inside parens, terminated by `)` (each clause body stops at `)` too).
  defp paren_clauses(t, i, acc, diags, nid, fuel) do
    i = skip_eoe(t, i)

    cond do
      fuel <= 0 -> {:lists.reverse(acc), i, diags, nid, fuel}
      tk(t, i) == :")" -> {:lists.reverse(acc), i, diags, nid, fuel}
      t_eof?(t, i) -> {:lists.reverse(acc), i, diags, nid, fuel}
      true -> paren_clause(t, i, acc, diags, nid, fuel)
    end
  end

  defp paren_clause(t, i, acc, diags, nid, fuel) do
    {clause, j, diags, nid, fuel} = parse_clause(t, i, :")", diags, nid, fuel)
    j = if j > i, do: j, else: i + 1
    paren_clauses(t, j, [clause | acc], diags, nid, fuel)
  end

  defp paren_stmts(t, i, acc, diags, nid, fuel) do
    cond do
      fuel <= 0 -> {:lists.reverse(acc), i, diags, nid, fuel}
      tk(t, i) == :")" -> {:lists.reverse(acc), i, diags, nid, fuel}
      t_eof?(t, i) -> {:lists.reverse(acc), i, diags, nid, fuel}
      true -> paren_stmt(t, i, acc, diags, nid, fuel)
    end
  end

  defp paren_stmt(t, i, acc, diags, nid, fuel) do
    {expr, i2, diags, nid, fuel} = parse_expr(t, i, 0, :no_parens, diags, nid, fuel - 1)
    i2 = if i2 > i, do: i2, else: i + 1
    {i3, diags, nid} = paren_end_stmt(t, i2, diags, nid)
    paren_stmts(t, i3, [expr | acc], diags, nid, fuel)
  end

  # A paren statement ends at `;` / newline (separator) or `)`; anything else is leftover (error).
  defp paren_end_stmt(t, i, diags, nid) do
    case tk(t, i) do
      k when k in [:eol, :";"] ->
        {skip_eoe(t, i), diags, nid}

      k when k in [:")", :eof] ->
        {i, diags, nid}

      :error ->
        {_id, d, n} = emit_lex_error(t, i, diags, nid)
        {skip_to_paren_eoe(t, i + 1), d, n}

      k ->
        {_id, d, n} =
          Diagnostics.emit(diags, nid, :parser, :error, :unexpected_token, tok_span(t, i), %{
            kind: k
          })

        {skip_to_paren_eoe(t, i + 1), d, n}
    end
  end

  defp skip_to_paren_eoe(t, i) do
    case tk(t, i) do
      k when k in [:eol, :";"] -> skip_eoe(t, i)
      k when k in [:")", :eof] -> i
      _ -> skip_to_paren_eoe(t, i + 1)
    end
  end

  defp parse_unexpected(t, i, diags, nid, fuel) do
    if t_eof?(t, i) do
      {id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :expected_expression, eof_span(t))

      {CST.missing(:expression, i, diag: id), i, diags, nid, fuel}
    else
      details = %{kind: tk(t, i)}

      {id, diags, nid} =
        Diagnostics.emit(diags, nid, :parser, :error, :unexpected_token, tok_span(t, i), details)

      {CST.token(i, error: true, diag: id), i + 1, diags, nid, fuel}
    end
  end

  # --- diagnostics for lexer error tokens (sole transport, P3) -----------

  defp emit_lex_error(t, i, diags, nid) do
    %LexError{code: code} = tv(t, i)
    Diagnostics.emit(diags, nid, :lexer, :error, code, tok_span(t, i))
  end

  # --- cursor helpers ----------------------------------------------------

  defp skip_eoe(t, i) do
    case tk(t, i) do
      :eol -> skip_eoe(t, i + 1)
      :";" -> skip_eoe(t, i + 1)
      _ -> i
    end
  end

  defp skip_eols(t, i) do
    case tk(t, i) do
      :eol -> skip_eols(t, i + 1)
      _ -> i
    end
  end

  # --- span resolution ---------------------------------------------------

  defp cst_span(t, cst) do
    case ctag(cst) do
      :node -> cspan(cst)
      :token -> tspan(t, ctoki(cst))
      :missing -> anchor_span(t, CST.anchor_index(cst))
    end
  end

  defp anchor_span(t, ai) do
    case tspan(t, ai) do
      nil -> eof_span(t)
      {sl, sc, _el, _ec} -> {sl, sc, sl, sc}
    end
  end

  defp list_span(_t, []), do: {1, 1, 1, 1}

  defp list_span(t, exprs),
    do: merge(cst_span(t, List.first(exprs)), cst_span(t, List.last(exprs)))

  defp merge(nil, b), do: b
  defp merge(a, nil), do: a
  defp merge({sl, sc, _, _}, {_, _, el, ec}), do: {sl, sc, el, ec}

  # Span from the start of token `i` to the end of token `j` in ONE tuple — reads the two token
  # tuples directly (no alloc) instead of `merge(tok_span(i), tok_span(j))`, which built two
  # throwaway `{sl,sc,el,ec}` spans (tprof: `Token.span/1` was ~5% of full-pipeline allocation).
  defp merge_tt(t, i, j) do
    ti = tt(t, i)
    tj = tt(t, j)

    if is_tuple(ti) and is_tuple(tj) do
      {_, sl, sc, _, _, _} = ti
      {_, _, _, el, ec, _} = tj
      {sl, sc, el, ec}
    else
      # one side is past EOF (a recovered/truncated node) — fall back to the eof-aware spans.
      merge(tok_span(t, i), tok_span(t, j))
    end
  end

  # Span from CST `a`'s start to token `j`'s end, in one tuple. A node's start comes from its stored
  # span (matched inline — no alloc); a token-leaf start delegates to `merge_tt`; else fall back.
  defp merge_ct(t, {:node, _k, {sl, sc, _, _}, _ch, _f, _d}, j) do
    case tt(t, j) do
      {_, _, _, el, ec, _} -> {sl, sc, el, ec}
      _ -> {sl, sc, sl, sc}
    end
  end

  defp merge_ct(t, {:token, i, _f, _d}, j), do: merge_tt(t, i, j)
  defp merge_ct(t, a, j), do: merge(cst_span(t, a), tok_span(t, j))

  # Span from token `i`'s start to CST `b`'s end, in one tuple (mirror of `merge_ct`).
  defp merge_tc(t, i, {:node, _k, {_, _, el, ec}, _ch, _f, _d}) do
    case tt(t, i) do
      {_, sl, sc, _, _, _} -> {sl, sc, el, ec}
      _ -> {el, ec, el, ec}
    end
  end

  defp merge_tc(t, i, {:token, j, _f, _d}), do: merge_tt(t, i, j)
  defp merge_tc(t, i, b), do: merge(tok_span(t, i), cst_span(t, b))

  defp tok_span(t, i), do: tspan(t, i) || eof_span(t)

  defp eof_span(t) do
    case Tokens.size(t) do
      0 ->
        {1, 1, 1, 1}

      n ->
        {_, _, el, ec} = tspan(t, n - 1)
        {el, ec, el, ec}
    end
  end
end
