# Turns a module of JavaScript into a plain script, since JavaScriptCore gives
# no program but Safari a way to load modules.
#
#     m = script_of(code)     # the module as a function, with what it imports
#     m.imports               # the addresses that it imports, as its code writes them: "three", "./a.js"
#     wrapped(m, ...)         # the script that gives LOADER the module's function
#
# A module becomes a function of four values: `__lm_x` adds to what it
# exports, `__lm_i(k)` gives what the module of its kth address exports,
# `__lm_meta` is `import.meta`, and `__lm_import` is `import()`. Its
# `import` and `export` lines are taken out of its code, and the code is
# otherwise the same, on the same lines, so an error names the right line.
#
#     import * as THREE from 'three'          const THREE = __lm_i(0);
#     import { a, b as c } from './x.js'      const {a, b: c} = __lm_i(1);
#     export function f() {}                  function f() {}             and f is exported
#     export { f as g }                       (taken out)                 and g is f
#     export default 4                        const __lm_default = 4
#
# What's left out: a name that's imported has the value that the module
# exported when the import ran, and not what it changes to later. Two modules
# that import each other can see each other half made. That's rare in the
# modules of the web, which import each other in one direction.
#
# LOADER is the JavaScript that keeps the modules and runs each one once,
# after the modules that it imports: see script.jl, which gets their files.

"A module as a function: its code, and the addresses that it imports, in the order of `__lm_i`"
struct Converted
  code::String
  imports::Vector{String}
end

# Zero-allocation byte comparisons for keyword checks in the hot lexer loop
@inline function bytes_eq(s, from::Int, to::Int, w::String)
  n = ncodeunits(w)
  to - from + 1 == n || return false
  @inbounds for k in 1:n
    s[from + k - 1] == codeunit(w, k) || return false
  end
  true
end

# The names after which a / starts a pattern (a regular expression) and not a division
@inline function is_before_pattern(s, from::Int, to::Int)
  n = to - from + 1
  (n < 2 || n > 10) && return false
  @inbounds c = s[from]
  if n == 2
    return (c == UInt8('i') && s[from+1] == UInt8('n')) ||
           (c == UInt8('o') && s[from+1] == UInt8('f')) ||
           (c == UInt8('d') && s[from+1] == UInt8('o'))
  elseif n == 3
    return c == UInt8('n') && bytes_eq(s, from, to, "new")
  elseif n == 4
    return (c == UInt8('v') && bytes_eq(s, from, to, "void")) ||
           (c == UInt8('c') && bytes_eq(s, from, to, "case")) ||
           (c == UInt8('e') && bytes_eq(s, from, to, "else"))
  elseif n == 5
    return (c == UInt8('t') && bytes_eq(s, from, to, "throw")) ||
           (c == UInt8('y') && bytes_eq(s, from, to, "yield")) ||
           (c == UInt8('a') && bytes_eq(s, from, to, "await"))
  elseif n == 6
    return (c == UInt8('r') && bytes_eq(s, from, to, "return")) ||
           (c == UInt8('t') && bytes_eq(s, from, to, "typeof")) ||
           (c == UInt8('d') && bytes_eq(s, from, to, "delete"))
  elseif n == 7
    return c == UInt8('e') && bytes_eq(s, from, to, "extends")
  elseif n == 10
    return c == UInt8('i') && bytes_eq(s, from, to, "instanceof")
  end
  false
end

# The names that start a statement: after a line break, the statement before has ended
@inline function is_start_keyword(s, from::Int, to::Int)
  n = to - from + 1
  (n < 2 || n > 8) && return false
  @inbounds c = s[from]
  if n == 2
    return (c == UInt8('i') && s[from+1] == UInt8('f')) || (c == UInt8('d') && s[from+1] == UInt8('o'))
  elseif n == 3
    return (c == UInt8('v') && bytes_eq(s, from, to, "var")) ||
           (c == UInt8('l') && bytes_eq(s, from, to, "let")) ||
           (c == UInt8('f') && bytes_eq(s, from, to, "for")) ||
           (c == UInt8('t') && bytes_eq(s, from, to, "try"))
  elseif n == 5
    return (c == UInt8('c') && (bytes_eq(s, from, to, "const") || bytes_eq(s, from, to, "class"))) ||
           (c == UInt8('w') && bytes_eq(s, from, to, "while")) ||
           (c == UInt8('t') && bytes_eq(s, from, to, "throw")) ||
           (c == UInt8('a') && bytes_eq(s, from, to, "async"))
  elseif n == 6
    return (c == UInt8('e') && bytes_eq(s, from, to, "export")) ||
           (c == UInt8('i') && bytes_eq(s, from, to, "import")) ||
           (c == UInt8('r') && bytes_eq(s, from, to, "return")) ||
           (c == UInt8('s') && bytes_eq(s, from, to, "switch"))
  elseif n == 8
    return c == UInt8('f') && bytes_eq(s, from, to, "function")
  end
  false
end

"Where the reading of a module's code has got to"
mutable struct Lexer
  s::Base.CodeUnits{UInt8,String}
  i::Int                  # the next byte to read
  last::Symbol            # what the last token was: :none, :name, :keyword (one of BEFORE_PATTERN), :value, :close (a ) or a ]) or :open
  dot::Bool               # the last token was a `.`, so a name after it is a property
  prop::Bool              # the last name that was read was a property, like `import` in `x.import`
  newline::Bool           # a line break came before the token that was read last
  depth::Int              # how many (, [ and { are open
  templates::Vector{Int}  # the depth at which each value of a template that's open was started, with \${
end
Lexer(s::Base.CodeUnits{UInt8,String}) = Lexer(s, 1, :none, false, false, false, 0, Int[])

"A token: what kind it is, and its first and last byte"
struct Token
  kind::Symbol            # :name, :string, :template, :pattern, :number, :punct or :end
  from::Int
  to::Int
end

isstart(c::UInt8) = UInt8('a') <= c <= UInt8('z') || UInt8('A') <= c <= UInt8('Z') || c == UInt8('_') || c == UInt8('$') || c == UInt8('\\') || c >= 0x80
ispart(c::UInt8) = isstart(c) || UInt8('0') <= c <= UInt8('9')
isdigitbyte(c::UInt8) = UInt8('0') <= c <= UInt8('9')

"The text of a token"
word(l::Lexer, t::Token) = String(l.s[t.from:t.to])
@inline is(l::Lexer, t::Token, w::String) = t.kind == :name && bytes_eq(l.s, t.from, t.to, w)
@inline ispunct(t::Token, l::Lexer, c::Char) = t.kind == :punct && t.from == t.to && @inbounds l.s[t.from] == UInt8(c)

"Skip the spaces, the line breaks and the comments from byte `i`. Gives the next byte to read."
blank!(l::Lexer, i) = begin
  s, n = l.s, length(l.s)
  l.newline = false
  while i <= n
    c = s[i]
    if c == UInt8(' ') || c == UInt8('\t') || c == UInt8('\r') || c == 0x0b || c == 0x0c
      i += 1
    elseif c == UInt8('\n')
      l.newline = true
      i += 1
    elseif c == UInt8('/') && i < n && s[i+1] == UInt8('/')
      while i <= n && s[i] != UInt8('\n') i += 1 end
    elseif c == UInt8('/') && i < n && s[i+1] == UInt8('*')
      i += 2
      while i < n && !(s[i] == UInt8('*') && s[i+1] == UInt8('/'))
        s[i] == UInt8('\n') && (l.newline = true)
        i += 1
      end
      i += 2
    elseif c == 0xc2 && i < n && s[i+1] == 0xa0                                        # a space that doesn't break
      i += 2
    elseif c == 0xe2 && i + 1 < n && s[i+1] == 0x80 && (s[i+2] == 0xa8 || s[i+2] == 0xa9)   # a line or paragraph break
      l.newline = true
      i += 3
    elseif c == 0xef && i + 1 < n && s[i+1] == 0xbb && s[i+2] == 0xbf                  # the mark at the start of some files
      i += 3
    else
      break
    end
  end
  i
end

"Read the rest of a template from byte `i`: to its end, or to the \$ and { that start a value in it"
template!(l::Lexer, i, from) = begin
  s, n = l.s, length(l.s)
  while i <= n
    c = s[i]
    if c == UInt8('\\')
      i += 2
    elseif c == UInt8('`')
      l.i, l.last, l.dot = i + 1, :value, false
      return Token(:template, from, i)
    elseif c == UInt8('$') && i < n && s[i+1] == UInt8('{')
      l.depth += 1
      push!(l.templates, l.depth)
      l.i, l.last, l.dot = i + 2, :open, false
      return Token(:template, from, i + 1)
    else
      i += 1
    end
  end
  l.i = n + 1
  Token(:template, from, n)
end

"Read the next token"
next!(l::Lexer) = begin
  s, n = l.s, length(l.s)
  i = blank!(l, l.i)
  l.i = i
  i > n && return Token(:end, i, i - 1)
  c = s[i]
  if c == UInt8('"') || c == UInt8('\'')
    j = i + 1
    while j <= n && s[j] != c && s[j] != UInt8('\n')
      s[j] == UInt8('\\') && (j += 1)
      j += 1
    end
    l.i, l.last, l.dot = j + 1, :value, false
    return Token(:string, i, min(j, n))
  elseif c == UInt8('`')
    return template!(l, i + 1, i)
  elseif c == UInt8('}') && !isempty(l.templates) && l.templates[end] == l.depth
    # The end of a value in a template: the template goes on
    pop!(l.templates)
    l.depth -= 1
    return template!(l, i + 1, i)
  elseif isstart(c)
    j = i
    while j <= n && ispart(s[j]) j += 1 end
    t = Token(:name, i, j - 1)
    l.i = j
    after = l.dot
    l.dot = false
    l.prop = after
    l.last = !after && is_before_pattern(s, i, j - 1) ? :keyword : :name
    return t
  elseif isdigitbyte(c) || (c == UInt8('.') && i < n && isdigitbyte(s[i+1]))
    j = i + 1
    while j <= n && (ispart(s[j]) || s[j] == UInt8('.')) j += 1 end
    l.i, l.last, l.dot = j, :value, false
    return Token(:number, i, j - 1)
  elseif c == UInt8('/') && !(l.last in (:name, :value, :close))
    # A pattern: up to the / that ends it, which isn't in a [ ] or after a \, then its flags
    j, within = i + 1, false
    while j <= n
      d = s[j]
      d == UInt8('\n') && break
      if d == UInt8('\\')
        j += 2
        continue
      end
      d == UInt8('[') ? (within = true) : d == UInt8(']') ? (within = false) : (d == UInt8('/') && !within && break)
      j += 1
    end
    if j <= n && s[j] == UInt8('/')
      j += 1
      while j <= n && ispart(s[j]) j += 1 end
      l.i, l.last, l.dot = j, :value, false
      return Token(:pattern, i, j - 1)
    end
  end
  # Any other character is a token by itself
  if c == UInt8('(') || c == UInt8('[') || c == UInt8('{')
    l.depth += 1
    l.last = :open
  elseif c == UInt8(')') || c == UInt8(']')
    l.depth -= 1
    l.last = :close
  elseif c == UInt8('}')
    l.depth -= 1
    l.last = :open    # a block ends, and a pattern can start the next statement
  else
    l.last = :open
  end
  l.dot = c == UInt8('.')
  l.i = i + 1
  Token(:punct, i, i)
end

"What `next!` would read, without reading it. `l.newline` then says whether a line break comes before it."
peek(l::Lexer) = begin
  i, last, dot, prop, depth = l.i, l.last, l.dot, l.prop, l.depth
  templates = isempty(l.templates) ? nothing : copy(l.templates)
  t = next!(l)
  l.i, l.last, l.dot, l.prop, l.depth = i, last, dot, prop, depth
  templates === nothing ? empty!(l.templates) : (l.templates = templates)
  t
end

"The text of a string token, without its quotes"
unquoted(l::Lexer, t::Token) = begin
  inner = String(l.s[t.from+1:t.to-1])
  replace(inner, r"\\(.)" => s"\1")
end

"The name or the string that a token is, as JavaScript writes a key"
key(l::Lexer, t::Token) = t.kind == :string ? repr(unquoted(l, t)) : word(l, t)
"The name that a key is, as a string of JavaScript"
quoted(name::AbstractString) = repr(String(name))

const MODULE_CACHE = Dict{UInt64,Pair{String,Converted}}()

"""
The module of JavaScript `code` as a function. `async` makes it an async
function, which a module with an `await` outside any function needs.
"""
script_of(code::AbstractString) = begin
  str = code isa String ? code : String(code)
  h = hash(str)
  cached = get(MODULE_CACHE, h, nothing)
  cached !== nothing && cached.first == str && return cached.second
  src = codeunits(str)
  l = Lexer(src)
  imports = String[]
  slot(spec) = (k = findfirst(==(spec), imports); k === nothing ? (push!(imports, spec); length(imports) - 1) : k - 1)
  binds = String[]                       # the lines that make the names that the module imports
  slot_decls = Dict{Int,Vector{String}}()      # per import slot: `let` variable names
  slot_assigns = Dict{Int,Vector{String}}()    # per import slot: live-binding assignments from `__m`
  reexport_slots = Set{Int}()                  # import slots re-exported by this module
  top_mutable = Set{String}()                  # top-level `let`/`var` names (potential live-mutated exports)
  exported = Pair{String,String}[]       # what it exports: the name, as a key of JavaScript, and the code of its value
  stars = Int[]                          # the modules all of whose exports it exports too
  edits = Tuple{Int,Int,String}[]        # the bytes to take out, from and to, and what goes in their place
  # A module can start with a line that says which program runs it
  length(src) >= 2 && src[1] == UInt8('#') && src[2] == UInt8('!') && push!(edits, (1, something(findfirst(==(UInt8('\n')), src), length(src) + 1) - 1, ""))
  # `import(...)` and `import.meta` can be anywhere
  dynamic!(t) = begin
    after = blank!(l, l.i)
    after <= length(src) || return false
    if src[after] == UInt8('(')
      push!(edits, (t.from, t.to, "__lm_import"))
      return true
    elseif src[after] == UInt8('.')
      m = blank!(l, after + 1)
      if m + 3 <= length(src) && bytes_eq(src, m, m + 3, "meta") && (m + 4 > length(src) || !ispart(src[m+4]))
        push!(edits, (t.from, m + 3, "__lm_meta"))
        l.i, l.last, l.dot = m + 4, :name, false
        return true
      end
    end
    false
  end
  # The end of an `import` or `export` line: what it adds after its address, like `with { type: 'json' }`, and its ;
  ending!() = begin
    t = peek(l)
    if (is(l, t, "with") || is(l, t, "assert")) && !l.newline
      next!(l)
      if ispunct(peek(l), l, '{')
        next!(l)
        base = l.depth - 1
        while (u = next!(l)).kind != :end && !(ispunct(u, l, '}') && l.depth == base) end
      end
    end
    ispunct(peek(l), l, ';') && next!(l)
    l.i - 1
  end
  # The address after `from`
  address!() = begin
    f = next!(l)
    is(l, f, "from") || return nothing
    t = next!(l)
    t.kind == :string ? unquoted(l, t) : nothing
  end
  # The names of `{ a, b as c }`, as (the name in the other module, the name here)
  list!() = begin
    names = Tuple{String,String}[]
    while (t = next!(l)).kind != :end
      ispunct(t, l, '}') && break
      ispunct(t, l, ',') && continue
      outer = key(l, t)
      inner = outer
      if is(l, peek(l), "as")
        next!(l)
        inner = key(l, next!(l))
      end
      push!(names, (outer, inner))
    end
    names
  end
  # The names that a declaration of `var`, `let` or `const` makes, for an `export` of one
  declared!() = begin
    names = String[]
    base = l.depth
    target!() = begin
      t = next!(l)
      if t.kind == :name
        push!(names, word(l, t))
      elseif ispunct(t, l, '{') || ispunct(t, l, '[')
        # A pattern: a name in it is made when it's a whole entry, or after a :, and not when a : follows it
        prev = t
        while (u = next!(l)).kind != :end
          l.depth == base && break
          if u.kind == :name && (ispunct(prev, l, '{') || ispunct(prev, l, '[') || ispunct(prev, l, ',') || ispunct(prev, l, ':') || ispunct(prev, l, '.')) &&
             !ispunct(peek(l), l, ':') && !ispunct(peek(l), l, '(')
            push!(names, word(l, u))
          end
          prev = u
        end
      end
    end
    target!()
    while true
      t = peek(l)
      t.kind == :end && break
      if l.depth == base && ispunct(t, l, ',')
        next!(l)
        target!()
        continue
      end
      l.depth == base && ispunct(t, l, ';') && break
      # Where a line break ends the statement
      l.depth == base && l.newline && l.last in (:name, :value, :close) && (t.kind in (:string, :number, :template) || (t.kind == :name && !(is(l, t, "in") || is(l, t, "instanceof") || is(l, t, "of")))) && break
      l.depth == base && l.newline && t.kind == :name && is_start_keyword(src, t.from, t.to) && break
      l.depth < base && break
      next!(l)
      t.kind == :name && is(l, t, "import") && dynamic!(t)
    end
    names
  end
  # The name of a function or a class that's declared after `export`, or nothing for one with none
  declared_name!() = begin
    t = next!(l)
    is(l, t, "async") && (t = next!(l))
    if is(l, t, "function")
      ispunct(peek(l), l, '*') && next!(l)
      u = peek(l)
      return u.kind == :name ? word(l, u) : nothing
    elseif is(l, t, "class")
      u = peek(l)
      return u.kind == :name && !is(l, u, "extends") ? word(l, u) : nothing
    end
    nothing
  end
  while true
    t = next!(l)
    t.kind == :end && break
    t.kind == :name || continue
    l.prop && continue   # a property, like `x.import`, is no keyword
    if is(l, t, "import")
      dynamic!(t) && continue
      l.depth == 0 || continue
      u = next!(l)
      if u.kind == :string
        slot(unquoted(l, u))
        push!(edits, (t.from, ending!(), ""))
        continue
      end
      default, space, names = nothing, nothing, Tuple{String,String}[]
      if u.kind == :name && !is(l, u, "from")
        default = word(l, u)
        ispunct(peek(l), l, ',') && (next!(l); u = next!(l))
      end
      if ispunct(u, l, '*')
        next!(l)   # as
        space = word(l, next!(l))
      elseif ispunct(u, l, '{')
        names = list!()
      end
      spec = address!()
      spec === nothing && continue
      k = slot(spec)
      push!(edits, (t.from, ending!(), ""))
      from = "__lm_i($k)"
      if default !== nothing
        push!(get!(() -> String[], slot_decls, k), default)
        push!(get!(() -> String[], slot_assigns, k), "try { $default = __m.default; } catch {}")
      end
      space === nothing || push!(binds, "const $space = $from;")
      if !isempty(names)
        decls = get!(() -> String[], slot_decls, k)
        assigns = get!(() -> String[], slot_assigns, k)
        for (o, i) in names
          push!(decls, i)
          okey = o[1] == '"' ? o : quoted(o)
          push!(assigns, "try { $i = __m[$okey]; } catch {}")
        end
      end
    elseif (is(l, t, "let") || is(l, t, "var")) && l.depth == 0
      foreach(n -> push!(top_mutable, n), declared!())
    elseif is(l, t, "export") && l.depth == 0
      u = peek(l)
      if ispunct(u, l, '*')
        next!(l)
        if is(l, peek(l), "as")
          next!(l)
          space = key(l, next!(l))
          spec = address!()
          spec === nothing && continue
          push!(exported, space => "__lm_i($(slot(spec)))")
        else
          spec = address!()
          spec === nothing && continue
          k = slot(spec)
          push!(stars, k)
          push!(reexport_slots, k)
        end
        push!(edits, (t.from, ending!(), ""))
      elseif ispunct(u, l, '{')
        next!(l)
        names = list!()
        if is(l, peek(l), "from")
          spec = address!()
          spec === nothing && continue
          k = slot(spec)
          push!(reexport_slots, k)
          foreach(((o, i),) -> push!(exported, i => "__lm_i($k)[$(o[1] == '"' ? o : quoted(o))]"), names)
        else
          foreach(((o, i),) -> push!(exported, i => o), names)
        end
        push!(edits, (t.from, ending!(), ""))
      elseif is(l, u, "default")
        next!(l)
        v = peek(l)
        if v.kind == :name && (is(l, v, "function") || is(l, v, "class") || is(l, v, "async"))
          at, last, depth = l.i, l.last, l.depth
          name = declared_name!()
          l.i, l.last, l.depth = at, last, depth
          if name !== nothing
            push!(edits, (t.from, u.to, ""))
            push!(exported, "default" => name)
            continue
          end
        end
        push!(edits, (t.from, u.to, "const __lm_default ="))
        push!(exported, "default" => "__lm_default")
      elseif is(l, u, "var") || is(l, u, "let") || is(l, u, "const")
        is_mut = is(l, u, "var") || is(l, u, "let")
        push!(edits, (t.from, t.to, ""))
        next!(l)
        for n in declared!()
          push!(exported, n => n)
          is_mut && push!(top_mutable, n)
        end
        semi = peek(l)
        if ispunct(semi, l, ';')
          next!(l)
          push!(edits, (semi.from, semi.to, ";__lm_x.n();"))
        else
          push!(edits, (l.i, l.i - 1, ";__lm_x.n();"))
        end
      elseif is(l, u, "function") || is(l, u, "class") || is(l, u, "async")
        push!(edits, (t.from, t.to, ""))
        at, last, depth = l.i, l.last, l.depth
        name = declared_name!()
        l.i, l.last, l.depth = at, last, depth
        name === nothing || push!(exported, name => name)
      end
    end
  end
  # If this module exports any mutable top-level `let`/`var`, wrap function bodies that assign to them with `try{...}finally{__lm_x.n();}`
  mut_exports = Set{String}()
  if !isempty(top_mutable) && !isempty(exported)
    for (_, v) in exported
      v in top_mutable && push!(mut_exports, v)
    end
  end
  if !isempty(mut_exports)
    l2 = Lexer(src)
    # Track control keywords before `(` so we distinguish `if (...) {` from `function f(...) {` / `foo(...) {`
    ctrl = Set{String}(["if", "while", "for", "with", "switch", "catch"])
    paren_ctrl = Bool[]          # for each open `(`, whether it belongs to a control statement
    fn_stack = Tuple{Int,Int,Bool}[]   # (depth_before_open_brace, open_brace_byte, assigned_mut_export)
    prev_t = Token(:end, 1, 0)
    prev_was_ctrl = false
    prev_was_arrow = false
    prev_closed_fn_paren = false
    prev_was_incdec = false
    n2 = length(src)
    while true
      t = next!(l2)
      t.kind == :end && break
      if ispunct(t, l2, '(')
        push!(paren_ctrl, prev_was_ctrl)
        prev_was_ctrl = false; prev_was_arrow = false; prev_closed_fn_paren = false; prev_was_incdec = false
        prev_t = t; continue
      elseif ispunct(t, l2, ')')
        was_c = isempty(paren_ctrl) ? false : pop!(paren_ctrl)
        prev_closed_fn_paren = !was_c
        prev_was_ctrl = false; prev_was_arrow = false; prev_was_incdec = false
        prev_t = t; continue
      elseif ispunct(t, l2, '=') && t.to < n2 && src[t.to + 1] == UInt8('>')
        # `=>` arrow token
        next!(l2)   # consume '>'
        prev_was_arrow = true; prev_was_ctrl = false; prev_closed_fn_paren = false; prev_was_incdec = false
        prev_t = t; continue
      elseif ispunct(t, l2, '{')
        if prev_was_arrow || prev_closed_fn_paren
          push!(fn_stack, (l2.depth - 1, t.from, false))
        end
        prev_was_ctrl = false; prev_was_arrow = false; prev_closed_fn_paren = false; prev_was_incdec = false
        prev_t = t; continue
      elseif ispunct(t, l2, '}')
        if !isempty(fn_stack) && fn_stack[end][1] == l2.depth
          _, open_pos, did_assign = pop!(fn_stack)
          if did_assign
            push!(edits, (open_pos, open_pos, "{try{"))
            push!(edits, (t.from, t.to, "}finally{__lm_x.n();}}"))
          end
        end
        prev_was_ctrl = false; prev_was_arrow = false; prev_closed_fn_paren = false; prev_was_incdec = false
        prev_t = t; continue
      end
      if !isempty(fn_stack) && t.kind == :name && !l2.prop
        w = word(l2, t)
        if w in mut_exports
          # Check if preceded by ++/-- or followed by assignment operator (=, +=, -=, ..., ++, --)
          is_assign = prev_was_incdec
          if !is_assign
            a = blank!(l2, l2.i)
            if a <= n2
              b1 = src[a]
              b2 = a + 1 <= n2 ? src[a + 1] : UInt8(0)
              b3 = a + 2 <= n2 ? src[a + 2] : UInt8(0)
              b4 = a + 3 <= n2 ? src[a + 3] : UInt8(0)
              if b1 == UInt8('=') && b2 != UInt8('=') && b2 != UInt8('>')
                is_assign = true
              elseif (b1 == UInt8('+') && b2 == UInt8('+')) || (b1 == UInt8('-') && b2 == UInt8('-'))
                is_assign = true
              elseif b2 == UInt8('=') && b1 in (UInt8('+'), UInt8('-'), UInt8('*'), UInt8('/'), UInt8('%'), UInt8('&'), UInt8('^'), UInt8('|'))
                is_assign = true
              elseif b3 == UInt8('=') && ((b1 == UInt8('*') && b2 == UInt8('*')) || (b1 == UInt8('<') && b2 == UInt8('<')) ||
                                          (b1 == UInt8('>') && b2 == UInt8('>')) || (b1 == UInt8('&') && b2 == UInt8('&')) ||
                                          (b1 == UInt8('|') && b2 == UInt8('|')) || (b1 == UInt8('?') && b2 == UInt8('?')))
                is_assign = true
              elseif b1 == UInt8('>') && b2 == UInt8('>') && b3 == UInt8('>') && b4 == UInt8('=')
                is_assign = true
              end
            end
          end
          if is_assign
            for fi in eachindex(fn_stack)
              fn_stack[fi] = (fn_stack[fi][1], fn_stack[fi][2], true)
            end
          end
        end
      end
      prev_was_incdec = t.kind == :punct && prev_t.kind == :punct && t.from == prev_t.to + 1 &&
                        ((src[t.from] == UInt8('+') && src[prev_t.from] == UInt8('+')) ||
                         (src[t.from] == UInt8('-') && src[prev_t.from] == UInt8('-')))
      prev_was_ctrl = t.kind == :name && !l2.prop && (word(l2, t) in ctrl)
      prev_was_arrow = false
      prev_closed_fn_paren = false
      prev_t = t
    end
  end
  # Emit live-binding subscriptions for imported slots
  for k in sort!(collect(keys(slot_decls)))
    decls = slot_decls[k]
    assigns = slot_assigns[k]
    push!(binds, "let " * join(decls, ", ") * "; __lm_i.s($k, __m => { " * join(assigns, " ") * " });")
  end
  # Forward live updates from re-exported modules
  for k in sort!(collect(reexport_slots))
    push!(binds, "__lm_i.s($k, () => __lm_x.n());")
  end
  # The code with the edits: what's taken out keeps its line breaks, so each line of the rest stays on its line
  out = IOBuffer()
  at = 1
  for (from, to, put) in sort!(edits)
    from < at && continue
    write(out, @view src[at:from-1])
    write(out, put)
    for k in from:to
      src[k] == UInt8('\n') && write(out, '\n')
    end
    at = to + 1
  end
  at <= length(src) && write(out, @view src[at:end])
  head = join(binds, " ")
  isempty(exported) || (head *= " __lm_x({" * join(("$(n[1] == '"' ? n : quoted(n)): () => $v" for (n, v) in exported), ", ") * "}); __lm_x.n();")
  for k in stars
    head *= " __lm_x.star(__lm_i($k));"
  end
  result = Converted(head * String(take!(out)), imports)
  length(MODULE_CACHE) >= 256 && empty!(MODULE_CACHE)
  MODULE_CACHE[h] = str => result
  result
end

"""
The script that gives LOADER the module `m`, whose address is `address`, as
a function. `url` is what `import.meta.url` is, and `imports` the addresses of
the modules that it imports, in the order of `m.imports`, made whole.
"""
wrapped(m::Converted, address, url, imports; async=false) =
  "globalThis[Symbol.for('ladder.modules')].define(" * quoted(address) * ", " * quoted(url) * ", [" * join(quoted.(imports), ", ") * "], " *
  (async ? "async " : "") * "function (__lm_x, __lm_i, __lm_meta, __lm_import) {'use strict'; " * m.code * "\n})"

const LOADER = raw"""
(function (native) {
'use strict'
// Each module by its address: what it imports, its function, the object of what it exports, and whether it has run
const modules = new Map()
const KEY = Symbol.for('ladder.modules')

function define(address, url, imports, run) {
  if (modules.has(address)) return
  const exports = Object.create(null)
  Object.defineProperty(exports, Symbol.toStringTag, {value: 'Module'})
  modules.set(address, {address, url, imports, run, exports, subs: [], notifying: false, state: 0, promise: undefined})
}

function notify(m) {
  if (m.notifying || !m.subs.length) return
  m.notifying = true
  try {
    for (let i = 0; i < m.subs.length; i++) m.subs[i](m.exports)
  } finally {
    m.notifying = false
  }
}

// What a module calls to say what it exports: a getter for each name, so a value that the module changes is seen
function exporter(m) {
  const x = getters => { for (const name in getters) Object.defineProperty(m.exports, name, {get: getters[name], enumerable: true, configurable: true}) }
  x.star = other => {
    for (const name of Object.keys(other))
      if (name !== 'default' && !Object.prototype.hasOwnProperty.call(m.exports, name))
        Object.defineProperty(m.exports, name, {get: () => other[name], enumerable: true, configurable: true})
  }
  x.n = () => notify(m)
  return x
}

function importsOf(m) {
  const get = k => modules.get(m.imports[k]).exports
  get.s = (k, fn) => {
    const dep = modules.get(m.imports[k])
    dep.subs.push(fn)
    fn(dep.exports)
  }
  return get
}

// `import(address)` in the module at `from`: the module, once it and what it imports have come and have run
const importer = from => address => new Promise((ok, no) => {
  const attempt = () => {
    let got
    try { got = native.gather(String(address), from) } catch (e) { return no(e) }
    if (got === false) return setTimeout(attempt, 30)
    try { Promise.resolve(run(got)).then(() => ok(modules.get(got).exports), no) } catch (e) { no(e) }
  }
  attempt()
})

// Run the module at `address`, after the modules that it imports. Gives a promise when one of them waits for something.
function run(address) {
  const m = modules.get(address)
  if (!m) throw new Error('The module ' + address + ' is missing')
  if (m.state) return m.promise
  m.state = 1
  const waits = []
  for (const a of m.imports) { const p = run(a); if (p) waits.push(p) }
  const go = () => {
    const meta = {url: m.url, resolve: name => native.resolve(String(name), m.url)}
    const r = m.run.call(undefined, exporter(m), importsOf(m), meta, importer(m.address))
    if (r && typeof r.then === 'function') return r.then(() => { m.state = 2; notify(m) })
    m.state = 2
    notify(m)
  }
  if (waits.length) return m.promise = Promise.all(waits).then(go)
  const r = go()
  if (r) return m.promise = r
  return r
}

globalThis[KEY] = {define, run}
})
"""

export Converted, script_of, wrapped, LOADER
