# Run an example so that the window uses your changes as soon as you save them.
# What the window shows stays as it was, so Finder stays in the same folder with
# the same files selected.
#
#     julia --project=. examples/hot_reload.jl examples/26_finder.jl ~/Desktop
#
# The arguments after the example go to the example. It watches the example's
# files and UI.jl's. The example needs a block at the end that opens its window
# when it's run on its own, as Finder, Disk Usage and the Clay website have:
#
#     if abspath(PROGRAM_FILE) == @__FILE__
#       open_finder(ARGS)
#     end
#
# When you save a file:
#   - Only the parts of it that you changed run again, so the caches at the top
#     of a file keep what's in them. A line that uses a name you changed runs
#     again too, here and in the files that use this one.
#   - If you change a struct's fields, the window can't use the new code, since
#     what it shows was made with the old fields. So the file and the files that
#     use it run again from the top, and the window opens again in the same place.
#   - If the file doesn't parse, none of it changes until you fix it.
#   - An error while the window draws or handles input is printed once, and the
#     window keeps its last picture. Save a fix and it carries on.
#   - If you add a new file and `@use` it (in either order), the new file is
#     watched as soon as it loads. If a `@use` fails because its file doesn't
#     exist yet or has an error, saving the file retries it automatically.
#   - A method you delete stays until you restart.
#
# Kip loads each file from its source here, not from its compiled caches, so that
# each file has a module to load changes into. That makes starting slower. It
# loads each repository from its own folder, as it is on your disk, and not from
# a copy of its last commit, so a library with nothing to commit is watched too.

const started = time()
using Kip, Logging
import GLFW

isempty(ARGS) && (println(stderr, "Give it an example to run: julia --project=. examples/hot_reload.jl examples/26_finder.jl"); exit(1))
const entry = realpath(popfirst!(ARGS))
ENV["KIP_FROZEN"] = "1"
# Load each repository from its own folder, even one with nothing to commit,
# since a snapshot of it in ~/.kip/refs isn't watched
ENV["KIP_WORKTREE"] = "1"

@use "github.com/jkroso/MiniFB.jl" => MiniFB

"""
Forget the layout of window `w`, so the next frame works it out again. An app
outside UI.jl's folder can load its own copy of UI.jl, so this calls the
`invalidate_layout!` of each copy of Interface/draw.jl that's loaded.
"""
invalidate_layout!(w) =
  for (path, mod) in Kip.modules
    endswith(path, joinpath("Interface", "draw.jl")) && Base.invokelatest(getglobal(mod, :invalidate_layout!), w)
  end

# The window's thread waits in GLFW for input, and Julia's timers don't run while
# it does. So the watcher needs a thread of its own.
Threads.threadpool() == :default && Threads.nthreads(:default) < 2 &&
  error("Hot reload needs a second thread to watch files. Run Julia without -t 1.")

"A file Kip loaded, the module it's in, and the code in it that last ran"
mutable struct Source
  path::String
  mod::Module
  mtime::Float64
  exprs::Vector{Tuple{LineNumberNode,Any}}
  failed::BitVector
end
Source(path, mod, mtime, exprs) = Source(path, mod, mtime, exprs, falses(length(exprs)))

const sources = Dict{String,Source}()
# Files a failed @use is waiting on (path => mtime when last seen; 0.0 if it doesn't exist yet)
const pending = Dict{String,Float64}()
# Modules Kip started loading on another thread that haven't finished `make_root!` yet
const in_flight = Tuple{String,Module}[]
# The watcher reads `sources`, `pending` and `in_flight` on its own thread
const watching = ReentrantLock()
# Set by the watcher when a file changes. The next frame loads it.
const saved = Threads.Atomic{Bool}(false)
# Set when the window has to open again
const restart = Ref(false)

short(path) = startswith(path, pwd()) ? relpath(path) : Base.contractuser(path)

"Print a line now. When the output goes to a file, Julia would hold it back."
say(io::IO, xs...) = (println(io, xs...); flush(io))
say(xs...) = say(stdout, xs...)

# --- reading code ------------------------------------------------------------

"Each top-level expression in the file at `path`, with the line it starts on"
top_level(path) = begin
  code = Meta.parseall(read(path, String), filename=path)
  exprs = Tuple{LineNumberNode,Any}[]
  line = LineNumberNode(1, Symbol(path))
  for ex in code.args
    if ex isa LineNumberNode
      line = ex
    else
      problem = parse_error(ex)
      problem === nothing || throw(problem)
      push!(exprs, (line, ex))
    end
  end
  exprs
end

parse_error(ex::Expr) =
  if ex.head in (:error, :incomplete)
    e = isempty(ex.args) ? nothing : ex.args[1]
    e isa Exception ? e : ErrorException(string(something(e, "incomplete code")))
  else
    for a in ex.args
      e = parse_error(a)
      e === nothing || return e
    end
    nothing
  end
parse_error(_) = nothing

"`ex` without its line numbers, to tell whether it changed or just moved"
bare(ex::Expr) =
  ex.head == :macrocall ? Expr(:macrocall, ex.args[1], nothing, map(bare, ex.args[3:end])...) :
                          Expr(ex.head, (bare(a) for a in ex.args if !(a isa LineNumberNode))...)
bare(x) = x

"The names that `ex` defines, like a function's or a struct's"
defines(ex) = begin
  names = Set{Symbol}()
  name(x) =
    if x isa Symbol
      push!(names, x)
    elseif x isa QuoteNode
      name(x.value)
    elseif Meta.isexpr(x, :.)
      name(x.args[end])
    elseif Meta.isexpr(x, (:call, :where, :(::), :curly, :<:)) && !isempty(x.args)
      name(x.args[1])
    end
  if Meta.isexpr(ex, (:function, :(=), :abstract, :primitive))
    name(ex.args[1])
  elseif Meta.isexpr(ex, :struct)
    name(ex.args[2])
  elseif Meta.isexpr(ex, (:const, :global, :block))
    foreach(a -> union!(names, defines(a)), ex.args)
  elseif Meta.isexpr(ex, :macrocall)
    # Docstrings, @kwdef and the like wrap a definition. The names an @use line
    # brings in are found by checking which values changed.
    foreach(a -> a isa Expr && union!(names, defines(a)), ex.args[3:end])
  end
  names
end

"Whether `ex` does something when it runs, rather than define a function or a type"
statement(ex) =
  !(Meta.isexpr(ex, (:function, :macro, :struct, :abstract, :primitive, :module, :macrocall,
                     :using, :import, :export, :public)) || Meta.isexpr(ex, :(=)) && signature(ex.args[1]))
signature(x) = Meta.isexpr(x, :call) || Meta.isexpr(x, (:where, :(::))) && signature(x.args[1])

mentions(ex::Symbol, names) = ex in names
mentions(ex::Expr, names) = any(a -> mentions(a, names), ex.args)
mentions(_, names) = false

inbrackets(ex) = Meta.isexpr(ex, (:vcat, :hcat, :vect))
bracket_rows(ex) =
  if Meta.isexpr(ex, (:hcat, :vect))
    [ex.args]
  else
    [Meta.isexpr(a, :row) ? a.args : Any[a] for a in ex.args if !(a isa LineNumberNode)]
  end

spec_string(x) = begin
  Meta.isexpr(x, :call) && length(x.args) >= 2 && x.args[1] === :(=>) && (x = x.args[2])
  Meta.isexpr(x, :...) && !isempty(x.args) && (x = x.args[1])
  x isa String ? x : nothing
end

"Resolve a `@use` path string relative to `dir` to a local filesystem path, or `nothing` if immutable/remote"
resolve_spec(dir, p) = begin
  startswith(p, "~/") && (p = homedir() * p[2:end])
  if startswith(p, "/")
    p
  elseif startswith(p, ".")
    normpath(dir, p)
  else
    m = match(Kip.gh_shorthand, p)
    m === nothing && return nothing
    user, repo, tag, sub = m.captures
    local_repo = Kip.findrepo(user, repo)
    local_repo === nothing && return nothing
    repo_key = joinpath(Kip.repos, user, repo)
    tag_key = tag === nothing ? nothing : String(tag)
    pkg = get(Kip.checkouts, (repo_key, realpath(local_repo), tag_key), nothing)
    if pkg === nothing
      for ((k_repo, _, k_tag), v) in Kip.checkouts
        k_repo == repo_key && k_tag == tag_key && (pkg = v; break)
      end
    end
    pkg === nothing && (pkg = realpath(local_repo))
    startswith(pkg, Kip.refs) && return nothing
    sub === nothing ? pkg : joinpath(pkg, sub)
  end
end

"The four paths Kip tries when completing `path` to a `.jl` file"
candidates(path) = begin
  name = Kip.pkgname(path)
  (path, path * ".jl", joinpath(path, "main.jl"), joinpath(path, "src", name * ".jl"))
end

"The existing file that Kip would complete `path` to, or `nothing`"
complete_file(path) = begin
  for c in candidates(path)
    isfile(c) && return realpath(c)
  end
  nothing
end

"The resolved local base paths that `ex`, an `@use` expression in `dir`, refers to"
use_paths(dir, ex) = begin
  out = String[]
  add_spec(s) = (p = resolve_spec(dir, s); p === nothing || push!(out, p))
  walk(x) = begin
    x isa Expr || return
    if Meta.isexpr(x, :macrocall) && !isempty(x.args) && x.args[1] === Symbol("@use") && length(x.args) >= 3
      base = spec_string(x.args[3])
      base === nothing && return
      rest = [a for a in x.args[4:end] if !(a isa LineNumberNode)]
      (isempty(rest) || !all(inbrackets, rest)) && add_spec(base)
      for a in rest
        inbrackets(a) || continue
        for row in bracket_rows(a)
          isempty(row) && continue
          sub = spec_string(row[1])
          sub === nothing && continue
          if startswith(base, ".") || startswith(base, "/") || startswith(base, "~/")
            resolved_base = resolve_spec(dir, base)
            resolved_base === nothing && continue
            sub_path = startswith(sub, "/") ? sub : startswith(sub, "~/") ? homedir() * sub[2:end] : normpath(resolved_base, sub)
            push!(out, sub_path)
          else
            add_spec(normpath(base, sub))
          end
        end
      end
    elseif x.head in (:block, :if, :elseif, :toplevel)
      foreach(walk, x.args)
    end
  end
  walk(ex)
  unique!(out)
end

"The module aliases (`=> Mod`) bound by an `@use` expression"
use_aliases(ex) = begin
  out = Set{Symbol}()
  add_alias(x) = Meta.isexpr(x, :call) && length(x.args) == 3 && x.args[1] === :(=>) && x.args[3] isa Symbol && push!(out, x.args[3])
  walk(x) = begin
    x isa Expr || return
    if Meta.isexpr(x, :macrocall) && !isempty(x.args) && x.args[1] === Symbol("@use") && length(x.args) >= 3
      add_alias(x.args[3])
      for a in x.args[4:end]
        inbrackets(a) || continue
        for row in bracket_rows(a)
          isempty(row) || add_alias(row[1])
        end
      end
    elseif x.head in (:block, :if, :elseif, :toplevel)
      foreach(walk, x.args)
    end
  end
  walk(ex)
  out
end

"Whether `ex` imports names with a splat (`exports...` or `path...`)"
uses_splat(ex::Expr) = ex.head === :... || any(uses_splat, ex.args)
uses_splat(_) = false

"The watched files that `ex`, an `@use` line in `src`, loads"
use_targets(src, ex) = begin
  out = String[]
  for base in use_paths(dirname(src.path), ex)
    file = complete_file(base)
    file !== nothing && haskey(sources, file) && push!(out, file)
  end
  unique!(out)
end

"Every watched file, each one after the files it uses"
load_order(exprs_of=s -> s.exprs) = begin
  order, done = Source[], Set{String}()
  visit(s) = begin
    s.path in done && return
    push!(done, s.path)
    for (_, ex) in exprs_of(s)
      for p in use_targets(s, ex)
        visit(sources[p])
      end
    end
    push!(order, s)
  end
  foreach(visit, sort!(collect(values(sources)), by=s -> s.path))
  order
end

"Stale watched files ordered using their current on-disk `@use` dependencies"
stale_order() = begin
  fresh = Dict{String,Vector{Tuple{LineNumberNode,Any}}}()
  for s in values(sources)
    isfile(s.path) && mtime(s.path) != s.mtime || continue
    try fresh[s.path] = top_level(s.path) catch end
  end
  [s for s in load_order(s -> get(fresh, s.path, s.exprs)) if isfile(s.path) && mtime(s.path) != s.mtime]
end

# How many files Kip had loaded when `track!` last ran
const loaded = Ref(0)

"Watch each file Kip has loaded that you can change. Kip's copies of GitHub packages never change."
track!() = begin
  added = String[]
  waiting = Tuple{String,Module}[]
  for (path, mod) in collect(Kip.modules)
    isabspath(path) && isfile(path) && !startswith(path, Kip.refs) && !haskey(sources, path) || continue
    if parentmodule(mod) !== mod
      push!(waiting, (path, mod))
      continue
    end
    exprs = try top_level(path) catch; continue end
    s = Source(path, mod, mtime(path), exprs)
    lock(() -> sources[path] = s, watching)
    push!(added, path)
  end
  lock(watching) do
    empty!(in_flight)
    append!(in_flight, waiting)
  end
  loaded[] = length(Kip.modules)
  added
end

"""
Watch the files Kip loaded since the last look. An example can load a file
while it runs, as Ladder does for the code in a `ui` block.
"""
track_new!() = begin
  has_ready = lock(watching) do
    any(((_, m),) -> parentmodule(m) === m, in_flight)
  end
  length(Kip.modules) == loaded[] && !has_ready && return String[]
  added = track!()
  isempty(added) || say("Watching ", plural(length(added), "more file", "more files"), " that the example loaded")
  added
end

pending_mtime(p) = isfile(p) ? mtime(p) : 0.0

"Collect missing or failed `@use` target paths from `ex` (and recursively from any untracked files it points to)"
pending_for!(out, dir, ex, visited) =
  for base in use_paths(dir, ex)
    file = complete_file(base)
    if file === nothing
      for c in candidates(base)
        p = normpath(c)
        out[p] = pending_mtime(p)
      end
    elseif !haskey(sources, file) && !(file in visited)
      push!(visited, file)
      out[file] = pending_mtime(file)
      exprs = try top_level(file) catch; continue end
      for (_, sub_ex) in exprs
        pending_for!(out, dirname(file), sub_ex, visited)
      end
    end
  end

"Rebuild the set of missing or broken files that failed `@use` lines are waiting for"
refresh_pending!() = begin
  next = Dict{String,Float64}()
  visited = Set{String}()
  for s in values(sources)
    any(s.failed) || continue
    for (i, (_, ex)) in enumerate(s.exprs)
      s.failed[i] || continue
      pending_for!(next, dirname(s.path), ex, visited)
    end
  end
  lock(watching) do
    empty!(pending)
    merge!(pending, next)
  end
end

pending_ready() =
  lock(watching) do
    any(((p, t),) -> (mt = pending_mtime(p); mt > 0.0 && mt != t), pending)
  end

"Whether a watched file changed, a pending file appeared or changed, or Kip loaded a new file"
changed_on_disk() =
  lock(watching) do
    any(s -> isfile(s.path) && mtime(s.path) != s.mtime, values(sources)) ||
    any(((p, t),) -> (mt = pending_mtime(p); mt > 0.0 && mt != t), pending) ||
    any(((_, m),) -> parentmodule(m) === m, in_flight)
  end || length(Kip.modules) != loaded[]

# --- running code ------------------------------------------------------------

"Leaves out the warning Julia gives when a docstring is replaced"
struct Quiet <: AbstractLogger
  next::AbstractLogger
end
Logging.min_enabled_level(l::Quiet) = Logging.min_enabled_level(l.next)
Logging.shouldlog(l::Quiet, level, _module, args...) = _module !== Base.Docs && Logging.shouldlog(l.next, level, _module, args...)
Logging.handle_message(l::Quiet, args...; kwargs...) = Logging.handle_message(l.next, args...; kwargs...)
Logging.catch_exceptions(l::Quiet) = Logging.catch_exceptions(l.next)

"Drop any newly-created Kip module that failed before `make_root!` so retrying loads it cleanly"
drop_half_loaded!(before_mods) = begin
  dropped = String[]
  for (p, m) in collect(Kip.modules)
    if !(p in before_mods) && parentmodule(m) !== m
      delete!(Kip.modules, p)
      push!(dropped, p)
    end
  end
  dropped
end

"""
Run `ex` in `src`'s module, as if Julia were including the file. Return whether
it worked. With `full`, an error is printed with its whole trace.
"""
run!(src, line, ex; full=false) = begin
  before_mods = Set(keys(Kip.modules))
  try
    with_logger(Quiet(current_logger())) do
      task_local_storage(:SOURCE_PATH, src.path) do
        Core.eval(src.mod, Expr(:toplevel, line, ex))
      end
    end
    true
  catch e
    dropped = drop_half_loaded!(before_mods)
    report("$(short(src.path)):$(line.line) failed", e, catch_backtrace(), dropped; full)
    false
  end
end

internal(n::Symbol) = startswith(String(n), '#')

"Each name in `m` and its value now. New code only sees new values, hence invokelatest."
values_in(m) = Base.invokelatest() do
  Dict{Symbol,Any}(n => getglobal(m, n) for n in names(m, all=true) if isdefinedglobal(m, n))
end

exports_in(m) = Base.invokelatest() do
  Set{Symbol}(names(m))
end

"""
Run the top-level expressions in `src` that `picks` chooses. Then run each later
statement that uses a name they defined, added or changed, or a name in `given`.

Julia 1.13 doesn't always drop the code it compiled with a constant's old value.
Code that picks between constants, like `use!(dark ? DARK : LIGHT)`, keeps the
old ones. So when a constant changes or appears, each definition that uses it
runs again too.
"""
rerun!(src, picks, given=Set{Symbol}()) = begin
  before = values_in(src.mod)
  exports_before = exports_in(src.mod)
  length(src.failed) == length(src.exprs) || (src.failed = falses(length(src.exprs)))
  changed() = Set(n for (n, v) in values_in(src.mod) if haskey(before, n) && before[n] !== v)
  added() = Set(n for (n, _) in values_in(src.mod) if !haskey(before, n) && !internal(n))
  hot = Set{Symbol}(given)
  ran = falses(length(src.exprs))
  run(i) = begin
    line, ex = src.exprs[i]
    prev_added = length(added())
    ok = run!(src, line, ex)
    src.failed[i] = !ok
    ran[i] = true
    now_added = added()
    union!(hot, defines(ex), changed(), now_added)
    # If an `@use "..." => Mod exports...` line brought in new bindings, mark its
    # module alias hot so re-export loops like `for low in (Mod, ...)` run again.
    length(now_added) > prev_added && union!(hot, use_aliases(ex))
  end
  picked = also = 0
  for (i, (_, ex)) in enumerate(src.exprs)
    if picks[i]
      picked += 1
      run(i)
    elseif statement(ex) && mentions(ex, hot)
      also += 1
      run(i)
    end
  end
  c = changed()
  a = added()
  rebind = union(c, a)
  for (i, (_, ex)) in enumerate(src.exprs)
    ran[i] || statement(ex) || !mentions(ex, rebind) || (also += 1; run(i))
  end
  c = changed()
  a = added()
  exports_after = exports_in(src.mod)
  exported_new = union(setdiff(exports_after, exports_before), intersect(a, exports_after))
  (; before, hot, changed=c, added=a, exported_new, picked, also)
end

plural(n, one, many) = n == 1 ? "1 $one" : "$n $many"
watch_summary(paths) =
  length(paths) <= 3 ? join(short.(paths), ", ", " and ") :
                       short(paths[1]) * " and " * plural(length(paths) - 1, "other file", "other files")

"Run what changed in `src` since it last ran, and what uses it"
update!(src) = begin
  exprs = try
    top_level(src.path)
  catch e
    report("$(short(src.path)) doesn't parse, so none of it changed", e, nothing)
    return
  end
  # An editor that writes a file in two steps can leave it empty for a moment
  isempty(exprs) && !isempty(src.exprs) && return
  left = Dict{Any,Int}()
  for (i, (_, ex)) in enumerate(src.exprs)
    i <= length(src.failed) && src.failed[i] && continue
    k = bare(ex)
    left[k] = get(left, k, 0) + 1
  end
  picks = map(exprs) do (_, ex)
    k = bare(ex)
    n = get(left, k, 0)
    n > 0 && (left[k] = n - 1)
    n == 0
  end
  had_failed = any(src.failed)
  src.exprs = exprs
  src.failed = falses(length(exprs))
  if !any(picks)
    had_failed && refresh_pending!()
    return say("$(short(src.path)): no code changed")
  end
  t = time()
  r = rerun!(src, picks)
  added_files = track!()
  say("Reloaded $(short(src.path)) in $(round(time() - t, digits=2)) s: ", plural(r.picked, "change", "changes"),
      r.also == 0 ? "" : ", and " * plural(r.also, "line that uses them", "lines that use them"))
  isempty(added_files) || say("Watching ", watch_summary(added_files))
  structs = [n for n in r.changed if haskey(r.before, n) && r.before[n] isa Type]
  isempty(structs) ? spread!(src, r) : reload_users!(src, structs)
  refresh_pending!()
end

"Retry the expressions in `src` that failed on an earlier reload"
retry!(src) = begin
  picks = copy(src.failed)
  any(picks) || return
  t = time()
  r = rerun!(src, picks)
  added_files = track!()
  say("Retried $(short(src.path)) in $(round(time() - t, digits=2)) s: ", plural(r.picked, "line", "lines"),
      r.also == 0 ? "" : ", and " * plural(r.also, "line that uses them", "lines that use them"))
  isempty(added_files) || say("Watching ", watch_summary(added_files))
  structs = [n for n in r.changed if haskey(r.before, n) && r.before[n] isa Type]
  isempty(structs) ? spread!(src, r) : reload_users!(src, structs)
  refresh_pending!()
end

"Retry failed expressions in watched files after a pending file appears or changes"
retry_failed!() = begin
  for s in load_order()
    any(s.failed) || continue
    retry!(s)
    restart[] && break
  end
end

"""
Run again the parts of the files that use `src` that used a name that changed
or appeared in it: their @use lines for `src`, then the statements that use
those names. Then do the same for the files that use those files, and so on.

Each file runs once, after every file that it uses, with what changed in all
of them. Most files of an app use its file of constants both themselves and
through other files. Such a file isn't done with when the first of those
reaches it, or it would keep the old value of a constant.
"""
spread!(src, r) = begin
  # What changed in each file so far, for the files that use it
  passed = Dict{String,Any}(src.path => (; changed=r.changed, added=r.added, exported_new=r.exported_new, hot=r.hot))
  for g in load_order()
    haskey(passed, g.path) && continue
    targets = [use_targets(g, ex) for (_, ex) in g.exprs]
    from = unique!(String[p for ps in targets for p in ps if haskey(passed, p)])
    isempty(from) && continue
    picks = map(enumerate(g.exprs)) do (i, (_, ex))
      (i <= length(g.failed) && g.failed[i]) && return true
      ps = targets[i]
      any(ps) do p
        haskey(passed, p) || return false
        info = passed[p]
        !isempty(info.changed) ||
          (uses_splat(ex) && !isempty(info.exported_new)) ||
          (!isempty(info.added) && mentions(ex, info.added))
      end
    end
    given = mapreduce(p -> passed[p].hot, union, from, init=Set{Symbol}())
    r2 = rerun!(g, picks, given)
    added_files = track!()
    r2.picked + r2.also == 0 && isempty(added_files) && continue
    # The file that you saved is named first, and a long list is cut short
    names = short.(sort!(from, by=p -> p != src.path))
    used = length(names) <= 3 ? join(names, ", ", " and ") : names[1] * " and " * plural(length(names) - 1, "other file", "other files")
    say("Reloaded $(short(g.path)): ", plural(r2.picked + r2.also, "line", "lines"), " that use ", used)
    isempty(added_files) || say("Watching ", watch_summary(added_files))
    structs = [n for n in r2.changed if haskey(r2.before, n) && r2.before[n] isa Type]
    isempty(structs) || return reload_users!(g, structs)
    passed[g.path] = (; changed=r2.changed, added=r2.added, exported_new=r2.exported_new,
                        hot=union(setdiff(r2.hot, given), r2.changed, r2.added))
  end
end

"""
A struct in `src` has new fields. What the window shows was made with the old
struct, and the methods in the files that use it are for the old struct too. So
run all of `src` and of each file that uses it, then open the window again.
"""
reload_users!(src, structs) = begin
  closed[] = time()
  say("The fields of ", join(structs, ", ", " and "), " changed. Running ", short(src.path),
          " and the files that use it again, then opening the window again.")
  affected = Set([src.path])
  order = load_order()
  for s in order
    any(((_, ex),) -> any(in(affected), use_targets(s, ex)), s.exprs) && push!(affected, s.path)
  end
  for s in order
    s.path in affected || continue
    rerun!(s, trues(length(s.exprs)))
    track!()
    # Kip runs a file's __init__ after it loads it
    Base.invokelatest(isdefinedglobal, s.mod, :__init__) && Base.invokelatest(getglobal(s.mod, :__init__))
  end
  restart!()
end

"Load the files that changed since they last ran"
reload!() = begin
  saved[] = false
  last_problem[] = ""
  track_new!()
  did = false
  pending_changed = pending_ready()
  stale = stale_order()
  for s in stale
    t = mtime(s.path)
    lock(() -> s.mtime = t, watching)
    update!(s)
    did = true
    restart[] && break
  end
  if !restart[] && pending_changed
    retry_failed!()
    did = true
  end
  track!()
  refresh_pending!()
  did && foreach(invalidate_layout!, shown)
end

# --- the window --------------------------------------------------------------

"""
Print an error, and the places in the watched files it went through. With
`full`, print the time and the whole trace. An error in Julia's own code or in
this file goes through no watched file, so the short form can't say where it was.
"""
report(what, e, bt, extra=String[]; full=false) = begin
  if full && bt !== nothing
    text = sprint((io, x) -> showerror(io, x, bt), e)
    return say(stderr, Libc.strftime("%H:%M:%S ", time()), what, ":\n  ", replace(text, "\n" => "\n  "))
  end
  say(stderr, what, ":\n  ", replace(sprint(showerror, e), "\n" => "\n  "))
  bt === nothing && return
  frames = unique(f -> (f.file, f.line), [f for f in stacktrace(bt) if haskey(sources, string(f.file)) || string(f.file) in extra])
  for f in first(frames, 5)
    say(stderr, "  in ", f.func, " at ", short(string(f.file)), ":", f.line)
  end
end

# The window would print the same error for every frame
const last_problem = Ref("")
window_error(what, e, bt) = begin
  msg = sprint(showerror, e)
  msg == last_problem[] && return
  last_problem[] = msg
  report(what, e, bt)
end

# What went wrong the last time that hot reload looked at the files
const last_check = Ref("")
"""
Call `f`, which looks at the files or loads them. An error in it is hot
reload's own, not the app's, so print all of it and keep the window open.
Return whether it worked. The watcher asks again while a file is still to be
loaded, so an error that comes back each time is printed once.
"""
check_files(f) = try
  f()
  true
catch e
  e isa InterruptException && rethrow()
  msg = sprint(showerror, e)
  if msg != last_check[]
    last_check[] = msg
    report("Hot reload couldn't look at the files", e, catch_backtrace(); full=true)
  end
  false
end

const shown = Base.IdSet{Any}()
# Where the window was when it closed to open again, and when the files started to run again
const place = Ref{Any}(nothing)
const closed = Ref(0.0)

const setters = (GLFW.SetKeyCallback, GLFW.SetMouseButtonCallback, GLFW.SetCursorPosCallback, GLFW.SetScrollCallback,
                 GLFW.SetDropCallback, GLFW.SetFramebufferSizeCallback, GLFW.SetWindowSizeCallback, GLFW.SetWindowPosCallback)

"Drop half-loaded Kip modules referenced in a failed dynamic load, and watch them for a fix"
recover_dynamic_load!(e, bt) = begin
  err = e
  files = Set{String}()
  while err isa LoadError
    isabspath(err.file) && isfile(err.file) && push!(files, realpath(err.file))
    err = err.error
  end
  for f in stacktrace(bt)
    p = string(f.file)
    isabspath(p) && isfile(p) && push!(files, realpath(p))
  end
  for p in files
    m = get(Kip.modules, p, nothing)
    if m !== nothing && parentmodule(m) !== m
      delete!(Kip.modules, p)
      lock(() -> pending[p] = mtime(p), watching)
    end
  end
end

"""
Catch the errors from the input handlers that MiniFB gave GLFW. An error would
otherwise end the window's loop and close it.
"""
guard_input!(w) =
  for set in setters
    inner = Ref{Any}(nothing)
    inner[] = set(w.glfw[1], (args...) -> begin
      n_before = length(Kip.modules)
      try
        inner[](args...)
      catch e
        bt = catch_backtrace()
        length(Kip.modules) > n_before && recover_dynamic_load!(e, bt)
        window_error("The window couldn't handle that input", e, bt)
      end
    end)
    inner[] === nothing && set(w.glfw[1], nothing)
  end

restart!() = begin
  restart[] = true
  # The app opens its first window again, so that's the one whose place is kept. A window that
  # the app opened later, like one for its settings, closes with it.
  for (i, w) in enumerate(copy(MiniFB.windows))
    i == 1 && (place[] = (GLFW.GetWindowPos(w.glfw[1]), GLFW.GetWindowSize(w.glfw[1])))
    close(w)
  end
  GLFW.PostEmptyEvent()
end

"""
MiniFB's loop calls this for each frame. Load the files that changed first, and
print an error from drawing rather than end the loop.
"""
MiniFB.redraw(w::MiniFB.Window) = begin
  if !(w in shown)
    push!(shown, w)
    guard_input!(w)
    if place[] !== nothing
      GLFW.SetWindowPos(w.glfw[1], place[][1]...)
      GLFW.SetWindowSize(w.glfw[1], place[][2]...)
      place[] = nothing
      say("The window opened again in $(round(time() - closed[], digits=1)) s")
    end
  end
  saved[] && check_files(reload!) && (last_check[] = "")
  restart[] && return
  n_before = length(Kip.modules)
  try
    invoke(MiniFB.redraw, Tuple{MiniFB.AbstractWindow}, w)
  catch e
    bt = catch_backtrace()
    length(Kip.modules) > n_before && recover_dynamic_load!(e, bt)
    window_error("The window couldn't draw, so it shows its last picture until you save a fix", e, bt)
  end
  # After the frame, since drawing it can load files, and the window may not draw again for a while
  check_files(track_new!)
end

"The block in `src` that opens its window when the file is run on its own"
opener(src) = begin
  for (line, ex) in src.exprs
    Meta.isexpr(ex, :if) && occursin("PROGRAM_FILE", string(ex.args[1])) && return (line, ex.args[2])
  end
  error("$(short(src.path)) has no `if abspath(PROGRAM_FILE) == @__FILE__` block to open its window")
end

# --- start -------------------------------------------------------------------

say("Loading $(short(entry))…")
Kip.require(entry, dirname(entry))
track!()
loaded[] = length(Kip.modules)
say("Loaded in $(round(Int, time() - started)) s. Watching $(length(sources)) files. Save one and the window uses it.")

"""
Sleep for `n` hundredths of a second. The watcher's thread is often the only one
in the default pool, so it shares it with tasks like the workers in Disk Usage's
scan. It sleeps in short steps and lets them run in between, or they'd never
run. The gc_safe sleep lets Julia collect garbage meanwhile.
"""
nap(n) = for _ in 1:n
  @ccall gc_safe=true usleep(10_000::Cuint)::Cint
  yield()
end

# Checking a file's time is quick, so the watcher can look 4 times a second
Threads.@spawn :default while true
  nap(25)
  changed_on_disk() || continue
  # Editors can write a file in more than one step. Give them time to finish.
  nap(5)
  saved[] = true
  # Wakes the window's loop from its wait, so it draws a frame
  GLFW.PostEmptyEvent()
end

while true
  restart[] = false
  ok = run!(sources[entry], opener(sources[entry])...; full=true)
  empty!(shown)
  restart[] && continue
  ok && break
  say(stderr, "Save a fix and the example starts again.")
  while !saved[]
    sleep(0.25)
  end
  check_files(reload!)
end
