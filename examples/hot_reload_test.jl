# Tests that a change to a constant reaches every file that uses it, in
# hot_reload.jl. An app's files use its file of constants in three ways: by an
# @use line of their own, through another file that uses it, and through one
# file that hands on the names of several (as Ladder's files could, with one
# line for its twelve low files). Before, a file that the reload reached first
# through another file was done with, and kept the constant's old value.
#
#     KIP_FROZEN=1 julia --project=. examples/hot_reload_test.jl

using Kip, Logging, Test

ENV["KIP_FROZEN"] = "1"   # Kip loads each file from its source, so each has a module to load changes into

# The parts of hot_reload.jl that read a file's code and run what changed in it. The parts that
# are about its window stay out. HOT_RELOAD_FILE names another copy of the file to test.
const WINDOW_PARTS = ("GLFW", "MiniFB", "ARGS", "started", "Threads.", "entry", "KIP_FROZEN", "while true", "using Kip")
for ex in Meta.parseall(read(get(ENV, "HOT_RELOAD_FILE", joinpath(@__DIR__, "hot_reload.jl")), String)).args
  ex isa Expr || continue
  any(part -> occursin(part, string(ex)), WINDOW_PARTS) && continue
  Core.eval(@__MODULE__, ex)
end
const saved = Ref(false)
restart!() = (restart[] = true)

"Write `text` to `path` with a strictly newer mtime so fast tests never collide on filesystem timestamps"
save_file(path, text) = begin
  old = isfile(path) ? mtime(path) : 0.0
  mkpath(dirname(path))
  write(path, text)
  # Ensure mtime advances even if two writes happen within the same filesystem tick
  while mtime(path) == old
    sleep(0.005)
    write(path, text)
  end
  path
end

"Run `f` with stdout and stderr silenced"
quiet(f) = with_logger(NullLogger()) do
  redirect_stdio(stdout=devnull, stderr=devnull) do
    f()
  end
end

"A folder of files that use each other as an app's files do, with `gap` as the value of the constant that they all use"
app_in(dir, gap) = begin
  write(joinpath(dir, "look.jl"), "export GAP, PAD\nconst GAP = $gap\nconst PAD = 3\n")
  # Uses the constants by a line of its own
  write(joinpath(dir, "flow.jl"), "@use \"./look\" exports...\nexport wide\nwide() = GAP * 2\n")
  # Hands on every name of the two files, and defines nothing
  write(joinpath(dir, "base.jl"), """
    @use "./look" => LowLook exports...
    @use "./flow" => LowFlow exports...
    for low in (LowLook, LowFlow), name in names(low)
      name === nameof(low) || Core.eval(@__MODULE__, Expr(:export, name))
    end
    """)
  # Uses the constants by a line of its own, and through flow.jl too
  write(joinpath(dir, "faces.jl"), """
    @use "./look" exports...
    @use "./flow" exports...
    export tall, gap_now
    const TALL = GAP + 10
    tall() = TALL
    gap_now() = GAP
    """)
  # Uses them only through base.jl
  write(joinpath(dir, "user.jl"), """
    @use "./base" exports...
    export room, gap_here
    const ROOM = GAP + 100
    room() = ROOM
    gap_here() = GAP
    """)
  write(joinpath(dir, "app.jl"), "@use \"./faces\" => Faces\n@use \"./user\" => User\n@use \"./flow\" => Flow\n")
  dir
end

"The value that `f()` gives in the file `name` of `dir`, with the code that's loaded now"
ask(dir, name, f) = Base.invokelatest(getglobal(Kip.modules[joinpath(dir, name)], f))
"The value of the constant `c` in the file `name` of `dir` now"
value(dir, name, c) = Base.invokelatest(getglobal, Kip.modules[joinpath(dir, name)], c)

@testset "a new value of a constant reaches each file that uses it, however it gets it" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()
  @test ask(dir, "faces.jl", :tall) == 11 && ask(dir, "user.jl", :room) == 101 && ask(dir, "flow.jl", :wide) == 2
  # Save the file of constants with another value, and load what changed
  write(joinpath(dir, "look.jl"), "export GAP, PAD\nconst GAP = 5\nconst PAD = 3\n")
  with_logger(NullLogger()) do
    redirect_stdout(devnull) do
      update!(sources[joinpath(dir, "look.jl")])
    end
  end
  @test !restart[]                                # no struct changed, so no window opens again
  @test value(dir, "look.jl", :GAP) == 5 && value(dir, "look.jl", :PAD) == 3
  # A file with a line of its own for the constants
  @test ask(dir, "flow.jl", :wide) == 10
  # A file that has such a line and uses flow.jl too: the reload can reach it through flow.jl first
  @test value(dir, "faces.jl", :GAP) == 5
  @test ask(dir, "faces.jl", :gap_now) == 5       # a function that uses the constant
  @test value(dir, "faces.jl", :TALL) == 15       # a constant made from it
  @test ask(dir, "faces.jl", :tall) == 15
  # A file that gets the constants only through the file that hands them on
  @test value(dir, "base.jl", :GAP) == 5
  @test value(dir, "user.jl", :GAP) == 5
  @test ask(dir, "user.jl", :gap_here) == 5
  @test value(dir, "user.jl", :ROOM) == 105
  @test ask(dir, "user.jl", :room) == 105
end

@testset "a change to a function still reaches the files that call it, and nothing else runs again" begin
  dir = app_in(realpath(mktempdir()), 2)
  Kip.require(joinpath(dir, "app.jl"))
  track!()
  @test ask(dir, "flow.jl", :wide) == 4
  write(joinpath(dir, "flow.jl"), "@use \"./look\" exports...\nexport wide\nwide() = GAP * 3\n")
  said = mktemp() do path, io
    redirect_stdout(io) do
      update!(sources[joinpath(dir, "flow.jl")])
    end
    flush(io)
    read(path, String)
  end
  @test ask(dir, "flow.jl", :wide) == 6
  @test value(dir, "faces.jl", :TALL) == 12 && value(dir, "user.jl", :ROOM) == 102
  # No constant changed, so no file that uses flow.jl ran a line again
  @test occursin("1 change", said) && !occursin("that use", said)
  # Adding a closure inside a function creates compiler `#` bindings, which must not trigger downstream reloads
  save_file(joinpath(dir, "flow.jl"), "@use \"./look\" exports...\nexport wide\nwide() = sum(x -> x * GAP, (1, 2, 3))\n")
  said2 = mktemp() do path, io
    redirect_stdout(io) do
      update!(sources[joinpath(dir, "flow.jl")])
    end
    flush(io)
    read(path, String)
  end
  @test ask(dir, "flow.jl", :wide) == 12
  @test occursin("1 change", said2) && !occursin("that use", said2)
end

@testset "a newly added file is watched, re-exported through base.jl, and hot-reloads on later edits" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()
  restart[] = false

  # Create a new file after startup and wire it into base.jl
  extra = save_file(joinpath(dir, "extra.jl"), "export EXTRA, bonus\nconst EXTRA = 7\nbonus() = EXTRA * 2\n")
  save_file(joinpath(dir, "base.jl"), """
    @use "./look" => LowLook exports...
    @use "./flow" => LowFlow exports...
    @use "./extra" => LowExtra exports...
    for low in (LowLook, LowFlow, LowExtra), name in names(low)
      name === nameof(low) || Core.eval(@__MODULE__, Expr(:export, name))
    end
    """)
  @test changed_on_disk()
  quiet(reload!)
  @test !restart[]
  @test haskey(sources, extra)
  @test !changed_on_disk()
  # Newly imported bindings reached base.jl AND downstream user.jl
  @test value(dir, "base.jl", :EXTRA) == 7
  @test value(dir, "user.jl", :EXTRA) == 7
  @test ask(dir, "user.jl", :bonus) == 14

  # Edit the newly added file: update an existing constant AND add a brand-new export
  save_file(extra, "export EXTRA, EXTRA2, bonus\nconst EXTRA = 20\nconst EXTRA2 = 99\nbonus() = EXTRA * 3\n")
  @test changed_on_disk()
  quiet(reload!)
  @test !restart[]
  @test !changed_on_disk()
  @test value(dir, "extra.jl", :EXTRA) == 20
  @test value(dir, "base.jl", :EXTRA) == 20 && value(dir, "base.jl", :EXTRA2) == 99
  @test value(dir, "user.jl", :EXTRA) == 20 && value(dir, "user.jl", :EXTRA2) == 99
  @test ask(dir, "user.jl", :bonus) == 60
end

@testset "adding @use before the new file exists recovers automatically when the file is created" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()
  restart[] = false

  # Save flow.jl referencing a file and a folder module that do not exist yet
  save_file(joinpath(dir, "flow.jl"), """
    @use "./look" exports...
    @use "./added" ADD_VAL
    @use "./subpkg" SUB_VAL
    export wide, combined
    const COMBINED = GAP + ADD_VAL + SUB_VAL
    wide() = GAP * 2
    combined() = COMBINED
    """)
  quiet(reload!)
  @test any(sources[joinpath(dir, "flow.jl")].failed)
  @test !changed_on_disk()   # must not spin while waiting for files

  # Creating the first file retries, loads & tracks it, while still waiting for subpkg
  added = save_file(joinpath(dir, "added.jl"), "export ADD_VAL\nconst ADD_VAL = 10\n")
  @test changed_on_disk()
  quiet(reload!)
  @test haskey(sources, added)
  @test !changed_on_disk()

  # Creating the empty folder alone must not trigger a premature retry
  mkdir(joinpath(dir, "subpkg"))
  @test !changed_on_disk()

  # Creating subpkg/main.jl completes the @use and retries the dependent const automatically
  submain = save_file(joinpath(dir, "subpkg", "main.jl"), "export SUB_VAL\nconst SUB_VAL = 100\n")
  @test changed_on_disk()
  quiet(reload!)
  @test haskey(sources, submain)
  @test !any(sources[joinpath(dir, "flow.jl")].failed)
  @test !changed_on_disk()
  @test value(dir, "flow.jl", :COMBINED) == 111
  @test ask(dir, "flow.jl", :combined) == 111
end

@testset "a new file with a syntax or runtime error on first load recovers cleanly when fixed" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()

  # 1. Syntax error on first load
  bad_parse = save_file(joinpath(dir, "bad_parse.jl"), "export PVAL\nconst PVAL = (1 +\n")
  save_file(joinpath(dir, "flow.jl"), """
    @use "./look" exports...
    @use "./bad_parse" PVAL
    export wide, pval
    wide() = GAP * 2
    pval() = PVAL
    """)
  quiet(reload!)
  @test !haskey(Kip.modules, bad_parse)   # half-loaded module was cleaned up
  @test !haskey(sources, bad_parse)
  @test !changed_on_disk()

  save_file(bad_parse, "export PVAL\nconst PVAL = 42\n")
  @test changed_on_disk()
  quiet(reload!)
  @test haskey(sources, bad_parse)
  @test !any(sources[joinpath(dir, "flow.jl")].failed)
  @test ask(dir, "flow.jl", :pval) == 42

  # 2. Runtime error partway through a new file (lines after the error never ran)
  bad_run = save_file(joinpath(dir, "bad_run.jl"), "export R1, R2\nconst R1 = undefined_symbol_xyz\nconst R2 = 55\n")
  save_file(joinpath(dir, "flow.jl"), """
    @use "./look" exports...
    @use "./bad_parse" PVAL
    @use "./bad_run" R1 R2
    export wide, pval, rsum
    wide() = GAP * 2
    pval() = PVAL
    rsum() = R1 + R2
    """)
  quiet(reload!)
  @test !haskey(Kip.modules, bad_run)     # half-loaded module was cleaned up
  @test !haskey(sources, bad_run)
  @test !changed_on_disk()

  save_file(bad_run, "export R1, R2\nconst R1 = 44\nconst R2 = 55\n")
  @test changed_on_disk()
  quiet(reload!)
  @test haskey(sources, bad_run)
  @test !any(sources[joinpath(dir, "flow.jl")].failed)
  @test ask(dir, "flow.jl", :rsum) == 99  # both R1 and R2 ran cleanly
end

@testset "chained new files recover when the deepest missing file is created" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()

  chain_a = save_file(joinpath(dir, "chain_a.jl"), "@use \"./chain_b\" BVAL\nexport AVAL\nconst AVAL = BVAL + 1\n")
  save_file(joinpath(dir, "flow.jl"), """
    @use "./look" exports...
    @use "./chain_a" AVAL
    export wide, aval
    wide() = GAP * 2
    aval() = AVAL
    """)
  quiet(reload!)
  @test !haskey(Kip.modules, chain_a)
  @test !changed_on_disk()

  chain_b = save_file(joinpath(dir, "chain_b.jl"), "export BVAL\nconst BVAL = 30\n")
  @test changed_on_disk()
  quiet(reload!)
  @test haskey(sources, chain_a) && haskey(sources, chain_b)
  @test !any(sources[joinpath(dir, "flow.jl")].failed)
  @test ask(dir, "flow.jl", :aval) == 31
end

@testset "bracketed @use tracks newly added files and propagates their edits" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()

  sub = joinpath(dir, "sub")
  p = save_file(joinpath(sub, "p.jl"), "export P\nconst P = 3\n")
  q = save_file(joinpath(sub, "q.jl"), "export Q\nconst Q = 4\n")
  save_file(joinpath(dir, "flow.jl"), """
    @use "./look" exports...
    @use $(repr(sub)) [
      "./p" P
      "./q" Q
    ]
    export wide, pq
    wide() = GAP * 2
    pq() = P + Q
    """)
  quiet(reload!)
  @test haskey(sources, p) && haskey(sources, q)
  @test ask(dir, "flow.jl", :pq) == 7

  save_file(p, "export P\nconst P = 10\n")
  quiet(reload!)
  @test ask(dir, "flow.jl", :pq) == 14
end

@testset "a new file with a struct does not restart on add, and restarts users when fields change" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()
  restart[] = false

  nt = save_file(joinpath(dir, "newtypes.jl"), "export Box\nstruct Box\n  w::Int\nend\n")
  save_file(joinpath(dir, "flow.jl"), """
    @use "./look" exports...
    @use "./newtypes" Box
    export wide, make_box
    wide() = GAP * 2
    make_box() = Box(GAP)
    """)
  quiet(reload!)
  @test !restart[]
  @test haskey(sources, nt)
  b1 = ask(dir, "flow.jl", :make_box)
  @test b1.w == 1

  # Now change Box's fields in the newly added file
  save_file(nt, "export Box\nstruct Box\n  w::Int\n  h::Int\nend\nBox(w) = Box(w, 2)\n")
  quiet(reload!)
  @test restart[]
  b2 = ask(dir, "flow.jl", :make_box)
  @test b2.w == 1 && b2.h == 2
  restart[] = false
end

@testset "dynamically Kip.required new files are noticed by the watcher and hot-reloaded" begin
  dir = app_in(realpath(mktempdir()), 1)
  Kip.require(joinpath(dir, "app.jl"))
  track!()
  @test !changed_on_disk()

  lazy = save_file(joinpath(dir, "lazy.jl"), "export ping\nping() = 1\n")
  Kip.require(lazy)
  @test changed_on_disk()   # watcher notices Kip.modules grew without waiting for a redraw
  quiet(reload!)
  @test haskey(sources, lazy)
  @test !changed_on_disk()
  @test ask(dir, "lazy.jl", :ping) == 1

  save_file(lazy, "export ping\nping() = 2\n")
  @test changed_on_disk()
  quiet(reload!)
  @test ask(dir, "lazy.jl", :ping) == 2
end

@testset "simultaneous edit orders stale files by their new @use dependencies" begin
  dir = app_in(realpath(mktempdir()), 1)
  zzz = save_file(joinpath(dir, "zzz.jl"), "export Z1\nconst Z1 = 1\n")
  Kip.require(joinpath(dir, "app.jl"))
  Kip.require(zzz)
  track!()

  # flow.jl sorts alphabetically BEFORE zzz.jl, and adds a brand-new @use for a brand-new symbol in zzz.jl
  save_file(zzz, "export Z1, Z2\nconst Z1 = 1\nconst Z2 = 77\n")
  save_file(joinpath(dir, "flow.jl"), """
    @use "./look" exports...
    @use "./zzz" Z2
    export wide, z2
    wide() = GAP * 2
    z2() = Z2
    """)
  quiet(reload!)
  @test !any(sources[joinpath(dir, "flow.jl")].failed)
  @test ask(dir, "flow.jl", :z2) == 77
end

"What `f()` prints to stderr"
complaint(f) = mktemp() do path, io
  redirect_stderr(f, io)
  flush(io)
  read(path, String)
end

@testset "an error while hot reload looks at the files is printed in full, once, and goes no further" begin
  last_check[] = ""
  broken() = Base.uv_error("write", Base.UV_EPIPE)
  worked = Ref(true)
  said = complaint(() -> worked[] = check_files(broken))
  @test !worked[]
  @test occursin("broken pipe (EPIPE)", said)
  @test occursin("uv_error", said) && occursin("broken", said)   # Julia's own code, which isn't watched
  @test occursin(r"^\d\d:\d\d:\d\d ", said)
  @test complaint(() -> check_files(broken)) == ""                # the same again
  @test check_files(() -> nothing)
  @test_throws InterruptException check_files(() -> throw(InterruptException()))
end

@testset "an error that closes the window is printed with its whole trace" begin
  src = Source("/tmp/none.jl", @__MODULE__, 0.0, [])
  ex = :(Base.uv_error("write", Base.UV_EPIPE))
  @test occursin("uv_error", complaint(() -> run!(src, LineNumberNode(1), ex; full=true)))
  @test !occursin("uv_error", complaint(() -> run!(src, LineNumberNode(1), ex)))
end
